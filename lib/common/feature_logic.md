# common 模块说明

> 最后核对：`lib/common/app_nav.dart`、`lib/common/text_patterns.dart`。

## 职责

存放跨模块共享的最小公共设施，避免各模块互相依赖。

## 文件

- `app_nav.dart`：全局 `navigatorKey`。`main.dart` 的 `MaterialApp` 挂载它；
  通知栏「打开下载管理」等脱离页面上下文的入口通过它取 rootContext。
- `text_patterns.dart`：热点路径上复用的已编译 `RegExp`（空白折叠、经文
  work id、卷内文件号、引文行号、HTML 标签等）。只构造一次，供 reader、
  search、dictionary 等模块共享，不要在循环里重新 `new RegExp`。
- `perf_diagnostics.dart`：日志统一开关 `PerfDiagnostics.enabled`，**只由
  `const` 值决定**（`kDebugMode || bool.fromEnvironment('BENCHMARK_LOGS')`）。
  debug 一律 true；release 要用 `--dart-define=BENCHMARK_LOGS=true` 另外打
  一支诊断包。**启动/性能问题必须在 release 上量**：debug 包带 79.7MB
  `kernel_blob.bin`（JIT），比 release 慢 4 倍以上，在 debug 上追启动耗时会
  追到假象。所有日志类（`AppLog`/`PerfLog`）的开关都走它，不要再写 `kDebugMode`。
  **不要**把这个开关改成含可变量的 getter（例如「标记档存在与否」）：AOT 就
  无法判死 `enabled == false`，整套日志字符串会留在正式包里——实测有/无旗标
  的 APK 位元组完全相同（52,307,238 bytes），等於白背代码。改成 const 后
  正式包反而是 49.59MB / `libapp.so` 9,634,396，日志字符串计数为 0。
- `app_log.dart`：日志。写 `files/logs/app.log`（事件）与
  `memory.log`（5 秒一列的 CSV 记忆体时间线）；`traced` / `tracedSync`
  包住模块入口做呼叫统计，编号表 `AppLog.callCodes`。关掉时全部空转。
- `perf_log.dart`：速度时间线 `files/logs/perf.log`（`ms,kind,label,
  rss_mb,peak_mb,detail`）。`PerfLog.start()` 在 `main()` 第一行呼叫，`ms`
  从**行程启动**起算，所以 `launch` 一列就是白屏时长；`mark()` / `measure()`
  记启动与搜寻节点，`trackFrames()` 每秒汇总一次 build/raster 帧耗时，另有
  `probe.loop` 事件循环延迟探针。`procOffset` / `nativeFirstFrame` 两列由
  原生 `XuefoApplication` + `FlutterUiDisplayListener` 提供，用来量
  「引擎加载」与「引擎首帧」。栏位判读见 `docs/debug_logs.md` 第五节。

## 注意

- 本模块不 import 任何业务模块，保持叶子依赖。
