import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'perf_diagnostics.dart';
import 'perf_log.dart';

/// debug 期間的持久化日誌。
///
/// 直接寫入 App Support 目錄（Android 為 `files/logs/app.log`），
/// 每次寫入都走 `writeStringSync`，程序被 OOM 或系統殺掉後仍能留下
/// 最後幾行；匯入流程會額外呼叫 [flush] 將核心緩衝落盤。
class AppLog {
  static const _fileName = 'app.log';
  static const _oldFileName = 'app.log.1';
  static const _nativeCrashFileName = 'native_crash.log';
  static const _memoryFileName = 'memory.log';
  static const _memoryOldFileName = 'memory.log.1';
  static const _maxBytes = 4 * 1024 * 1024;

  /// 以 8 小時的全量經文下載估算，每小時約寫 100 KB（5 秒 tick 加 60 秒
  /// 呼叫統計），4 MB 足夠撐完整場測試而不輪替；輪替只保留一份 `.1`，
  /// 額度太小會把開頭的基準線吃掉。
  static int _memoryMaxBytes = 4 * 1024 * 1024;
  static const _callFlushEveryTicks = 12;
  static const _memoryCsvHeader =
      'sec,event,phase,works,juans,rss_mb,peak_mb,op,note';

  static Directory? _directory;
  static File? _file;
  static RandomAccessFile? _handle;
  static bool _ready = false;
  static bool _captureInstalled = false;
  static final List<String> _pending = [];

  static RandomAccessFile? _memoryHandle;
  static Stopwatch? _memoryWatch;
  static int _memoryBytes = 0;
  static Timer? _memoryTimer;
  static String _memoryPhase = 'idle';
  static int? _memoryWorks;
  static int? _memoryJuans;
  static String? _lastOpCode;
  static int _lastOpMs = 0;
  static final Map<String, Timer> _settleTimers = {};
  static final Map<String, String?> _settleNotes = {};
  static final Map<String, _CallStat> _callStats = {};
  static final Map<String, int> _activeCalls = {};
  static final Map<String, int> _callOverlap = {};
  static int _tickCount = 0;
  static const _scopeZoneKey = #applog.callScope;

  static String? get filePath => _file?.path;

  static Future<void> initialize() async {
    // release 完全不建立日誌檔，避免佔用空間與任何寫入開銷。
    if (!PerfDiagnostics.enabled || _ready) return;
    try {
      final support = await getApplicationSupportDirectory();
      final directory = Directory(
        '${support.path}${Platform.pathSeparator}logs',
      );
      await directory.create(recursive: true);
      _directory = directory;

      var file = File('${directory.path}${Platform.pathSeparator}$_fileName');
      if (await file.exists() && await file.length() > _maxBytes) {
        final old = File(
          '${directory.path}${Platform.pathSeparator}$_oldFileName',
        );
        if (await old.exists()) await old.delete();
        await file.rename(old.path);
        file = File('${directory.path}${Platform.pathSeparator}$_fileName');
      }
      _file = file;
      _handle = await file.open(mode: FileMode.append);
      _ready = true;
      _write(
        '===== session start ${_stamp()} '
        'platform=${Platform.operatingSystem} '
        '${Platform.operatingSystemVersion} debug=$kDebugMode '
        '${memory()} =====',
      );
      for (final line in _pending) {
        _write(line);
      }
      _pending.clear();
      flush();
      _startMemorySession();
    } catch (_) {
      // 日誌初始化失敗不能影響 App 啟動。
      _ready = false;
    }
  }

