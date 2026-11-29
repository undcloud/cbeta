import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import '../scripture/cache.dart';
import '../common/app_log.dart';
import '../scripture/index_update_service.dart';
import '../scripture/offline_scan.dart';
import 'api_rate_limiter.dart';
import 'catalog_cache.dart';
import 'catalog_store.dart';
import 'download_models.dart';
import 'download_notifications.dart';
import 'download_store.dart';
import 'work_archive.dart';

class DownloadManager extends ChangeNotifier {
  DownloadManager();

  final List<DownloadGroup> _queue = [];
  final Map<String, LocalVersion> _versions = {};
  final Map<String, List<String>> _workJuans = {};

  /// 面板每次重建都會問「完整/部分下載幾部」；直接從 `_versions` 逐 key
  /// `split(':')` 再建 Set，會在數萬卷時每幀製造數 MB 垃圾。這裡改成按作
  /// 品累計已下載卷數，查詢只做 map 走訪。
  final Map<String, int> _downloadedByWork = {};
  final Set<String> _downloadedWorks = {};
  late final Set<String> _downloadedWorksView = UnmodifiableSetView(
    _downloadedWorks,
  );
  bool _workJuansDirty = false;
  final List<String> _failedWorkIds = [];
  String? _catalogRelease;
  DownloadStatus _status = DownloadStatus.pending;
  DownloadProgress? _progress;
  bool _cancelled = false;
  int _completedCount = 0;
  int _failedCount = 0;
  int _completedJuans = 0;
  int _totalItems = 0;
  int _totalJuans = 0;
  final List<({DateTime time, int bytes})> _speedSamples = [];
  int _receivedBytes = 0;

  List<DownloadGroup> get queue => List.unmodifiable(_queue);
  Map<String, LocalVersion> get versions => Map.unmodifiable(_versions);
  List<String> get failedWorkIds => List.unmodifiable(_failedWorkIds);
  DownloadStatus get status => _status;
  DownloadProgress? get progress => _progress;
  bool get isDownloading => _status == DownloadStatus.downloading;
  bool get hasQueuedItems =>
      _queue.any((group) => group.items.any((item) => !_isItemComplete(item)));
  bool get canResume => !isDownloading && hasQueuedItems;
  int get downloadedWorkCount => downloadedWorkIds.length;
  int get downloadedJuanCount => _versions.length;

  Set<String> get downloadedWorkIds => _downloadedWorksView;

  /// 已完成全部經卷的作品數；與 [partialWorkCount] 分開呈現，避免和待下載
  /// 清單相加時重複計算部分下載的作品。
  int get completeWorkCount => _countWorks(complete: true);

  int get partialWorkCount => _countWorks(complete: false);

  int _countWorks({required bool complete}) {
    var count = 0;
    for (final entry in _downloadedByWork.entries) {
      final expected = _expectedJuans(entry.key).length;
      if (expected <= 0) continue;
      if (complete ? entry.value >= expected : entry.value < expected) {
        count++;
      }
    }
    return count;
  }

  List<LocalVersion> versionsForWork(String work) =>
      _versions.values.where((version) => version.work == work).toList();
  int get pendingWorkCount => _queue
      .expand((group) => group.items)
      .where((item) => !_isItemComplete(item))
      .length;
  int get pendingJuanCount => _queue
      .expand((group) => group.items)
      .fold<int>(0, (sum, item) => sum + pendingJuans(item).length);

  /// 最近兩秒的平均下載速度；沒有傳輸時回傳 0。
  double get downloadSpeedBytesPerSecond {
    if (_speedSamples.length < 2) return 0;
    final latest = _speedSamples.last;
    if (DateTime.now().difference(latest.time) > const Duration(seconds: 2)) {
      return 0;
    }
    final cutoff = latest.time.subtract(const Duration(seconds: 2));
    var oldest = latest;
    for (final sample in _speedSamples) {
      if (!sample.time.isBefore(cutoff)) {
        oldest = sample;
        break;
      }
    }
    final elapsed = latest.time.difference(oldest.time).inMilliseconds;
    if (elapsed <= 0) return 0;
    return (latest.bytes - oldest.bytes) * 1000 / elapsed;
  }

