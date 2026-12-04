import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart' hide Text;
import 'package:flutter_localizations/flutter_localizations.dart';

import 'common/app_log.dart';
import 'common/app_nav.dart';
import 'common/dila_http_client.dart';
import 'common/perf_diagnostics.dart';
import 'common/perf_log.dart';
import 'dictionary/fodict_download_manager.dart';
import 'download/catalog_cache.dart';
import 'download/catalog_store.dart';
import 'download/download_manager.dart';
import 'download/download_notifications.dart';
import 'download/download_status_ui.dart';
import 'download/update_manager.dart';
import 'home/home_page.dart';
import 'mirror/mirror_importer.dart';
import 'mirror/mirror_storage.dart';
import 'scripture/cache.dart';
import 'scripture/index_update_notification.dart';
import 'scripture/index_update_service.dart';
import 'search/conversion.dart';
import 'search/offline_preference.dart';
import 'settings/display_settings.dart';
import 'settings/display_settings_ui.dart';
import 'widgets/display_text.dart';

export 'scripture/cache.dart';
export 'scripture/index_update_service.dart';
export 'scripture/index_update_status.dart';
export 'scripture/models.dart';
export 'scripture/parser.dart';
export 'search/conversion.dart';
export 'search/goto.dart';
export 'settings/display_settings.dart';
export 'about/about_dialog.dart';
export 'ai/ai_search_page.dart';
export 'app_update/app_update.dart';
export 'common/app_nav.dart';
export 'common/cbeta_http_client.dart';
export 'common/text_patterns.dart';
export 'dictionary/dictionary_sticky_headers.dart';
export 'download/download_status_ui.dart';
export 'home/home_page.dart';
export 'reader/reader_citations.dart';
export 'reader/reader_layout.dart';
export 'reader/reader_page.dart';
export 'reader/reader_store.dart';
export 'search/full_text_search_page.dart';
export 'search/offline_preference.dart';
export 'search/passage_resolver.dart';
export 'search/search_api.dart';
export 'settings/display_settings_ui.dart';
export 'widgets/result_widgets.dart';
export 'work_picker/creator_collation.dart';
export 'work_picker/work_picker_page.dart';

