import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// 在线歌曲「边听边存」缓存服务。
///
/// 播放器不再直连 CDN，而是连本机回环代理：
///
/// ```
/// just_audio ──► http://127.0.0.1:<port>/song?k=<key>&x=<ext>&t=<token>&u=<b64url>
///                          │
///                          ├─ 命中完整缓存 → 直接按 Range 读磁盘（零网络）
///                          └─ 未命中 → 边向上游拉流边写 `<key>.<ext>.part`
/// ```
///
/// 三条设计原则：
/// 1. **只在顺序播放时落盘**：只有从 0 开始（或恰好接着已有前缀）的请求才写入，
///    seek 到中段的请求走纯转发——避免为「跳着听」的场景维护复杂的区间拼接，
///    也不会写坏前缀语义（part 文件永远表示「从 0 开始的连续前缀」）。
/// 2. **前缀续传**：用户中途切歌时保留 `.part`；下次再放同一首，从已有长度
///    续拉（`Range: bytes=<prefix>-`），不必从头再下。
/// 3. **原子完成**：下载长度等于上游总长才 `rename` 成正式文件；同时写 `.json`
///    记录总长，上游换文件（长度变化）时作废旧前缀重来，避免拼出坏音频。
///
/// 只绑定回环地址 + 每次进程启动随机 token：局域网与其它 App 无法借用代理。
class SongStreamCacheService {
  SongStreamCacheService({
    this.cacheDirProvider,
    this.httpClientFactory = HttpClient.new,
    this.bindPort = 0,
    this.allowLoopbackTarget = false,
  });

  static final SongStreamCacheService instance = SongStreamCacheService();

  /// 代理路由（唯一入口）。
  static const String routePath = '/song';

  /// 默认歌曲缓存上限：1GB（设置页可调）。
  static const int defaultMaxBytes = 1024 * 1024 * 1024;

  final Future<Directory> Function()? cacheDirProvider;
  final HttpClient Function() httpClientFactory;
  final int bindPort;

  /// 是否允许代理目标指向回环地址（仅单测需要；生产拒绝，防止代理被当成跳板）。
  final bool allowLoopbackTarget;

  HttpServer? _server;
  HttpClient? _client;
  int? _port;
  String? _token;
  Directory? _cacheDir;
  Future<bool>? _preparing;
  int _maxBytes = defaultMaxBytes;

  /// 是否启用歌曲缓存。设置为 false 时（对应上限 0）：
  /// 不改写播放 URL（直接连 CDN）、不写盘、不清理已有文件之外做任何事，
  /// 相当于把这一层整体旁路掉。
  bool _enabled = true;

  /// 当前是否启用缓存。
  bool get isEnabled => _enabled;

  /// 正在被读写的缓存键：配额清理与清空时必须跳过，否则会把在播文件删掉。
  final Set<String> _activeKeys = <String>{};

  /// 当前正在播放的缓存键（命中完整缓存的场景不经过写手，需单独标记）。
  String? _playingKey;

  /// 当前是否已就绪（端口与 token 均已生成）。
  bool get isReady => _server != null && _port != null && _token != null;

  /// 代理端口（未启动返回 null，主要供诊断/测试）。
  int? get port => _port;

  /// 预热：解析缓存目录并启动回环服务器。可重复调用（幂等）。
  Future<bool> prepare() async {
    if (kIsWeb) return false;
    if (isReady) return true;
    final pending = _preparing;
    if (pending != null) return pending;
    final future = _prepare();
    _preparing = future;
    try {
      return await future;
    } finally {
      if (identical(_preparing, future)) _preparing = null;
    }
  }

