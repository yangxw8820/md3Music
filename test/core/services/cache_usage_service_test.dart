import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:md3music/core/services/cache_usage_service.dart';
import 'package:md3music/core/services/song_stream_cache.dart';

void main() {
  group('CacheUsage.formatBytes', () {
    test('0/字节/KB/MB/GB 边界', () {
      expect(CacheUsage.formatBytes(0), '0 B');
      expect(CacheUsage.formatBytes(512), '512 B');
      expect(CacheUsage.formatBytes(2048), '2 KB');
      expect(CacheUsage.formatBytes(3 * 1024 * 1024), '3.0 MB');
      expect(CacheUsage.formatBytes(1536 * 1024 * 1024), '1.50 GB');
    });

    test('总量为三类之和', () {
      const usage = CacheUsage(
        imageBytes: 100,
        songBytes: 200,
        otherBytes: 300,
      );
      expect(usage.totalBytes, 600);
    });
  });

  group('CacheUsageService', () {
    late Directory root;
    late SongStreamCacheService songCache;
    late CacheUsageService service;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('cache_usage_test_');
      final songDir = Directory('${root.path}${Platform.pathSeparator}song');
      await songDir.create(recursive: true);
      songCache = SongStreamCacheService(
        cacheDirProvider: () async => songDir,
        allowLoopbackTarget: true,
      );
      service = CacheUsageService(
        songCache: songCache,
        manageImageCache: false,
        // 图片缓存由宿主注入的默认管理器统计，单测里只验证歌曲与其他目录
        otherDirsProvider: () async => <Directory>[
          Directory('${root.path}${Platform.pathSeparator}other_a'),
          Directory('${root.path}${Platform.pathSeparator}other_b'),
        ],
      );
      await songCache.prepare();
    });

    tearDown(() async {
      await songCache.dispose();
      if (root.existsSync()) await root.delete(recursive: true);
    });

    test('songBytes 统计含未完成的 .part', () async {
      final dir = Directory('${root.path}${Platform.pathSeparator}song');
      File('${dir.path}${Platform.pathSeparator}a.mp3')
          .writeAsBytesSync(List<int>.filled(1000, 1));
      File('${dir.path}${Platform.pathSeparator}b.mp3.part')
          .writeAsBytesSync(List<int>.filled(500, 2));
      expect(await service.songBytes(), 1500);
    });

    test('otherBytes 汇总多个目录（不存在目录视为 0）', () async {
      final a = Directory('${root.path}${Platform.pathSeparator}other_a')
        ..createSync(recursive: true);
      File('${a.path}${Platform.pathSeparator}x.png')
          .writeAsBytesSync(List<int>.filled(300, 1));
      Directory('${root.path}${Platform.pathSeparator}other_b')
          .createSync(recursive: true);
      expect(await service.otherBytes(), 300);
    });

    test('applyLimits 同时记录歌曲上限并立即淘汰', () async {
      final dir = Directory('${root.path}${Platform.pathSeparator}song');
      final old = File('${dir.path}${Platform.pathSeparator}old.mp3')
        ..writeAsBytesSync(List<int>.filled(700 * 1024, 1));
      old.setLastModifiedSync(DateTime.now().subtract(const Duration(days: 2)));
      final fresh = File('${dir.path}${Platform.pathSeparator}fresh.mp3')
        ..writeAsBytesSync(List<int>.filled(700 * 1024, 2));
      fresh.setLastModifiedSync(DateTime.now());

      await service.applyLimits(imageCapMb: 1, songCapMb: 1);
      // 1MB 上限：总 1.4MB 超限，删掉最旧的
      expect(old.existsSync(), isFalse);
      expect(fresh.existsSync(), isTrue);
    });

    test('compute 在无缓存时返回全 0', () async {
      final usage = await service.compute();
      expect(usage.songBytes, 0);
      expect(usage.otherBytes, 0);
      expect(usage.totalBytes, greaterThanOrEqualTo(0));
    });

    test('songCapMb = 0：关闭歌曲缓存并清空已有文件', () async {
      final dir = Directory('${root.path}${Platform.pathSeparator}song');
      final cached = File('${dir.path}${Platform.pathSeparator}k3_abc.mp3')
        ..writeAsBytesSync(List<int>.filled(4096, 1));
      final part = File('${cached.path}.part')
        ..writeAsBytesSync(List<int>.filled(1024, 1));

      await service.applyLimits(imageCapMb: 1, songCapMb: 0);

      expect(songCache.isEnabled, isFalse);
      expect(cached.existsSync(), isFalse);
      expect(part.existsSync(), isFalse);
      expect(await service.songBytes(), 0);
    });

    test('上限从 0 调回非 0 时重新开启缓存', () async {
      await service.applyLimits(imageCapMb: 1, songCapMb: 0);
      expect(songCache.isEnabled, isFalse);

      await service.applyLimits(imageCapMb: 1, songCapMb: 1);
      expect(songCache.isEnabled, isTrue);
    });
  });
}