Future<void> main() async {
  // 日誌開關是**編譯期常數**（`PerfDiagnostics.enabled`）：正式 release 包裡
  // 整套日誌程式碼會被 AOT 連同字串一起移除，零體積、零啟動成本。
  // 要量啟動耗時就打一支帶旗標的包（見 `common/perf_diagnostics.dart`）。
  //
  // 白屏時間幾乎都在 Dart 起跑之前：`start()` 只開一個 Stopwatch，並從
  // `/proc/self/stat` 算出「行程已跑多久」，所以第一行 `launch` 的 ms
  // 就是真正的白屏時長，不是 Dart main 之後的相對時間。
  PerfLog.start();
  PerfLog.mark('launch');
  WidgetsFlutterBinding.ensureInitialized();
  PerfLog.mark('binding');
  await AppLog.initialize();
  AppLog.installDebugPrintCapture();
  PerfLog.mark('logging');
  await PerfLog.initialize();
  // 原生側的進程啟動時刻：fire-and-forget，**不能 await**。
  // 實測在 runApp 之前 await 這個 MethodChannel 會白卡 4.4 秒（平台訊息要等
  // 引擎就緒才回應）。拿到值才補寫一列 `procOffset`，拿不到就算了。
  PerfLog.loadNativeProcessOffset();
  PerfLog.trackFrames();
  ui.PlatformDispatcher.instance.onError = (error, stack) {
    AppLog.error('[uncaught]', error, stack);
    return false;
  };
  if (PerfDiagnostics.enabled) {
    // 建置/佈局例外會走 FlutterError，不經過 SEARCH_DIAG；這裡補一行統一前綴，
    // 讓 adb logcat 只需過濾一個標記就能同時看到搜尋狀態與框架錯誤。
    // 用 `PerfDiagnostics.enabled`（不是 `kDebugMode`）：診斷版 release 包也要
    // 能記錄框架錯誤；正式包此值為 const false，整塊被 AOT 移除，onError 行為不變。
    var overflowDetailsLogged = 0;
    FlutterError.onError = (details) {
      final message = details.exceptionAsString();
      AppLog.error(
        '[flutter-error] $message',
        details.exception,
        details.stack,
      );
      debugPrint('SEARCH_DIAG flutter-error $message');
      // RenderFlex 溢出只報「某處溢出」，沒有 widget 鏈就找不到來源；
      // 每場除錯只留前兩筆完整診斷（截斷 3000 字），避免灌爆 app.log。
      if (message.contains('overflowed by') && overflowDetailsLogged < 2) {
        overflowDetailsLogged++;
        final detail = details.toString();
        AppLog.error(
          '[flutter-error:detail] '
          '${detail.length > 3000 ? detail.substring(0, 3000) : detail}',
          details.exception,
          details.stack,
        );
      }
      FlutterError.presentError(details);
    };
  }
  AppLog.info(
    '[app] main start ${AppLog.memory()} log=${AppLog.filePath ?? 'unavailable'}',
  );
  // 首帧只等「畫面需要的东西」：凭证书、显示设定。其余都在 runApp 之后再补。
  // perf.log 实测：converter 762ms、downloadManager 4530ms 都串在这里，而
  // 它们没有一个会改变首帧长什么样（首页要等用户输入才搜索）。
  // 简繁表只在「显示文字时」才用到；未加载时 `toTraditionalDisplay` 原样
  // 返回输入，所以首帧不会因为缺表而显示错误。
  await PerfLog.measure('trust', installDilaTrust);
  await PerfLog.measure('settings', scriptureDisplaySettings.load);
  // 首頁的「離線／聯網」按鈕狀態直接讀這兩個全域值，所以留在首幀前。
  // 它只是一次 SharedPreferences 讀取，比搬家省下的風險划算。
  await PerfLog.measure('offlineMode', loadOfflineMode);
  CatalogCache.instance.localFileLoader = catalogStore.read;
  // 通知栏点击的 MethodChannel handler 注册是同步、零成本的，必须留在
  // runApp **之前**：否则延后初始化那几秒内用户点「正在下载」通知，
  // 事件会因为 handler 还没挂上而丢（`_consumePendingDownloadManagerRequest`
  // 只兜冷启动的 pending，兜不住运行中点击）。`onOpenDownloadManager`
  // 回调用到 navigatorKey，但那是触发时才读，注册时不需要 context。
  downloadNotifications
    ..initialize()
    ..onOpenDownloadManager = _openDownloadManagerFromNotification;
  AppLog.info('[app] first-frame deps ready ${AppLog.memory()}');
  PerfLog.mark('firstFrameDeps');
  // runApp 是同步的：它末尾的 `scheduleWarmUpFrame()` 會建構＋佈局＋繪製第一幀，
  // 這段時間主執行緒被完全占住（`lockEvents`），所以 `runApp` 這行本身可能就吃掉
  // 好幾秒。把「進入 runApp」與「runApp 返回」分開標記，才能看出是它慢還是
  // 之後的引擎 rastar 慢。
  PerfLog.mark('runApp.enter');
  runApp(const CbetaSearchApp());
  PerfLog.mark('runApp');
  // 首幀前的主 isolate 探針：runApp 只是把 widget 樹交出去，真正的首幀
  // （`firstFrame`）要等引擎排到。低端機上這段曾實測 8.1 秒（`runApp` 1554ms
  // → `firstFrame` 10705ms），而首幀那幀 `buildMax=0.0ms`——不是 Flutter 在
  // 建 frame。下面兩個探針把這段拆開：
  //   microtask → 微任務能否立刻跑（同步工作有沒堵住事件循環）
  //   zeroTimer → 0ms timer 的排程延遲
  // 只在 `PerfDiagnostics.enabled`（debug 或帶 BENCHMARK_LOGS 的 release）時才跑。
  if (PerfDiagnostics.enabled) _probeFirstFrameGap();
  if (PerfDiagnostics.enabled) _markFirstFrame();
  // 原生首幀時刻（和 Dart 的 `firstFrame` 對照，分辨引擎慢還是合成器慢）。
  if (PerfDiagnostics.enabled) PerfLog.loadNativeFirstFrame();
  // 以下都不影响首帧，让出主线程后再跑；首页与各页面自己也会按需 load，
  // 這裡只是把「還沒人點」的工作提前鋪好，避免第一次操作時才等。
  _servicesReady = _initializeDeferredServices();
  unawaited(_servicesReady);

  if (PerfDiagnostics.enabled) {
    // 啟動後自動匯出一次：若上一輪在解壓時被殺，這次啟動已把崩潰的
    // memory.log 輪替成 .1，匯出後不必手動點按鈕也能直接 adb pull。
    //
    // 閘門必須是 `PerfDiagnostics.enabled` 而不是 `kDebugMode`：診斷版
    // release 包用 `run-as` 拉私有目錄會被拒絕（not debuggable），公有
    // Download 匯出是它**唯一**的取回路徑。
    unawaited(
      Future<void>.delayed(const Duration(seconds: 2), autoExportDebugLogs),
    );
  }
  unawaited(_consumePendingDownloadManagerRequest());
  unawaited(_startBackgroundIndexUpdate());
}

