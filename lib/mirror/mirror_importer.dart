import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';

import '../common/app_log.dart';
import '../download/catalog_cache.dart';
import '../download/download_manager.dart';
import '../download/download_models.dart';
import '../download/download_notifications.dart';
import '../download/update_manager.dart';
import '../download/work_archive.dart';
import '../scripture/cache.dart';
import '../scripture/index_maintenance.dart';
import '../scripture/index_update_service.dart';
import '../scripture/offline_scan.dart';
import 'mirror_config.dart';
import 'mirror_identity.dart';
import 'mirror_models.dart';
import 'mirror_service.dart';
import 'mirror_stats.dart';
import 'mirror_storage.dart';

/// 讀入外層 ZIP 後交給背景 isolate 解壓、正規化的一批作品。
class _WorkArchiveBatchItem {
  const _WorkArchiveBatchItem(this.work, this.filePrefix, this.bytes);

  final String work;
  final String filePrefix;
  final Uint8List bytes;
}

List<CachedScriptureVolume> _extractArchiveBatch(
  List<_WorkArchiveBatchItem> items,
  String version,
) {
  final volumes = <CachedScriptureVolume>[];
  for (final item in items) {
    volumes.addAll(
      extractWorkArchive(
        item.bytes,
        work: item.work,
        filePrefix: item.filePrefix,
        version: version,
      ),
    );
  }
  return volumes;
}

/// 背景 worker 解完一批後回報的經卷；只帶路徑，HTML 留在 worker 內。
class _WrittenVolume {
  const _WrittenVolume(this.work, this.juan, this.path, this.version);

  final String work;
  final String juan;
  final String path;
  final String? version;
}

class _ExtractRequest {
  const _ExtractRequest(
    this.id,
    this.reply,
    this.directory,
    this.version,
    this.items,
  );

  final int id;
  final SendPort reply;
  final String directory;
  final String version;
  final List<_WorkArchiveBatchItem> items;
}

class _ExtractReply {
  const _ExtractReply(this.id, this.volumes, this.timing, [this.error]);

  final int id;
  final List<_WrittenVolume> volumes;
  final _BatchTiming timing;
  final String? error;
}

/// worker 內一批作品的解壓/寫檔耗時；用來把主 isolate 的等待拆成
/// 「內層解壓」「JSON 編碼＋寫檔」與 RSS，看記憶體跟著哪一步長。
class _BatchTiming {
  const _BatchTiming({
    this.unzipMs = 0,
    this.writeMs = 0,
    this.jsonBytes = 0,
    this.workerRssMb = 0,
  });

  final int unzipMs;
  final int writeMs;
  final int jsonBytes;
  final int workerRssMb;
}

class _ExtractResult {
  const _ExtractResult(this.volumes, this.timing);

  final List<_WrittenVolume> volumes;
  final _BatchTiming timing;
}

final RegExp _volumeWorkPattern = RegExp(r'^[A-Za-z0-9]+$');

/// worker 內解壓一批作品並直接寫成主 isolate 的經卷 JSON。
///
/// 經卷動輒數 MB，回傳 HTML 會讓主 isolate 跟著承擔整份資料的配置與 GC；
/// 寫檔留在 worker 內，主 isolate 只收路徑與卷號。
(List<_WrittenVolume>, _BatchTiming) _writeArchiveBatch(
  List<_WorkArchiveBatchItem> items,
  String directoryPath,
  String version,
) {
  final directory = Directory(directoryPath);
  final written = <_WrittenVolume>[];
  var unzipUs = 0;
  var writeUs = 0;
  var jsonBytes = 0;
  for (final item in items) {
    final unzipWatch = Stopwatch()..start();
    final volumes = extractWorkArchive(
      item.bytes,
      work: item.work,
      filePrefix: item.filePrefix,
      version: version,
    );
    unzipUs += unzipWatch.elapsedMicroseconds;
    for (final volume in volumes) {
      if (!_volumeWorkPattern.hasMatch(volume.work)) continue;
      final file = File(
        '${directory.path}${Platform.pathSeparator}'
        '${volume.work}-${volume.juan}.json',
      );
      final encoded = jsonEncode(volume.toJson());
      jsonBytes += encoded.length;
      final writeWatch = Stopwatch()..start();
      try {
        file.writeAsStringSync(encoded, flush: true);
      } catch (_) {
        writeUs += writeWatch.elapsedMicroseconds;
        continue;
      }
      writeUs += writeWatch.elapsedMicroseconds;
      written.add(
        _WrittenVolume(
          volume.work,
          volume.juan,
          file.path,
          volume.contentVersion,
        ),
      );
    }
  }
  if (written.isNotEmpty) bumpVolumesGenerationSync(directory);
  var workerRssMb = 0;
  try {
    workerRssMb = ProcessInfo.currentRss ~/ (1024 * 1024);
  } catch (_) {}
  return (
    written,
    _BatchTiming(
      unzipMs: unzipUs ~/ 1000,
      writeMs: writeUs ~/ 1000,
      jsonBytes: jsonBytes,
      workerRssMb: workerRssMb,
    ),
  );
}

void _zipExtractWorkerMain(SendPort ready) {
  final port = ReceivePort();
  ready.send(port.sendPort);
  var chain = Future<void>.value();
  port.listen((dynamic message) {
    if (message is! _ExtractRequest) return;
    chain = chain.then((_) async {
      List<_WrittenVolume> volumes = const [];
      var timing = const _BatchTiming();
      String? error;
      try {
        final result = _writeArchiveBatch(
          message.items,
          message.directory,
          message.version,
        );
        volumes = result.$1;
        timing = result.$2;
      } catch (failure) {
        error = '$failure';
      }
      message.reply.send(_ExtractReply(message.id, volumes, timing, error));
    });
  });
}

/// 整輪匯入共用一個解壓 isolate。
///
/// 每批都 `Isolate.run` 會留下數百個短命 isolate 的堆積，debug build 下
/// RSS 會一路漲到數 GB；常駐 worker 讓堆積正常被回收。
class _ZipExtractWorker {
  _ZipExtractWorker._(this._isolate, this._replies, this._commands);

  final Isolate _isolate;
  final ReceivePort _replies;
  final SendPort _commands;
  final Map<int, Completer<_ExtractResult>> _pending = {};
  int _nextId = 1;

  static Future<_ZipExtractWorker> spawn() async {
    final handshake = ReceivePort();
    final isolate = await Isolate.spawn(
      _zipExtractWorkerMain,
      handshake.sendPort,
      debugName: 'mirror-extract',
    );
    final commands = await handshake.first as SendPort;
    handshake.close();
    final worker = _ZipExtractWorker._(isolate, ReceivePort(), commands);
    worker._replies.listen(worker._onReply);
    return worker;
  }

