import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:path_provider/path_provider.dart';

import 'perf_diagnostics.dart';

/// debug 專用的「速度」時間線：啟動階段耗時 ＋ 每幀 build/raster 延遲。
///
/// 與 `memory.log` 的分工：
/// - `memory.log` 是 5 秒粒度、面向「記憶體有沒有漲」；
/// - `perf.log` 是毫秒粒度、面向「哪一段慢、哪一幀卡」。
///
/// 兩份都用同一套寫法：每行 `writeStringSync`＋`flushSync`，App 被 OOM 或
/// 系統殺掉後仍留得下最後幾行；超過額度就地輪替成 `perf.log.1`。release、
/// 網頁版完全不建立檔案。
///
/// CSV 欄位固定：
/// ```
/// ms,kind,label,rss_mb,peak_mb,detail
/// ```
/// - `ms`：從**行程啟動**（不是 Dart `main()`）經過的毫秒。`/proc` 讀得到
///   行程起點時會加上 native／引擎載入的時間，所以第一行 `launch` 的 `ms`
///   就是「白屏到 Dart 開始跑」的實測值；讀不到（桌機以外的怪環境）時退回
///   從 [PerfLog.start] 起算。
/// - `kind`：`phase`（啟動／搜尋節點）／ `frame`（一段繪製視窗的彙總）／
///   `session`（每次啟動的分界列）／ `rotate`（同輪超過額度）。
/// - `label`：節點名（`launch`／`binding`／`converter`／`runApp`／`firstFrame`／
///   `search.submit`…）或 `window`。
/// - `detail`：`wall=`（對齊 app.log 的牆鐘）、`dt=`（距上一個 phase 行）、
///   `took=`（measure 區間）、`procOffset=`（行程啟動到 Dart 起跑的毫秒）、
///   或 `frames=/slow=/jank=/buildMax=/rasterMax=/at=`（該視窗結束時的節點）。
class PerfLog {
  PerfLog._();

  static const _fileName = 'perf.log';
  static const _oldFileName = 'perf.log.1';
  static const _csvHeader = 'ms,kind,label,rss_mb,peak_mb,detail';

  /// 每累積滿這個時間窗就寫一行 `frame` 彙總（小於此的零碎幀併進下一窗）。
  static const Duration _frameWindow = Duration(seconds: 1);

  /// 一幀 build 或 raster 超過這個毫秒數算「卡幀」。60Hz 預算約 16.6ms，
  /// 取 33ms（掉到 30fps 以下）才算真正影響滑動體驗。
  static const double _slowFrameMs = 33.0;

  /// 2MB 約能撐一整場啟動＋數十次搜尋的幀統計；超過輪替，保留一份 `.1`。
  static int _maxBytes = 2 * 1024 * 1024;

  static final Stopwatch _clock = Stopwatch();
  static Directory? _directory;
  static RandomAccessFile? _handle;
  static int _bytes = 0;
  static bool _ready = false;
  static bool _trackingFrames = false;

  /// [start] 是否已被呼叫。沒呼叫過就不記錄任何東西——widget 測試會建出
  /// 首頁並捲動、搜尋，但不會跑 `main()`；不擋的話每一列都往記憶體緩衝塞。
  static bool _started = false;
  static final List<String> _pending = [];

  static int? _lastMarkMs;

  /// 上一個 `phase` 節點名：`frame` 彙總帶上 `at=`，才知道卡頓發生在哪一段。
  static String _lastLabel = 'launch';

  /// 行程啟動到 Dart 開始跑的毫秒（native 載入＋引擎初始化＋白屏）。
  /// 讀不到 `/proc` 時為 0，此時 `ms` 就是單純從 [start] 起算。
  static int _procOffsetMs = 0;

  // 當前視窗的幀計數。
  static int _frames = 0;
  static int _slow = 0;
  static double _buildMax = 0;
  static double _rasterMax = 0;
  static DateTime? _lastFrameFlush;

  static bool get _enabled => PerfDiagnostics.enabled && !kIsWeb;

  static int get _now =>
      (_clock.isRunning ? _clock.elapsedMilliseconds : 0) + _procOffsetMs;

  /// 在 `main()` 最開頭呼叫：只把碼錶跑起來，檔案還沒開，先存到記憶體。
  static void start() {
    if (!_enabled || _started) return;
    _started = true;
    _clock.start();
    _procOffsetMs = _readProcessOffsetMs();
  }

