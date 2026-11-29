package io.gitee.undclouds.cbeta

import android.app.Application

/**
 * 記錄進程啟動時刻，供啟動耗時診斷使用。
 *
 * 低端機白屏十秒幾乎都在「進程啟動 → Dart main() 開始跑」這段：引擎載入
 * `libflutter.so`（debug 31MB）與 `libicu_capi.so`（20MB）、dex 驗證、
 * `FlutterActivity` 初始化。Dart 側的 `perf.log` 從 `main()` 才起算，
 * 完全看不到這段，`PerfLog` 讀 `/proc/self/stat` 在某些設備上也失敗
 * （日誌裡 `procOffset=0ms`）。
 *
 * [Application.onCreate] 是 Java 側最早的可靠鉤子（比任何 Activity 都早），
 * 在這裡記下 `SystemClock.elapsedRealtime()`，Dart 之後透過 MethodChannel
 * 取回，兩者相減就是「原生啟動 + 引擎初始化」的實測時長。
 *
 * 只是一個 static long，release 也照記（成本可忽略），但只有 debug 的日誌
 * 會讀它。
 */
class XuefoApplication : Application() {
    companion object {
        /**
         * 進程啟動到 [onCreate] 的近似起點（`elapsedRealtime`，含深度睡眠）。
         * 0 表示尚未初始化。
         */
        @Volatile
        var processStartElapsedRealtime: Long = 0
            private set
    }

    override fun onCreate() {
        // 必須在 super.onCreate() 之前記：super 會建立整個 Application 環境。
        processStartElapsedRealtime = android.os.SystemClock.elapsedRealtime()
        super.onCreate()
    }
}