  void _handleBytesReceived(int bytes) {
    if (bytes <= 0) return;
    final now = DateTime.now();
    _receivedBytes += bytes;
    _speedSamples.add((time: now, bytes: _receivedBytes));
    final cutoff = now.subtract(const Duration(seconds: 2));
    while (_speedSamples.length > 2 &&
        _speedSamples.first.time.isBefore(cutoff)) {
      _speedSamples.removeAt(0);
    }
    // 只留樣本給速度顯示：面板改由「每落盤一卷」等工作量點通知，
    // 不再按 500ms 定時重繪。
  }

  Future<void> initialize() async {
    // 經目與三個下載存檔互不相依，一起發出去；低端機上一次磁碟／asset 讀取
    // 都是幾十到幾百毫秒，串行 await 等於把它們疊起來算總時間。
    // `CatalogCache.load()` 仍要在 `_expectedJuans` 被用到之前完成（下面
    // `_isItemComplete` 會查它），所以等 Future.wait 一併回來。
    final results = await Future.wait<Object?>([
      CatalogCache.instance.load(),
      _readCatalogRelease(),
      downloadStore.loadQueue(),
      downloadStore.loadVersions(),
      downloadStore.loadWorkJuans(),
    ]);
    _catalogRelease = results[1] as String?;
    final savedQueue = results[2] as List<DownloadGroup>;
    final savedVersions = results[3] as Map<String, LocalVersion>;
    final savedWorkJuans = results[4] as Map<String, List<String>>;
    _queue
      ..clear()
      ..addAll(_normalizeQueue(savedQueue));
    _versions
      ..clear()
      ..addAll(savedVersions);
    _workJuans
      ..clear()
      ..addAll(savedWorkJuans);
    _downloadedByWork.clear();
    _downloadedWorks.clear();
    for (final version in _versions.values) {
      _downloadedWorks.add(version.work);
      _downloadedByWork[version.work] =
          (_downloadedByWork[version.work] ?? 0) + 1;
    }
    _workJuansDirty = false;
    if (savedQueue.isNotEmpty) {
      await _saveQueue();
    }
    if (_queue.isNotEmpty &&
        _queue.any((g) => g.items.any((i) => !_isItemComplete(i)))) {
      _status = DownloadStatus.pending;
    }
    notifyListeners();
  }

  /// 讀經目版本戳記；失敗只記一行，不影響下載管理可用性。
  Future<String?> _readCatalogRelease() async {
    try {
      final meta = await catalogStore.readMeta();
      return meta.releaseVersion.isEmpty ? null : meta.releaseVersion;
    } catch (error) {
      debugPrint('Catalog release load failed: $error');
      return null;
    }
  }

  bool isWorkDownloaded(String work) {
    final downloaded = _downloadedByWork[work] ?? 0;
    if (downloaded <= 0) return false;
    final expected = _expectedJuans(work).length;
    return expected > 0 && downloaded >= expected;
  }

  bool isWorkPartiallyDownloaded(String work) {
    final downloaded = _downloadedByWork[work] ?? 0;
    if (downloaded <= 0) return false;
    final expected = _expectedJuans(work).length;
    return expected > 0 && downloaded < expected;
  }

  /// 經目卷號只是「1..N」的推定值；下載過的作品以壓縮檔解析出的真實卷號為準。
  List<String> _expectedJuans(String work) =>
      _workJuans[work] ??
      CatalogCache.instance.lookupWork(work)?.juans ??
      const [];

  List<String> _expectedJuansForItem(DownloadItem item) {
    final resolved = _workJuans[item.work];
    if (resolved != null) return resolved;
    if (item.juans.isNotEmpty) return item.juans;
    return _expectedJuans(item.work);
  }