  Future<_ExtractResult> run(
    List<_WorkArchiveBatchItem> items,
    String directory,
    String version,
  ) {
    final id = _nextId++;
    final completer = Completer<_ExtractResult>();
    _pending[id] = completer;
    _commands.send(
      _ExtractRequest(id, _replies.sendPort, directory, version, items),
    );
    return completer.future.timeout(
      const Duration(minutes: 10),
      onTimeout: () {
        _pending.remove(id);
        throw const MirrorException('解壓批次逾時');
      },
    );
  }

  void _onReply(dynamic message) {
    if (message is! _ExtractReply) return;
    final completer = _pending.remove(message.id);
    if (completer == null || completer.isCompleted) return;
    final error = message.error;
    if (error != null) {
      completer.completeError(StateError(error));
    } else {
      completer.complete(_ExtractResult(message.volumes, message.timing));
    }
  }

  void dispose() {
    _replies.close();
    try {
      _isolate.kill(priority: Isolate.immediate);
    } catch (_) {
      // 已經自己結束的 worker 不必再殺。
    }
  }
}

/// 全量鏡像 ZIP 的下載、解壓與匯入。
///
/// 流程：私有目錄下載 `.part`（支援 Range 續傳）→ 串流讀外層 ZIP →
/// 每批作品在背景 isolate 解壓/正規化 → 寫入與 CBETA 相同的
/// `cbeta_scripture` 目錄並建索引 → 匯出 ZIP 到公有 Downloads。
class MirrorImporter extends ChangeNotifier {
  static const _zipName = 'cbeta_html_full.zip';
  static const _batchWorks = 12;
  static const _batchBytes = 8 * 1024 * 1024;
  // 每次 flush 都會全量重寫 versions.json；實測 48 部一次時每回留下約
  // 3.7MB 的 native 高水位（整輪約 100 回、350~400MB），而解壓本身不慢，
  // 因此放寬到 256 部，落盤頻率降為原本的 1/5。崩潰最多丟 256 部的進度
  // 記錄，但卷檔早已在磁碟上，重導是冪等的。
  static const _flushEveryWorks = 256;
  // 索引進度回調是每 64 卷一次（約 2 次/秒）。面板只在每 512 卷（實測約
  // 4 秒）重建一次，其餘回調只更新計數與通知欄：逐次重建整張面板實測每秒
  // 要吃 2MB 以上的 native 高水位（2026-11-23 的 1Hz 全量刷新峰值 1288MB，
  // 對照組每 256 部刷新一次時峰值 737MB）。
  static const _indexUiStep = 512;
  // 下載階段（非本機 ZIP）也按工作量刷新面板：每完成 1% 或 8MB（取大者）
  // 通知一次；通知欄仍逐次更新。
  static const _downloadUiStep = 8 << 20;
  static const _downloadUiMaxStep = 32 << 20;

  MirrorConfig? _config;
  MirrorLocalState _local = const MirrorLocalState();
  MirrorProbe? _lastProbe;
  MirrorImportPhase _phase = MirrorImportPhase.idle;
  String? _message;
  int _receivedBytes = 0;
  int _totalBytes = 0;
  int _works = 0;
  int _juans = 0;
  int _totalWorks = 0;
  int _indexDone = 0;
  int _indexTotal = 0;
  int _lastIndexNotifyDone = 0;
  int _lastDownloadNotifyBytes = 0;
  String? _currentWork;
  String _release = '';
  String _session = '';
  bool _cancelled = false;
  Future<bool>? _running;
  _ZipExtractWorker? _extractWorker;
  String? _localZipPath;
  bool _lastAttemptWasLocal = false;
  final List<({DateTime time, int bytes})> _speedSamples = [];
  int _sampleBytes = 0;
  DateTime _lastNotification = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastPendingSave = DateTime.fromMillisecondsSinceEpoch(0);

  // 解壓取樣（每 5 秒一行）：主 isolate 各步驟耗時 + 卷數 + 原生記憶體，
  // 只在解壓階段累計，樣本輸出後清零，代表「上一個 5 秒窗口」。
  Stopwatch? _extractSampleWatch;
  int _sampleReadMs = 0;
  int _sampleWaitMs = 0;
  int _sampleUnzipMs = 0;
  int _sampleWriteMs = 0;
  int _sampleRegisterMs = 0;
  int _sampleFlushMs = 0;
  int _sampleJsonBytes = 0;
  int _sampleBatches = 0;

  MirrorConfig? get config => _config;
  MirrorLocalState get local => _local;
  MirrorProbe? get lastProbe => _lastProbe;
  MirrorImportPhase get phase => _phase;
  String get release => _release;
  int get works => _works;
  int get juans => _juans;
  int get receivedBytes => _receivedBytes;
  int get totalBytes => _totalBytes;
  String? get message => _message;

  /// debug 本機匯入使用的 ZIP；非 null 時可重新匯入同一個檔案。
  String? get localZipPath => _localZipPath;

  bool get isImporting =>
      _phase == MirrorImportPhase.probing ||
      _phase == MirrorImportPhase.downloading ||
      _phase == MirrorImportPhase.extracting ||
      _phase == MirrorImportPhase.indexing ||
      _phase == MirrorImportPhase.exporting;

  bool get hasPendingData =>
      !_local.importCompleted && _local.size > 0 && _local.release.isNotEmpty;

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

  MirrorImportProgress get progress => MirrorImportProgress(
    phase: _phase,
    receivedBytes: _receivedBytes,
    totalBytes: _totalBytes,
    works: _works,
    juans: _juans,
    totalWorks: _totalWorks,
    indexDone: _indexDone,
    indexTotal: _indexTotal,
    currentWork: _currentWork,
    message: _message,
    speedBytesPerSecond: downloadSpeedBytesPerSecond,
  );

  bool isUpToDateFor(MirrorProbe probe) =>
      _local.isUpToDate && _local.matchesProbe(probe);