  Future<bool> _prepare() async {
    debugPrint('[SongCache] 回环代理准备启动');
    try {
      _cacheDir = await (cacheDirProvider?.call() ?? _defaultCacheDir());
      if (!_cacheDir!.existsSync()) {
        await _cacheDir!.create(recursive: true);
      }
      // 键算法升级过：旧键文件永远命不中，启动时一次性清掉
      _purgeLegacyKeys(_cacheDir!);
      _client ??= httpClientFactory();
      _client!.connectionTimeout = const Duration(seconds: 10);
      _token ??= _newToken();
      final server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        bindPort,
      );
      server.autoCompress = false;
      _server = server;
      _port = server.port;
      server.listen(
        (request) => unawaited(_handleRequest(request)),
        onError: (Object error) {
          debugPrint('[SongCache] 代理监听异常：$error');
        },
      );
      debugPrint('[SongCache] 回环代理已启动 127.0.0.1:$_port');
      return true;
    } catch (error) {
      debugPrint('[SongCache] 代理启动失败：$error');
      return false;
    }
  }

  /// 供播放链路同步改写 URL：命中完整缓存返回 `file://`，否则返回代理 URL。
  ///
  /// **必须是同步的**：`_createAudioSource` 在构造 `AudioSource` 时同步取 URL。
  /// 未 [prepare]（如 Web、单元测试、启动极早期）时原样返回，保证不改变既有行为。
  ///
  /// 只需要 URL：键完全由 URL 里的文件名决定（见 [cacheKeyFor]），
  /// `Song.id` 自身就是易变值，不能参与。
  String? rewritePlaybackUrl({required String? url}) {
    if (url == null || url.isEmpty) return url;
    // 上限 0 = 不使用缓存：既不读旧文件，也不走代理，直接交给播放器连 CDN
    if (!_enabled) return url;
    if (kIsWeb || !_looksLikeHttp(url) || isProxyUrl(url)) return url;
    final dir = _cacheDir;
    final port = _port;
    final token = _token;
    if (dir == null || port == null || token == null) return url;

    final uri = Uri.tryParse(url);
    if (uri == null) return url;
    final key = cacheKeyFor(url: url);
    final ext = extensionOf(uri.path);
    final finalFile = File(_join(dir.path, '$key.$ext'));
    try {
      if (finalFile.existsSync() && finalFile.lengthSync() > 0) {
        finalFile.setLastModifiedSync(DateTime.now());
        return Uri.file(finalFile.path).toString();
      }
    } catch (_) {
      // 磁盘读失败（权限/被占用）：退回代理或原始 URL。
    }
    final encoded = base64Url.encode(utf8.encode(url));
    return 'http://127.0.0.1:$port$routePath'
        '?k=$key&x=$ext&t=$token&u=$encoded';
  }

  /// 标记当前正在播放的缓存键；传 null 表示当前播放不走缓存。
  ///
  /// 用于「清理歌曲缓存 / 调整上限」时保护在播文件：命中完整缓存时播放链路
  /// 不再经过写手，只有这个标记能告诉淘汰逻辑「这份别动」。
  void setPlayingKey(String? key) {
    _playingKey = (key == null || key.isEmpty) ? null : key;
  }

  /// 从播放 URL 反推缓存键：代理 URL 取 `k` 参数，本地缓存文件取文件名主干。
  static String? cacheKeyFromPlaybackUrl(String url) {
    if (isProxyUrl(url)) {
      return Uri.tryParse(url)?.queryParameters['k'];
    }
    if (url.startsWith('file:')) {
      final uri = Uri.tryParse(url);
      if (uri == null || uri.pathSegments.isEmpty) return null;
      final name = uri.pathSegments.last;
      final dot = name.lastIndexOf('.');
      return dot > 0 ? name.substring(0, dot) : name;
    }
    return null;
  }

  /// 是否是本服务生成的代理 URL（避免二次改写）。
  static bool isProxyUrl(String url) =>
      url.startsWith('http://127.0.0.1:') && url.contains('$routePath?');

  /// 缓存键版本前缀。
  ///
  /// 键的算法/指纹口径一旦变化，旧键对应的文件就永远命不中，只会白占配额，
  /// 所以 [prepare] 时会把不带本前缀的旧文件清掉。改算法时记得同步 +1。
  static const String keyPrefix = 'k3_';

  /// 缓存键：**只用 URL 里的文件名**当指纹。
  ///
  /// 酷狗同一条音源两次解析出来的直链，变化的不只是 query 签名和路径前两段，
  /// 连 `Song.id` 本身都会变（实测两次分别是 `42245c87…` 和 `5ecde0ba…`，
  /// 正好就是路径里的那两段 hash）：
  /// ```
  /// /202611301101/42245c8786a608706d0f8f8bfe85d0b8/v3/5e5ba787…/yp/full/ap3116_…_qu128_…mp3
  /// /202611301112/5ecde0ba2dead9d1d69ba88d13abb2b8/v3/5e5ba787…/yp/full/ap3116_…_qu128_…mp3
  /// ```
  /// 所以 songId、日期分片、鉴权 hash 全不能进键，唯一跨请求稳定的是文件名：
  /// 它同时带歌曲标识（`_s2711193868`、`_mx88155622`）与音质（`_qu128`）。
  ///
  /// 也不带 host：CDN 会在 `fs.youthandroid2` / `…3` 之间轮换，同一份内容应当共用缓存。
  static String cacheKeyFor({required String url}) {
    final uri = Uri.tryParse(url);
    final fingerprint = _stableFingerprintOf(uri, url);
    return '$keyPrefix${sha1.convert(utf8.encode(fingerprint))}';
  }

  /// 从 URL 里提炼「跨请求稳定」的标识（逐个降级，不抛异常）。
  ///
  /// 1. 最后一小段路径（文件名）—— 绝大多数 CDN 都满足；
  /// 2. 路径为空时的兜底：找 query 里像文件名的参数（`/download?file=a.flac`）；
  /// 3. 再兜底用整条 path，宁可少命中也不要和别的歌串键。
  static String _stableFingerprintOf(Uri? uri, String fallback) {
    if (uri == null) return fallback;
    String decode(String value) {
      try {
        return Uri.decodeComponent(value);
      } catch (_) {
        return value;
      }
    }

    if (uri.pathSegments.isNotEmpty) {
      final name = decode(uri.pathSegments.last);
      if (name.isNotEmpty) return name;
    }
    for (final value in uri.queryParameters.values) {
      final decoded = decode(value);
      final dot = decoded.lastIndexOf('.');
      if (dot > 0 && decoded.length - dot <= 6) return decoded;
    }
    return uri.path.isNotEmpty ? uri.path : fallback;
  }

  /// 清掉缓存键升级前留下的文件：只保留当前 [keyPrefix] 命名的缓存。
  ///
  /// 认的是「可选 `k<N>_` 前缀 + 40 位十六进制 + 音频扩展名 + 可选 .part/.json」，
  /// 也就是历史各代命名（k1 裸 sha1、k2 带 songId 的 sha1）；目录里混入的其它
  /// 文件不动。
  void _purgeLegacyKeys(Directory dir) {
    if (!dir.existsSync()) return;
    final cacheLike = RegExp(
      r'^(k\d+_)?[0-9a-f]{40}(\.[A-Za-z0-9]{1,5})?(\.(part|json))?$',
    );
    var removed = 0;
    for (final entity in dir.listSync(followLinks: false)) {
      if (entity is! File) continue;
      final name = entity.uri.pathSegments.last;
      if (!cacheLike.hasMatch(name)) continue;
      if (name.startsWith(keyPrefix)) continue;
      try {
        entity.deleteSync();
        removed++;
      } catch (_) {}
    }
    if (removed > 0) {
      debugPrint('[SongCache] 缓存键算法升级，已清理 $removed 个旧缓存文件');
    }
  }

  /// 从 URL 路径推断扩展名（白名单，未知时回退 mp3）。
  static String extensionOf(String path) {
    final dot = path.lastIndexOf('.');
    if (dot < 0 || path.length - dot > 6) return 'mp3';
    final ext = path.substring(dot + 1).toLowerCase();
    const known = {
      'mp3',
      'mp2',
      'mpga',
      'flac',
      'm4a',
      'm4b',
      'mp4',
      'aac',
      'ogg',
      'opus',
      'wav',
      'ape',
      'wma',
      'aif',
      'aiff',
      'mka',
    };
    return known.contains(ext) ? ext : 'mp3';
  }

  /// 按扩展名映射 Content-Type（上游没给时兜底）。
  static String mimeForExtension(String ext) {
    switch (ext) {
      case 'mp3':
      case 'mp2':
      case 'mpga':
        return 'audio/mpeg';
      case 'flac':
        return 'audio/x-flac';
      case 'm4a':
      case 'm4b':
      case 'mp4':
        return 'audio/mp4';
      case 'aac':
        return 'audio/aac';
      case 'ogg':
        return 'audio/ogg';
      case 'opus':
        return 'audio/opus';
      case 'wav':
        return 'audio/wav';
      case 'ape':
        return 'audio/x-ape';
      case 'wma':
        return 'audio/x-ms-wma';
      case 'aif':
      case 'aiff':
        return 'audio/aiff';
      case 'mka':
        return 'audio/x-matroska';
      default:
        return 'application/octet-stream';
    }
  }

  /// 缓存目录占用量（字节，含未完成的 `.part` 与元数据）。
  Future<int> cacheSizeBytes() async {
    Directory dir;
    try {
      dir = await _resolvedDir();
    } catch (_) {
      // 路径插件不可用（Web/测试环境）：统计按 0 处理，不影响设置页渲染
      return 0;
    }
    if (!dir.existsSync()) return 0;
    var total = 0;
    for (final entity in dir.listSync(followLinks: false)) {
      if (entity is File) {
        try {
          total += entity.lengthSync();
        } catch (_) {}
      }
    }
    return total;
  }

  /// 设置上限（只记录，不立即清理；调用方按需再调 [enforceLimit]）。
  ///
  /// 上限为 0 等价于「不使用缓存」，由 [setEnabled] 显式控制开关——这里只记数字，
  /// 避免出现「设了 0 但仍在写盘」这种半开状态。
  void setLimitBytes(int maxBytes) {
    _maxBytes = maxBytes.clamp(0, 1 << 40);
  }

  /// 开启 / 关闭歌曲缓存。
  ///
  /// 关闭后：所有 `rewritePlaybackUrl` 原样返回（播放器直连 CDN），代理不再落盘。
  /// 已有缓存文件由调用方按需 [clearCache]；这里只翻开关，避免隐式删数据。
  void setEnabled(bool enabled) {
    _enabled = enabled;
  }

  /// 超限时按最近使用时间淘汰（跳过正在读写的键）。
  ///
  /// 以「一首歌的全部文件」为淘汰单位：正式文件、未完成的 `.part` 与 `.json`
  /// 一起删，否则会留下永远无法复用的孤儿前缀。
  Future<void> enforceLimit(int maxBytes) async {
    Directory dir;
    try {
      dir = await _resolvedDir();
    } catch (_) {
      return;
    }
    if (!dir.existsSync()) return;
    final entries = <String, _EntryUsage>{};
    for (final entity in dir.listSync(followLinks: false)) {
      if (entity is! File) continue;
      final name = entity.uri.pathSegments.last;
      final base = _baseNameOf(name);
      final usage = entries.putIfAbsent(base, () => _EntryUsage(base));
      try {
        final length = entity.lengthSync();
        final modified = entity.lastModifiedSync();
        usage.bytes += length;
        if (name.endsWith('.part') || _isAudioName(name)) {
          if (usage.touched == null || modified.isAfter(usage.touched!)) {
            usage.touched = modified;
          }
        }
        usage.files.add(entity);
      } catch (_) {}
    }
    var total = entries.values.fold<int>(0, (sum, e) => sum + e.bytes);
    if (total <= maxBytes) return;

    final candidates = entries.values
        .where((e) => !_isActive(e.base))
        .toList()
      ..sort((a, b) {
        final at = a.touched ?? DateTime.fromMillisecondsSinceEpoch(0);
        final bt = b.touched ?? DateTime.fromMillisecondsSinceEpoch(0);
        return at.compareTo(bt);
      });
    for (final entry in candidates) {
      if (total <= maxBytes) break;
      var freed = 0;
      for (final file in entry.files) {
        try {
          final length = file.lengthSync();
          file.deleteSync();
          freed += length;
        } catch (_) {}
      }
      total -= freed;
    }
  }

  /// 清空歌曲缓存（跳过正在播放的条目）。
  Future<void> clearCache() async {
    Directory dir;
    try {
      dir = await _resolvedDir();
    } catch (_) {
      return;
    }
    if (!dir.existsSync()) return;
    for (final entity in dir.listSync(followLinks: false)) {
      if (entity is! File) continue;
      final base = _baseNameOf(entity.uri.pathSegments.last);
      if (_isActive(base)) continue;
      try {
        entity.deleteSync();
      } catch (_) {}
    }
  }

  /// 释放资源（测试用；生产进程退出即可）。
  Future<void> dispose() async {
    await _server?.close(force: true);
    _server = null;
    _port = null;
    _client?.close(force: true);
    _client = null;
    _activeKeys.clear();
  }

  // ───────────────────────────── HTTP 处理 ─────────────────────────────

  Future<void> _handleRequest(HttpRequest request) async {
    final response = request.response;
    try {
      if (request.uri.path != routePath) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
      final query = request.uri.queryParameters;
      if (!_isTokenValid(query['t'])) {
        response.statusCode = HttpStatus.forbidden;
        await response.close();
        return;
      }
      final key = query['k'];
      final ext = query['x'] ?? 'mp3';
      final encoded = query['u'];
      final target = encoded == null ? null : _decodeTarget(encoded);
      if (key == null || key.isEmpty || target == null) {
        response.statusCode = HttpStatus.badRequest;
        await response.close();
        return;
      }
      if (request.method != 'GET' && request.method != 'HEAD') {
        response.statusCode = HttpStatus.methodNotAllowed;
        await response.close();
        return;
      }

      final files = await _filesFor(key, ext);
      final range = _parseRange(request.headers.value(HttpHeaders.rangeHeader));
      if (request.method == 'HEAD') {
        await _serveHead(request, files, target);
        return;
      }
      if (files.finalFile.existsSync() && files.finalFile.lengthSync() > 0) {
        await _serveFile(request, files.finalFile, range, ext);
        return;
      }
      await _serveUncached(request, files, target, range);
    } catch (error) {
      debugPrint('[SongCache] 代理请求失败：$error');
      try {
        await response.close();
      } catch (_) {}
    }
  }

  Future<void> _serveHead(
    HttpRequest request,
    _CacheFiles files,
    Uri target,
  ) async {
    final response = request.response;
    if (files.finalFile.existsSync()) {
      final length = files.finalFile.lengthSync();
      response.statusCode = HttpStatus.ok;
      response.headers.set(HttpHeaders.contentLengthHeader, length);
      response.headers.set(
        HttpHeaders.contentTypeHeader,
        mimeForExtension(files.ext),
      );
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      await response.close();
      return;
    }
    // 未缓存：向上游探一次长度，失败就回一个不带长度的 200。
    try {
      final upstream = await _openUpstream(target, 0, incoming: request);
      if (upstream.statusCode == 200 || upstream.statusCode == 206) {
        final total = _totalOf(upstream).total;
        if (total != null) {
          response.headers.set(HttpHeaders.contentLengthHeader, total);
        }
        response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      }
      await upstream.drain<void>();
    } catch (_) {}
    response.statusCode = HttpStatus.ok;
    await response.close();
  }

  Future<void> _serveFile(
    HttpRequest request,
    File file,
    _ByteRange? range,
    String ext,
  ) async {
    final response = request.response;
    final length = file.lengthSync();
    var start = 0;
    var end = length - 1;
    var partial = false;
    if (range != null) {
      if (range.start == null && range.end == null) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
        await response.close();
        return;
      }
      if (range.start == null) {
        // `bytes=-N`：取末尾 N 字节
        final suffix = range.end ?? 0;
        start = max(0, length - suffix);
      } else {
        start = range.start!;
        end = range.end == null ? length - 1 : min(range.end!, length - 1);
      }
      if (start >= length || start > end) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
        await response.close();
        return;
      }
      partial = true;
    }

    response.statusCode = partial ? HttpStatus.partialContent : HttpStatus.ok;
    response.headers.set(HttpHeaders.contentTypeHeader, mimeForExtension(ext));
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    if (partial) {
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$length',
      );
      response.headers.set(HttpHeaders.contentLengthHeader, end - start + 1);
    } else {
      response.headers.set(HttpHeaders.contentLengthHeader, length);
    }
    try {
      file.setLastModifiedSync(DateTime.now());
    } catch (_) {}
    await file.openRead(start, end + 1).pipe(response);
  }

  Future<void> _serveUncached(
    HttpRequest request,
    _CacheFiles files,
    Uri target,
    _ByteRange? range,
  ) async {
    final start = range?.start;
    // 只有「无 Range」或「从 0 开始的开放区间（bytes=0-）」才适合边播边存：
    // 有明确终点的分段请求（部分播放器会按 64KB 切片）如果照整文件回，
    // Content-Length 与请求区间不符，会直接把播放器搞崩，因此纯转发。
    final openEnded = range == null || (start == 0 && range.end == null);
    // `_enabled` 为 false（上限 0）时即使收到残留的代理 URL 也只转发，不落盘
    final canFill =
        _enabled && openEnded && !_activeKeys.contains(files.key);
    if (!canFill) {
      // seek 到中段 / 同一条目已有写手：纯转发，不落盘
      await _relay(request, target, range);
      return;
    }
    _activeKeys.add(files.key);
    try {
      await _fillAndServe(request, files, target);
    } finally {
      _activeKeys.remove(files.key);
    }
  }

  /// 边拉边写：把上游字节同时写给播放器与 `.part` 文件。
  Future<void> _fillAndServe(
    HttpRequest request,
    _CacheFiles files,
    Uri target,
  ) async {
    final part = files.partFile;
    var prefix = 0;
    if (part.existsSync()) {
      try {
        prefix = part.lengthSync();
      } catch (_) {}
    }
    var meta = _readMeta(files.metaFile);
    final metaTotal = meta?['total'];
    if (prefix > 0 && metaTotal is int && prefix > metaTotal) {
      // 前缀比记录的完整长度还大：文件被外部改过，弃用
      try {
        part.deleteSync();
      } catch (_) {}
      prefix = 0;
    }

    HttpClientResponse upstream;
    try {
      upstream = await _openUpstream(target, prefix, incoming: request);
    } catch (error) {
      debugPrint('[SongCache] 上游连接失败：$error');
      await _fail(request, HttpStatus.badGateway);
      return;
    }

    int? total;
    var upstreamStart = 0;
    var retried = false;
    while (true) {
      if (upstream.statusCode == HttpStatus.requestedRangeNotSatisfiable &&
          prefix > 0) {
        // 前缀已经等于文件总长（上次写完后进程被杀，没来得及改名）
        await upstream.drain<void>().catchError((_) {});
        await _finalize(part, files.finalFile, prefix);
        await _serveFile(
          request,
          files.finalFile,
          _parseRange(request.headers.value(HttpHeaders.rangeHeader)),
          files.ext,
        );
        return;
      }
      if (upstream.statusCode != HttpStatus.ok &&
          upstream.statusCode != HttpStatus.partialContent) {
        await _relayUpstream(request, upstream);
        return;
      }
      final parsed = _totalOf(upstream);
      total = parsed.total;
      upstreamStart = parsed.start;
      final changed =
          total != null && metaTotal is int && total != metaTotal;
      final invalidStart = upstreamStart > prefix;
      if (!retried && (changed || invalidStart)) {
        // 上游文件换了 / 返回区间与本地前缀不接续：丢掉旧前缀重来一次
        retried = true;
        meta = null;
        await upstream.drain<void>().catchError((_) {});
        try {
          if (part.existsSync()) part.deleteSync();
        } catch (_) {}
        prefix = 0;
        try {
          upstream = await _openUpstream(target, 0, incoming: request);
        } catch (error) {
          debugPrint('[SongCache] 上游重连失败：$error');
          await _fail(request, HttpStatus.badGateway);
          return;
        }
        continue;
      }
      if (upstreamStart > prefix) {
        // 仍然接不上：宁可只转发，也不能拼出坏文件
        await _relayUpstream(request, upstream);
        return;
      }
      break;
    }

    if (total != null && prefix >= total) {
      await upstream.drain<void>().catchError((_) {});
      await _finalize(part, files.finalFile, prefix);
      await _serveFile(
        request,
        files.finalFile,
        _parseRange(request.headers.value(HttpHeaders.rangeHeader)),
        files.ext,
      );
      return;
    }

    final response = request.response;
    // 客户端是否显式要了 Range：ExoPlayer 会发 `bytes=0-`，Media Foundation
    // 常常不发。没要 Range 却回 206 会让部分平台播放器判为协议异常，
    // 因此这里按「有没有 Range」决定 200 / 206，内容始终是从 0 开始的完整文件。
    final clientRequestedRange =
        request.headers.value(HttpHeaders.rangeHeader) != null;
    if (total != null) {
      if (clientRequestedRange) {
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes 0-${total - 1}/$total',
        );
      } else {
        response.statusCode = HttpStatus.ok;
      }
      response.headers.set(HttpHeaders.contentLengthHeader, total);
    } else {
      // 上游不给总长（分块传输）：仍然可以播，只是没法 seek
      response.statusCode = HttpStatus.ok;
    }
    final contentType = upstream.headers.contentType?.value.trim();
    response.headers.set(
      HttpHeaders.contentTypeHeader,
      (contentType == null || contentType.isEmpty)
          ? mimeForExtension(files.ext)
          : contentType,
    );
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');

    var clientGone = false;
    unawaited(
      response.done.then<void>((_) {}, onError: (Object _) {
        clientGone = true;
      }),
    );

    RandomAccessFile? raf;
    var written = prefix;
    var completed = false;
    try {
      if (prefix > 0) {
        await response.addStream(part.openRead(0, prefix));
      }
      final writer = await part.open(mode: FileMode.append);
      raf = writer;
      // 上游若从 0 开始（服务器忽略 Range）而本地已有前缀，跳过重复部分
      var skip = prefix - upstreamStart;
      await for (final chunk in upstream) {
        if (clientGone) break;
        var data = chunk;
        if (skip > 0) {
          if (data.length <= skip) {
            skip -= data.length;
            continue;
          }
          data = data.sublist(skip);
          skip = 0;
        }
        try {
          response.add(data);
        } catch (_) {
          clientGone = true;
          break;
        }
        // 播放途中把上限调成 0：继续把字节喂给播放器，但停止写盘
        if (_enabled) {
          await writer.writeFrom(data);
          written += data.length;
        }
      }
      await writer.flush();
      // 完成判定只看「字节是否齐」：播放器读完最后一块后立刻断开连接是
      // 常见行为（切歌/预加载结束），此时 clientGone 在 flush 期间才置位，
      // 不能因此丢掉一份完整的缓存。
      completed = _enabled && total != null && written >= total;
    } catch (error) {
      // 客户端断开（切歌/seek）或上游中断：保留已有前缀，供下次续传
      debugPrint('[SongCache] 流式中断（保留前缀 $written 字节）：$error');
    } finally {
      try {
        await raf?.close();
      } catch (_) {}
    }

    if (!_enabled) {
      // 本次播放期间被关掉（上限调成 0）：不留半成品，否则「已关闭缓存」
      // 却又在目录里堆了文件，下次统计还会被算进去
      for (final file in <File>[part, files.metaFile]) {
        try {
          if (file.existsSync()) file.deleteSync();
        } catch (_) {}
      }
    } else if (completed) {
      await _finalize(part, files.finalFile, written);
      _writeMeta(files.metaFile, total!, target);
      unawaited(enforceLimit(_maxBytes));
    } else if (total != null && written > 0) {
      // 未完成也记下总长，下次启动可校验上游是否换了文件
      _writeMeta(files.metaFile, total, target);
    }

    try {
      await response.close();
    } catch (_) {}
  }

  /// 纯转发（不落盘）。
  Future<void> _relay(
    HttpRequest request,
    Uri target,
    _ByteRange? range,
  ) async {
    HttpClientResponse upstream;
    try {
      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
      upstream = await _openUpstream(
        target,
        0,
        incoming: request,
        rawRangeHeader: rangeHeader,
      );
    } catch (error) {
      debugPrint('[SongCache] 转发连接失败：$error');
      await _fail(request, HttpStatus.badGateway);
      return;
    }
    await _relayUpstream(request, upstream);
  }

  Future<void> _relayUpstream(
    HttpRequest request,
    HttpClientResponse upstream,
  ) async {
    final response = request.response;
    try {
      response.statusCode = upstream.statusCode;
      for (final name in const [
        HttpHeaders.contentTypeHeader,
        HttpHeaders.contentLengthHeader,
        HttpHeaders.contentRangeHeader,
        HttpHeaders.acceptRangesHeader,
        HttpHeaders.lastModifiedHeader,
        HttpHeaders.etagHeader,
      ]) {
        final value = upstream.headers.value(name);
        if (value != null) response.headers.set(name, value);
      }
      await upstream.pipe(response);
    } catch (error) {
      debugPrint('[SongCache] 转发出错：$error');
      try {
        await response.close();
      } catch (_) {}
    }
  }

  Future<void> _fail(HttpRequest request, int status) async {
    try {
      request.response.statusCode = status;
      await request.response.close();
    } catch (_) {}
  }

  Future<HttpClientResponse> _openUpstream(
    Uri target,
    int prefix, {
    HttpRequest? incoming,
    String? rawRangeHeader,
  }) async {
    var client = _client;
    if (client == null) {
      client = httpClientFactory()
        ..connectionTimeout = const Duration(seconds: 10);
      _client = client;
    }
    final request = await client.getUrl(target);
    request.followRedirects = true;
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    // 透传播放器的 UA / Referer / Cookie：部分 CDN 会校验，直连能播就要保持一致
    for (final name in const [
      HttpHeaders.userAgentHeader,
      HttpHeaders.refererHeader,
      HttpHeaders.cookieHeader,
      HttpHeaders.authorizationHeader,
      HttpHeaders.acceptLanguageHeader,
    ]) {
      final value = incoming?.headers.value(name);
      if (value != null) request.headers.set(name, value);
    }
    final range = rawRangeHeader ?? (prefix > 0 ? 'bytes=$prefix-' : null);
    if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
    return request.close();
  }

  ({int? total, int start}) _totalOf(HttpClientResponse response) {
    if (response.statusCode == HttpStatus.partialContent) {
      final header = response.headers.value(HttpHeaders.contentRangeHeader);
      final match = header == null
          ? null
          : RegExp(r'bytes\s+(\d+)-(\d+)/(\d+|\*)').firstMatch(header);
      if (match == null) {
        return (total: null, start: 0);
      }
      final totalPart = match.group(3)!;
      return (
        total: totalPart == '*' ? null : int.tryParse(totalPart),
        start: int.tryParse(match.group(1)!) ?? 0,
      );
    }
    final length = response.contentLength;
    return (total: length >= 0 ? length : null, start: 0);
  }

  Future<void> _finalize(File part, File finalFile, int written) async {
    try {
      if (finalFile.existsSync()) finalFile.deleteSync();
      if (part.existsSync()) {
        final renamed = await part.rename(finalFile.path);
        try {
          renamed.setLastModifiedSync(DateTime.now());
        } catch (_) {}
      }
    } catch (error) {
      debugPrint('[SongCache] 落盘失败（保留 .part）：$error');
    } finally {
      if (written <= 0 && finalFile.existsSync()) {
        try {
          finalFile.deleteSync();
        } catch (_) {}
      }
    }
  }

  _ByteRange? _parseRange(String? header) {
    if (header == null || header.isEmpty) return null;
    // 只支持单区间；多区间（含逗号）按「无 Range」处理，避免拼错响应头
    if (header.contains(',')) return null;
    final match = RegExp(r'bytes=(\d*)-(\d*)').firstMatch(header.trim());
    if (match == null) return null;
    final startText = match.group(1)!;
    final endText = match.group(2)!;
    if (startText.isEmpty && endText.isEmpty) return null;
    return _ByteRange(
      startText.isEmpty ? null : int.tryParse(startText),
      endText.isEmpty ? null : int.tryParse(endText),
    );
  }

  Uri? _decodeTarget(String encoded) {
    try {
      final url = utf8.decode(base64Url.decode(encoded));
      final uri = Uri.tryParse(url);
      if (uri == null) return null;
      if (uri.scheme != 'http' && uri.scheme != 'https') return null;
      if (uri.host.isEmpty) return null;
      // 拒绝指向本机的目标，防止把代理当跳板形成回环（单测可用
      // [allowLoopbackTarget] 放开，让假上游也能跑在 127.0.0.1）
      if (!allowLoopbackTarget &&
          (uri.host == '127.0.0.1' || uri.host == 'localhost')) {
        return null;
      }
      return uri;
    } catch (_) {
      return null;
    }
  }

  Future<Directory> _resolvedDir() async {
    final cached = _cacheDir;
    if (cached != null) return cached;
    final dir = await (cacheDirProvider?.call() ?? _defaultCacheDir());
    _cacheDir = dir;
    return dir;
  }

  Future<Directory> _defaultCacheDir() async {
    Directory base;
    try {
      final dirs = await getExternalCacheDirectories();
      if (dirs == null || dirs.isEmpty) {
        base = await getApplicationCacheDirectory();
      } else {
        base = dirs.first;
      }
    } catch (_) {
      base = await getTemporaryDirectory();
    }
    return Directory(_join(base.path, 'song_cache'));
  }

  Future<_CacheFiles> _filesFor(String key, String ext) async {
    final dir = await _resolvedDir();
    if (!dir.existsSync()) {
      try {
        await dir.create(recursive: true);
      } catch (_) {}
    }
    final base = _join(dir.path, '$key.$ext');
    return _CacheFiles(
      key: key,
      ext: ext,
      finalFile: File(base),
      partFile: File('$base.part'),
      metaFile: File('$base.json'),
    );
  }

  Map<String, Object?>? _readMeta(File file) {
    try {
      if (!file.existsSync()) return null;
      final decoded = jsonDecode(file.readAsStringSync());
      return decoded is Map ? decoded.cast<String, Object?>() : null;
    } catch (_) {
      return null;
    }
  }

  void _writeMeta(File file, int total, Uri target) {
    try {
      file.writeAsStringSync(
        jsonEncode({
          'total': total,
          'path': target.path,
          'updatedAt': DateTime.now().toIso8601String(),
        }),
      );
    } catch (_) {}
  }

  bool _isActive(String base) {
    final playing = _playingKey;
    if (playing != null && base.startsWith(playing)) return true;
    for (final key in _activeKeys) {
      if (base.startsWith(key)) return true;
    }
    return false;
  }

  bool _isTokenValid(String? token) {
    final expected = _token;
    return expected != null && token != null && token == expected;
  }

  static bool _looksLikeHttp(String url) =>
      url.startsWith('http://') || url.startsWith('https://');

  static bool _isAudioName(String name) {
    final dot = name.lastIndexOf('.');
    if (dot < 0) return false;
    final ext = name.substring(dot + 1);
    return ext != 'part' && ext != 'json';
  }

  /// 去掉 `.part` / `.json` 后缀，得到「一首歌」的基名。
  static String _baseNameOf(String name) {
    if (name.endsWith('.part')) return name.substring(0, name.length - 5);
    if (name.endsWith('.json')) return name.substring(0, name.length - 5);
    return name;
  }

  static String _join(String a, String b) =>
      '$a${Platform.pathSeparator}$b';

  static String _newToken() {
    final random = Random.secure();
    final bytes = List<int>.generate(24, (_) => random.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }
}

class _CacheFiles {
  const _CacheFiles({
    required this.key,
    required this.ext,
    required this.finalFile,
    required this.partFile,
    required this.metaFile,
  });

  final String key;
  final String ext;
  final File finalFile;
  final File partFile;
  final File metaFile;
}

class _ByteRange {
  const _ByteRange(this.start, this.end);

  final int? start;
  final int? end;
}

class _EntryUsage {
  _EntryUsage(this.base);

  final String base;
  final List<File> files = <File>[];
  int bytes = 0;
  DateTime? touched;
}