  int _expectedJuanCount(DownloadItem item) {
    final count = _expectedJuansForItem(item).length;
    return count == 0 ? 1 : count;
  }

  List<String> _pendingJuans(String work, List<String> juans) =>
      juans.where((juan) => !_versions.containsKey('$work:$juan')).toList();

  static bool _sameJuans(List<String> left, List<String> right) {
    if (left.length != right.length) return false;
    for (var i = 0; i < left.length; i++) {
      if (left[i] != right[i]) return false;
    }
    return true;
  }

  void _adoptWorkJuans(String work, List<String> juans) {
    if (_sameJuans(_workJuans[work] ?? const <String>[], juans)) return;
    _workJuans[work] = List.unmodifiable(juans);
    _workJuansDirty = true;
  }

  void _recordVersion(String work, LocalVersion version) {
    final key = '$work:${version.juan}';
    final existing = _versions.containsKey(key);
    _versions[key] = version;
    if (existing) return;
    _downloadedWorks.add(work);
    _downloadedByWork[work] = (_downloadedByWork[work] ?? 0) + 1;
  }

  bool _isItemComplete(DownloadItem item) => _expectedJuansForItem(
    item,
  ).every((juan) => _versions.containsKey('${item.work}:$juan'));

  bool isItemComplete(DownloadItem item) => _isItemComplete(item);

  List<String> pendingJuans(DownloadItem item) => _expectedJuansForItem(
    item,
  ).where((juan) => !_versions.containsKey('${item.work}:$juan')).toList();

  void addToQueue(List<DownloadGroup> groups) {
    if (groups.isEmpty) return;
    _queue
      ..clear()
      ..addAll(_normalizeQueue([..._queue, ...groups]));
    _saveQueue();
    notifyListeners();
  }

  /// 跨群組合併同一部作品，並去除重複的卷號。
  ///
  /// 重複提交下載時不會再產生重複的 work，舊佇列中的重複項目也會一併收斂。
  static List<DownloadGroup> _normalizeQueue(Iterable<DownloadGroup> groups) {
    final items = <String, DownloadItem>{};
    final workGroup = <String, String>{};
    final groupOrder = <String>[];
    final groupLabels = <String, String>{};

    for (final group in groups) {
      if (!groupLabels.containsKey(group.id)) {
        groupLabels[group.id] = group.label;
        groupOrder.add(group.id);
      }
      for (final item in group.items) {
        final work = item.work.trim();
        if (work.isEmpty) continue;
        final juans = _uniqueJuans(item.juans);
        final existing = items[work];
        if (existing == null) {
          items[work] = item.copyWith(juans: juans);
          workGroup.putIfAbsent(work, () => group.id);
          continue;
        }
        final merged = _uniqueJuans([...existing.juans, ...juans]);
        if (merged.length != existing.juans.length) {
          items[work] = existing.copyWith(juans: merged);
        }
      }
    }

    final itemsByGroup = <String, List<DownloadItem>>{
      for (final id in groupOrder) id: <DownloadItem>[],
    };
    for (final entry in items.entries) {
      itemsByGroup[workGroup[entry.key]]!.add(entry.value);
    }

    return [
      for (final id in groupOrder)
        if (itemsByGroup[id]!.isNotEmpty)
          DownloadGroup(
            id: id,
            label: _syncGroupLabel(groupLabels[id]!, itemsByGroup[id]!.length),
            items: itemsByGroup[id]!,
          ),
    ];
  }

  static List<String> _uniqueJuans(Iterable<String> juans) {
    final seen = <String>{};
    final unique = <String>[];
    for (final juan in juans) {
      final value = juan.trim();
      if (value.isEmpty || !seen.add(value)) continue;
      unique.add(value);
    }
    return unique;
  }