  Future<void> initialize() async {
    _config = await MirrorConfigService.loadCached();
    _local = await MirrorLocalState.load();
    _release = _local.release;

    final pending = await MirrorPendingState.load();
    final pendingCompleted =
        pending != null &&
        _local.importCompleted &&
        (pending.release.isEmpty || pending.release == _local.release);
    if (pending != null && pending.isResumable && !pendingCompleted) {
      _restorePending(pending);
    } else if (hasPendingData) {
      // 相容舊版：ZIP 已下載但匯入中斷，本機狀態裡已有大小與版本。
      _receivedBytes = _local.size;
      _totalBytes = _local.size;
      _phase = MirrorImportPhase.cancelled;
      _message = '上次匯入中斷，已下載的 ZIP 可繼續匯入';
    } else if (!_local.importCompleted && !kIsWeb) {
      await _restorePendingFiles();
    }
    if (pending != null && !pending.isResumable) {
      unawaited(MirrorPendingState.clear());
    }
    notifyListeners();
  }

  void _restorePending(MirrorPendingState pending) {
    _release = pending.release.isNotEmpty ? pending.release : _release;
    _totalBytes = pending.totalBytes;
    _receivedBytes = pending.receivedBytes;
    _totalWorks = pending.totalWorks;
    _works = pending.works;
    _juans = pending.juans;
    _phase = MirrorImportPhase.cancelled;
    _message = pending.fullyDownloaded
        ? '上次匯入中斷，已下載的 ZIP 可繼續匯入'
        : '上次下載中斷，可從 ${formatMirrorBytes(pending.receivedBytes)} 繼續';
  }

  /// 舊版沒有中斷快照時，至少從私有目錄裡的 `.part`/ZIP 還原已下載量。
  Future<void> _restorePendingFiles() async {
    try {
      final temp = await MirrorStorage.tempDirectory();
      final zip = File('${temp.path}${Platform.pathSeparator}$_zipName');
      final part = File('${zip.path}.part');
      final partBytes = await part.exists() ? await part.length() : 0;
      final zipBytes = await zip.exists() ? await zip.length() : 0;
      final bytes = math.max(partBytes, zipBytes);
      if (bytes <= 0) return;
      _receivedBytes = bytes;
      _totalBytes = _local.size > 0
          ? _local.size
          : (zipBytes > 0 ? zipBytes : 0);
      _phase = MirrorImportPhase.cancelled;
      _message = zipBytes > 0 ? '上次匯入中斷，已下載的 ZIP 可繼續匯入' : '上次下載中斷，可繼續';
    } catch (error) {
      debugPrint('還原鏡像中斷進度失敗: $error');
    }
  }

  /// 探測伺服器；不會下載。匯入進行中時直接回傳上次結果。
  Future<MirrorProbe> probe() => AppLog.traced('mirror.probe', _probe);

  Future<MirrorProbe> _probe() async {
    final current = _lastProbe;
    if (isImporting && current != null) return current;
    final config = await MirrorConfigService.load();
    _config = config;
    _phase = MirrorImportPhase.probing;
    _message = '正在檢查鏡像...';
    _notify();
    final result = await MirrorService.probe(config);
    _lastProbe = result;
    if (result.usable) {
      _release = _resolveRelease(config, result);
      _totalBytes = result.size;
      _message = null;
    } else {
      _message = result.error ?? '鏡像暫不可用';
    }
    _phase = MirrorImportPhase.idle;
    _notify();
    return result;
  }

  Future<bool> start({bool force = false}) {
    final running = _running;
    if (running != null) return running;
    AppLog.op('mirror.start');
    final future = _run(force: force);
    _running = future;
    return future.whenComplete(() {
      if (identical(_running, future)) _running = null;
    });
  }

  /// debug 專用：直接解壓本機全量 ZIP，跳過探測與下載。
  Future<bool> startLocal(String zipPath) {
    final running = _running;
    if (running != null) return running;
    AppLog.op('mirror.local');
    _localZipPath = zipPath;
    _lastAttemptWasLocal = true;
    final future = _runLocal(zipPath);
    _running = future;
    return future.whenComplete(() {
      if (identical(_running, future)) _running = null;
    });
  }

  /// 面板的「繼續」按鈕：中斷的是本機匯入就重跑本機 ZIP，否則走網路續傳。
  Future<bool> resume() {
    AppLog.op('mirror.resume');
    final local = _localZipPath;
    if (_lastAttemptWasLocal && local != null) return startLocal(local);
    return start();
  }

  void cancel() {
    if (!isImporting) return;
    AppLog.op('mirror.cancel');
    _cancelled = true;
    _message = '正在暫停...';
    _savePending(force: true);
    _notify();
  }

  void _resetForRun() {
    _cancelled = false;
    _message = null;
    _receivedBytes = 0;
    _works = 0;
    _juans = 0;
    _totalWorks = 0;
    _indexDone = 0;
    _indexTotal = 0;
    _lastIndexNotifyDone = 0;
    _lastDownloadNotifyBytes = 0;
    _currentWork = null;
    _speedSamples.clear();
    _sampleBytes = 0;
    _lastNotification = DateTime.fromMillisecondsSinceEpoch(0);
    _lastPendingSave = DateTime.fromMillisecondsSinceEpoch(0);
    _session = MirrorIdentity.newSessionId();
  }

  /// 匯入開始／結束只往持續記錄的 memory.log 插入標記；取樣由 AppLog 負責。
  void _startMemoryLog(String label) {
    AppLog.memoryBegin(label);
    AppLog.memorySetPhase(phase: _phaseCode, works: _works, juans: _juans);
  }

  void _stopMemoryLog() {
    AppLog.memoryEnd(_phaseCode, works: _works, juans: _juans);
  }

  String get _phaseCode {
    switch (_phase) {
      case MirrorImportPhase.idle:
        return 'idle';
      case MirrorImportPhase.probing:
        return 'probe';
      case MirrorImportPhase.downloading:
        return 'down';
      case MirrorImportPhase.extracting:
        return 'extract';
      case MirrorImportPhase.indexing:
        return 'index';
      case MirrorImportPhase.exporting:
        return 'export';
      case MirrorImportPhase.completed:
        return 'done';
      case MirrorImportPhase.failed:
        return 'fail';
      case MirrorImportPhase.cancelled:
        return 'cancel';
    }
  }

  Future<bool> _run({required bool force}) =>
      AppLog.traced('mirror.run', () => _runImpl(force: force));