  /// 從原生端取「進程啟動到現在」的毫秒數，作為 [start] 之前黑箱的實測值。
  ///
  /// **絕對不能 `await` 在啟動關鍵路徑上。** 2026-11-28 實測：在 `runApp()`
  /// 之前 `await` 這個 MethodChannel，平台訊息要等引擎就緒才回應，白卡 4.4 秒
  /// （`logging → trust` 之間的 `dt=4423ms`），而且最後還失敗（`procOffset=0`）。
  /// 所以這裡是 fire-and-forget：拿到值才補寫一行 `kind=phase,label=procOffset`，
  /// 拿不到就什麼都不寫，**對啟動零成本**。
  ///
  /// 為什麼要用原生時間：`/proc/self/stat` 在部分 Android 設備上讀不到
  /// （日誌一直是 `procOffset=0ms`），而引擎載入 `libflutter.so`／
  /// `libicu_capi.so`、dex 驗證、`FlutterActivity` 初始化這些時間 Dart 完全
  /// 看不到。原生側在 `Application.onCreate` 記了起點。
  static void loadNativeProcessOffset() {
    if (!_enabled || _nativeOffsetLoaded) return;
    _nativeOffsetLoaded = true;
    if (!Platform.isAndroid) return;
    // 不 await、不 catch 到呼叫端：失敗只代表少一行診斷資訊。
    unawaited(() async {
      try {
        const channel = MethodChannel('xuefo/startup');
        final value = await channel.invokeMethod<int>(
          'elapsedRealtimeSinceProcessStart',
        );
        if (value == null || value <= 0) return;
        final beforeDart = value - _clock.elapsedMilliseconds;
        if (beforeDart <= 0) return;
        _procOffsetMs = beforeDart;
        // 補寫一列：放在 `session` 之後、其他節點並存，不影響時間線順序。
        _emit(
          'phase',
          'procOffset',
          'beforeDart=${beforeDart}ms nativeTotal=${value}ms',
        );
      } catch (_) {
        // 舊安裝沒有這個 channel、或非 Android：保持 0。
      }
    }());
  }

  static bool _nativeOffsetLoaded = false;

  /// 取原生側看到的首幀時刻，補寫一列 `nativeFirstFrame`。
  ///
  /// 和 Dart 的 `firstFrame` 對照：原生較早表示 Dart 的 `FrameTiming` 回報被
  /// 拖後（引擎早就畫完，在等合成器）；兩者相近則慢在引擎內部。
  /// 同樣 fire-and-forget——絕不能 await 在關鍵路徑上。
  static void loadNativeFirstFrame() {
    if (!_enabled || _nativeFirstFrameLoaded) return;
    _nativeFirstFrameLoaded = true;
    if (!Platform.isAndroid) return;
    // 等一段時間再問：原生首幀通常在 Dart 首幀之後才上報。
    Future<void>.delayed(const Duration(seconds: 1), () async {
      try {
        const channel = MethodChannel('xuefo/startup');
        final value = await channel.invokeMethod<int>('nativeFirstFrame');
        if (value == null || value <= 0) return;
        _emit(
          'phase',
          'nativeFirstFrame',
          'sinceProcessStart=${value}ms dartFirstFrame=${_lastMarkMs ?? 0}ms',
        );
      } catch (_) {
        // 取不到就少一行。
      }
    });
  }

  static bool _nativeFirstFrameLoaded = false;

  /// `/proc/uptime` 減去 `/proc/self/stat` 的 starttime，就是行程已跑的毫秒。
  /// 低端機白屏十秒幾乎都花在這裡（引擎載入、Dart VM 起跑），只看 Dart
  /// 碼錶會從 0 開始而漏掉整段。任何一步失敗都回 0，不影響日誌。
  static int _readProcessOffsetMs() {
    if (!Platform.isAndroid && !Platform.isLinux) return 0;
    try {
      final stat = File('/proc/self/stat').readAsStringSync();
      final close = stat.lastIndexOf(')');
      if (close < 0) return 0;
      // 第 22 欄 starttime（jiffies）；`)` 之後從第 3 欄起算。
      final fields = stat.substring(close + 2).split(' ');
      final startTicks = int.tryParse(fields[19]);
      if (startTicks == null) return 0;
      final uptime = File('/proc/uptime').readAsStringSync().split(' ').first;
      final uptimeMs = (double.tryParse(uptime) ?? 0) * 1000;
      if (uptimeMs <= 0) return 0;
      final hz = _clockTicksPerSecond();
      if (hz <= 0) return 0;
      final offset = (uptimeMs - startTicks * 1000 / hz).round();
      // 明顯不合理的值（負數、超過一天）就當讀失敗。
      if (offset < 0 || offset > 24 * 60 * 60 * 1000) return 0;
      return offset;
    } catch (_) {
      return 0;
    }
  }