  static String _syncGroupLabel(String label, int itemCount) =>
      label.replaceFirst(RegExp(r'（\d+ 部）\s*$'), '（$itemCount 部）');

  void removeFromQueue(String groupId) {
    AppLog.op('dl.remove');
    _queue.removeWhere((g) => g.id == groupId);
    _saveQueue();
    notifyListeners();
  }

  void clearQueue() {
    AppLog.op('dl.clear');
    _queue.clear();
    _saveQueue();
    notifyListeners();
  }

  Future<void> startDownload() async {
    if (_status == DownloadStatus.downloading) return;
    AppLog.op('dl.start');
    AppLog.memoryBegin('cbeta-api');
    _syncMemoryPhase();
    unawaited(AppLog.debugHeapProfile('pre-download'));
    try {
      try {
        final meta = await catalogStore.readMeta();
        _catalogRelease = meta.releaseVersion.isEmpty
            ? null
            : meta.releaseVersion;
      } catch (error) {
        debugPrint('Catalog release refresh failed: $error');
      }
      _cancelled = false;
      _completedCount = 0;
      _failedCount = 0;
      _failedWorkIds.clear();
      _completedJuans = 0;
      _totalItems = 0;
      _totalJuans = 0;
      _speedSamples.clear();
      _receivedBytes = 0;
      _status = DownloadStatus.downloading;
      _progress = const DownloadProgress(
        totalItems: 0,
        completedItems: 0,
        failedItems: 0,
        totalJuans: 0,
        completedJuans: 0,
      );
      unawaited(_startNotification());
      notifyListeners();

      final attempted = <String>{};
      while (!_cancelled) {
        final items = _collectPendingItems(attempted);
        if (items.isEmpty) break;
        for (final item in items) {
          attempted.add(item.work);
        }
        _totalItems += items.length;
        _totalJuans += items.fold<int>(
          0,
          (sum, item) => sum + _expectedJuanCount(item),
        );
        _progress = _buildProgress(
          currentWork: _progress?.currentWork,
          currentJuan: _progress?.currentJuan,
        );
        _updateNotification();
        notifyListeners();
        await _processDownloadQueue(items);
      }

      await _saveWorkJuansIfDirty();

      // 索引建置在背景 worker 裡追進度：收完才宣告結束，否則使用者以為下載好了，
      // 第一次搜還是得自己把沒建完的卷補一遍。
      await offlineIndexQueue.flush();
      if (_completedJuans > 0) indexUpdateService.requestUpdate();

      _status = _cancelled
          ? DownloadStatus.cancelled
          : _failedCount > 0
          ? DownloadStatus.failed
          : DownloadStatus.completed;
      _progress = _buildProgress(
        currentWork: _progress?.currentWork,
        currentJuan: _progress?.currentJuan,
      );
      notifyListeners();
      unawaited(downloadNotifications.stop());
    } finally {
      // 全量下載要跑數小時，開頭與結尾各留一個 g1 堆探針，才好把峰值歸因到
      // Dart 堆、scudo 原生頁或檔案映射。
      _syncMemoryPhase();
      await AppLog.debugHeapProfile('post-download');
      AppLog.memoryEnd(
        'cbeta-api',
        works: _completedCount,
        juans: _completedJuans,
      );
    }
  }

  void _syncMemoryPhase() {
    AppLog.memorySetPhase(
      phase: 'down',
      works: _completedCount,
      juans: _completedJuans,
    );
  }

  String _notificationText(DownloadProgress progress) {
    final counts =
        '${progress.completedItems}/${progress.totalItems} 部 · '
        '${progress.completedJuans}/${progress.totalJuans} 卷';
    final current = progress.currentWork;
    if (current == null) return counts;
    final juan = progress.currentJuan;
    return juan == null ? '$current · $counts' : '$current 卷 $juan · $counts';
  }