/// 延後初始化的完成信號。背景索引更新必須等它——`needsUpdate` 在
/// `IndexUpdateService.initialize()` 之前恆為 false，不等的話這條路會永遠
/// 不啟動（改成延後初始化前，它是靠 `main()` 裡的 `await` 保證的順序）。
Future<void> _servicesReady = Future<void>.value();

/// 首帧之后才做的初始化（顺序无关，全部并行）。
///
/// 这些都不影响「能不能看懂第一屏」，串在 `main()` 里只会把白屏时间加长。
/// 每一步仍用 `PerfLog.measure` 单独计时，`perf.log` 里能看出哪一步慢。
/// 失败只记日志，不阻塞其他步骤——和原本串行 `await` 的容错一致。
Future<void> _initializeDeferredServices() async {
  // 這個 0ms timer 會一直等到 warm-up frame 結束才輪到（`runApp` 內的
  // `lockEvents` 鎖住事件循環直到首幀畫完），所以它的 `took=` 就是
  // 「主執行緒被首幀佔用了多久」——不是這段程式碼本身慢，數字很常是幾秒。
  await PerfLog.measure('idle', () => Future<void>.delayed(Duration.zero));
  await Future.wait([
    // 简繁表只影响「显示出来的字」，不影响首帧结构；延后加载后第一次
    // 显示文字仍是原文（`toTraditionalDisplay` 在映射为空时原样返回），
    // 加载完下一次重建就正常转换。
    PerfLog.measure(
      'converter',
      SimplifiedTraditionalConverter.load,
    ).catchError((_) {}),
    PerfLog.measure(
      'downloadManager',
      downloadManager.initialize,
    ).catchError((_) {}),
    PerfLog.measure(
      'updateManager',
      updateManager.initialize,
    ).catchError((_) {}),
    PerfLog.measure(
      'fodictDownload',
      fodictDownloadManager.initialize,
    ).catchError((_) {}),
    PerfLog.measure(
      'mirrorImporter',
      mirrorImporter.initialize,
    ).catchError((_) {}),
    PerfLog.measure(
      'indexUpdate',
      indexUpdateService.initialize,
    ).catchError((_) {}),
    // 離線模式：预热經卷清單。有 `.refs_manifest` 时只是读一个小文件（几十 ms）；
    // 没有（首装／下载过／匯入过）才扫一次目录并补写清单，之后永远不用再扫。
    // 放在启动空档跑，免得第一次搜索排在按鈕后面乾等（perf.log
    // `search.dispatch → search.firstResult` 曾 2.8s）。`listRefs()` 内部会去重，
    // 预热未完就开始搜时共用同一个 future。
    if (offlineMode)
      PerfLog.measure(
        'refsWarm',
        scriptureVolumeStore.listRefs,
      ).catchError((_) => <ScriptureVolumeRef>[]),
  ]);
  indexUpdateService.isBusy = () =>
      downloadManager.isDownloading ||
      updateManager.isUpdating ||
      mirrorImporter.isImporting;
  indexUpdateNotification.otherTaskActive = () =>
      downloadManager.isDownloading ||
      updateManager.isUpdating ||
      mirrorImporter.isImporting;
  indexUpdateNotification.initialize();
  AppLog.info('[app] services initialized ${AppLog.memory()}');
  PerfLog.mark('services');
}