  /// `sysconf(_SC_CLK_TCK)`：`_SC_CLK_TCK` 這個常數是 2，回傳值是每秒的
  /// clock tick 數（Android/Linux 的 USER_HZ 一般是 100）。取不到時回 0，
  /// 呼叫端會放棄 offset、改從 [start] 起算。
  static int _clockTicksPerSecond() {
    try {
      final sysconf = DynamicLibrary.process()
          .lookupFunction<Int32 Function(Int32), int Function(int)>('sysconf');
      final hz = sysconf(2);
      return hz > 0 ? hz : 0;
    } catch (_) {
      return 0;
    }
  }

  /// 開啟 `files/logs/perf.log`（與 AppLog 同目錄）並把 [start] 之後累積的
  /// 行補寫下去。失敗不影響 App 啟動。
  static Future<void> initialize() async {
    if (!_enabled || !_started || _ready) return;
    try {
      final support = await getApplicationSupportDirectory();
      final directory = Directory(
        '${support.path}${Platform.pathSeparator}logs',
      );
      await directory.create(recursive: true);
      _openSync(directory);
      _ready = true;
    } catch (_) {
      _ready = false;
    }
  }

  /// 記錄一個時間點。會先把累積的幀視窗刷出去，讓 `frame` 行正好落在這個
  /// 節點之前——搜尋的 submit／first／done 因此能和卡頓視窗對齊。
  static void mark(String label, {String? detail}) {
    if (!_enabled || !_started) return;
    _maybeFlushFrames(force: true);
    final now = _now;
    final first = _lastMarkMs == null;
    final dt = first ? 0 : now - _lastMarkMs!;
    _lastMarkMs = now;
    _lastLabel = label;
    _emit(
      'phase',
      label,
      [
        'wall=${_stamp()}',
        'dt=${dt}ms',
        // 第一列順便把「行程已跑多久才輪到 Dart」寫清楚：白屏十秒幾乎都在
        // 這一段，沒有它就分不出是原生慢還是 Dart 慢。
        if (first) 'procOffset=${_procOffsetMs}ms',
        if (detail != null && detail.isNotEmpty) detail,
      ].join(' '),
    );
  }

  /// 包住一段 await，結束時寫一行 `phase`，`took=` 為區間毫秒。
  /// 拋例外時也會寫（finally），不改變原本的擲行行為。
  static Future<T> measure<T>(String label, Future<T> Function() body) async {
    if (!_enabled || !_started) return body();
    final start = _now;
    try {
      return await body();
    } finally {
      mark(label, detail: 'took=${_now - start}ms');
    }
  }

  /// 安裝每幀計時回調（冪等）。FrameTiming 只能在回調內讀，這裡只取
  /// build/raster 延遲累加進當前視窗。
  static void trackFrames() {
    if (!_enabled || !_started || _trackingFrames) return;
    _trackingFrames = true;
    SchedulerBinding.instance.addTimingsCallback(_onTimings);
    startEventLoopProbe();
  }

  /// 事件循環延遲探針：每 500ms 排一個 0ms timer，量「排程 → 真的執行」的落差。
  ///
  /// 這是區分「主 isolate 被同步工作佔滿」與「引擎／GPU 慢」的關鍵：
  /// - 延遲很大 → Dart 主 isolate 有東西在阻塞（同步 JSON、密集計算、大量重建）。
  /// - 延遲很小但 `frame` 的 rasterMax 很大 → Dart 沒問題，慢在引擎／GPU。
  ///
  /// 先前只看 `idle`（`Future.delayed(Duration.zero)`）不夠細：它只在一個
  /// 特定時刻取樣一次，看不出那 8 秒裡是「整段卡死」還是「間歇卡頓」。
  static void startEventLoopProbe() {
    if (!_enabled || !_started || _probing) return;
    _probing = true;
    _probeLoop();
  }