  Future<void> _startNotification() async {
    await downloadNotifications.requestPermission();
    final progress = _progress;
    if (_status != DownloadStatus.downloading || progress == null) return;
    await downloadNotifications.start(
      title: '正在下載經文',
      text: _notificationText(progress),
      progress: 0,
      max: 1,
    );
  }

  void _updateNotification() {
    final progress = _progress;
    if (_status != DownloadStatus.downloading || progress == null) return;
    final max = progress.totalJuans > 0
        ? progress.totalJuans
        : progress.totalItems;
    final value = progress.totalJuans > 0
        ? progress.completedJuans
        : progress.completedItems;
    unawaited(
      downloadNotifications.update(
        title: '正在下載經文',
        text: _notificationText(progress),
        progress: value,
        max: max < 1 ? 1 : max,
      ),
    );
  }

  DownloadProgress _buildProgress({String? currentWork, String? currentJuan}) =>
      DownloadProgress(
        totalItems: _totalItems,
        completedItems: _completedCount,
        failedItems: _failedCount,
        totalJuans: _totalJuans,
        completedJuans: _completedJuans,
        currentWork: currentWork,
        currentJuan: currentJuan,
      );

  List<DownloadItem> _collectPendingItems(Set<String> attempted) {
    final items = <DownloadItem>[];
    for (final group in _queue) {
      for (final item in group.items) {
        if (attempted.contains(item.work) || _isItemComplete(item)) continue;
        items.add(item);
      }
    }
    return items;
  }

  Future<void> _processDownloadQueue(List<DownloadItem> items) async {
    for (final item in items) {
      if (_cancelled) break;
      await _downloadItem(item);
    }
  }

  Future<void> _downloadItem(DownloadItem item) =>
      AppLog.traced('download.item', () => _downloadItemImpl(item));

  Future<void> _downloadItemImpl(DownloadItem item) async {
    final entry = CatalogCache.instance.lookupWork(item.work);
    var expected = _expectedJuansForItem(item);
    var pending = _pendingJuans(item.work, expected);
    if (pending.isEmpty) {
      _completedCount++;
      _syncMemoryPhase();
      notifyListeners();
      return;
    }
    var failed = false;
    final release = _catalogRelease;

    _progress = _buildProgress(currentWork: item.work);
    _updateNotification();
    notifyListeners();

    WorkArchive? archive;
    final filePrefix =
        entry?.file ?? CatalogCache.instance.lookupWorkFile(item.work) ?? '';
    try {
      archive = await apiRateLimiter.run(
        () => fetchWorkArchive(
          item.work,
          filePrefix: filePrefix,
          onBytesReceived: _handleBytesReceived,
        ),
      );
    } catch (e) {
      debugPrint('Work archive download failed ${item.work}: $e');
    }

    if (archive == null || archive.volumes.isEmpty) {
      // 壓縮檔失敗時改用經目 TOC 的真實卷號，避免拿 1..N 反覆打單卷 API。
      try {
        final tocJuans = await apiRateLimiter.run(
          () => fetchWorkTocJuans(item.work),
        );
        if (tocJuans.isNotEmpty) {
          if (!_sameJuans(expected, tocJuans)) {
            _totalJuans += tocJuans.length - expected.length;
            expected = tocJuans;
            _adoptWorkJuans(item.work, tocJuans);
          }
          pending = _pendingJuans(item.work, expected);
        }
      } catch (e) {
        debugPrint('Work TOC lookup failed ${item.work}: $e');
      }
    }

    if (archive != null && archive.volumes.isNotEmpty) {
      // 壓縮檔內的卷號才是原書真實卷次；經目標題的 (N卷) 只是卷數。
      final archiveJuans = archive.volumes
          .map((volume) => volume.juan)
          .toList();
      if (!_sameJuans(expected, archiveJuans)) {
        _totalJuans += archiveJuans.length - expected.length;
        expected = archiveJuans;
        _adoptWorkJuans(item.work, archiveJuans);
      }
      pending = _pendingJuans(item.work, expected);
      final byJuan = {
        for (final volume in archive.volumes) volume.juan: volume,
      };
      // 不在 1..N 內的真實卷也要落地，否則這部作品永遠補不齊。
      for (final juan in expected) {
        if (_cancelled) return;
        if (_versions.containsKey('${item.work}:$juan')) continue;
        final volume = byJuan[juan];
        if (volume == null) continue;
        if (!await _storeVolume(item.work, volume, release: release)) {
          failed = true;
        }
      }
    }

    // 壓縮檔缺少部分經卷時，退回單卷 API 補齊。
    for (final juan in pending) {
      if (_cancelled) return;
      final key = '${item.work}:$juan';
      if (_versions.containsKey(key)) continue;

      _progress = _buildProgress(currentWork: item.work, currentJuan: juan);
      _updateNotification();
      notifyListeners();

      try {
        final volume = await apiRateLimiter.run(
          () => fetchScriptureVolume(
            item.work,
            juan,
            onBytesReceived: _handleBytesReceived,
          ),
        );
        if (!await _storeVolume(item.work, volume, release: release)) {
          failed = true;
        }
      } catch (e) {
        debugPrint('Download failed $key: $e');
        failed = true;
      }
    }

    if (failed) {
      _failedCount++;
      if (!_failedWorkIds.contains(item.work)) {
        _failedWorkIds.add(item.work);
      }
    } else {
      _completedCount++;
    }
    // 每部作品一行：8 小時的長跑裡，事後可把 RSS 跳升對到當時下的是哪一部。
    _syncMemoryPhase();
    AppLog.memoryTick(
      phase: 'down',
      works: _completedCount,
      juans: _completedJuans,
      note: 'w=${item.work}',
    );
    _progress = _buildProgress(
      currentWork: _progress?.currentWork,
      currentJuan: _progress?.currentJuan,
    );
    _updateNotification();
    notifyListeners();
  }