  /// 把 `debugPrint` 同步鏡射到檔案；只影響 debug build。
  static void installDebugPrintCapture() {
    if (!PerfDiagnostics.enabled || _captureInstalled) return;
    _captureInstalled = true;
    final original = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null && message.isNotEmpty) {
        _write('${_stamp()} D $message');
      }
      original(message, wrapWidth: wrapWidth);
    };
  }

  static void info(String message) {
    if (!PerfDiagnostics.enabled) return;
    _write('${_stamp()} I $message');
  }

  /// 匯入流程專用：固定前綴，方便事後直接搜 `IMPORT`。
  static void import(String message) {
    if (!PerfDiagnostics.enabled) return;
    _write('${_stamp()} I IMPORT $message');
  }

  static void error(String context, Object error, [StackTrace? stack]) {
    if (!PerfDiagnostics.enabled) return;
    _write('${_stamp()} E $context: $error');
    if (stack != null) {
      final lines = stack.toString().split('\n');
      for (final line in lines.take(40)) {
        _write('  $line');
      }
    }
    flush();
  }

  /// 診斷 OOM 用；取不到時回傳空字串。
  static String memory() {
    try {
      final rss = ProcessInfo.currentRss ~/ (1024 * 1024);
      final maxRss = ProcessInfo.maxRss ~/ (1024 * 1024);
      return 'rss=${rss}MB peak=${maxRss}MB';
    } catch (_) {
      return '';
    }
  }

  /// debug 模式下從 App 啟動就持續記錄：每 5 秒一行 CSV，匯入開始／結束只是
  /// 往同一張表插入 `begin` / `end` 列。上一輪 session 在啟動時改名為
  /// `memory.log.1`，所以匯入途中被 OOM 殺掉也能保住最後幾行；同一輪 session
  /// 裡超過額度時由 [_rotateMemoryLog] 就地輪替，不會停寫。
  static void _startMemorySession() {
    final directory = _directory;
    if (directory == null) return;
    try {
      final file = File(
        '${directory.path}${Platform.pathSeparator}$_memoryFileName',
      );
      final old = File(
        '${directory.path}${Platform.pathSeparator}$_memoryOldFileName',
      );
      try {
        if (old.existsSync()) old.deleteSync();
        if (file.existsSync()) file.renameSync(old.path);
      } catch (_) {}
      _memoryHandle = file.openSync(mode: FileMode.append);
      _memoryWatch = Stopwatch()..start();
      _memoryBytes = 0;
      _memoryPhase = 'idle';
      _memoryWorks = null;
      _memoryJuans = null;
      _callStats.clear();
      _activeCalls.clear();
      _callOverlap.clear();
      _tickCount = 0;
      _memoryWrite(_memoryCsvHeader);
      _memoryWrite(
        _row(event: 'session', phase: 'idle', note: 'start=${_stamp()}'),
      );
    } catch (_) {
      _memoryHandle = null;
      _memoryWatch = null;
      return;
    }
    _memoryTimer?.cancel();
    _memoryTimer = Timer.periodic(const Duration(seconds: 5), (_) => _onTick());
  }

  /// 5 秒 heartbeat；每 [_callFlushEveryTicks] 次（約 60 秒）才把呼叫統計倒成一輪
  /// `event=call` 列。2026-11-22 實測：逐 tick 倒出 2671 列 call、790 列 tick，
  /// 256 KB 額度在 396 秒用盡，匯入最後 67 秒連 `end` 列都寫不進去。
  static void _onTick() {
    _writeTick(_memoryPhase, works: _memoryWorks, juans: _memoryJuans);
    if (++_tickCount % _callFlushEveryTicks == 0) _flushCallStats();
  }

  /// 測試用：走一次定時器節拍，用來驗證 flush 節奏與「在飛的呼叫不進統計表」。
  @visibleForTesting
  static void debugTick() => _onTick();

  @visibleForTesting
  static int get debugCallFlushEveryTicks => _callFlushEveryTicks;

  @visibleForTesting
  static int get debugPendingCallStats => _callStats.length;

  /// 測試用：把累積區與節拍計數歸零，節奏斷言因此與測試執行順序無關。
  @visibleForTesting
  static void debugResetCallWindow() {
    _tickCount = 0;
    _callStats.clear();
    _callOverlap.clear();
  }

  /// 測試用：指定日誌目錄並開始一個 session，隨後把定時器停掉——測試裡不該留下
  /// 一直運作的 pending timer，節奏由 [debugTick] 手動推動。
  @visibleForTesting
  static void debugStartMemorySession(Directory directory) {
    _directory = directory;
    _startMemorySession();
    _memoryTimer?.cancel();
    _memoryTimer = null;
  }

  /// 測試用：縮小輪替額度，不必真的寫滿 4 MB 才能驗證輪替。
  @visibleForTesting
  static void debugSetMemoryCap(int bytes) => _memoryMaxBytes = bytes;

  /// 測試用：關閉記憶體時間線的檔案句柄，讓測試可以刪掉臨時目錄。
  @visibleForTesting
  static void debugCloseMemoryLog() {
    _memoryTimer?.cancel();
    _memoryTimer = null;
    for (final timer in _settleTimers.values) {
      timer.cancel();
    }
    _settleTimers.clear();
    _settleNotes.clear();
    try {
      _memoryHandle?.closeSync();
    } catch (_) {}
    _memoryHandle = null;
    _memoryWatch = null;
    _memoryBytes = 0;
  }

  /// 匯入流程標記；時間線本身從 App 啟動就一直在跑。
  static void memoryBegin(String label) {
    if (!PerfDiagnostics.enabled) return;
    if (_memoryHandle == null || _memoryWatch == null) _startMemorySession();
    _memoryWrite(_row(event: 'begin', phase: _memoryPhase, note: label));
    _memoryPhase = 'begin';
  }

  static void memorySetPhase({required String phase, int? works, int? juans}) {
    if (!PerfDiagnostics.enabled) return;
    _memoryPhase = phase;
    _memoryWorks = works;
    _memoryJuans = juans;
  }

  /// 使用者操作後的記憶體快照；寫成一行 CSV，代碼見
  /// `docs/debug_logs.md` 的操作代碼表。匯入期間會附帶階段與作品/卷數。
  static void op(String code, {String? note}) {
    if (!PerfDiagnostics.enabled) return;
    if (_memoryWatch == null) _startMemorySession();
    final watch = _memoryWatch;
    if (watch == null) return;
    // 同一個操作常被多層 listener 同時觸發，200ms 內只留一行。
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (code == _lastOpCode && nowMs - _lastOpMs < 200) return;
    _lastOpCode = code;
    _lastOpMs = nowMs;
    _memoryWrite(
      _row(
        event: 'op',
        phase: _memoryPhase,
        works: _memoryWorks,
        juans: _memoryJuans,
        opCode: code,
        note: note,
      ),
    );
  }

  /// 同 [op]，但附上整程 RSS 拆分（只讀 `/proc/self/status`，幾 KB）。
  ///
  /// 用在每次拆池這種高頻節點；smaps 聚合留給低頻的 [opWithNative]。
  static void opWithRss(String code, {String? note}) {
    if (!PerfDiagnostics.enabled) return;
    if (_memoryWatch == null) _startMemorySession();
    if (_memoryWatch == null) return;
    final rss = _statusSummary();
    op(
      code,
      note: [
        if (note != null && note.isNotEmpty) note,
        if (rss.isNotEmpty) rss,
      ].join(' '),
    );
  }

  /// 同 [op]，但附上整程原生記憶體拆分（含 scudo 聚合）。
  ///
  /// 會讀完整 smaps（實機約 1.7MB、兩千多個映射），解析本身就有配置；
  /// 只放在低頻節點，否則探針會污染它要量的原生水位。
  static void opWithNative(String code, {String? note}) {
    if (!PerfDiagnostics.enabled) return;
    if (_memoryWatch == null) _startMemorySession();
    if (_memoryWatch == null) return;
    final native = _nativeSummary();
    op(
      code,
      note: [
        if (note != null && note.isNotEmpty) note,
        if (native.isNotEmpty) native,
      ].join(' '),
    );
  }

  static void memoryTick({
    required String phase,
    int? works,
    int? juans,
    String? note,
  }) {
    if (!PerfDiagnostics.enabled) return;
    _writeTick(phase, works: works, juans: juans, note: note);
  }

  /// 互動操作「落定」後的取樣：延遲寫一列 `event=tick`，`note` 以
  /// `after.<label>` 開頭並附 `heap=used/capMB`。
  ///
  /// `op` 行記的是點下去那一刻，字體切換、側欄展開、搜尋結果這類分配發生在
  /// 之後的重建幀，只有延遲樣本看得到。同一 label 在延遲內重複呼叫只留最後
  /// 一次（字體滑桿一次拖動會觸發十幾次 `update`），不同 label 各自計時。
  /// 沒開日誌檔（測試、release）時直接跳過，不留下 pending timer。
  static void tickLater(String label, {String? note, int delayMs = 800}) {
    if (!PerfDiagnostics.enabled) return;
    if (_memoryWatch == null) _startMemorySession();
    if (_memoryWatch == null) return;
    _settleNotes[label] = note;
    _settleTimers[label]?.cancel();
    _settleTimers[label] = Timer(Duration(milliseconds: delayMs), () {
      _settleTimers.remove(label);
      final settledNote = _settleNotes.remove(label);
      unawaited(() async {
        final heap = await heapSample();
        memoryTick(
          phase: _memoryPhase,
          works: _memoryWorks,
          juans: _memoryJuans,
          note: [
            'after.$label',
            if (settledNote != null && settledNote.isNotEmpty) settledNote,
            if (heap.isNotEmpty) heap,
          ].join(' '),
        );
      }());
    });
  }

  static void memoryEnd(String note, {int? works, int? juans}) {
    if (!PerfDiagnostics.enabled) return;
    _flushCallStats();
    _memoryWrite(
      _row(event: 'end', phase: 'end', works: works, juans: juans, note: note),
    );
    _memoryPhase = 'idle';
    _memoryWorks = null;
    _memoryJuans = null;
  }

  /// debug 專用堆探針（`event=g1`）：從 App 內部連自己的 VM service，對每個
  /// isolate 取 allocation profile，第一刀帶 `gc=true` 先做一次完整 GC。
  ///
  /// 用途：RSS 分不出「活集合」與「old-gen 高水位」——Dart 的 old-gen 是
  /// 標記清除、不還頁給系統，收集掉的垃圾頁仍算在程序 RSS 裡。`heap=usage/
  /// capacity`：usage 是 GC 後的活位元組，capacity 是堆高水位；兩者差很多是
  /// 碎片／高水位（churn 造成），接近才是真活物件，`top=` 直接列出佔最多的
  /// 類別。拿不到 VM service（release、測試環境）時靜默跳過。
  static Future<void> debugHeapProfile(
    String phase, {
    bool purge = true,
    bool gcAll = false,
  }) async {
    if (!PerfDiagnostics.enabled) return;
    try {
      final base = await _serviceBase();
      if (base == null) return;
      final vm = await _serviceGet(base, 'getVM');
      final isolates = vm?['isolates'];
      if (isolates is! List) return;
      final nz = vm?['nativeZoneMemoryUsage'];
      if (nz is Map && nz['memoryUsage'] is int) {
        _memoryWrite(
          _row(
            event: 'g1',
            phase: phase,
            opCode: 'g1',
            note: 'nativeZone=${(nz['memoryUsage'] as int) ~/ (1024 * 1024)}MB',
          ),
        );
      }
      var first = true;
      for (final entry in isolates) {
        if (entry is! Map) continue;
        final id = entry['id'];
        final name = entry['name'];
        if (id is! String ||
            (name is String && name.startsWith('vm-service'))) {
          continue;
        }
        // VM service 只接受省略或 `gc=true`；傳 `gc=false` 會被判 Invalid
        // params 而整筆跳過，worker 的堆就永遠量不到。
        final args = <String, String>{'isolateId': id};
        // 掃描後的探針要對每個 worker 先 GC，不然回報的 usage 含垃圾，
        // 分不出「活物件」與「old-gen 高水位」。
        if (first || gcAll) args['gc'] = 'true';
        final profile = await _serviceGet(base, 'getAllocationProfile', args);
        first = false;
        if (profile == null) {
          _memoryWrite(
            _row(
              event: 'g1',
              phase: phase,
              opCode: 'g1',
              note: 'iso=${_shortIsolateName(name)} profile=unavailable',
            ),
          );
          continue;
        }
        final usage = profile['memoryUsage'];
        String mbOf(Object? bytes) =>
            bytes is int ? (bytes / (1024 * 1024)).toStringAsFixed(0) : '?';
        _memoryWrite(
          _row(
            event: 'g1',
            phase: phase,
            opCode: 'g1',
            note:
                'iso=${_shortIsolateName(name)}'
                ' heap=${mbOf(usage is Map ? usage['heapUsage'] : null)}/'
                '${mbOf(usage is Map ? usage['heapCapacity'] : null)}MB'
                ' ext=${mbOf(usage is Map ? usage['externalUsage'] : null)}MB'
                '${_heapTopClasses(profile)}',
          ),
        );
      }
      final proc = await _serviceGet(base, 'getProcessMemoryUsage');
      final root = proc?['root'];
      if (root is Map) {
        _memoryWrite(
          _row(
            event: 'g1',
            phase: phase,
            opCode: 'g1',
            note: _processMemoryTree(root),
          ),
        );
      }
      final purgeResult = purge ? _mallocPurge() : '';
      final meta = [
        'isos=${isolates.length}',
        if (purgeResult.isNotEmpty) purgeResult,
      ].join(' ');
      final native = _nativeSummary();
      if (native.isNotEmpty) {
        _memoryWrite(
          _row(event: 'g1', phase: phase, opCode: 'g1', note: '$native $meta'),
        );
      }
    } catch (error) {
      _memoryWrite(
        _row(event: 'g1', phase: phase, opCode: 'g1', note: 'error=$error'),
      );
    }
  }

  /// 匯入結束的統一收尾：請 bionic 的 scudo 把「已釋放但還留著的分頁」
  /// 還給系統，降低匯入後的常駐 RSS。這不是 GC——垃圾物件仍由 Dart GC
  /// 回收（old-gen 標記清除不還頁），這裡只收回原生配置器的空白頁。
  /// release 同樣執行；非 Android／查不到符號時靜默跳過。
  static void trimNativeMemory() {
    final result = _mallocPurge();
    if (result.isEmpty) return;
    _memoryWrite(
      _row(event: 'op', phase: _memoryPhase, opCode: 'purge', note: result),
    );
  }

  /// debug：請 VM 對整個 isolate group 做一次完整 GC。
  ///
  /// 掃描留下的結果是「已死但還沒回收」的 old-gen 垃圾；Dart 的標記清除
  /// 要整頁都空才還頁，連續換字會把 RSS 一輪輪墊高，往往要等下一個高峰
  /// 才掉回去（日誌裡是開啟閱讀器大量配置之後才掉 900MB）。掃完兩秒請
  /// VM 收一次，垃圾頁就會在下一輪之前還給系統。
  ///
  /// 用 VM service 的 `_collectAllGarbage`（只收垃圾、不回 allocation
  /// profile），比 `getAllocationProfile(gc=true)` 便宜得多；release 沒有
  /// VM service，直接跳過。回傳 `gc=前->後MB`，掉很多就證明那是堆高水位
  /// 而非洩漏。
  static Future<String> forceFullGc(String label) async {
    if (!PerfDiagnostics.enabled) return '';
    try {
      final base = await _serviceBase();
      if (base == null) return '';
      final id = await _mainIsolateId(base);
      if (id == null) return '';
      final before = ProcessInfo.currentRss ~/ (1024 * 1024);
      final result = await _serviceGet(base, '_collectAllGarbage', {
        'isolateId': id,
      });
      if (result == null) return '';
      final after = ProcessInfo.currentRss ~/ (1024 * 1024);
      final note = 'gc=$before->${after}MB';
      _memoryWrite(
        _row(
          event: 'op',
          phase: _memoryPhase,
          opCode: 'gc',
          note: '$label $note',
        ),
      );
      return note;
    } catch (_) {
      return '';
    }
  }

  /// debug：所有 isolate 的 Dart 堆摘要（`getMemoryUsage`，不帶 allocation
  /// profile，成本低）。
  ///
  /// `scan.done` 的 RSS 扣掉主 isolate 的 `heap=` 之後還有幾百 MB 時，這行
  /// 直接給出 worker 的 used/capacity：`w=4 …` 很大就是 worker 的堆，
  /// 都很小則剩下的都在原生配置器／VM 保留區，不必再往 Dart 物件找。
  static Future<void> sampleIsolateHeaps(String label) async {
    if (!PerfDiagnostics.enabled) return;
    try {
      final base = await _serviceBase();
      if (base == null) return;
      final vm = await _serviceGet(base, 'getVM');
      final isolates = vm?['isolates'];
      if (isolates is! List) return;
      var mainUsed = 0;
      var mainCap = 0;
      var workerUsed = 0;
      var workerCap = 0;
      var workers = 0;
      var external = 0;
      for (final entry in isolates) {
        if (entry is! Map) continue;
        final id = entry['id'];
        final name = entry['name'];
        if (id is! String) continue;
        final usage = await _serviceGet(base, 'getMemoryUsage', {
          'isolateId': id,
        });
        if (usage == null) continue;
        final used = usage['heapUsage'];
        final cap = usage['heapCapacity'];
        final ext = usage['externalUsage'];
        if (ext is int) external += ext;
        if (used is! int || cap is! int) continue;
        if (name == 'main') {
          mainUsed += used;
          mainCap += cap;
        } else if (name is String && name.startsWith('cbeta-offline-scan')) {
          workerUsed += used;
          workerCap += cap;
          workers += 1;
        }
      }
      String mb(int bytes) => '${bytes ~/ (1024 * 1024)}';
      _memoryWrite(
        _row(
          event: 'op',
          phase: _memoryPhase,
          opCode: 'iso',
          note:
              '$label main=${mb(mainUsed)}/${mb(mainCap)}MB'
              ' w=$workers ${mb(workerUsed)}/${mb(workerCap)}MB'
              ' ext=${mb(external)}MB',
        ),
      );
    } catch (_) {
      // 量不到只少一行，不影響收尾。
    }
  }

  /// 要求 bionic 的 scudo 把 allocator 內「已釋放但還留著的分頁」還給系統。
  /// 回傳 `purge=前->後MB`：掉很多表示 RSS 是 malloc 高原，不是活物件；
  /// 幾乎不掉才可能是真的洩漏。非 Android／查不到符號就靜默跳過。
  static String _mallocPurge() {
    if (!Platform.isAndroid) return '';
    try {
      final mallopt = DynamicLibrary.process()
          .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
            'mallopt',
          );
      final before = ProcessInfo.currentRss ~/ (1024 * 1024);
      // M_PURGE_ALL(-104) 是 Android 12+；M_PURGE(-101) 較舊。兩者都試，
      // 舊機型不支援時回 0，不會有副作用。
      final r1 = mallopt(-104, 0);
      final r2 = mallopt(-101, 0);
      final after = ProcessInfo.currentRss ~/ (1024 * 1024);
      return 'purge=$before->${after}MB rc=$r1/$r2';
    } catch (_) {
      return '';
    }
  }

  /// 把 VM service 的 `getProcessMemoryUsage` 樹壓成一行。
  /// RSS 有 1GB 以上對不上任何 isolate heap 時，這行直接給出
  /// 「Dart 各 isolate group 的保留容量／頁快取／映射檔」各佔多少，
  /// 剩下的就是不在樹裡的 native 映射（scudo 等）。
  static String _processMemoryTree(Map root) {
    String mb(Object? v) => v is int ? '${v ~/ (1024 * 1024)}MB' : '?';
    final parts = <String>[];
    final children = root['children'];
    if (children is List) {
      for (final child in children) {
        if (child is! Map) continue;
        final size = child['size'];
        if (size is! int || size < 8 * 1024 * 1024) continue;
        final name = '${child['name']}';
        if (name == 'Dart VM') {
          final sub = <String>[];
          final grand = child['children'];
          if (grand is List) {
            for (final group in grand) {
              if (group is! Map) continue;
              final gs = group['size'];
              if (gs is! int || gs < 8 * 1024 * 1024) continue;
              final used = <String>[];
              final cells = group['children'];
              if (cells is List) {
                for (final cell in cells) {
                  if (cell is! Map) continue;
                  final cs = cell['size'];
                  if (cs is int && cs > 4 * 1024 * 1024) {
                    used.add('${cell['name']}=${mb(cs)}');
                  }
                }
              }
              sub.add(
                used.isEmpty
                    ? '${group['name']}=${mb(gs)}'
                    : '${group['name']}=${mb(gs)}(${used.join('/')})',
              );
            }
          }
          parts.add('DartVM=${mb(size)}[${sub.join(',')}]');
        } else {
          parts.add('${name.split('/').last}=${mb(size)}');
        }
      }
    }
    return 'tree=${parts.join(' ')}';
  }

  static Uri? _serviceBaseCache;

  /// 內部 VM service 的 HTTP 根位址；拿不到時回 null。
  static Future<Uri?> _serviceBase() async {
    final cached = _serviceBaseCache;
    if (cached != null) return cached;
    try {
      final info = await developer.Service.getInfo();
      final ws = info.serverUri;
      if (ws == null) return null;
      return _serviceBaseCache = Uri(
        scheme: 'http',
        host: ws.host,
        port: ws.port,
        pathSegments: ws.pathSegments.take(ws.pathSegments.length - 1),
      );
    } catch (_) {
      return null;
    }
  }

  static String? _mainIsolateIdCache;

  static Future<String?> _mainIsolateId(Uri base) async {
    final cached = _mainIsolateIdCache;
    if (cached != null) return cached;
    final vm = await _serviceGet(base, 'getVM');
    final isolates = vm?['isolates'];
    if (isolates is! List) return null;
    String? fallback;
    for (final entry in isolates) {
      if (entry is! Map) continue;
      final id = entry['id'];
      final name = entry['name'];
      if (id is! String) continue;
      if (name == 'main') return _mainIsolateIdCache = id;
      if (fallback == null && (name is! String || !name.startsWith('vm-'))) {
        fallback = id;
      }
    }
    return _mainIsolateIdCache = fallback;
  }

  /// 解壓取樣用的輕量堆用量：只對主 isolate 呼叫 `getMemoryUsage`，
  /// 不帶 GC、不用 allocation profile，避免取樣本身干擾被測流程。
  /// 回傳 `heap=used/capacityMB`；取不到時回空字串。
  static Future<String> heapSample() async {
    if (!PerfDiagnostics.enabled) return '';
    try {
      final base = await _serviceBase();
      if (base == null) return '';
      final id = await _mainIsolateId(base);
      if (id == null) return '';
      final usage = await _serviceGet(base, 'getMemoryUsage', {
        'isolateId': id,
      });
      if (usage == null) return '';
      String mb(Object? v) => v is int ? '${v ~/ (1024 * 1024)}' : '?';
      return 'heap=${mb(usage['heapUsage'])}/${mb(usage['heapCapacity'])}MB';
    } catch (_) {
      return '';
    }
  }

  /// 解壓期每 5 秒取樣：RSS 拆分 + 按標籤聚合的映射總量（只取 scudo 與
  /// 匿名頁，避免把 top5 的長列表塞進每個樣本）。取不到時回空字串。
  static String nativeLabels() {
    if (!PerfDiagnostics.enabled) return '';
    try {
      final blocks = _smapsBlocks();
      if (blocks == null) return '';
      final status = File('/proc/self/status').readAsStringSync();
      final values = <String, String>{};
      for (final line in status.split('\n')) {
        final i = line.indexOf(':');
        if (i < 0) continue;
        values[line.substring(0, i)] = line.substring(i + 1).trim();
      }
      String mb(String key) {
        final v = values[key];
        if (v == null) return '?';
        final n = int.tryParse(v.split(RegExp(r'\s+')).first);
        return n == null ? '?' : (n ~/ 1024).toString();
      }

      final totals = <String, (int, int)>{};
      for (final block in blocks) {
        final raw = block.$1;
        if (raw.startsWith('/')) continue;
        final label = raw.startsWith('[anon:scudo')
            ? raw
            : raw.startsWith('[anon')
            ? '[anon:other]'
            : raw;
        final prev = totals[label] ?? (0, 0);
        totals[label] = (prev.$1 + block.$2, prev.$2 + 1);
      }
      final sums = totals.entries.toList()
        ..sort((a, b) => b.value.$1.compareTo(a.value.$1));
      final labels = sums
          .map((e) => '${e.key}=${e.value.$1 ~/ 1024}MB(${e.value.$2})')
          .join(' ');
      return 'native=rss=${mb('VmRSS')} anon=${mb('RssAnon')} '
          'file=${mb('RssFile')} $labels';
    } catch (_) {
      return '';
    }
  }

  /// `/proc/self/status` + `/proc/self/smaps` 的 RSS 拆分。Dart 的
  /// `ProcessInfo.currentRss` 是整程數字，分不出 anon／file／shmem；這份拆分
  /// 能回答「不在任何 isolate heap 裡的記憶體」是匿名頁（native malloc、VM
  /// 保留頁）還是檔案映射。非 Linux（iOS、測試）讀不到就回空字串。
  static String _nativeSummary() {
    final summary = _statusSummary();
    if (summary.isEmpty) return '';
    final top = _topSmaps();
    return top.isEmpty ? summary : '$summary top=$top';
  }

  /// 只讀 `/proc/self/status` 的 RSS 拆分；沒有 smaps 的逐映射聚合。
  static String _statusSummary() {
    try {
      final status = File('/proc/self/status').readAsStringSync();
      final values = <String, String>{};
      for (final line in status.split('\n')) {
        final i = line.indexOf(':');
        if (i < 0) continue;
        values[line.substring(0, i)] = line.substring(i + 1).trim();
      }
      String mb(String key) {
        final v = values[key];
        if (v == null) return '?';
        final n = int.tryParse(v.split(RegExp(r'\s+')).first);
        return n == null ? '?' : (n ~/ 1024).toString();
      }

      return 'vmRss=${mb('VmRSS')} anon=${mb('RssAnon')} '
          'file=${mb('RssFile')} shmem=${mb('RssShmem')} '
          'swap=${mb('VmSwap')} data=${mb('VmData')}MB';
    } catch (_) {
      return '';
    }
  }

  static String _topSmaps() {
    try {
      final blocks = _smapsBlocks();
      if (blocks == null) return '';
      // 只列 top5 會看不到真正的去處：scudo 可能散在幾十個映射裡，
      // 單一最大者不大、加起來卻是 GB 級。這裡按映射標籤聚合總量。
      final totals = <String, (int, int)>{};
      for (final block in blocks) {
        final raw = block.$1;
        final label = raw.startsWith('/')
            ? 'file'
            : raw.startsWith('[anon:scudo')
            ? raw
            : raw.startsWith('[anon')
            ? '[anon]'
            : raw;
        final prev = totals[label] ?? (0, 0);
        totals[label] = (prev.$1 + block.$2, prev.$2 + 1);
      }
      final sums = totals.entries.toList()
        ..sort((a, b) => b.value.$1.compareTo(a.value.$1));
      final sumText = sums
          .take(6)
          .map((e) => '${e.key}=${e.value.$1 ~/ 1024}MB(${e.value.$2})')
          .join(' ');
      blocks.sort((a, b) => b.$2.compareTo(a.$2));
      final top = blocks
          .take(5)
          .map((block) => '${block.$1}=${block.$2 ~/ 1024}MB')
          .join('|');
      return sumText.isEmpty ? top : '$top sum=$sumText';
    } catch (_) {
      return '';
    }
  }

  /// 逐個映射列出 `(標籤, Rss bytes)`；`_topSmaps` 與取樣共用同一份解析。
  static List<(String, int)>? _smapsBlocks() {
    try {
      final text = File('/proc/self/smaps').readAsStringSync();
      final blocks = <(String, int)>[];
      var name = '';
      var rss = 0;
      void flush() {
        if (name.isNotEmpty) blocks.add((name, rss));
        name = '';
        rss = 0;
      }

      for (final line in text.split('\n')) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) {
          flush();
        } else if (trimmed.startsWith('Rss:')) {
          rss += int.tryParse(trimmed.split(RegExp(r'\s+'))[1]) ?? 0;
        } else if (RegExp(r'^[0-9a-f]').hasMatch(line)) {
          flush();
          final last = line.split(RegExp(r'\s+')).last;
          name = last.startsWith('/') || last.startsWith('[') ? last : '[anon]';
        }
      }
      flush();
      return blocks;
    } catch (_) {
      return null;
    }
  }

  static Future<Map<String, dynamic>?> _serviceGet(
    Uri base,
    String method, [
    Map<String, String> args = const {},
  ]) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final uri = base.replace(
        path: '${base.path}/$method',
        queryParameters: args,
      );
      final request = await client.getUrl(uri);
      final response = await request.close();
      final body = await utf8.decoder.bind(response).join();
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['result'] is Map) {
        return decoded['result'] as Map<String, dynamic>;
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static String _shortIsolateName(Object? name) {
    if (name is! String || name.isEmpty) return 'main';
    final cut = name.indexOf(RegExp('[: (]'));
    final base = cut < 0 ? name : name.substring(0, cut);
    return base.isEmpty ? name : base;
  }

  static String _heapTopClasses(Map<String, dynamic> profile) {
    try {
      final classTable = profile['classTable'];
      final classes = classTable is Map ? classTable['classes'] : null;
      if (classes is! List) return '';
      final rows = <(String, int)>[];
      for (final entry in classes) {
        if (entry is! Map) continue;
        // ClassHeapStats 的類別參照欄位叫 `classRef`（不是 `class`），
        // 讀錯鍵會讓 `name` 永遠是 null、整段 top= 空白。
        final cls = entry['classRef'] ?? entry['class'];
        final name = cls is Map ? cls['name'] : null;
        // VM service 的 ClassHeapStats 欄位是 `bytesCurrent`；舊版日誌裡的
        // `bytes` 在現行 SDK 不存在，只讀它會讓整段 top= 空白。
        final bytes = entry['bytesCurrent'] ?? entry['bytes'];
        if (name is String && bytes is int && bytes > 512 * 1024) {
          rows.add((name, bytes));
        }
      }
      rows.sort((a, b) => b.$2.compareTo(a.$2));
      final top = rows
          .take(5)
          .map(
            (row) =>
                '${row.$1}=${(row.$2 / (1024 * 1024)).toStringAsFixed(0)}MB',
          )
          .join('|');
      return top.isEmpty ? '' : ' top=$top';
    } catch (_) {
      return '';
    }
  }

  /// `event=call` 列 `op`／`p=` 欄用的固定編號。對照表同步寫在
  /// `docs/debug_logs.md` 第四節；新增入口要兩邊都補，
  /// `test/app_log_trace_test.dart` 會掃 `lib/` 下所有 `AppLog.traced(...)`
  /// 的字面量，漏編號的會直接測試失敗（漏了也只是退回寫完整名字，不影響執行）。
  static const callCodes = <String, String>{
    // m：鏡像／本地 ZIP 匯入
    'mirror.probe': 'm1',
    'mirror.run': 'm2',
    'mirror.runLocal': 'm3',
    'mirror.importZip': 'm4',
    'mirror.batchExtract': 'm5',
    'mirror.afterWork': 'm6',
    // d：下載管理
    'download.item': 'd1',
    'download.importVolumes': 'd2',
    'download.registerVolumes': 'd3',
    'download.flushProgress': 'd4',
    // s：下載／版本持久化
    'store.saveVersions': 's1',
    'store.saveWorkJuans': 's2',
    'store.writeJson': 's3',
    // c：經卷檔快取
    'cache.read': 'c1',
    'cache.write': 'c2',
    'cache.list': 'c3',
    // q：匯入期索引佇列
    'index.queue.add': 'q1',
    'index.queue.batch': 'q2',
    'index.queue.flush': 'q3',
    // n：離線掃描／建索引池
    'scan.prepare': 'n1',
    'scan.chunk': 'n2',
    'scan.isolateRun': 'n3',
    'scan.build': 'n4',
    'scan.expand': 'n5',
    'scan.postings': 'n6',
    'scan.trim': 'n7',
    // p：經文解析
    'scripture.parse': 'p1',
    // r：閱讀器
    'reader.loadJuan': 'r1',
    // h／a／w／f／i／t／u：其餘模組入口
    'home.search': 'h1',
    'search.fetchBatch': 'a1',
    'search.facets': 'a2',
    'search.facetFilter': 'a3',
    'picker.json': 'w1',
    'dictionary.search': 'f1',
    'dictionary.warm': 'f2',
    'dictionary.suggest': 'f3',
    'dictionary.loadFonts': 'f4',
    'dictionary.syncFontPack': 'f5',
    'ai.search': 'i1',
    'catalog.load': 't1',
    'update.downloadApk': 'u1',
  };

  /// 呼叫級記憶體統計：包住模組入口，離開時累計次數、耗時與 rss 變化。
  ///
  /// `ProcessInfo.currentRss` 是整程（含所有 isolate）的數字，所以被包住的那
  /// 次呼叫期間背景 isolate 吃掉的記憶體也會算在同一列，不需要跨 isolate 回報。
  /// 反過來說，同時在跑的幾條管線會互相算進對方的 `d`，所以要配 `x<N>` 一起看：
  /// 那是這個作用域在同一視窗內重疊執行的最大路數，出現時 `d` 只能當參考值。
  /// 巢狀關係只記直接上層（`p=`），併發的 async 呼叫不會互相汙染歸屬。
  /// release 模式直接執行 [body]，不建立 Stopwatch、不寫日誌。
  static Future<T> traced<T>(String name, Future<T> Function() body) async {
    if (!PerfDiagnostics.enabled) return body();
    final call = _beginCall(name);
    var failed = false;
    try {
      return await Zone.current
          .fork(zoneValues: {_scopeZoneKey: call.scope})
          .run(body);
    } catch (_) {
      failed = true;
      rethrow;
    } finally {
      _endCall(call, failed);
    }
  }

  static T tracedSync<T>(String name, T Function() body) {
    if (!PerfDiagnostics.enabled) return body();
    final call = _beginCall(name);
    var failed = false;
    try {
      return Zone.current
          .fork(zoneValues: {_scopeZoneKey: call.scope})
          .run(body);
    } catch (_) {
      failed = true;
      rethrow;
    } finally {
      _endCall(call, failed);
    }
  }

  /// 統計按模組入口本身分組（不疊巢狀路徑）；`op` 寫 [callCodes] 裡的固定編號，
  /// 呼叫者放進 `p=`，同一入口有多个父級時用 `|` 分開。
  ///
  /// 這裡**不**建立 [_CallStat]：還沒結束的呼叫沒有可報的次數與耗時，先登记會被
  /// flush 成 `calls=0 ms=0 d=+0.0` 的垃圾列（2026-11-22 那輪有 279 列這種東西，
  /// 佔掉 10% 額度）。重疊路數記在 [_callOverlap]，完成時才併入統計列。
  static _CallBegin _beginCall(String name) {
    final parent = Zone.current[_scopeZoneKey] as _CallScope?;
    final active = (_activeCalls[name] ?? 0) + 1;
    _activeCalls[name] = active;
    if (active > (_callOverlap[name] ?? 1)) _callOverlap[name] = active;
    return _CallBegin(
      scope: (name: name, code: callCodes[name] ?? name),
      parentCode: parent?.code,
      beginRss: _currentRss(),
      watch: Stopwatch()..start(),
    );
  }

  static void _endCall(_CallBegin call, bool failed) {
    final name = call.scope.name;
    final active = (_activeCalls[name] ?? 1) - 1;
    if (active <= 0) {
      _activeCalls.remove(name);
    } else {
      _activeCalls[name] = active;
    }
    _recordCall(
      name,
      call.parentCode,
      call.watch.elapsed.inMilliseconds,
      call.beginRss,
      failed,
    );
  }

  static int _currentRss() {
    try {
      return ProcessInfo.currentRss ~/ 1024;
    } catch (_) {
      return 0;
    }
  }

  static void _recordCall(
    String name,
    String? parentCode,
    int ms,
    int entryRss,
    bool failed,
  ) {
    if (!PerfDiagnostics.enabled) return;
    if (_memoryWatch == null) _startMemorySession();
    final deltaKb = _currentRss() - entryRss;
    final stat = _callStats.putIfAbsent(name, _CallStat.new);
    stat.calls++;
    stat.ms += ms;
    stat.deltaKb += deltaKb;
    if (ms > stat.maxMs) stat.maxMs = ms;
    if (deltaKb.abs() > stat.maxDeltaKb.abs()) stat.maxDeltaKb = deltaKb;
    if (parentCode != null) stat.parents.add(parentCode);
    if (failed) stat.errors++;
  }

  /// 把累積的呼叫統計寫成 `event=call` 列後清空。只有每 60 秒一次的 tick 與匯入
  /// 結束會呼叫，所以一整輪導入只有幾十列，不會擠掉時間線。
  static void _flushCallStats() {
    if (_callStats.isEmpty) return;
    final names = _callStats.keys.toList()..sort();
    for (final name in names) {
      final stat = _callStats.remove(name)!;
      final parents = stat.parents.toList()..sort();
      // 還在飛的入口不清重疊記錄，等它完成的那一輪才寫得進去。
      final overlap = _activeCalls.containsKey(name)
          ? (_callOverlap[name] ?? 1)
          : (_callOverlap.remove(name) ?? 1);
      _memoryWrite(
        _row(
          event: 'call',
          phase: _memoryPhase,
          works: _memoryWorks,
          juans: _memoryJuans,
          opCode: callCodes[name] ?? name,
          note:
              'calls=${stat.calls} ms=${stat.ms} maxms=${stat.maxMs} '
              'd=${_mb(stat.deltaKb)} maxd=${_mb(stat.maxDeltaKb)}'
              '${parents.isEmpty ? '' : ' p=${parents.join('|')}'}'
              '${overlap > 1 ? ' x$overlap' : ''}'
              '${stat.errors > 0 ? ' err=${stat.errors}' : ''}',
        ),
      );
    }
  }

  static String _mb(int kb) {
    final mb = kb / 1024;
    final text = mb.abs() >= 10
        ? mb.abs().round().toString()
        : mb.abs().toStringAsFixed(1);
    return '${kb < 0 ? '-' : '+'}$text';
  }

  /// tick 列本身；呼叫統計由 [_onTick] 按 60 秒節奏另外倒，批次 tick（匯入器直接
  /// 呼叫的 [memoryTick]）不觸發 flush，否則每批 12 部就會多寫一輪十幾列。
  static void _writeTick(String phase, {int? works, int? juans, String? note}) {
    if (_memoryWatch == null) return;
    _memoryWrite(
      _row(event: 'tick', phase: phase, works: works, juans: juans, note: note),
    );
  }

  /// 一列 CSV：`sec,event,phase,works,juans,rss_mb,peak_mb,op,note`。
  static String _row({
    required String event,
    String? phase,
    int? works,
    int? juans,
    String? opCode,
    String? note,
  }) {
    final watch = _memoryWatch;
    var rss = '';
    var peak = '';
    try {
      rss = '${ProcessInfo.currentRss ~/ (1024 * 1024)}';
      peak = '${ProcessInfo.maxRss ~/ (1024 * 1024)}';
    } catch (_) {}
    return [
      watch == null ? '' : '${watch.elapsed.inSeconds}',
      event,
      _csv(phase),
      works?.toString() ?? '',
      juans?.toString() ?? '',
      rss,
      peak,
      _csv(opCode),
      _csv(note),
    ].join(',');
  }

  static String _csv(String? value) {
    if (value == null || value.isEmpty) return '';
    if (!value.contains(',') &&
        !value.contains('"') &&
        !value.contains('\n') &&
        !value.contains('\r')) {
      return value;
    }
    return '"${value.replaceAll('"', '""')}"';
  }

  /// 記憶體時間線的寫入。超過 `_memoryMaxBytes` 不再靜音（2026-11-22 那樣做
  /// 把匯入最後 67 秒連 `end` 列都吃掉了），而是就地輪替：整份改名为
  /// `memory.log.1`，新的 `memory.log` 接着寫。`sec` 仍從本次啟動算起，
  /// 兩份串起來就是完整時間線，匯出端（`MainActivity.appendMemoryCsv`）
  /// 本來就是先 `.1` 後 `memory.log`。
  static void _memoryWrite(String line) {
    if (_memoryHandle == null) return;
    if (_memoryBytes > _memoryMaxBytes && !_rotateMemoryLog()) return;
    _memoryAppend(line);
  }

  static void _memoryAppend(String line) {
    final handle = _memoryHandle;
    if (handle == null) return;
    try {
      final text = '$line\n';
      handle.writeStringSync(text);
      handle.flushSync();
      _memoryBytes += text.length;
    } catch (_) {}
  }

  static bool _rotateMemoryLog() {
    final directory = _directory;
    final handle = _memoryHandle;
    if (directory == null || handle == null) return false;
    final path = '${directory.path}${Platform.pathSeparator}$_memoryFileName';
    try {
      handle.closeSync();
      final old = File(
        '${directory.path}${Platform.pathSeparator}$_memoryOldFileName',
      );
      if (old.existsSync()) old.deleteSync();
      File(path).renameSync(old.path);
      _memoryHandle = File(path).openSync(mode: FileMode.append);
      _memoryBytes = 0;
      _memoryAppend(_memoryCsvHeader);
      _memoryAppend(
        _row(
          event: 'rotate',
          phase: _memoryPhase,
          works: _memoryWorks,
          juans: _memoryJuans,
          note: 'cap=${_memoryMaxBytes ~/ 1024}KB',
        ),
      );
      return true;
    } catch (_) {
      // 檔名替換失敗時回到原本的檔案繼續追加，寧可超出額度也不要从此沒有時間線。
      try {
        _memoryHandle = File(path).openSync(mode: FileMode.append);
      } catch (_) {
        _memoryHandle = null;
      }
      return false;
    }
  }

  static void flush() {
    try {
      _handle?.flushSync();
    } catch (_) {}
  }

  /// 讀取日誌最後 [maxLines] 行，供 App 內查看或複製。
  ///
  /// 應用分身等情境下檔案分享/`run-as` 可能不可用，UI 直接顯示內容最保險。
  static Future<String> tail({int maxLines = 150}) async {
    if (!PerfDiagnostics.enabled) return '';
    final path = _file?.path;
    if (path == null) return '日誌尚未初始化';
    try {
      final file = File(path);
      if (!await file.exists()) return '找不到日誌檔：$path';
      final lines = await file.readAsLines();
      if (lines.length <= maxLines) return lines.join('\n');
      return '...(省略 ${lines.length - maxLines} 行)\n'
          '${lines.sublist(lines.length - maxLines).join('\n')}';
    } catch (error) {
      return '讀取日誌失敗：$error';
    }
  }

  /// Android 原生/Java 未捕獲異常的記錄；不存在時回傳空字串。
  static Future<String> crashTail({int maxLines = 200}) async {
    if (!PerfDiagnostics.enabled) return '';
    final directory = _directory;
    if (directory == null) return '';
    try {
      final file = File(
        '${directory.path}${Platform.pathSeparator}$_nativeCrashFileName',
      );
      if (!await file.exists()) return '';
      final lines = await file.readAsLines();
      if (lines.isEmpty) return '';
      if (lines.length <= maxLines) return lines.join('\n');
      return '...(省略 ${lines.length - maxLines} 行)\n'
          '${lines.sublist(lines.length - maxLines).join('\n')}';
    } catch (_) {
      return '';
    }
  }

  /// `memory.log` 最後 [maxLines] 行；不存在時回傳空字串。
  static Future<String> memoryTail({int maxLines = 400}) async {
    if (!PerfDiagnostics.enabled) return '';
    return _tailFile(_memoryFileName, maxLines);
  }

  static Future<String> _tailFile(String name, int maxLines) async {
    final directory = _directory;
    if (directory == null) return '';
    try {
      final file = File('${directory.path}${Platform.pathSeparator}$name');
      if (!await file.exists()) return '';
      final lines = await file.readAsLines();
      if (lines.isEmpty) return '';
      if (lines.length <= maxLines) return lines.join('\n');
      return '...(省略 ${lines.length - maxLines} 行)\n'
          '${lines.sublist(lines.length - maxLines).join('\n')}';
    } catch (_) {
      return '';
    }
  }

  /// 可匯出的日誌檔（含輪替前一份與 Android 原生崩潰記錄）。
  static Future<List<String>> exportFiles() async {
    if (!PerfDiagnostics.enabled) return const [];
    final directory = _directory;
    if (directory == null) return const [];
    final paths = <String>[];
    for (final name in [
      _memoryFileName,
      _memoryOldFileName,
      _fileName,
      _oldFileName,
      _nativeCrashFileName,
    ]) {
      final file = File('${directory.path}${Platform.pathSeparator}$name');
      try {
        if (await file.exists() && await file.length() > 0) {
          paths.add(file.path);
        }
      } catch (_) {}
    }
    // perf.log 由 PerfLog 管理（與 AppLog 共用同一個日誌目錄）。
    for (final name in ['perf.log', 'perf.log.1']) {
      final file = File('${directory.path}${Platform.pathSeparator}$name');
      try {
        if (await file.exists() && await file.length() > 0) {
          paths.add(file.path);
        }
      } catch (_) {}
    }
    return paths;
  }

  /// debug 專用：清掉磁碟上的日誌（含輪替 `.1` 與原生崩潰記錄），
  /// 用於釋放空間與除錯時的 context。仍在寫的兩份就地清空並把句柄
  /// 移回檔首，後續寫入不受影響；輪替舊檔直接刪除。
  /// 回傳釋放的位元組數。
  static Future<int> clearLogs() async {
    if (!PerfDiagnostics.enabled) return 0;
    final directory = _directory;
    if (directory == null) return 0;
    flush();
    var freed = 0;
    for (final name in [
      _fileName,
      _oldFileName,
      _memoryFileName,
      _memoryOldFileName,
      _nativeCrashFileName,
    ]) {
      final file = File('${directory.path}${Platform.pathSeparator}$name');
      try {
        if (await file.exists()) freed += await file.length();
      } catch (_) {}
    }
    try {
      _handle?.truncateSync(0);
      _handle?.setPositionSync(0);
    } catch (_) {}
    try {
      _memoryHandle?.truncateSync(0);
      _memoryHandle?.setPositionSync(0);
      _memoryBytes = 0;
      _memoryAppend(_memoryCsvHeader);
    } catch (_) {}
    for (final name in [
      _oldFileName,
      _memoryOldFileName,
      _nativeCrashFileName,
    ]) {
      try {
        final file = File('${directory.path}${Platform.pathSeparator}$name');
        if (file.existsSync()) file.deleteSync();
      } catch (_) {}
    }
    _write('${_stamp()} I logs cleared freed=${freed ~/ 1024}KB');
    // perf.log 由 PerfLog 自己持有句柄，這裡另外清；它會就地清空並保留表頭。
    freed += await PerfLog.clear();
    return freed;
  }

  static void _write(String line) {
    if (!_ready) {
      // 啟動初期（logger 尚未初始化）先暫存，避免遺失。
      if (_pending.length < 200) _pending.add(line);
      return;
    }
    try {
      _handle?.writeStringSync('$line\n');
    } catch (_) {}
  }

  static String _stamp() {
    final now = DateTime.now();
    String two(int value) => value.toString().padLeft(2, '0');
    String three(int value) => value.toString().padLeft(3, '0');
    return '${now.year}-${two(now.month)}-${two(now.day)} '
        '${two(now.hour)}:${two(now.minute)}:${two(now.second)}.'
        '${three(now.millisecond)}';
  }
}

/// 當前呼叫鏈的所在位置：`name` 是模組入口名（統計用它分組），`code` 是寫進
/// `op`／`p=` 欄的固定編號。
typedef _CallScope = ({String name, String code});

class _CallBegin {
  _CallBegin({
    required this.scope,
    required this.parentCode,
    required this.beginRss,
    required this.watch,
  });

  final _CallScope scope;
  final String? parentCode;
  final int beginRss;
  final Stopwatch watch;
}

/// [AppLog.traced] 每個模組入口在一個 flush 視窗（約 60 秒）內的累積量；
/// 寫成 `event=call` 列後就丟棄。編號與重疊路數分別存在 [callCodes] 與
/// [_callOverlap]，這裡只放加總。
class _CallStat {
  int calls = 0;
  int ms = 0;
  int maxMs = 0;
  int deltaKb = 0;
  int maxDeltaKb = 0;
  int errors = 0;
  final Set<String> parents = {};
}
