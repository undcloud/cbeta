import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kIsWeb;

import '../common/app_log.dart';
import 'cache.dart';
import 'offline_scan.dart';
import 'sidx_segment.dart';
import 'sidx_store.dart';

/// 一次重建的卷數：派給常駐池的訊息次數與批大小折衷。
const int _rebuildBatchSize = 256;

/// 搜尋索引（`.sidx`）的維護動作。
///
/// `.sidx` 是經卷 `.json` 的派生物，刪掉就能從頭重建；沒有它，驗證「索引到底
/// 省下多少時間」只能把兩萬多卷重下一遍，所以留一條不用重下的路。
class ScriptureIndexMaintenance {
  ScriptureIndexMaintenance({
    ScriptureIndexStore? indexStore,
    ScriptureVolumeStore? volumeStore,
  }) : _indexStore = indexStore,
       _volumeStore = volumeStore;

  /// null 時取全域實例（正式路徑）；測試傳自己 tmp 目錄的實例。
  final ScriptureIndexStore? _indexStore;
  final ScriptureVolumeStore? _volumeStore;

  ScriptureIndexStore get indexStore => _indexStore ?? scriptureIndexStore;
  ScriptureVolumeStore get volumeStore => _volumeStore ?? scriptureVolumeStore;
  SidxSegmentStore get segmentStore =>
      SidxSegmentStore(directoryProvider: indexStore.directoryProvider);

  /// 清掉全部派生索引（不動經卷本體），回傳刪除的卷索引數。
  Future<int> clearAllIndexes() async {
    if (kIsWeb) return 0;
    final count = await countIndexes();
    await segmentStore.clearAll();
    await indexStore.clearAll();
    return count;
  }

  /// 目前已有索引的卷數；段式索引為空時才回退去數舊版 `.sidx`。
  Future<int> countIndexes() async {
    if (kIsWeb) return 0;
    final segmented = await segmentStore.countVolumes();
    if (segmented > 0) return segmented;
    try {
      final directory = Directory(await indexStore.directoryPath());
      if (!await directory.exists()) return 0;
      var count = 0;
      await for (final entity in directory.list()) {
        if (entity is File && entity.path.endsWith('.sidx')) count++;
      }
      return count;
    } catch (_) {
      return 0;
    }
  }

  /// 逐卷重建索引，回傳實際建好（或確認已是最新）的卷數。
  ///
  /// 戳記相符的卷會被 `buildOfflineIndexBatch` 跳過，所以重複呼叫是無害的增量
  /// 重建；[shouldAbort] 讓呼叫端在離開頁面或取消時停手。
  Future<int> rebuildIndexes({
    void Function(int done, int total)? onProgress,
    void Function(int done, int total)? onPostingsProgress,
    bool Function()? shouldAbort,
    Future<void> Function()? beforeBatch,
    int? batchSize,
    OfflineScanPool? pool,
  }) async {
    if (kIsWeb) return 0;
    final refs = await scriptureVolumeStore.listRefs();
    final targets = [
      for (final ref in refs)
        if ((ref.path ?? '').isNotEmpty)
          OfflineScanTarget(
            work: ref.work,
            juan: ref.juan,
            path: ref.path ?? '',
          ),
    ];
    final total = targets.length;
    final size = math.max(1, batchSize ?? _rebuildBatchSize);
    var built = 0;
    for (var start = 0; start < total; start += size) {
      if (shouldAbort != null && shouldAbort()) break;
      if (beforeBatch != null) await beforeBatch();
      if (shouldAbort != null && shouldAbort()) break;
      final batch = targets.sublist(start, math.min(start + size, total));
      built += await _runBuildBatch(batch, pool: pool);
      onProgress?.call(math.min(start + batch.length, total), total);
      // 主 isolate 自己掃的場合（測試、網頁版）要讓出畫面，否則几千卷會把 UI
      // 排死在解析 HTML 上。
      await Future<void>.delayed(Duration.zero);
    }
    await _buildPostings(
      targets,
      shouldAbort: shouldAbort,
      beforeBatch: beforeBatch,
      onProgress: onPostingsProgress,
      pool: pool,
    );
    return built;
  }

  /// `.sidx` 都就位後再一次補齊段倒排。
  ///
  /// 不能按批建：同一段會被後面的批次再寫入新卷，逐批建會讓每段重建几十次。
  /// 只在有 worker 池時預建；測試、網頁版留給第一次查詢的惰性建置。
  Future<void> _buildPostings(
    List<OfflineScanTarget> targets, {
    bool Function()? shouldAbort,
    Future<void> Function()? beforeBatch,
    void Function(int done, int total)? onProgress,
    OfflineScanPool? pool,
  }) async {
    if (kIsWeb || !offlineScanSupportsIsolate()) return;
    if (shouldAbort != null && shouldAbort()) return;
    String? sample;
    final segmentIds = <int>{};
    for (final target in targets) {
      if (target.path.isEmpty) continue;
      sample ??= target.path;
      segmentIds.add(sidxSegmentId(target.work));
    }
    if (sample == null || segmentIds.isEmpty) return;
    final scanPool = pool ?? sharedOfflineScanPool();
    final ids = segmentIds.toList()..sort();
    const chunk = 64;
    // 建倒排的尖峰取決於同時存活的 worker：逐卷串流後每個 worker 的峰值
    // 約為一段的壓縮位置，兩個就夠把全部段在幾十秒內跑完，再上去只是
    // 把 scudo 高水位疊高。
    final workers = math.min(2, math.max(1, Platform.numberOfProcessors));
    await AppLog.debugHeapProfile('pre-postings');
    try {
      for (var start = 0; start < ids.length; start += chunk) {
        if (shouldAbort != null && shouldAbort()) return;
        if (beforeBatch != null) await beforeBatch();
        if (shouldAbort != null && shouldAbort()) return;
        await scanPool.runPostings(
          OfflinePostingsBuildRequest(
            samplePath: sample,
            segmentIds: ids.sublist(start, math.min(start + chunk, ids.length)),
          ),
          workers,
        );
        onProgress?.call(math.min(start + chunk, ids.length), ids.length);
      }
    } finally {
      await AppLog.debugHeapProfile('post-postings');
    }
  }

  Future<int> _runBuildBatch(
    List<OfflineScanTarget> batch, {
    OfflineScanPool? pool,
  }) async {
    if (batch.isEmpty) return 0;
    final scanPool =
        pool ?? (offlineScanSupportsIsolate() ? sharedOfflineScanPool() : null);
    if (scanPool == null) return buildOfflineIndexBatch(batch);
    await scanPool.runBuild(
      OfflineIndexBuildRequest(targets: batch),
      math.min(4, math.max(2, Platform.numberOfProcessors)),
    );
    // 池的回覆只帶「成功與否」，計數以派出去的卷數為準：戳記相符的卷會被
    // 跳過，呼叫端只关心進度有没有推進。
    return batch.length;
  }
}

final ScriptureIndexMaintenance scriptureIndexMaintenance =
    ScriptureIndexMaintenance();