  Future<bool> _storeVolume(
    String work,
    CachedScriptureVolume volume, {
    String? release,
  }) async {
    try {
      final path = await scriptureVolumeStore.write(volume);
      // 經卷一落地就把搜尋索引排在後面：攢著到下載結束才建的話，
      // 使用者第一次搜要把整藏重解析一遍。
      await offlineIndexQueue.add(work, volume.juan, path);
      _recordVersion(
        work,
        LocalVersion(
          work: work,
          juan: volume.juan,
          ver: volume.contentVersion ?? 'unknown',
          release: release,
          savedAt: DateTime.now().toUtc(),
        ),
      );
      await _saveVersions();
      _completedJuans++;
      _syncMemoryPhase();
      _progress = _buildProgress(currentWork: work, currentJuan: volume.juan);
      _updateNotification();
      notifyListeners();
      return true;
    } catch (e) {
      debugPrint('Failed to store $work:${volume.juan}: $e');
      return false;
    }
  }

  /// 寫入整部新下載的作品；經卷落地即排入搜尋索引佇列。
  Future<int> storeDownloadedWork(
    String work,
    Iterable<CachedScriptureVolume> volumes, {
    String? release,
  }) => importVolumes(work, volumes, release: release);

  /// 寫入一批經卷；鏡像匯入時把 [persist] 與 [flushIndex] 關掉，
  /// 每數十部作品再呼叫 [flushImportProgress]，避免每部都重寫整份
  /// `versions.json`（數萬卷時會變成 O(n²)）。
  Future<int> importVolumes(
    String work,
    Iterable<CachedScriptureVolume> volumes, {
    String? release,
    bool persist = true,
    bool flushIndex = true,
    bool queueIndex = true,
  }) => AppLog.traced(
    'download.importVolumes',
    () => _importVolumesImpl(
      work,
      volumes,
      release: release,
      persist: persist,
      flushIndex: flushIndex,
      queueIndex: queueIndex,
    ),
  );