  Future<bool> _runImpl({required bool force}) async {
    _lastAttemptWasLocal = false;
    _resetForRun();
    _startMemoryLog('network');
    AppLog.import('network start force=$force ${AppLog.memory()}');

    MirrorConfig? config;
    try {
      if (downloadManager.isDownloading) {
        return _fail('經文下載進行中，完成後再匯入鏡像');
      }
      if (updateManager.isUpdating) {
        return _fail('經目更新進行中，完成後再匯入鏡像');
      }
      config = await MirrorConfigService.load();
      _config = config;
      if (!config.enabled) return _fail('鏡像下載未啟用');

      _phase = MirrorImportPhase.probing;
      _message = '正在檢查鏡像...';
      _notify();
      final probe = await MirrorService.probe(config);
      _lastProbe = probe;
      if (!probe.usable) {
        return _fail(probe.error ?? '鏡像暫不可用');
      }
      _release = _resolveRelease(config, probe);
      _totalBytes = probe.size;

      if (!force && isUpToDateFor(probe)) {
        _phase = MirrorImportPhase.completed;
        _message = '本機已匯入 ${_releaseLabel()}';
        _notify();
        return true;
      }

      await MirrorStats.report(
        config,
        event: 'start',
        session: _session,
        release: _release,
      );

      final temp = await MirrorStorage.tempDirectory();
      final requiredBytes = probe.size * 5;
      final free = await MirrorStorage.freeBytes(temp);
      if (free >= 0 && free < requiredBytes) {
        return _fail(
          '儲存空間不足：約需 ${formatMirrorBytes(requiredBytes)}，'
          '可用 ${formatMirrorBytes(free)}',
        );
      }

      // 下載、解壓、建索引全程保持前景服務，避免螢幕關閉或切到背景後被系統殺掉。
      await _startNotification();

      final device = await MirrorIdentity.deviceId();
      final prepared = await _prepareZip(config, probe, device, temp);
      final zipPath = prepared.path;

      await _importZip(zipPath, _release);

      _phase = MirrorImportPhase.exporting;
      _message = '正在匯出壓縮檔...';
      _notify();
      _updateNotification(force: true);
      final exported = await MirrorStorage.exportZip(
        zipPath,
        fileName: _zipName,
      );
      var keptZipPath = zipPath;
      var publicZipPath = '';
      if (exported != null && exported.isNotEmpty) {
        publicZipPath = exported;
        keptZipPath = '';
        await _deleteQuietly(File(zipPath));
      }

      _local = MirrorLocalState(
        release: _release,
        etag: probe.etag,
        size: probe.size,
        downloadedAt: _local.downloadedAt ?? DateTime.now(),
        importedAt: DateTime.now(),
        importedWorks: _works,
        importedJuans: _juans,
        zipPath: keptZipPath,
        publicZipPath: publicZipPath,
        importCompleted: true,
      );
      await _local.save();
      await MirrorPendingState.clear();
      await MirrorStats.report(
        config,
        event: 'import_complete',
        session: _session,
        release: _release,
        bytes: probe.size,
        detail: 'works=$_works juans=$_juans',
      );
      _phase = MirrorImportPhase.completed;
      _message =
          '鏡像匯入完成：$_works 部 · $_juans 卷'
          '${publicZipPath.isEmpty ? '' : ' · ZIP 已存到 Downloads'}';
      AppLog.import(
        'network end ok works=$_works juans=$_juans ${AppLog.memory()}',
      );
      AppLog.flush();
      _notify();
      unawaited(downloadNotifications.stop());
      return true;
    } on MirrorCancelledException {
      _phase = MirrorImportPhase.cancelled;
      _message = '已暫停；下次開始會從已下載部分續傳';
      _savePending(force: true);
      AppLog.import('network end cancelled works=$_works juans=$_juans');
      AppLog.flush();
      _notify();
      unawaited(downloadNotifications.stop());
      return false;
    } catch (error, stack) {
      AppLog.error('[import] network failed', error, stack);
      final detail = error is MirrorException ? error.message : '$error';
      if (config != null) {
        unawaited(
          MirrorStats.report(
            config,
            event: 'failed',
            session: _session,
            release: _release,
            detail: detail,
          ),
        );
      }
      return _fail(error is MirrorException ? error.message : '鏡像匯入失敗：$detail');
    } finally {
      offlineIndexQueue.releaseWorkers();
      AppLog.trimNativeMemory();
      _stopMemoryLog();
      // 匯入結束自動刷新公有日誌，不必再手動點「存到 Download」。
      unawaited(MirrorStorage.exportDebugLogToDownloads());
    }
  }

  /// debug 路徑：不探測、不下載、不上報，直接把本機 ZIP 解壓匯入。
  Future<bool> _runLocal(String zipPath) =>
      AppLog.traced('mirror.runLocal', () => _runLocalImpl(zipPath));

  Future<bool> _runLocalImpl(String zipPath) async {
    _resetForRun();
    _startMemoryLog('local');
    unawaited(AppLog.debugHeapProfile('pre-import'));
    AppLog.import('local start path=$zipPath ${AppLog.memory()}');
    try {
      if (downloadManager.isDownloading) {
        return _failLocal('經文下載進行中，完成後再匯入鏡像');
      }
      if (updateManager.isUpdating) {
        return _failLocal('經目更新進行中，完成後再匯入鏡像');
      }

      final zip = File(zipPath);
      if (!await zip.exists()) {
        return _failLocal('找不到本機 ZIP：$zipPath');
      }
      final size = await zip.length();
      if (size <= 0) {
        return _failLocal('本機 ZIP 是空檔案');
      }
      final temp = await MirrorStorage.tempDirectory();
      final free = await MirrorStorage.freeBytes(temp);
      AppLog.import(
        'local zip size=${formatMirrorBytes(size)} '
        'free=${free < 0 ? 'unknown' : formatMirrorBytes(free)} '
        'temp=${temp.path}',
      );
      if (free >= 0 && free < size * 2) {
        return _failLocal(
          '儲存空間不足：解壓需約 ${formatMirrorBytes(size * 2)}，'
          '可用 ${formatMirrorBytes(free)}',
        );
      }

      _localZipPath = zipPath;
      _release = 'local-$size';
      _receivedBytes = size;
      _totalBytes = size;
      // 本機匯入無法從舊的網路快照續傳，先清掉避免重啟後誤恢復。
      await MirrorPendingState.clear();

      await _startNotification();
      AppLog.import('local extract begin');
      await _importZip(zipPath, _release);

      _local = MirrorLocalState(
        release: _release,
        size: size,
        downloadedAt: DateTime.now(),
        importedAt: DateTime.now(),
        importedWorks: _works,
        importedJuans: _juans,
        zipPath: zipPath,
        publicZipPath: '',
        importCompleted: true,
      );
      await _local.save();
      await MirrorPendingState.clear();
      _phase = MirrorImportPhase.completed;
      _message = '本機 ZIP 匯入完成：$_works 部 · $_juans 卷';
      AppLog.import(
        'local end ok works=$_works juans=$_juans ${AppLog.memory()}',
      );
      AppLog.flush();
      _notify();
      unawaited(downloadNotifications.stop());
      return true;
    } on MirrorCancelledException {
      _phase = MirrorImportPhase.cancelled;
      _message = '已暫停本機匯入；可直接重新匯入同一個 ZIP';
      unawaited(MirrorPendingState.clear());
      AppLog.import('local end cancelled works=$_works juans=$_juans');
      AppLog.flush();
      _notify();
      unawaited(downloadNotifications.stop());
      return false;
    } catch (error, stack) {
      AppLog.error('[import] local failed', error, stack);
      final detail = error is MirrorException ? error.message : '$error';
      return _failLocal('本機 ZIP 匯入失敗：$detail');
    } finally {
      offlineIndexQueue.releaseWorkers();
      AppLog.trimNativeMemory();
      _stopMemoryLog();
      // 匯入結束自動刷新公有日誌，不必再手動點「存到 Download」。
      unawaited(MirrorStorage.exportDebugLogToDownloads());
    }
  }