  static bool _probing = false;
  static int _probeMax = 0;
  static int _probeCount = 0;

  static void _probeLoop() {
    if (!_probing) return;
    final scheduled = DateTime.now();
    Timer(Duration.zero, () {
      if (!_probing) return;
      final lag = DateTime.now().difference(scheduled).inMilliseconds;
      _probeCount++;
      if (lag > _probeMax) _probeMax = lag;
      // 每 2 秒（4 個樣本）倒一列；只有明顯卡頓才記，避免灌爆額度。
      if (_probeCount % 4 == 0) {
        if (_probeMax >= 50) {
          _emit('probe', 'loop', 'maxLag=${_probeMax}ms at=$_lastLabel');
        }
        _probeMax = 0;
      }
      Timer(const Duration(milliseconds: 500), _probeLoop);
    });
  }

  static void _onTimings(List<FrameTiming> timings) {
    for (final timing in timings) {
      _feedFrame(
        timing.buildDuration.inMicroseconds / 1000.0,
        timing.rasterDuration.inMicroseconds / 1000.0,
      );
    }
    _maybeFlushFrames();
  }

  static void _feedFrame(double buildMs, double rasterMs) {
    _frames += 1;
    if (buildMs > _slowFrameMs || rasterMs > _slowFrameMs) _slow += 1;
    if (buildMs > _buildMax) _buildMax = buildMs;
    if (rasterMs > _rasterMax) _rasterMax = rasterMs;
  }

  static void _maybeFlushFrames({bool force = false}) {
    if (_frames == 0) return;
    final now = DateTime.now();
    final last = _lastFrameFlush;
    if (!force && last != null && now.difference(last) < _frameWindow) return;
    _lastFrameFlush = now;
    final jank = (_slow * 100 / _frames).round();
    _emit(
      'frame',
      'window',
      [
        'wall=${_stamp()}',
        'frames=$_frames',
        'slow=$_slow',
        'jank=$jank%',
        'buildMax=${_buildMax.toStringAsFixed(1)}ms',
        'rasterMax=${_rasterMax.toStringAsFixed(1)}ms',
        'at=$_lastLabel',
      ].join(' '),
    );
    _frames = 0;
    _slow = 0;
    _buildMax = 0;
    _rasterMax = 0;
  }

  static void _emit(String kind, String label, String detail) {
    final line = [
      '$_now',
      kind,
      _csv(label),
      '${ProcessInfo.currentRss ~/ (1024 * 1024)}',
      '${ProcessInfo.maxRss ~/ (1024 * 1024)}',
      _csv(detail),
    ].join(',');
    final handle = _handle;
    if (handle == null) {
      // 檔案還沒開（initialize 之前）：先緩衝，避免丟掉最早的啟動行。
      if (_pending.length < 500) _pending.add(line);
      return;
    }
    _append(line);
  }

  static void _append(String line) {
    final handle = _handle;
    if (handle == null) return;
    if (_bytes > _maxBytes && !_rotate()) return;
    final text = '$line\n';
    try {
      handle.writeStringSync(text);
      handle.flushSync();
      _bytes += text.length;
    } catch (_) {
      // 寫入失敗（磁碟滿／被刪）不能拖垮 App。
    }
  }

  static void _openSync(Directory directory) {
    _directory = directory;
    final path = '${directory.path}${Platform.pathSeparator}$_fileName';
    final file = File(path);
    if (file.existsSync() && file.lengthSync() > _maxBytes) {
      final old = File(
        '${directory.path}${Platform.pathSeparator}$_oldFileName',
      );
      if (old.existsSync()) old.deleteSync();
      file.renameSync(old.path);
    }
    _handle = file.openSync(mode: FileMode.append);
    _bytes = file.existsSync() ? file.lengthSync() : 0;
    if (_bytes == 0) {
      _append(_csvHeader);
    } else {
      // perf.log 會跨多次啟動累積，`ms` 每輪都從行程起點重新算；插一列
      // 分界，才不會把上一輪的尾段誤讀成「這一輪倒著跑」。
      _append('$_now,session,,,,wall=${_stamp()}');
    }
    for (final line in _pending) {
      _append(line);
    }
    _pending.clear();
  }