  Future<int> _importVolumesImpl(
    String work,
    Iterable<CachedScriptureVolume> volumes, {
    required String? release,
    required bool persist,
    required bool flushIndex,
    required bool queueIndex,
  }) async {
    final list = volumes.toList();
    if (list.isEmpty) return 0;
    _adoptWorkJuans(work, [for (final volume in list) volume.juan]);
    var stored = 0;
    for (final volume in list) {
      try {
        final path = await scriptureVolumeStore.write(volume);
        if (queueIndex) {
          await offlineIndexQueue.add(work, volume.juan, path);
        }
        _recordVersion(
          work,
          LocalVersion(
            work: work,
            juan: volume.juan,
            ver: volume.contentVersion ?? 'unknown',
            release: release,
            savedAt: DateTime.now().toUtc(),
          ),
        );
        stored++;
      } catch (e) {
        debugPrint('Failed to store $work:${volume.juan}: $e');
      }
    }
    if (stored > 0) {
      if (flushIndex) await offlineIndexQueue.flush();
      if (persist) {
        await _saveVersions();
        await _saveWorkJuansIfDirty();
      }
      // 匯入期不逐部通知：由 importer 按工作量（每 256 部）統一刷新，
      // debug 與 release 走同一條路徑。
    }
    return stored;
  }

  /// 鏡像匯入用：經卷檔已由背景 worker 直接寫好，這裡只更新
  /// 卷號、版本與索引佇列，避免把整卷 HTML 帶回主 isolate。
  Future<int> registerImportedVolumes(
    String work,
    Iterable<({String juan, String path, String? version})> volumes, {
    String? release,
    bool queueIndex = true,
  }) => AppLog.traced(
    'download.registerVolumes',
    () => _registerImportedVolumesImpl(
      work,
      volumes,
      release: release,
      queueIndex: queueIndex,
    ),
  );

  Future<int> _registerImportedVolumesImpl(
    String work,
    Iterable<({String juan, String path, String? version})> volumes, {
    required String? release,
    required bool queueIndex,
  }) async {
    final list = [
      for (final volume in volumes)
        if (volume.path.isNotEmpty) volume,
    ];
    if (list.isEmpty) return 0;
    _adoptWorkJuans(work, [for (final volume in list) volume.juan]);
    var stored = 0;
    for (final volume in list) {
      if (queueIndex) {
        await offlineIndexQueue.add(work, volume.juan, volume.path);
      }
      _recordVersion(
        work,
        LocalVersion(
          work: work,
          juan: volume.juan,
          ver: volume.version ?? 'unknown',
          release: release,
          savedAt: DateTime.now().toUtc(),
        ),
      );
      stored++;
    }
    return stored;
  }

  /// 鏡像匯入的階段性落盤：索引隊列、`versions.json`、`work_juans.json`。
  ///
  /// 不發 UI 通知：importer 會在 flush 後按工作量統一刷新，兩種模式下一致。
  Future<void> flushImportProgress() =>
      AppLog.traced('download.flushProgress', () async {
        await offlineIndexQueue.flush();
        await _saveVersions();
        await _saveWorkJuansIfDirty();
      });

  void cancelDownload() {
    AppLog.op('dl.cancel');
    _cancelled = true;
    _status = DownloadStatus.cancelled;
    notifyListeners();
    unawaited(downloadNotifications.stop());
  }

  void resumeDownload() {
    AppLog.op('dl.resume');
    if (!isDownloading && hasQueuedItems) {
      unawaited(startDownload());
    }
  }

  Future<void> _saveQueue() => downloadStore.saveQueue(_queue);
  Future<void> _saveVersions() => downloadStore.saveVersions(_versions);

  Future<void> _saveWorkJuansIfDirty() async {
    if (!_workJuansDirty) return;
    _workJuansDirty = false;
    await downloadStore.saveWorkJuans(_workJuans);
  }
}

final downloadManager = DownloadManager();