  bool _failLocal(String message) {
    _phase = MirrorImportPhase.failed;
    _message = message;
    unawaited(MirrorPendingState.clear());
    _notify();
    unawaited(downloadNotifications.stop());
    return false;
  }

  Future<({String path, bool downloaded})> _prepareZip(
    MirrorConfig config,
    MirrorProbe probe,
    String device,
    Directory temp,
  ) async {
    final zip = File('${temp.path}${Platform.pathSeparator}$_zipName');
    final part = File('${zip.path}.part');

    if (await zip.exists()) {
      final length = await zip.length();
      if (length == probe.size && _sameSource(probe)) {
        _receivedBytes = probe.size;
        _savePending(force: true);
        return (path: zip.path, downloaded: false);
      }
      await _deleteQuietly(zip);
    }

    if (_local.publicZipPath.isNotEmpty) {
      final location = await MirrorStorage.publicZipLocation(
        fileName: _zipName,
      );
      if (location != null && location.isNotEmpty) {
        _phase = MirrorImportPhase.downloading;
        _message = '正在從公有目錄取回鏡像...';
        _notify();
        _updateNotification(force: true);
        await _deleteQuietly(part);
        final copied = await MirrorStorage.copyPublicToPrivate(
          zip.path,
          fileName: _zipName,
        );
        if (copied && await zip.exists() && await zip.length() == probe.size) {
          _receivedBytes = probe.size;
          _savePending(force: true);
          return (path: zip.path, downloaded: false);
        }
        await _deleteQuietly(zip);
      }
    }

    _phase = MirrorImportPhase.downloading;
    _message = '正在下載鏡像...';
    _notify();
    _updateNotification(force: true);

    var attempt = 0;
    while (true) {
      if (_cancelled) throw const MirrorCancelledException();
      try {
        await MirrorService.download(
          config: config,
          probe: probe,
          partFile: part,
          deviceId: device,
          session: _session,
          isCancelled: () => _cancelled,
          onProgress: (received, total) {
            _receivedBytes = received;
            if (total > 0) _totalBytes = total;
            _updateNotification();
            _savePending();
            // 面板按工作量刷新：每 1%（夾在 8–32MB 之間）重建一次，
            // 完成時一定刷新；其餘回調只更新通知欄與續傳記錄。
            final percentStep = _totalBytes ~/ 100;
            final step = percentStep < _downloadUiStep
                ? _downloadUiStep
                : percentStep > _downloadUiMaxStep
                ? _downloadUiMaxStep
                : percentStep;
            if (received - _lastDownloadNotifyBytes >= step ||
                (_totalBytes > 0 && received >= _totalBytes)) {
              _lastDownloadNotifyBytes = received;
              _notify();
            }
          },
          onBytes: _handleBytes,
        );
        break;
      } on MirrorBusyException catch (error) {
        attempt++;
        if (attempt > 8) throw MirrorException(error.message);
        final wait =
            error.retryAfter ?? Duration(seconds: math.min(60, 5 * attempt));
        _message = '${error.message}，${wait.inSeconds} 秒後重試（已下載部分會續傳）';
        _notify();
        await _sleepCancellable(wait);
      } on MirrorException catch (error) {
        if (!error.retryable) rethrow;
        attempt++;
        if (attempt > 6) throw MirrorException(error.message);
        final wait = Duration(seconds: math.min(30, 3 * attempt));
        _message = '${error.message}，${wait.inSeconds} 秒後重試';
        _notify();
        await _sleepCancellable(wait);
      }
    }

    if (!await part.exists()) {
      throw const MirrorException('鏡像下載未完成');
    }
    final length = await part.length();
    if (length != probe.size) {
      throw MirrorException(
        '鏡像下載不完整（${formatMirrorBytes(length)} / '
        '${formatMirrorBytes(probe.size)}）',
        retryable: true,
      );
    }
    await _deleteQuietly(zip);
    await part.rename(zip.path);
    _receivedBytes = probe.size;
    _totalBytes = probe.size;
    _local = _local.copyWith(
      release: _release,
      etag: probe.etag,
      size: probe.size,
      downloadedAt: DateTime.now(),
      zipPath: zip.path,
      importCompleted: false,
    );
    await _local.save();
    _savePending(force: true);
    await MirrorStats.report(
      config,
      event: 'download_complete',
      session: _session,
      release: _release,
      bytes: probe.size,
    );
    _updateNotification(force: true);
    return (path: zip.path, downloaded: true);
  }

  Future<void> _importZip(String zipPath, String release) =>
      AppLog.traced('mirror.importZip', () => _importZipImpl(zipPath, release));