  static bool _rotate() {
    final directory = _directory;
    final handle = _handle;
    if (directory == null || handle == null) return false;
    final path = '${directory.path}${Platform.pathSeparator}$_fileName';
    try {
      handle.closeSync();
      final old = File(
        '${directory.path}${Platform.pathSeparator}$_oldFileName',
      );
      if (old.existsSync()) old.deleteSync();
      File(path).renameSync(old.path);
      _handle = File(path).openSync(mode: FileMode.append);
      _bytes = 0;
      _append(_csvHeader);
      _append('$_now,rotate,,,,cap=${_maxBytes ~/ 1024}KB');
      return true;
    } catch (_) {
      try {
        _handle = File(path).openSync(mode: FileMode.append);
      } catch (_) {
        _handle = null;
      }
      return false;
    }
  }

  /// 清空磁碟上的 perf.log（含輪替舊檔），仍在本輪繼續寫。回傳釋放位元組。
  static Future<int> clear() async {
    if (!_enabled || !_started) return 0;
    final directory = _directory;
    if (directory == null) return 0;
    var freed = 0;
    for (final name in [_fileName, _oldFileName]) {
      try {
        final file = File('${directory.path}${Platform.pathSeparator}$name');
        if (await file.exists()) freed += await file.length();
      } catch (_) {}
    }
    try {
      _handle?.truncateSync(0);
      _handle?.setPositionSync(0);
      _bytes = 0;
      _append(_csvHeader);
    } catch (_) {}
    try {
      final old = File(
        '${directory.path}${Platform.pathSeparator}$_oldFileName',
      );
      if (old.existsSync()) old.deleteSync();
    } catch (_) {}
    return freed;
  }

  static String _stamp() {
    final now = DateTime.now();
    String two(int value) => value.toString().padLeft(2, '0');
    String three(int value) => value.toString().padLeft(3, '0');
    return '${two(now.hour)}:${two(now.minute)}:${two(now.second)}'
        '.${three(now.millisecond)}';
  }

  /// 讀取 perf.log 最後 [maxLines] 行（含上一輪的 `.1`），供 App 內查看。
  /// 未啟用或檔案不存在時回空字串。
  static Future<String> tail({int maxLines = 200}) async {
    if (!_enabled || !_started) return '';
    final directory = _directory;
    if (directory == null) return '';
    try {
      final lines = <String>[];
      for (final name in [_oldFileName, _fileName]) {
        final file = File('${directory.path}${Platform.pathSeparator}$name');
        if (!await file.exists()) continue;
        lines.addAll(await file.readAsLines());
      }
      if (lines.isEmpty) return '';
      // 只留一份表頭，跨兩份檔案拼接時才不會中間又插一列。
      final header = lines.firstWhere(
        (line) => line.startsWith('ms,'),
        orElse: () => '',
      );
      final body = lines.where((line) => !line.startsWith('ms,')).toList();
      if (body.length <= maxLines) {
        return [if (header.isNotEmpty) header, ...body].join('\n');
      }
      return [
        if (header.isNotEmpty) header,
        '...(省略 ${body.length - maxLines} 行)',
        ...body.sublist(body.length - maxLines),
      ].join('\n');
    } catch (_) {
      return '';
    }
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

  @visibleForTesting
  static void debugStart(Directory directory) {
    _started = true;
    _clock
      ..reset()
      ..start();
    _pending.clear();
    _bytes = 0;
    _frames = 0;
    _slow = 0;
    _buildMax = 0;
    _rasterMax = 0;
    _lastMarkMs = null;
    _lastFrameFlush = null;
    _lastLabel = 'launch';
    _procOffsetMs = 0;
    _openSync(directory);
    _ready = true;
  }

  @visibleForTesting
  static void debugClose() {
    try {
      _handle?.closeSync();
    } catch (_) {}
    _handle = null;
    _directory = null;
    _ready = false;
    _started = false;
    _bytes = 0;
    _pending.clear();
    if (_clock.isRunning) _clock.stop();
  }

  @visibleForTesting
  static void debugFeedFrame({
    required double buildMs,
    required double rasterMs,
  }) => _feedFrame(buildMs, rasterMs);

  @visibleForTesting
  static void debugFlushFrames() => _maybeFlushFrames(force: true);

  @visibleForTesting
  static void debugSetCap(int bytes) => _maxBytes = bytes;

  @visibleForTesting
  static void debugResetCap() => _maxBytes = 2 * 1024 * 1024;
}
