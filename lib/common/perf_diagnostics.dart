import 'package:flutter/foundation.dart';

/// 日誌與診斷的統一開關。
///
/// ## 為什麼需要這個開關
///
/// release 包原本完全不寫日誌，但「啟動慢」這類問題**必須在 release 上量才
/// 準**：debug 包帶著 79.7 MB 的 `kernel_blob.bin`（Dart JIT 位元組碼），冷啟動
/// 要走完整個 JIT 流程，實測白屏 14.6 秒，而 release 只要 2~3 秒。也就是說，
/// 在 debug 包上追啟動耗時，追的其實是 debug 的假象。
///
/// ## 編譯期單一判斷，避免體積與啟動成本
///
/// **這個開關必須只由 `const` 值決定。** 一旦把可變狀態（例如「有沒有標記檔」
/// 的 bool）混進來，Dart AOT 就無法證明 `enabled == false`，所有日誌分支、
/// 日誌字串、CSV 表頭都會被保留在 `libapp.so` 裡——實測這樣做的版本和不加
/// 日誌的版本**位元組完全相同**（都 52,307,238 bytes），卻讓每個啟動節點
/// 多一次方法呼叫與分支判斷。
///
/// 所以：
/// - `BENCHMARK_LOGS` 是**編譯期常數**（`bool.fromEnvironment`），打進包裡就是
///   固定值。關閉時整個日誌程式碼被 AOT 判死並移除，release 使用者拿到的包
///   和不加日誌功能前一樣小、一樣快。
/// - 要診斷就**另外打一支**帶旗標的包：
///   ```bash
///   flutter build apk --release --dart-define=BENCHMARK_LOGS=true
///   ```
///   這支包才有日誌；正式包永遠沒有。
///
/// 早期版本還提供「執行期標記檔」開關（`files/logs/.enable-release-logs`），
/// 已移除：它需要可變狀態，代價是正式包永遠背著整套日誌程式碼，換來的只是
/// 「不必重打包」——而這個專案的診斷包本來就要另外安裝，重打包沒有額外成本。
class PerfDiagnostics {
  PerfDiagnostics._();

  /// 編譯期旗標：`--dart-define=BENCHMARK_LOGS=true`。
  ///
  /// 必須是 `const`，見類別註釋；少了它就會失去 tree-shaking。
  static const bool _compileTimeFlag = bool.fromEnvironment('BENCHMARK_LOGS');

  /// 是否要寫日誌。
  ///
  /// **只由編譯期常數與 `kDebugMode` 決定**，不含任何可變狀態，AOT 才能在
  /// 正式包里把整個日誌分支連同字串一起移除。
  static const bool enabled = kDebugMode || (!kIsWeb && _compileTimeFlag);
}