  Future<void> _importZipImpl(String zipPath, String release) async {
    _phase = MirrorImportPhase.extracting;
    _works = 0;
    _juans = 0;
    _currentWork = null;
    _message = '正在解壓經文...';
    _resetExtractSamples();
    // 解壓與建索引已分成兩段；若中途被殺，隔次啟動必須知道索引還缺，
    // 因此在動工前就先留 dirty 記號，成功建完再清掉。
    indexUpdateService.requestUpdate();
    _notify();
    _updateNotification(force: true);
    AppLog.import('zip open path=$zipPath release=$release ${AppLog.memory()}');

    final input = InputFileStream(zipPath);
    try {
      final archive = ZipDecoder().decodeStream(input);
      AppLog.import(
        'zip decoded entries=${archive.files.length} ${AppLog.memory()}',
      );
      _totalWorks = archive.files
          .where((entry) => entry.isFile && _zipEntryWork(entry) != null)
          .length;
      if (_totalWorks == 0) {
        throw const MirrorException('ZIP 內找不到 *.html.zip，請選擇全量鏡像壓縮包');
      }
      AppLog.import('zip totalWorks=$_totalWorks ${AppLog.memory()}');
      AppLog.flush();
      _updateNotification(force: true);
      _savePending(force: true);
      final volumesDirectory = kIsWeb
          ? ''
          : await scriptureVolumeStore.directoryPath();
      AppLog.import('volumes dir=$volumesDirectory ${AppLog.memory()}');
      final batch = <_WorkArchiveBatchItem>[];
      var batchBytes = 0;
      for (final entry in archive.files) {
        if (_cancelled) throw const MirrorCancelledException();
        if (!entry.isFile) continue;
        final work = _zipEntryWork(entry);
        if (work == null) continue;
        AppLog.import('entry start work=$work size=${entry.size}');
        final readWatch = Stopwatch()..start();
        final bytes = entry.readBytes();
        entry.clear();
        _sampleReadMs += readWatch.elapsedMilliseconds;
        if (bytes == null || bytes.isEmpty) {
          AppLog.import('entry empty work=$work');
          continue;
        }
        AppLog.import('entry done work=$work bytes=${bytes.length}');
        final prefix = CatalogCache.instance.lookupWorkFile(work) ?? '';
        batch.add(_WorkArchiveBatchItem(work, prefix, bytes));
        batchBytes += bytes.length;
        if (batch.length >= _batchWorks || batchBytes >= _batchBytes) {
          AppLog.import(
            'batch trigger works=${batch.length} bytes=$batchBytes '
            '${AppLog.memory()}',
          );
          await _flushBatch(batch, release, volumesDirectory);
          batchBytes = 0;
        }
      }
      if (batch.isNotEmpty) {
        await _flushBatch(batch, release, volumesDirectory);
      }
    } catch (error, stack) {
      AppLog.error('[import] zip loop', error, stack);
      rethrow;
    } finally {
      input.closeSync();
      _extractWorker?.dispose();
      _extractWorker = null;
    }

    await _logExtractSample(force: true);
    _extractSampleWatch?.stop();
    AppLog.import(
      'extract done works=$_works/$_totalWorks juans=$_juans '
      '${AppLog.memory()}',
    );
    AppLog.flush();

    // 第一階段收尾：經卷已全部落盤，這裡只整理版本與卷號，不建索引。
    _phase = MirrorImportPhase.indexing;
    _message = '正在整理匯入結果...';
    _currentWork = null;
    _notify();
    _updateNotification(force: true);
    AppLog.import('extract flush start ${AppLog.memory()}');
    await downloadManager.flushImportProgress();
    offlineIndexQueue.drain();
    await offlineIndexQueue.flush();
    offlineIndexQueue.releaseWorkers();
    AppLog.import('extract flush done ${AppLog.memory()}');
    await AppLog.debugHeapProfile('post-extract');
    AppLog.flush();

    // 第二階段：等所有經卷落地後再統一建索引。
    await _buildIndexes();
  }