/// debug 專用：把 `runApp → firstFrame` 這段黑箱拆成可量測的節點。
///
/// 2026-11-28 低端機日誌：`runApp=1554ms`、`firstFrame=10705ms`，中間 9.1 秒
/// 完全沒有 frame，首幀 `buildMax=0.0ms`。原因是 `runApp()` 末尾會同步呼叫
/// `scheduleWarmUpFrame()`，它用 `lockEvents` 把事件循環鎖到第一幀畫完，
/// 而 warm-up frame **不計入 `FrameTiming`**——所以 `frame` 行看到的
/// `buildMax=0.0ms` 是第二幀，誤導性極強。
///
/// 下面幾個探針把這段拆開：微任務／0ms timer 的延遲代表事件循環被鎖多久，
/// `runApp.returned` 代表 `runApp` 本體佔用主執行緒的時間。
/// 全部寫進 `perf.log`（`kind=probe`），release 不執行。
void _probeFirstFrameGap() {
  // 1) 微任務：如果連 microtask 都要等，代表事件循環被同步工作佔住。
  scheduleMicrotask(() {
    PerfLog.mark('probe.microtask');
  });
  // 2) 0ms timer：排程延遲就是「事件循環有多忙」。
  Timer(Duration.zero, () {
    PerfLog.mark('probe.zeroTimer');
  });
}

/// debug 專用：記下「白屏真正結束」的時間點。
///
/// `runApp` 只代表 widget 樹交出去；[waitUntilFirstFrameRasterized] 要等
/// 第一幀 raster 完成、真的上了螢幕才回報，是最接近使用者眼中「開好了」
/// 的節點。低端機的白屏十秒就落在 `launch → firstFrame` 這段。
void _markFirstFrame() {
  final binding = WidgetsBinding.instance;
  if (binding.firstFrameRasterized) {
    PerfLog.mark('firstFrame');
    return;
  }
  binding.waitUntilFirstFrameRasterized.then((_) {
    PerfLog.mark('firstFrame');
  });
}

/// 把日誌自動寫到公有 `Download/xuefo_logs/`；失敗不影響 App。
///
/// 開關同 `PerfDiagnostics.enabled`：診斷版 release（`BENCHMARK_LOGS=true`）
/// 也必須能匯出——那種包 `run-as` 不可用，公有目錄是唯一取回路徑。
Future<void> autoExportDebugLogs() async {
  if (!PerfDiagnostics.enabled) return;
  try {
    final saved = await MirrorStorage.exportDebugLogToDownloads();
    if (saved != null) AppLog.info('[app] logs auto-exported: $saved');
  } catch (error) {
    AppLog.info('[app] logs auto-export failed: $error');
  }
}

/// APP 升級後若索引版本落後，等第一幀畫完再在背景重建，避免拖慢啟動。
Future<void> _startBackgroundIndexUpdate() async {
  // `needsUpdate` 要等 IndexUpdateService 初始化後才有意義；延後初始化的
  // 完成點就是它。少了這一行，背景索引更新會在 needsUpdate 尚為 false 時
  // 判斷成「不需要更新」而直接結束。
  await _servicesReady;
  if (!indexUpdateService.needsUpdate) return;
  await Future<void>.delayed(const Duration(seconds: 2));
  final started = await indexUpdateService.startIfNeeded();
  if (!started) return;
  final context = navigatorKey.currentContext;
  if (context == null || !context.mounted) return;
  ScaffoldMessenger.maybeOf(context)?.showSnackBar(
    SnackBar(
      content: Text('正在背景更新搜尋索引，完成後離線全文搜尋會自動使用新索引'),
      action: SnackBarAction(
        label: displayText('查看'),
        onPressed: _openDownloadManagerFromNotification,
      ),
    ),
  );
}

Future<void> _consumePendingDownloadManagerRequest() async {
  if (await downloadNotifications.consumePendingOpenRequest()) {
    _openDownloadManagerFromNotification();
  }
}

