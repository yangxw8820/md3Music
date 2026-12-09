import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:path_provider/path_provider.dart';

import 'song_stream_cache.dart';

/// 一次缓存占用快照。
@immutable
class CacheUsage {
  const CacheUsage({
    this.imageBytes = 0,
    this.songBytes = 0,
    this.otherBytes = 0,
  });

  /// 网络图片缓存（cached_network_image / flutter_cache_manager 共用池）。
  final int imageBytes;

  /// 在线歌曲「边听边存」缓存。
  final int songBytes;

  /// 其它可重建缓存：3D 封面深度图、远程存储下载缓存。
  ///
  /// 只统计不限额——深度图与远程下载分别有自己的淘汰/完整性约束，
  /// 混进总量配额会在播放中被清掉，反而制造「封面闪回平面」「远程歌曲重下」。
  final int otherBytes;

  int get totalBytes => imageBytes + songBytes + otherBytes;

  static const List<String> _units = ['B', 'KB', 'MB', 'GB', 'TB'];

  /// 人类可读的容量文本（设置页展示用，同时便于单测覆盖边界）。
  static String formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    var value = bytes.toDouble();
    var unit = 0;
    while (value >= 1024 && unit < _units.length - 1) {
      value /= 1024;
      unit++;
    }
    if (unit == 0) return '$bytes B';
    final digits = unit == 1 ? 0 : (unit == 2 ? 1 : 2);
    return '${value.toStringAsFixed(digits)} ${_units[unit]}';
  }
}

/// 缓存占用统计与配额执行。
///
/// 两类缓存的生命周期不同，配额实现也不同：
/// - **图片**：由 `DefaultCacheManager` 下载并写库，只能按库里的 `touched`
///   顺序逐条走官方 `removeCachedFile` 删除——直接删目录会让数据库留下
///   死索引，后续访问反复失败。
/// - **歌曲**：由本项目的 [SongStreamCacheService] 全权管理目录，按文件
///   最近使用时间淘汰，跳过正在播放的条目。
class CacheUsageService {
  CacheUsageService({
    this.imageCacheManager,
    SongStreamCacheService? songCache,
    this.otherDirsProvider,
    this.manageImageCache = true,
  }) : _songCache = songCache ?? SongStreamCacheService.instance;


  static final CacheUsageService instance = CacheUsageService();

  static const int bytesPerMb = 1024 * 1024;

  final CacheManager? imageCacheManager;
  final SongStreamCacheService _songCache;
  final Future<List<Directory>> Function()? otherDirsProvider;

  /// 是否接管图片缓存。单测/无插件环境可关掉：`DefaultCacheManager` 的构造
  /// 会异步打开 JSON 索引，缺少 path_provider 时会产生无法捕获的异步异常。
  final bool manageImageCache;

  CacheManager get _images => imageCacheManager ?? DefaultCacheManager();

  bool? _imageStorageAvailable;

  /// 探测路径插件是否可用后再碰 `DefaultCacheManager`。
  ///
  /// 它的构造函数会异步打开 JSON/SQLite 索引；在缺少 path_provider 的环境
  /// （widget 测试、极早期启动）会抛出一个**外部无法捕获的异步异常**，
  /// 直接把测试/首帧顶掉。因此这里先用 path_provider 探一次路。
  Future<bool> _canUseImageCache() async {
    if (!manageImageCache) return false;
    final cached = _imageStorageAvailable;
    if (cached != null) return cached;
    var available = false;
    try {
      await getTemporaryDirectory();
      available = true;
    } catch (_) {
      available = false;
    }
    _imageStorageAvailable = available;
    return available;
  }

  SongStreamCacheService get songCache => _songCache;

  /// 三类缓存并行统计。
  Future<CacheUsage> compute() async {
    final results = await Future.wait<int>([
      imageBytes(),
      songBytes(),
      otherBytes(),
    ]);
    return CacheUsage(
      imageBytes: results[0],
      songBytes: results[1],
      otherBytes: results[2],
    );
  }

  Future<int> imageBytes() async {
    if (!await _canUseImageCache()) return 0;
    try {
      final objects = await _images.config.repo.getAllObjects();
      var total = 0;
      for (final object in objects) {
        try {
          final file = File(object.relativePath);
          total += file.existsSync()
              ? file.lengthSync()
              : (object.length ?? 0);
        } catch (_) {}
      }
      return total;
    } catch (error) {
      debugPrint('[CacheUsage] 统计图片缓存失败：$error');
      return 0;
    }
  }