  /// 第二階段：對磁碟上的經卷重建搜尋索引。
  ///
  /// 匯入改成分步後，解壓／寫檔階段完全不碰索引，兩個階段不交錯，記憶體與
  /// 耗時才能各自歸因；索引本身是 `.json` 的派生物，失敗也只留 dirty 記號
  /// 待下次啟動續建，不影響已落盤的經文。
  Future<void> _buildIndexes() async {
    if (kIsWeb) {
      indexUpdateService.requestUpdate();
      return;
    }
    _phase = MirrorImportPhase.indexing;
    _indexDone = 0;
    _indexTotal = 0;
    _lastIndexNotifyDone = 0;
    _message = '正在建立搜尋索引...';
    _notify();
    _updateNotification(force: true);
    AppLog.import('index build start ${AppLog.memory()}');
    AppLog.flush();
    var aborted = false;
    // 匯入用專用池：不受搜尋池生命週期影響，索引結束立刻 dispose，
    // worker 的堆（含索引快取）能及早還給系統。
    final pool = offlineScanSupportsIsolate() ? OfflineScanPool() : null;
    try {
      final built = await scriptureIndexMaintenance.rebuildIndexes(
        shouldAbort: () {
          if (_cancelled) aborted = true;
          return aborted;
        },
        onProgress: (done, total) {
          _indexDone = done;
          _indexTotal = total;
          _message = '正在建立搜尋索引：$done/$total 卷';
          // 通知欄走原生、每秒最多一次，成本可忽略，照舊每批更新。
          _updateNotification();
          // 面板按工作量刷新：每 512 卷重建一次，其餘回調不觸發 notify，
          // 避免每秒多次重建整張面板。
          if (done - _lastIndexNotifyDone >= _indexUiStep || done >= total) {
            _lastIndexNotifyDone = done;
            _notify();
          }
        },
        onPostingsProgress: (done, total) {
          _message = '正在建立段倒排：$done/$total 段';
          _updateNotification();
          _notify();
        },
        batchSize: 64,
        pool: pool,
      );
      AppLog.import(
        'index build done built=$built aborted=$aborted ${AppLog.memory()}',
      );
      if (aborted) {
        indexUpdateService.requestUpdate();
      } else {
        await indexUpdateService.markCurrentVersion();
      }
    } catch (error, stack) {
      AppLog.error('[import] index build', error, stack);
      indexUpdateService.requestUpdate();
    } finally {
      pool?.dispose();
    }
    if (pool != null) {
      // 等 isolate kill 收尾，post-index 的 RSS 才不會還把 worker 算進去。
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    _message = '匯入完成：$_works 部 · $_juans 卷';
    _notify();
    _updateNotification(force: true);
    await AppLog.debugHeapProfile('post-index');
    AppLog.flush();
  }

  Future<void> _flushBatch(
    List<_WorkArchiveBatchItem> batch,
    String release,
    String volumesDirectory,
  ) => AppLog.traced(
    'mirror.batchExtract',
    () => _flushBatchImpl(batch, release, volumesDirectory),
  );

  Future<void> _flushBatchImpl(
    List<_WorkArchiveBatchItem> batch,
    String release,
    String volumesDirectory,
  ) async {
    if (batch.isEmpty) return;
    final items = List<_WorkArchiveBatchItem>.of(batch);
    batch.clear();

    final worksLabel = items.map((item) => item.work).join(',');
    final batchBytes = items.fold<int>(
      0,
      (sum, item) => sum + item.bytes.length,
    );
    AppLog.import(
      'batch extract start works=${items.length} bytes=$batchBytes '
      '[$worksLabel] ${AppLog.memory()}',
    );
    AppLog.memoryTick(
      phase: _phaseCode,
      works: _works,
      juans: _juans,
      note: 'b=${items.length}/${batchBytes}B',
    );

    if (kIsWeb) {
      final List<CachedScriptureVolume> volumes;
      try {
        volumes = _extractArchiveBatch(items, release);
      } catch (error, stack) {
        AppLog.error('[import] extract [$worksLabel]', error, stack);
        rethrow;
      }
      if (_cancelled) throw const MirrorCancelledException();
      AppLog.import(
        'batch extract done volumes=${volumes.length} ${AppLog.memory()}',
      );
      final byWork = <String, List<CachedScriptureVolume>>{};
      for (final volume in volumes) {
        byWork.putIfAbsent(volume.work, () => []).add(volume);
      }
      for (final entry in byWork.entries) {
        if (_cancelled) throw const MirrorCancelledException();
        _currentWork = entry.key;
        AppLog.import(
          'store start work=${entry.key} juans=${entry.value.length}',
        );
        final stored = await downloadManager.importVolumes(
          entry.key,
          entry.value,
          release: release,
          persist: false,
          flushIndex: false,
          queueIndex: false,
        );
        await _afterWorkStored(entry.key, stored);
      }
      AppLog.import(
        'batch done works=$_works juans=$_juans ${AppLog.memory()}',
      );
      AppLog.memoryTick(
        phase: _phaseCode,
        works: _works,
        juans: _juans,
        note: 'b=done',
      );
      return;
    }

    final worker = _extractWorker ??= await _ZipExtractWorker.spawn();
    final _ExtractResult result;
    final waitWatch = Stopwatch()..start();
    try {
      result = await worker.run(items, volumesDirectory, release);
    } catch (error, stack) {
      AppLog.error('[import] worker extract [$worksLabel]', error, stack);
      _extractWorker?.dispose();
      _extractWorker = null;
      rethrow;
    }
    _sampleWaitMs += waitWatch.elapsedMilliseconds;
    final written = result.volumes;
    final timing = result.timing;
    _sampleUnzipMs += timing.unzipMs;
    _sampleWriteMs += timing.writeMs;
    _sampleJsonBytes += timing.jsonBytes;
    _sampleBatches += 1;
    if (_cancelled) throw const MirrorCancelledException();
    AppLog.import(
      'batch extract done volumes=${written.length} '
      'wait=${waitWatch.elapsedMilliseconds}ms unzip=${timing.unzipMs}ms '
      'write=${timing.writeMs}ms '
      'json=${(timing.jsonBytes / (1024 * 1024)).toStringAsFixed(1)}MB '
      'wrss=${timing.workerRssMb}MB ${AppLog.memory()}',
    );

    final byWork = <String, List<_WrittenVolume>>{};
    for (final volume in written) {
      byWork.putIfAbsent(volume.work, () => []).add(volume);
    }
    final registerWatch = Stopwatch()..start();
    for (final entry in byWork.entries) {
      if (_cancelled) throw const MirrorCancelledException();
      _currentWork = entry.key;
      AppLog.import(
        'store start work=${entry.key} juans=${entry.value.length}',
      );
      final stored = await downloadManager.registerImportedVolumes(
        entry.key,
        [
          for (final volume in entry.value)
            (juan: volume.juan, path: volume.path, version: volume.version),
        ],
        release: release,
        queueIndex: false,
      );
      await _afterWorkStored(entry.key, stored);
    }
    _sampleRegisterMs += registerWatch.elapsedMilliseconds;
    AppLog.import('batch done works=$_works juans=$_juans ${AppLog.memory()}');
    AppLog.memoryTick(
      phase: _phaseCode,
      works: _works,
      juans: _juans,
      note: 'b=done',
    );
    await _logExtractSample();
  }

  /// 一部作品落地後的共用收尾：計數、階段性落盤與 UI 通知。
  Future<void> _afterWorkStored(String work, int stored) => AppLog.traced(
    'mirror.afterWork',
    () => _afterWorkStoredImpl(work, stored),
  );

  Future<void> _afterWorkStoredImpl(String work, int stored) async {
    if (stored > 0) {
      _works++;
      _juans += stored;
    }
    AppLog.import(
      'store done work=$work stored=$stored '
      'works=$_works/$_totalWorks juans=$_juans ${AppLog.memory()}',
    );
    if (_works > 0 && _works % _flushEveryWorks == 0) {
      AppLog.import('flush progress start works=$_works ${AppLog.memory()}');
      _savePending(force: true);
      final flushWatch = Stopwatch()..start();
      await downloadManager.flushImportProgress();
      _sampleFlushMs += flushWatch.elapsedMilliseconds;
      final temp = await MirrorStorage.tempDirectory();
      final free = await MirrorStorage.freeBytes(temp);
      AppLog.import(
        'flush progress done works=$_works '
        'free=${free < 0 ? 'unknown' : formatMirrorBytes(free)} '
        '${AppLog.memory()}',
      );
      // 解壓階段的面板刷新按工作量：每 256 部（隨 flush）重建一次；不逐部
      // notify，否則 release 會以 300ms 節流重繪整張面板。
      _notify();
    }
    _updateNotification();
  }

  void _resetExtractSamples() {
    _sampleReadMs = 0;
    _sampleWaitMs = 0;
    _sampleUnzipMs = 0;
    _sampleWriteMs = 0;
    _sampleRegisterMs = 0;
    _sampleFlushMs = 0;
    _sampleJsonBytes = 0;
    _sampleBatches = 0;
    (_extractSampleWatch ??= Stopwatch()).reset();
    _extractSampleWatch!.start();
  }

  /// 解壓期間每 5 秒一行：把上一個窗口的步驟耗時、JSON 位元組與三種記憶體
  /// 視角（RSS／主 isolate 堆／smaps 標籤）放在同一行，避免事後對時。
  Future<void> _logExtractSample({bool force = false}) async {
    final watch = _extractSampleWatch;
    if (watch == null || _sampleBatches == 0) return;
    if (!force && watch.elapsed < const Duration(seconds: 5)) return;
    watch.reset();
    final heap = await AppLog.heapSample();
    AppLog.import(
      'extract sample works=$_works/$_totalWorks juans=$_juans '
      'batches=$_sampleBatches read=${_sampleReadMs}ms '
      'wait=${_sampleWaitMs}ms unzip=${_sampleUnzipMs}ms '
      'write=${_sampleWriteMs}ms reg=${_sampleRegisterMs}ms '
      'flush=${_sampleFlushMs}ms '
      'json=${(_sampleJsonBytes / (1024 * 1024)).toStringAsFixed(1)}MB '
      '${AppLog.memory()} $heap ${AppLog.nativeLabels()}',
    );
    _sampleReadMs = 0;
    _sampleWaitMs = 0;
    _sampleUnzipMs = 0;
    _sampleWriteMs = 0;
    _sampleRegisterMs = 0;
    _sampleFlushMs = 0;
    _sampleJsonBytes = 0;
    _sampleBatches = 0;
  }

  String? _zipEntryWork(ArchiveFile entry) {
    final base = entry.name.split('/').last;
    if (!base.toLowerCase().endsWith('.html.zip')) return null;
    final work = base.substring(0, base.length - '.html.zip'.length).trim();
    return work.isEmpty ? null : work;
  }

  bool _sameSource(MirrorProbe probe) {
    if (_local.etag.isNotEmpty && probe.etag.isNotEmpty) {
      return _local.etag == probe.etag &&
          (_local.size == 0 || probe.size == 0 || _local.size == probe.size);
    }
    if (_local.release.isNotEmpty &&
        probe.release.isNotEmpty &&
        _local.release != probe.release) {
      return false;
    }
    return _local.size == 0 || probe.size == 0 || _local.size == probe.size;
  }

  String _resolveRelease(MirrorConfig config, MirrorProbe probe) {
    if (probe.release.isNotEmpty) return probe.release;
    if (config.release.isNotEmpty) return config.release;
    if (probe.etag.isNotEmpty) return probe.etag;
    return '${probe.size}';
  }

  String _releaseLabel() => _release.isEmpty ? '目前版本' : _release;

  bool _fail(String message) {
    _phase = MirrorImportPhase.failed;
    _message = message;
    _savePending(force: true);
    _notify();
    unawaited(downloadNotifications.stop());
    return false;
  }

  /// 節流寫入中斷快照；APP 被系統殺掉時最多損失數秒進度。
  void _savePending({bool force = false}) {
    // 本機 ZIP 匯入不支援中途續傳，重跑時從頭解壓，寫快照只會誤導續傳。
    if (_lastAttemptWasLocal) return;
    if (_receivedBytes <= 0 && _works <= 0) return;
    final now = DateTime.now();
    if (!force &&
        now.difference(_lastPendingSave) < const Duration(seconds: 3)) {
      return;
    }
    _lastPendingSave = now;
    unawaited(
      MirrorPendingState(
        release: _release,
        etag: _lastProbe?.etag ?? _local.etag,
        totalBytes: _totalBytes,
        receivedBytes: _receivedBytes,
        totalWorks: _totalWorks,
        works: _works,
        juans: _juans,
        phase: _phase,
        updatedAt: now,
      ).save(),
    );
  }

  Future<void> _sleepCancellable(Duration duration) async {
    final deadline = DateTime.now().add(duration);
    while (DateTime.now().isBefore(deadline)) {
      if (_cancelled) throw const MirrorCancelledException();
      final remaining = deadline.difference(DateTime.now());
      final step = remaining > const Duration(milliseconds: 500)
          ? const Duration(milliseconds: 500)
          : remaining;
      if (step <= Duration.zero) break;
      await Future<void>.delayed(step);
    }
    if (_cancelled) throw const MirrorCancelledException();
  }

  void _handleBytes(int bytes) {
    if (bytes <= 0) return;
    _sampleBytes += bytes;
    final now = DateTime.now();
    _speedSamples.add((time: now, bytes: _sampleBytes));
    final cutoff = now.subtract(const Duration(seconds: 2));
    while (_speedSamples.length > 2 &&
        _speedSamples.first.time.isBefore(cutoff)) {
      _speedSamples.removeAt(0);
    }
  }

  Future<void> _startNotification() async {
    await downloadNotifications.requestPermission();
    if (!isImporting) return;
    await downloadNotifications.start(
      title: '全量鏡像匯入中',
      text: '下載、解壓與建索引都在背景下進行',
      progress: 0,
      max: 1000,
    );
  }

  void _updateNotification({bool force = false}) {
    // 通知欄更新走原生、每秒最多一次，成本可忽略；不跟 Flutter UI 一起凍結，
    // 這樣匯入期間仍能看到即時進度。
    final now = DateTime.now();
    if (!force &&
        now.difference(_lastNotification) < const Duration(seconds: 1)) {
      return;
    }
    _lastNotification = now;

    const max = 1000;
    final String title;
    final String text;
    final int progress;
    if (_phase == MirrorImportPhase.downloading) {
      final fraction = _totalBytes <= 0 ? 0.0 : _receivedBytes / _totalBytes;
      title = '正在下載全量鏡像';
      text = _totalBytes > 0
          ? '${formatMirrorBytes(_receivedBytes)} / '
                '${formatMirrorBytes(_totalBytes)}'
                ' · ${formatDownloadSpeed(downloadSpeedBytesPerSecond)}'
          : '正在接收鏡像資料';
      progress = (fraction.clamp(0.0, 1.0) * max).round();
    } else if (_phase == MirrorImportPhase.extracting) {
      final fraction = _totalWorks <= 0 ? 0.0 : _works / _totalWorks;
      title = '正在解壓經文';
      text = '$_works/$_totalWorks 部 · $_juans 卷';
      progress = (fraction.clamp(0.0, 1.0) * max).round();
    } else if (_phase == MirrorImportPhase.indexing) {
      final fraction = _indexTotal <= 0 ? 0.0 : _indexDone / _indexTotal;
      title = '正在建立搜尋索引';
      text = _indexTotal > 0
          ? '$_indexDone/$_indexTotal 卷'
          : '$_works/$_totalWorks 部 · $_juans 卷';
      progress = (fraction.clamp(0.0, 1.0) * max).round();
    } else if (_phase == MirrorImportPhase.exporting) {
      title = '正在匯出鏡像';
      text = '完成後 ZIP 會移到 Downloads';
      progress = max;
    } else {
      return;
    }
    unawaited(
      downloadNotifications.update(
        title: title,
        text: text,
        progress: progress,
        max: max,
      ),
    );
  }

  /// 匯入進度只在工作量點（下載 1%、解壓每 256 部、索引每 512 卷）通知，
  /// 呼叫端本身已節流，這裡不再按時間二次節流，debug 與 release 一致。
  void _notify() {
    AppLog.memorySetPhase(phase: _phaseCode, works: _works, juans: _juans);
    notifyListeners();
  }

  Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (error) {
      debugPrint('刪除鏡像暫存失敗：$error');
    }
  }
}

final mirrorImporter = MirrorImporter();