void _openDownloadManagerFromNotification() {
  final context = navigatorKey.currentContext;
  if (context != null) {
    unawaited(showDownloadStatusPanel(context));
    return;
  }
  WidgetsBinding.instance.addPostFrameCallback((_) {
    final readyContext = navigatorKey.currentContext;
    if (readyContext != null) {
      unawaited(showDownloadStatusPanel(readyContext));
    }
  });
}

class CbetaSearchApp extends StatefulWidget {
  const CbetaSearchApp({super.key, this.indexUpdateService});

  final IndexUpdateService? indexUpdateService;

  @override
  State<CbetaSearchApp> createState() => _CbetaSearchAppState();
}

class _CbetaSearchAppState extends State<CbetaSearchApp>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    scriptureDisplaySettings.setPlatformDark(
      WidgetsBinding.instance.platformDispatcher.platformBrightness ==
          Brightness.dark,
    );
    // 简繁表在首帧之后才加载完成（见 `_initializeDeferredServices`）。
    // 就绪时重建一次，让已显示的原文换成转换后的字。
    SimplifiedTraditionalConverter.ready.addListener(_onConverterReady);
  }

  void _onConverterReady() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    SimplifiedTraditionalConverter.ready.removeListener(_onConverterReady);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangePlatformBrightness() {
    scriptureDisplaySettings.setPlatformDark(
      WidgetsBinding.instance.platformDispatcher.platformBrightness ==
          Brightness.dark,
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      AppLog.op('app.pause');
      // 退到背景時刷新公有日誌，讓 memory.log 的操作軌跡可直接 adb pull。
      unawaited(autoExportDebugLogs());
    } else if (state == AppLifecycleState.resumed) {
      AppLog.op('app.resume');
    }
  }

  @override
  Widget build(BuildContext context) {
    const green = Color(0xFF176B67);

    return AnimatedBuilder(
      animation: scriptureDisplaySettings,
      builder: (context, _) {
        final settings = scriptureDisplaySettings;
        final colors =
            ColorScheme.fromSeed(
              seedColor: green,
              brightness: settings.isDark ? Brightness.dark : Brightness.light,
            ).copyWith(
              surface: settings.surfaceColor,
              onSurface: settings.textColor,
            );
        return ScriptDisplayScope(
          notifier: settings,
          child: MaterialApp(
            navigatorKey: navigatorKey,
            debugShowCheckedModeBanner: false,
            title: 'Fodian 經文搜尋',
            locale: const Locale('zh', 'TW'),
            supportedLocales: const [Locale('zh', 'TW')],
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            theme: ThemeData(
              useMaterial3: true,
              colorScheme: colors,
              scaffoldBackgroundColor: settings.backgroundColor,
              appBarTheme: AppBarTheme(
                backgroundColor: settings.surfaceColor,
                foregroundColor: settings.textColor,
                surfaceTintColor: Colors.transparent,
              ),
              cardTheme: CardThemeData(
                color: settings.surfaceColor,
                surfaceTintColor: Colors.transparent,
                elevation: 0,
                margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              ),
              expansionTileTheme: ExpansionTileThemeData(
                backgroundColor: settings.surfaceColor,
                collapsedBackgroundColor: settings.surfaceColor,
                iconColor: settings.textColor,
                textColor: settings.textColor,
              ),
              drawerTheme: DrawerThemeData(
                backgroundColor: settings.surfaceColor,
              ),
              navigationDrawerTheme: NavigationDrawerThemeData(
                backgroundColor: settings.surfaceColor,
                surfaceTintColor: Colors.transparent,
              ),
              snackBarTheme: SnackBarThemeData(
                backgroundColor: settings.surfaceColor,
                contentTextStyle: TextStyle(color: settings.textColor),
                actionTextColor: green,
              ),
              inputDecorationTheme: const InputDecorationTheme(
                hintStyle: TextStyle(color: Color(0xFF84918D)),
              ),
              dialogTheme: DialogThemeData(
                backgroundColor: settings.backgroundColor,
                surfaceTintColor: Colors.transparent,
              ),
              bottomSheetTheme: BottomSheetThemeData(
                backgroundColor: settings.backgroundColor,
                surfaceTintColor: Colors.transparent,
              ),
            ),
            home: ScriptureSearchPage(
              indexUpdateService: widget.indexUpdateService,
            ),
          ),
        );
      },
    );
  }
}