  Future<int> songBytes() => _songCache.cacheSizeBytes();

  Future<int> otherBytes() async {
    final dirs = await (otherDirsProvider?.call() ?? _defaultOtherDirs());
    var total = 0;
    for (final dir in dirs) {
      total += await _dirBytes(dir);
    }
    return total;
  }

  /// 图片缓存按字节上限淘汰（最久未用的先删）。
  Future<void> pruneImageCache(int maxBytes) async {
    if (!await _canUseImageCache()) return;
    try {
      final manager = _images;
      final objects = await manager.config.repo.getAllObjects();
      if (objects.isEmpty) return;

      final sizes = <CacheObject, int>{};
      var total = 0;
      for (final object in objects) {
        var size = object.length ?? 0;
        try {
          final file = File(object.relativePath);
          if (file.existsSync()) size = file.lengthSync();
        } catch (_) {}
        sizes[object] = size;
        total += size;
      }
      if (total <= maxBytes) return;

      final sorted = objects.toList()
        ..sort((a, b) {
          final at = a.touched ?? a.validTill;
          final bt = b.touched ?? b.validTill;
          return at.compareTo(bt);
        });
      for (final object in sorted) {
        if (total <= maxBytes) break;
        final size = sizes[object] ?? 0;
        try {
          await manager.store.removeCachedFile(object);
          total -= size;
        } catch (_) {}
      }
    } catch (error) {
      debugPrint('[CacheUsage] 清理图片缓存失败：$error');
    }
  }

  Future<void> clearImageCache() async {
    if (!await _canUseImageCache()) return;
    try {
      await _images.emptyCache();
    } catch (error) {
      debugPrint('[CacheUsage] 清空图片缓存失败：$error');
    }
  }

  Future<void> pruneSongCache(int maxBytes) => _songCache.enforceLimit(maxBytes);

  Future<void> clearSongCache() => _songCache.clearCache();

  /// 关闭歌曲缓存（上限 0）：播放改为直连 CDN，并清空已有文件。
  Future<void> disableSongCache() async {
    _songCache.setEnabled(false);
    await _songCache.clearCache();
  }

  /// 打开歌曲缓存并应用上限。
  Future<void> enableSongCache(int maxBytes) async {
    _songCache.setEnabled(true);
    _songCache.setLimitBytes(maxBytes);
    await _songCache.enforceLimit(maxBytes);
  }

  /// 应用设置里的两个上限：记录 + 立即按新上限淘汰一次。
  ///
  /// **上限为 0 表示不使用该类缓存**：
  /// - 歌曲：关闭回环代理改写（播放直连 CDN）并清空已有文件，彻底不写盘；
  /// - 图片：清空已有文件。底层 `CachedNetworkImage` 无法从外部关掉磁盘写入，
  ///   所以图片只能保证「不留历史缓存、下次启动再清一次」，会话内仍会重新写盘。
  Future<void> applyLimits({
    required int imageCapMb,
    required int songCapMb,
  }) async {
    final imageOff = imageCapMb <= 0;
    final songOff = songCapMb <= 0;
    await Future.wait<void>([
      imageOff ? clearImageCache() : pruneImageCache(imageCapMb * bytesPerMb),
      songOff
          ? disableSongCache()
          : enableSongCache(songCapMb * bytesPerMb),
    ]);
  }

  Future<int> _dirBytes(Directory dir) async {
    if (!dir.existsSync()) return 0;
    var total = 0;
    try {
      await for (final entity in dir.list(recursive: true, followLinks: false)) {
        if (entity is File) {
          try {
            total += await entity.length();
          } catch (_) {}
        }
      }
    } catch (_) {}
    return total;
  }

  /// 其它缓存目录（与各自服务保持同一路径口径）。
  Future<List<Directory>> _defaultOtherDirs() async {
    final dirs = <Directory>[];
    // 3D 深度图：Android 优先外部存储，桌面回落到文档目录（同 DepthCoverCache）
    try {
      final external = await getExternalStorageDirectory();
      if (external != null) {
        dirs.add(Directory('${external.path}/stream_cache/depth_cover'));
      }
    } catch (_) {}
    try {
      final documents = await getApplicationDocumentsDirectory();
      dirs.add(Directory('${documents.path}/stream_cache/depth_cover'));
    } catch (_) {}
    try {
      final cache = await getApplicationCacheDirectory();
      dirs.add(Directory('${cache.path}/remote_download_cache'));
    } catch (_) {}
    return dirs;
  }
}
