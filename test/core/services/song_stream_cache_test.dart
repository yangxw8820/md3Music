import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:md3music/core/services/song_stream_cache.dart';

void main() {
  late Directory cacheDir;
  late HttpServer upstream;
  late SongStreamCacheService service;

  List<int> payload(int size) =>
      List<int>.generate(size, (index) => index % 251);

  setUp(() async {
    cacheDir = await Directory.systemTemp.createTemp('song_cache_test_');
    service = SongStreamCacheService(
      cacheDirProvider: () async => cacheDir,
      allowLoopbackTarget: true,
    );
  });

  tearDown(() async {
    await service.dispose();
    if (cacheDir.existsSync()) {
      await cacheDir.delete(recursive: true);
    }
  });

  Future<void> startUpstream(List<int> data) async {
    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((request) async {
      final length = data.length;
      var start = 0;
      var end = length - 1;
      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
      if (rangeHeader != null) {
        final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(rangeHeader);
        if (match != null) {
          start = int.parse(match.group(1)!);
          if (start >= length) {
            request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
            request.response.headers
                .set(HttpHeaders.contentRangeHeader, 'bytes */$length');
            await request.response.close();
            return;
          }
          final endText = match.group(2)!;
          end = endText.isEmpty
              ? length - 1
              : min(int.parse(endText), length - 1);
        }
      }
      request.response.statusCode = rangeHeader == null
          ? HttpStatus.ok
          : HttpStatus.partialContent;
      request.response.headers.contentType = ContentType('audio', 'mpeg');
      if (rangeHeader != null) {
        request.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/$length',
        );
      }
      request.response.headers.contentLength = end - start + 1;
      request.response.add(data.sublist(start, end + 1));
      await request.response.close();
    });
  }

  /// 等播放器读完后，服务端还要把 .part 改名；轮询少量时间避免断言与落盘竞态。
  Future<File?> waitForCachedFile(int minBytes) async {
    for (var attempt = 0; attempt < 100; attempt++) {
      if (cacheDir.existsSync()) {
        for (final entity in cacheDir.listSync()) {
          if (entity is! File) continue;
          final name = entity.path;
          if (name.endsWith('.part') || name.endsWith('.json')) continue;
          if (entity.lengthSync() >= minBytes) return entity;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return null;
  }

  Future<({int status, List<int> bytes})> fetch(
    String url, {
    String? range,
  }) async {
    final client = HttpClient();
    try {
      final request = await client.getUrl(Uri.parse(url));
      if (range != null) {
        request.headers.set(HttpHeaders.rangeHeader, range);
      }
      final response = await request.close();
      final bytes = await response.fold<List<int>>(
        <int>[],
        (buffer, chunk) => buffer..addAll(chunk),
      );
      return (status: response.statusCode, bytes: bytes);
    } finally {
      client.close(force: true);
    }
  }

  test('完整播放后落盘，二次播放零网络（上游已关闭）', () async {
    final data = payload(256 * 1024);
    await startUpstream(data);
    await service.prepare();
    final proxyUrl = service.rewritePlaybackUrl(
      url: 'http://127.0.0.1:${upstream.port}/music/a.mp3?sig=abc',
    )!;
    expect(proxyUrl, contains('/song?'));

    final first = await fetch(proxyUrl);
    // 未带 Range 的客户端（Media Foundation）拿 200，安卓 ExoPlayer 走 206
    expect(first.status, HttpStatus.ok);
    expect(first.bytes, data);

    // 完成落盘：.part 已改名，正式文件可被命中
    final cachedFile = await waitForCachedFile(data.length);
    expect(cachedFile, isNotNull);
    final cached = service.rewritePlaybackUrl(
      url: 'http://127.0.0.1:${upstream.port}/music/a.mp3?sig=changed',
    )!;
    expect(cached.startsWith('file://'), isTrue);
    expect(File(Uri.parse(cached).toFilePath()).lengthSync(), data.length);

    // 关闭上游后仍能完整读出（证明走磁盘而非网络）
    await upstream.close(force: true);
    final second = await fetch(proxyUrl);
    expect(second.bytes, data);
  });

  test('带 Range 的首次请求回 206 与 Content-Range', () async {
    final data = payload(32 * 1024);
    await startUpstream(data);
    await service.prepare();
    final proxyUrl = service.rewritePlaybackUrl(
      url: 'http://127.0.0.1:${upstream.port}/music/b.mp3',
    )!;
    final result = await fetch(proxyUrl, range: 'bytes=0-');
    expect(result.status, HttpStatus.partialContent);
    expect(result.bytes, data);
  });

  test('有界分段请求走纯转发（不落盘、长度与请求一致）', () async {
    final data = payload(16 * 1024);
    await startUpstream(data);
    await service.prepare();
    final proxyUrl = service.rewritePlaybackUrl(
      url: 'http://127.0.0.1:${upstream.port}/music/c.mp3',
    )!;
    final result = await fetch(proxyUrl, range: 'bytes=0-1023');
    expect(result.status, HttpStatus.partialContent);
    expect(result.bytes, data.sublist(0, 1024));
    // 有界请求不产生缓存条目
    expect(await service.cacheSizeBytes(), 0);
  });

  test('带签名的直链共享同一缓存键', () async {
    await startUpstream(payload(1024));
    await service.prepare();
    final a = service.rewritePlaybackUrl(
      url: 'http://127.0.0.1:${upstream.port}/music/a.mp3?sig=1&t=2',
    )!;
    final b = service.rewritePlaybackUrl(
      url: 'http://127.0.0.1:${upstream.port}/music/a.mp3?sig=9&t=8',
    )!;
    // 签名不同 → 代理 URL 的 u 参数不同，但缓存键必须一致
    expect(
      Uri.parse(a).queryParameters['k'],
      Uri.parse(b).queryParameters['k'],
    );
    // 不同音质（路径不同）必须分开缓存
    final otherQuality = service.rewritePlaybackUrl(
      url: 'http://127.0.0.1:${upstream.port}/music/a.flac',
    )!;
    expect(otherQuality, isNot(a));
  });

  test('酷狗直链：日期分片 / 鉴权 hash / 主机变化都不影响缓存键', () async {
    await startUpstream(payload(1024));
    await service.prepare();
    // 同一首歌、同一音质，两次 /song/url 解析出的真实直链（取自实际响应）：
    // 日期段、紧随其后的 hash（也就是 Song.id）每次都变，只有文件名稳定。
    const first =
        'http://fs.youthandroid2.kugou.com/202611301101/'
        '42245c8786a608706d0f8f8bfe85d0b8/v3/5e5ba787a1f218d3d24307050c197ba7/'
        'yp/full/ap3116_us2216037485_df4eonpn4ecxnu2nwbtt1puevc_pi411_'
        'mx88155622_qu128_pa967177915_ct530100_s2711193868.mp3';
    const second =
        'http://fs.youthandroid2.kugou.com/202611301112/'
        '5ecde0ba2dead9d1d69ba88d13abb2b8/v3/5e5ba787a1f218d3d24307050c197ba7/'
        'yp/full/ap3116_us2216037485_df4eonpn4ecxnu2nwbtt1puevc_pi411_'
        'mx88155622_qu128_pa967177915_ct530100_s2711193868.mp3';

    final a = service.rewritePlaybackUrl(url: first)!;
    final b = service.rewritePlaybackUrl(url: second)!;
    expect(
      Uri.parse(a).queryParameters['k'],
      Uri.parse(b).queryParameters['k'],
    );
    // 扩展名仍从 URL 推断
    expect(Uri.parse(a).queryParameters['x'], 'mp3');
    // CDN 主机轮换（fs2 → fs3）也应共用同一份缓存
    final otherHost = service.rewritePlaybackUrl(
      url: first.replaceFirst('youthandroid2', 'youthandroid3'),
    )!;
    expect(
      Uri.parse(otherHost).queryParameters['k'],
      Uri.parse(a).queryParameters['k'],
    );
    // 换音质（文件名里 qu 段不同）必须分开存
    final flac = service.rewritePlaybackUrl(
      url: first.replaceAll('_qu128_', '_qu320_').replaceAll('.mp3', '.flac'),
    )!;
    expect(
      Uri.parse(flac).queryParameters['k'],
      isNot(Uri.parse(a).queryParameters['k']),
    );
  });

  test('旧键（裸 sha1 / k2_ 前缀）文件在 prepare 时被清理', () async {
    File cacheFile(String name, int size) => File(
      '${cacheDir.path}${Platform.pathSeparator}$name',
    )..writeAsBytesSync(List<int>.filled(size, 7));

    final legacy = cacheFile(
      '0123456789abcdef0123456789abcdef01234567.mp3',
      512,
    );
    final legacyPart = cacheFile(
      '0123456789abcdef0123456789abcdef01234567.mp3.part',
      128,
    );
    // 上一代带 songId 的键（k2_）：songId 本身易变，这批缓存同样永远命不中
    final previous = cacheFile('k2_${'a' * 40}.mp3', 256);
    // 当前代键必须保留
    final current = cacheFile('k3_${'b' * 40}.mp3', 64);
    final keep = File('${cacheDir.path}${Platform.pathSeparator}notes.txt')
      ..writeAsStringSync('keep me');

    await service.prepare();

    expect(legacy.existsSync(), isFalse);
    expect(legacyPart.existsSync(), isFalse);
    expect(previous.existsSync(), isFalse);
    expect(current.existsSync(), isTrue);
    // 非缓存文件不受影响
    expect(keep.existsSync(), isTrue);
  });

  test('已有 .part 前缀时从断点续传，拼出的文件完整', () async {
    final data = payload(200 * 1024);
    await startUpstream(data);
    await service.prepare();
    final url = 'http://127.0.0.1:${upstream.port}/music/resume.mp3';
    final proxyUrl = service.rewritePlaybackUrl(url: url)!;
    final key = Uri.parse(proxyUrl).queryParameters['k']!;
    final ext = Uri.parse(proxyUrl).queryParameters['x']!;

    // 预置「上次听了 4096 字节就切歌」的前缀
    final partFile = File('${cacheDir.path}${Platform.pathSeparator}$key.$ext.part');
    partFile.writeAsBytesSync(data.sublist(0, 4096));

    final result = await fetch(proxyUrl);
    expect(result.status, HttpStatus.ok);
    expect(result.bytes, data);

    final finalFile = File('${cacheDir.path}${Platform.pathSeparator}$key.$ext');
    expect(finalFile.existsSync(), isTrue);
    expect(finalFile.readAsBytesSync(), data);
    expect(partFile.existsSync(), isFalse);
  });

  test('命中完整缓存时支持 Range（seek 不走网络）', () async {
    final data = payload(64 * 1024);
    await startUpstream(data);
    await service.prepare();
    final proxyUrl = service.rewritePlaybackUrl(
      url: 'http://127.0.0.1:${upstream.port}/music/range.mp3',
    )!;
    await fetch(proxyUrl);
    await upstream.close(force: true);
    // 等服务端把 .part 改名后再断言：fetch 拿到最后一个字节就返回，
    // 落盘是紧随其后的一步，不等会偶发「还没 rename」的假失败
    expect(await waitForCachedFile(data.length), isNotNull);

    final ranged = await fetch(proxyUrl, range: 'bytes=100-199');
    expect(ranged.status, HttpStatus.partialContent);
    expect(ranged.bytes, data.sublist(100, 200));
  });

  test('token 不正确时拒绝访问', () async {
    await startUpstream(payload(1024));
    await service.prepare();
    final proxyUrl = service.rewritePlaybackUrl(
      url: 'http://127.0.0.1:${upstream.port}/music/deny.mp3',
    )!;
    final tampered = proxyUrl.replaceFirst(RegExp(r't=[0-9a-f]+'), 't=deadbeef');
    final result = await fetch(tampered);
    expect(result.status, HttpStatus.forbidden);
  });

  test('未 prepare 时改写是空操作（不影响既有播放路径）', () {
    final url = 'http://127.0.0.1:${upstream.port}/music/none.mp3';
    final svc = SongStreamCacheService(
      cacheDirProvider: () async => cacheDir,
      allowLoopbackTarget: true,
    );
    expect(svc.rewritePlaybackUrl(url: url), url);
  });

  test('超限按最近使用时间淘汰，清理最久未用的歌', () async {
    await service.prepare();
    final now = DateTime.now();
    final old = File('${cacheDir.path}${Platform.pathSeparator}old.mp3')
      ..writeAsBytesSync(List<int>.filled(600 * 1024, 1));
    old.setLastModifiedSync(now.subtract(const Duration(days: 3)));
    final newer = File('${cacheDir.path}${Platform.pathSeparator}new.mp3')
      ..writeAsBytesSync(List<int>.filled(600 * 1024, 2));
    newer.setLastModifiedSync(now);

    await service.enforceLimit(800 * 1024);
    expect(old.existsSync(), isFalse);
    expect(newer.existsSync(), isTrue);
  });

  test('clearCache 保护正在播放的条目', () async {
    await service.prepare();
    final playing = File('${cacheDir.path}${Platform.pathSeparator}playing.mp3')
      ..writeAsBytesSync(List<int>.filled(1024, 1));
    final idle = File('${cacheDir.path}${Platform.pathSeparator}idle.mp3')
      ..writeAsBytesSync(List<int>.filled(1024, 2));
    service.setPlayingKey('playing');
    await service.clearCache();
    expect(playing.existsSync(), isTrue);
    expect(idle.existsSync(), isFalse);
  });

  test('clearCache 删除全部缓存文件', () async {
    await service.prepare();
    File('${cacheDir.path}${Platform.pathSeparator}a.mp3')
        .writeAsBytesSync(List<int>.filled(1024, 1));
    await service.clearCache();
    expect(cacheDir.listSync().whereType<File>(), isEmpty);
  });

  test('关闭缓存后不改写 URL（已有完整缓存也不读）', () async {
    await service.prepare();
    const url = 'http://127.0.0.1:9/music/disabled.mp3';
    final key = SongStreamCacheService.cacheKeyFor(url: url);
    File('${cacheDir.path}${Platform.pathSeparator}$key.mp3')
        .writeAsBytesSync(List<int>.filled(2048, 3));

    // 默认开启：命中完整缓存 → file://
    expect(service.rewritePlaybackUrl(url: url), startsWith('file:'));

    service.setEnabled(false);
    expect(service.isEnabled, isFalse);
    // 关闭后原样返回：播放器直连 CDN，既不读缓存也不走代理
    expect(service.rewritePlaybackUrl(url: url), url);

    service.setEnabled(true);
    expect(service.rewritePlaybackUrl(url: url), startsWith('file:'));
  });
}
