package io.gitee.undclouds.cbeta

import android.Manifest
import android.app.PendingIntent
import android.content.ClipData
import android.content.ContentUris
import android.content.ContentValues
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageInstaller
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.StatFs
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.provider.Settings
import android.util.Log
import androidx.annotation.RequiresApi
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.renderer.FlutterUiDisplayListener
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private val channelName = "xuefo/app_updater"
    private val downloadChannelName = "xuefo/download_notifications"
    private val lifecycleChannelName = "xuefo/app_lifecycle"
    private val mirrorStorageChannelName = "xuefo/mirror_storage"
    private val startupChannelName = "xuefo/startup"
    private var downloadChannel: MethodChannel? = null
    private var pendingOpenDownloadManager = false
    private val mirrorIoExecutor = Executors.newSingleThreadExecutor()
    private var pendingPickZipResult: MethodChannel.Result? = null
    private var crashLoggerInstalled = false

    /**
     * 原生側看到的第一幀時刻（相對進程啟動的毫秒）。0 表示還沒到。
     *
     * 來源是 Flutter 的 `FlutterActivity` 首幀回調——engine 認為首幀可以上屏時
     * 就記，比 Dart 的 `FrameTiming` 更貼近「引擎結束工作」的時刻。和 Dart 的
     * `firstFrame` 對照，能分辨「引擎早就好、在等 Android 合成器」還是
     * 「引擎本身就慢」。
     */
    @Volatile
    private var nativeFirstFrameMs: Long = 0

    /** 只有 debug 安裝包才寫 native_crash.log。 */
    private val isDebugBuild: Boolean
        get() = (applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0

    private companion object {
        const val REQUEST_PICK_ZIP = 0x5A31
        const val LOCAL_IMPORT_ZIP = "local_import.zip"
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        if (isDebugBuild) installCrashLogger()
        // 原生側首幀：`FlutterUiDisplayListener` 在 engine 認為畫面可以顯示時
        // 觸發（比 Dart `FrameTiming` 更接近「引擎結束工作」）。和 Dart 的
        // `firstFrame` 對照，能分辨「引擎早就好、在等 Android 合成器」還是
        // 「引擎本身就慢」。
        flutterEngine.renderer.addIsDisplayingFlutterUiListener(
            object : FlutterUiDisplayListener {
                override fun onFlutterUiDisplayed() {
                    val start = XuefoApplication.processStartElapsedRealtime
                    if (nativeFirstFrameMs <= 0 && start > 0) {
                        nativeFirstFrameMs =
                            android.os.SystemClock.elapsedRealtime() - start
                    }
                }

                override fun onFlutterUiNoLongerDisplayed() {}
            },
        )
        // 啟動耗時診斷：`elapsedRealtimeSinceProcessStart` 回傳「進程啟動到現在」
        // 的毫秒數，Dart 側在 main() 最開頭取一次，就是
        // 「引擎載入 + dex 驗證 + FlutterActivity 初始化」這段黑箱時長
        // ——perf.log 從 Dart main() 才開始算，看不到它。
        //
        // `nativeFirstFrame` 是原生側看到的第一幀（Flutter 回報首幀時寫）。
        // 它和 Dart 的 `firstFrame` 對照，能分辨「Flutter 早就畫完但在等
        // Android 合成器」還是「Flutter 自己就很慢」。
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            startupChannelName,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "elapsedRealtimeSinceProcessStart" -> {
                    val start = XuefoApplication.processStartElapsedRealtime
                    result.success(
                        if (start <= 0) {
                            -1L
                        } else {
                            android.os.SystemClock.elapsedRealtime() - start
                        },
                    )
                }
                "nativeFirstFrame" -> {
                    result.success(nativeFirstFrameMs)
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            channelName,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "canInstallPackages" -> {
                    val allowed = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        packageManager.canRequestPackageInstalls()
                    } else {
                        true
                    }
                    result.success(allowed)
                }
                "supportedAbis" -> {
                    result.success(Build.SUPPORTED_ABIS.toList())
                }
                "installedApkPath" -> {
                    // 自身安裝包路徑（/data/app/…/base.apk，world-readable）；
                    // 設定頁「分享安裝包」用它複製成帶版本號的檔名再分享。
                    // 本 App 經 Gitee APK 直裝（非 Play AAB），base.apk 即完整套件。
                    result.success(applicationInfo.sourceDir)
                }
                "openInstallPermissionSettings" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        val intent = Intent(
                            Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                            Uri.parse("package:$packageName"),
                        )
                        startActivity(intent)
                        result.success(true)
                    } else {
                        result.success(false)
                    }
                }
                "installApk" -> {
                    val path = call.argument<String>("path")
                    if (path.isNullOrBlank()) {
                        result.error("invalid_path", "APK 路徑為空", null)
                        return@setMethodCallHandler
                    }
                    try {
                        // 優先使用 ACTION_VIEW，系統會顯示明確的安裝／權限提示。
                        launchInstallerIntent(path)
                        result.success(null)
                    } catch (error: Exception) {
                        try {
                            // 退回 PackageInstaller 工作階段安裝。
                            installWithPackageInstaller(path)
                            result.success(null)
                        } catch (fallbackError: Exception) {
                            result.error(
                                "install_failed",
                                fallbackError.message
                                    ?: error.message
                                    ?: "無法啟動安裝程式",
                                null,
                            )
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
        val notificationChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            downloadChannelName,
        )
        downloadChannel = notificationChannel
        notificationChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "requestPermission" -> {
                    requestNotificationPermission()
                    result.success(null)
                }
                "start" -> dispatchDownloadService(
                    DownloadForegroundService.ACTION_START,
                    call,
                    result,
                )
                "update" -> dispatchDownloadService(
                    DownloadForegroundService.ACTION_UPDATE,
                    call,
                    result,
                )
                "stop" -> dispatchDownloadService(
                    DownloadForegroundService.ACTION_STOP,
                    call,
                    result,
                )
                "consumeOpenDownloadManager" -> {
                    result.success(pendingOpenDownloadManager)
                    pendingOpenDownloadManager = false
                }
                else -> result.notImplemented()
            }
        }
        if (intent?.getBooleanExtra(
                DownloadForegroundService.EXTRA_OPEN_DOWNLOAD_MANAGER,
                false,
            ) == true
        ) {
            intent.removeExtra(DownloadForegroundService.EXTRA_OPEN_DOWNLOAD_MANAGER)
            pendingOpenDownloadManager = true
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            mirrorStorageChannelName,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "getTempDirectory" -> {
                    val directory = File(getExternalFilesDir(null) ?: filesDir, "mirror")
                    if (!directory.exists()) directory.mkdirs()
                    result.success(directory.absolutePath)
                }
                "getFreeBytes" -> {
                    val path = call.argument<String>("path")
                    try {
                        val stat = StatFs(
                            path?.takeIf { it.isNotEmpty() } ?: filesDir.absolutePath,
                        )
                        result.success(stat.availableBytes)
                    } catch (error: Exception) {
                        result.success(-1L)
                    }
                }
                "exportToDownloads" -> {
                    val sourcePath = call.argument<String>("sourcePath")
                    val fileName = call.argument<String>("fileName")
                        ?: "cbeta_html_full.zip"
                    if (sourcePath.isNullOrBlank()) {
                        result.error("invalid_source", "鏡像 ZIP 路徑為空", null)
                    } else {
                        mirrorIoExecutor.execute {
                            try {
                                val location = if (Build.VERSION.SDK_INT >=
                                    Build.VERSION_CODES.Q
                                ) {
                                    exportToDownloads(File(sourcePath), fileName)
                                } else {
                                    null
                                }
                                runOnUiThread { result.success(location) }
                            } catch (error: Exception) {
                                runOnUiThread {
                                    result.error(
                                        "export_failed",
                                        error.message ?: "匯出失敗",
                                        null,
                                    )
                                }
                            }
                        }
                    }
                }
                "publicZipLocation" -> {
                    val fileName = call.argument<String>("fileName")
                        ?: "cbeta_html_full.zip"
                    mirrorIoExecutor.execute {
                        val location = if (Build.VERSION.SDK_INT >=
                            Build.VERSION_CODES.Q
                        ) {
                            publicZipLocation(fileName)
                        } else {
                            null
                        }
                        runOnUiThread { result.success(location) }
                    }
                }
                "copyPublicToPrivate" -> {
                    val destPath = call.argument<String>("destPath")
                    val fileName = call.argument<String>("fileName")
                        ?: "cbeta_html_full.zip"
                    if (destPath.isNullOrBlank()) {
                        result.error("invalid_dest", "目標路徑為空", null)
                    } else {
                        mirrorIoExecutor.execute {
                            val copied = if (Build.VERSION.SDK_INT >=
                                Build.VERSION_CODES.Q
                            ) {
                                copyPublicToPrivate(destPath, fileName)
                            } else {
                                false
                            }
                            runOnUiThread { result.success(copied) }
                        }
                    }
                }
                "pickZip" -> pickZip(result)
                "copyZipToLocal" -> {
                    val uri = call.argument<String>("uri")
                    if (uri.isNullOrBlank()) {
                        result.error("invalid_uri", "未選擇 ZIP 檔案", null)
                    } else {
                        mirrorIoExecutor.execute {
                            try {
                                val path = copyZipToLocal(Uri.parse(uri))
                                runOnUiThread { result.success(path) }
                            } catch (error: Exception) {
                                runOnUiThread {
                                    result.error(
                                        "copy_failed",
                                        error.message ?: "複製 ZIP 失敗",
                                        null,
                                    )
                                }
                            }
                        }
                    }
                }
                "localImportZipPath" -> {
                    val file = File(mirrorDirectory(), LOCAL_IMPORT_ZIP)
                    result.success(
                        if (file.exists() && file.length() > 0) {
                            file.absolutePath
                        } else {
                            null
                        },
                    )
                }
                "exportDebugLogToDownloads" -> {
                    mirrorIoExecutor.execute {
                        try {
                            // 不再限制 Android 10+：9 及以下改寫 App 專屬外部目錄
                            // （見 writeExternalFilesLog）。release 包無法 run-as，
                            // 舊設備又沒有 MediaStore.Downloads，這是唯一取回路徑。
                            val location = exportDebugLogToDownloads()
                            runOnUiThread { result.success(location) }
                        } catch (error: Exception) {
                            runOnUiThread {
                                result.error(
                                    "export_logs_failed",
                                    error.message ?: "匯出日誌失敗",
                                    null,
                                )
                            }
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            lifecycleChannelName,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "moveTaskToBack" -> result.success(moveTaskToBack(true))
                else -> result.notImplemented()
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (!intent.getBooleanExtra(
                DownloadForegroundService.EXTRA_OPEN_DOWNLOAD_MANAGER,
                false,
            )
        ) {
            return
        }
        intent.removeExtra(DownloadForegroundService.EXTRA_OPEN_DOWNLOAD_MANAGER)
        val channel = downloadChannel
        if (channel == null) {
            pendingOpenDownloadManager = true
        } else {
            channel.invokeMethod("openDownloadManager", null)
        }
    }

    /**
     * Java/Kotlin 未捕獲例外寫入與 Dart 日誌相同的目錄，便於一起匯出。
     * 原生 SIGSEGV／OOM 不會經過這裡，只能靠 Dart 日誌的最後一行定位。
     */
    private fun installCrashLogger() {
        if (crashLoggerInstalled) return
        crashLoggerInstalled = true
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, error ->
            try {
                val directory = File(filesDir, "logs")
                directory.mkdirs()
                File(directory, "native_crash.log").appendText(
                    "\n${Date()} thread=${thread.name}\n" +
                        Log.getStackTraceString(error) + "\n",
                )
            } catch (_: Throwable) {}
            previous?.uncaughtException(thread, error)
        }
    }

    private fun mirrorDirectory(): File {
        val directory = File(getExternalFilesDir(null) ?: filesDir, "mirror")
        if (!directory.exists()) directory.mkdirs()
        return directory
    }

    private fun pickZip(result: MethodChannel.Result) {
        if (pendingPickZipResult != null) {
            result.error("picker_busy", "檔案選擇視窗已開啟", null)
            return
        }
        pendingPickZipResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "application/zip"
            // 部分檔案管理員把 ZIP 標成 octet-stream，放寬 MIME 才選得到。
            putExtra(
                Intent.EXTRA_MIME_TYPES,
                arrayOf(
                    "application/zip",
                    "application/x-zip-compressed",
                    "application/octet-stream",
                ),
            )
        }
        try {
            startActivityForResult(intent, REQUEST_PICK_ZIP)
        } catch (error: Exception) {
            pendingPickZipResult = null
            result.error(
                "picker_failed",
                error.message ?: "無法開啟檔案選擇器",
                null,
            )
        }
    }

    override fun onActivityResult(
        requestCode: Int,
        resultCode: Int,
        data: Intent?,
    ) {
        if (requestCode == REQUEST_PICK_ZIP) {
            val pending = pendingPickZipResult
            pendingPickZipResult = null
            val uri = data?.data
            if (resultCode == RESULT_OK && uri != null) {
                pending?.success(uri.toString())
            } else {
                pending?.success(null)
            }
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    /**
     * 把使用者選取的全量 ZIP 複製到 App 專屬目錄，供 debug 匯入直接解壓；
     * 目標檔名固定，重開 App 後仍可「重新匯入上次的 ZIP」。
     */
    private fun copyZipToLocal(uri: Uri): String {
        val directory = mirrorDirectory()
        val target = File(directory, LOCAL_IMPORT_ZIP)
        val temp = File(directory, "$LOCAL_IMPORT_ZIP.part")
        temp.delete()

        val sourceSize = contentResolver.query(
            uri,
            arrayOf(OpenableColumns.SIZE),
            null,
            null,
            null,
        )?.use { cursor ->
            if (cursor.moveToFirst() && !cursor.isNull(0)) {
                cursor.getLong(0)
            } else {
                -1L
            }
        } ?: -1L
        if (sourceSize > 0) {
            val available = StatFs(directory.absolutePath).availableBytes
            if (available < sourceSize + 16L * 1024 * 1024) {
                throw IllegalStateException(
                    "儲存空間不足：需要約 ${sourceSize / (1024 * 1024)} MB",
                )
            }
        }

        try {
            val input = contentResolver.openInputStream(uri)
                ?: throw IllegalStateException("無法讀取 ZIP")
            var copied = 0L
            input.use { source ->
                temp.outputStream().use { out ->
                    copied = source.copyTo(out, 128 * 1024)
                }
            }
            if (copied <= 0) throw IllegalStateException("ZIP 是空檔案")
            if (target.exists() && !target.delete()) {
                throw IllegalStateException("無法覆蓋舊的暫存 ZIP")
            }
            if (!temp.renameTo(target)) {
                throw IllegalStateException("無法寫入暫存 ZIP")
            }
            return target.absolutePath
        } catch (error: Exception) {
            temp.delete()
            throw error
        }
    }

    private val mirrorRelativePath = "${Environment.DIRECTORY_DOWNLOADS}/Fodian/"
    private val logRelativePath = "${Environment.DIRECTORY_DOWNLOADS}/xuefo_logs/"
    private val memoryCsvHeader = "sec,event,phase,works,juans,rss_mb,peak_mb,op,note"

    /**
     * debug 日誌寫到公有 Downloads/xuefo_logs，應用分身無法 run-as／分享失敗時
     * 仍可由檔案管理員取出。簡潔的 memory.log 與詳細的 app.log 分成兩個檔案：
     * `xuefo_memory_log.txt` 與 `xuefo_debug_log.txt`。寫入前清空該目錄舊檔，
     * 避免 MediaStore 自動改名產生 `(1)` 之類的重複檔。
     *
     * `memory.log` 已經是 CSV；`memory.log.1` 可能是舊版 key=value 格式，
     * 這裡一併轉成同一張表，匯出檔只有一個表頭，可直接用表格軟體開啟。
     *
     * **不再限制 Android 10+。** 這台 TRT-AL00 是 Android 8.1／9（API ≤28），
     * 沒有 `MediaStore.Downloads`；若沿用 `@RequiresApi(Q)`，App 在 `main()`
     * 與切背景時的自動匯出會被整段跳過，`Download/xuefo_logs/` 永遠是空的
     * （實測 `adb pull` 拿到的是 shell 的 `run-as ... not debuggable` 錯誤，
     * 不是日誌）。9 及以下改寫 App 專屬外部目錄，見 [saveExported]。
     */
    private fun exportDebugLogToDownloads(): String? {
        val logsDir = File(filesDir, "logs")
        if (!logsDir.exists()) return null
        val appLog = File(logsDir, "app.log")
        val oldLog = File(logsDir, "app.log.1")
        val crashLog = File(logsDir, "native_crash.log")
        val memoryLog = File(logsDir, "memory.log")
        val memoryOldLog = File(logsDir, "memory.log.1")
        val perfLog = File(logsDir, "perf.log")
        val perfOldLog = File(logsDir, "perf.log.1")
        val hasApp = appLog.exists() && appLog.length() > 0
        val hasOld = oldLog.exists() && oldLog.length() > 0
        val hasCrash = crashLog.exists() && crashLog.length() > 0
        val hasMemory = memoryLog.exists() && memoryLog.length() > 0
        val hasMemoryOld = memoryOldLog.exists() && memoryOldLog.length() > 0
        val hasPerf = perfLog.exists() && perfLog.length() > 0
        val hasPerfOld = perfOldLog.exists() && perfOldLog.length() > 0
        if (!hasApp && !hasOld && !hasCrash && !hasMemory &&
            !hasMemoryOld && !hasPerf && !hasPerfOld
        ) {
            return null
        }

        // Android 10+：寫入前先清空該目錄舊檔，避免 MediaStore 自動改名產生
        // `(1)` 之類的重複檔。9 及以下沒有 MediaStore.Downloads（類別本身在
        // API 29 才加入，直接引用會 NoClassDefFoundError），跳過清理，改由
        // writeExternalFilesLog 覆寫同名檔。
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val resolver = contentResolver
            val collection = MediaStore.Downloads.EXTERNAL_CONTENT_URI
            resolver.delete(
                collection,
                "${MediaStore.MediaColumns.RELATIVE_PATH}=?",
                arrayOf(logRelativePath),
            )
        }

        // 兩個檔案總是都產生，即使某一邊沒有內容也寫明原因，
        // 避免使用者以為匯出壞掉或版本不對。
        val memory = StringBuilder()
        if (hasMemoryOld || hasMemory) {
            memory.append(memoryCsvHeader).append('\n')
            if (hasMemoryOld) appendMemoryCsv(memory, memoryOldLog)
            if (hasMemory) appendMemoryCsv(memory, memoryLog)
        } else {
            memory.append("（memory.log 不存在：這版 App 一啟動就會建立，請確認安裝的是最新 debug APK）\n")
        }

        val debug = StringBuilder()
        if (hasOld) {
            debug.append("===== app.log.1 (tail) =====\n")
            appendTail(debug, oldLog, 1500)
            debug.append('\n')
        }
        if (hasApp) {
            debug.append("===== app.log (tail) =====\n")
            appendTail(debug, appLog, 3000)
            debug.append('\n')
        } else {
            debug.append("===== app.log =====\n")
            debug.append("（app.log 不存在或為空：請確認安裝的是 debug 版 APK）\n")
        }
        if (hasCrash) {
            debug.append("===== native_crash.log =====\n")
            appendTail(debug, crashLog, 400)
        }

        // perf.log 是毫秒粒度的啟動／卡頓時間線；接在 debug 檔後面，
        // 這樣「啟動慢、關鍵字卡頓」只需要看一個檔案。
        if (hasPerfOld || hasPerf) {
            debug.append("\n===== perf.log（啟動耗時與卡頓幀）=====\n")
            if (hasPerfOld) appendTail(debug, perfOldLog, 400)
            if (hasPerf) appendTail(debug, perfLog, 2000)
        }

        val saved = mutableListOf<String>()
        val header = buildLogHeader(logsDir)
        saved.add(saveExported("xuefo_memory_log.txt", header + memory.toString()))
        saved.add(saveExported("xuefo_debug_log.txt", header + debug.toString()))
        return saved.joinToString("，")
    }

    /**
     * 依裝置版本選擇匯出位置：
     * - Android 10+：MediaStore 寫進公有 `Download/xuefo_logs/`。
     * - Android 9 及以下：沒有 `MediaStore.Downloads`，改寫 App 專屬外部目錄
     *   `Android/data/<包名>/files/Download/xuefo_logs/`。release 包無法
     *   `run-as`，這是舊設備唯一能被 `adb pull` 直接取回的路徑。
     */
    private fun saveExported(fileName: String, content: String): String =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            writePublicLog(fileName, content)
        } else {
            writeExternalFilesLog(fileName, content)
        }

    private fun writeExternalFilesLog(fileName: String, content: String): String {
        val external = getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS)
            ?: getExternalFilesDir(null)
            ?: throw IllegalStateException("外部儲存不可用")
        val dir = File(external, "xuefo_logs")
        if (!dir.exists() && !dir.mkdirs()) {
            throw IllegalStateException("無法建立 ${dir.absolutePath}")
        }
        File(dir, fileName).writeText(content)
        return "${dir.absolutePath}/$fileName"
    }

    /** 匯出檔頭：確認手機跑的是哪一版、安裝時間、私有日誌是否存在。 */
    @Suppress("DEPRECATION")
    private fun buildLogHeader(logsDir: File): String {
        val builder = StringBuilder()
        builder.append("===== xuefo logs export =====\n")
        try {
            val info = packageManager.getPackageInfo(packageName, 0)
            val code = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                info.longVersionCode
            } else {
                info.versionCode.toLong()
            }
            val installed = SimpleDateFormat(
                "yyyy-MM-dd HH:mm:ss",
                Locale.US,
            ).format(Date(info.lastUpdateTime))
            builder.append("package=$packageName version=${info.versionName} code=$code\n")
            builder.append("apkInstalledAt=$installed\n")
        } catch (error: Exception) {
            builder.append("packageInfo=unavailable ($error)\n")
        }
        builder.append("logsDir=${logsDir.absolutePath}\n")
        val names = listOf(
            "app.log",
            "app.log.1",
            "memory.log",
            "memory.log.1",
            "perf.log",
            "perf.log.1",
            "native_crash.log",
        )
        val listing = names.joinToString(" ") { name ->
            val file = File(logsDir, name)
            "$name=${if (file.exists()) "${file.length()}B" else "missing"}"
        }
        builder.append("files=$listing\n\n")
        return builder.toString()
    }

    @RequiresApi(Build.VERSION_CODES.Q)
    private fun writePublicLog(fileName: String, content: String): String {
        val resolver = contentResolver
        val collection = MediaStore.Downloads.EXTERNAL_CONTENT_URI
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, fileName)
            put(MediaStore.MediaColumns.MIME_TYPE, "text/plain")
            put(MediaStore.MediaColumns.RELATIVE_PATH, logRelativePath)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val uri = resolver.insert(collection, values)
            ?: throw IllegalStateException("無法建立日誌檔")
        try {
            val output = resolver.openOutputStream(uri)
                ?: throw IllegalStateException("無法寫入公有 Download")
            output.use { out ->
                out.write(content.toByteArray(Charsets.UTF_8))
            }
            resolver.update(
                uri,
                ContentValues().apply {
                    put(MediaStore.MediaColumns.IS_PENDING, 0)
                },
                null,
                null,
            )
            return "${Environment.DIRECTORY_DOWNLOADS}/xuefo_logs/$fileName"
        } catch (error: Exception) {
            resolver.delete(uri, null, null)
            throw error
        }
    }

    private fun appendTail(
        builder: StringBuilder,
        file: File,
        maxLines: Int,
    ) {
        val lines = file.readLines()
        val start = (lines.size - maxLines).coerceAtLeast(0)
        if (start > 0) {
            builder.append("...(省略 $start 行)\n")
        }
        for (index in start until lines.size) {
            builder.append(lines[index]).append('\n')
        }
    }

    /** 把 memory.log（CSV）與 memory.log.1（可能為舊格式）串成同一張表。 */
    private fun appendMemoryCsv(builder: StringBuilder, file: File) {
        var sessionStartMs: Long? = null
        val stampFormat = SimpleDateFormat("yyyy-MM-dd HH:mm:ss.SSS", Locale.US)
        file.forEachLine { raw ->
            val line = raw.trim()
            if (line.isEmpty() || line == memoryCsvHeader) return@forEachLine
            if (!line.startsWith("#") && !line.startsWith("+")) {
                builder.append(raw).append('\n')
                return@forEachLine
            }
            // 2026-11 之前的 key=value 格式，匯出時轉成 CSV 欄位。
            val tokens = line.split(' ')
            val rss = legacyValue(tokens, "rss")?.removeSuffix("MB") ?: ""
            val peak = legacyValue(tokens, "peak")?.removeSuffix("MB") ?: ""
            when {
                line.startsWith("# session ") -> {
                    val stamp = line.removePrefix("# session ").substringBefore(" rss=")
                    sessionStartMs = parseStamp(stampFormat, stamp)
                    builder.append("0,session,idle,,,")
                        .append(rss).append(',').append(peak).append(",,")
                        .append(csvField("start=$stamp")).append('\n')
                }
                line.startsWith("# begin ") -> {
                    val stamp = line.removePrefix("# begin ").substringBefore(" label=")
                    val startMs = parseStamp(stampFormat, stamp)
                    val start = sessionStartMs
                    val sec = if (startMs != null && start != null) {
                        ((startMs - start) / 1000).coerceAtLeast(0).toString()
                    } else {
                        ""
                    }
                    builder.append(sec).append(",begin,idle,,,")
                        .append(rss).append(',').append(peak).append(",,")
                        .append(csvField(legacyValue(tokens, "label") ?: ""))
                        .append('\n')
                }
                else -> {
                    val match = Regex("^\\+(\\d+)s$").find(tokens.firstOrNull() ?: "")
                    if (match == null) return@forEachLine
                    val op = legacyValue(tokens, "op")
                    val note = tokens.drop(1).filterNot { token ->
                        listOf("ph=", "op=", "w=", "j=", "rss=", "peak=")
                            .any { token.startsWith(it) }
                    }.joinToString(" ")
                    builder.append(match.groupValues[1]).append(',')
                        .append(if (op != null) "op" else "tick").append(',')
                        .append(csvField(legacyValue(tokens, "ph"))).append(',')
                        .append(legacyValue(tokens, "w") ?: "").append(',')
                        .append(legacyValue(tokens, "j") ?: "").append(',')
                        .append(rss).append(',').append(peak).append(',')
                        .append(csvField(op)).append(',')
                        .append(csvField(note)).append('\n')
                }
            }
        }
    }

    private fun legacyValue(tokens: List<String>, key: String): String? =
        tokens.firstOrNull { it.startsWith("$key=") }?.substringAfter('=')

    private fun parseStamp(format: SimpleDateFormat, value: String): Long? = try {
        format.parse(value)?.time
    } catch (_: Exception) {
        null
    }

    private fun csvField(value: String?): String {
        if (value.isNullOrEmpty()) return ""
        if (!value.contains(',') && !value.contains('"') && !value.contains('\n')) {
            return value
        }
        return "\"${value.replace("\"", "\"\"")}\""
    }

    /**
     * Android 10+ 用 MediaStore 寫入公有 Downloads，不需要儲存權限。
     * 同名舊檔會先刪除，避免每次匯入都留一份 500 MB 的副本。
     */
    @RequiresApi(Build.VERSION_CODES.Q)
    private fun exportToDownloads(source: File, fileName: String): String? {
        if (!source.exists()) return null
        val resolver = contentResolver
        val collection = MediaStore.Downloads.EXTERNAL_CONTENT_URI
        resolver.delete(
            collection,
            "${MediaStore.MediaColumns.DISPLAY_NAME}=? AND " +
                "${MediaStore.MediaColumns.RELATIVE_PATH}=?",
            arrayOf(fileName, mirrorRelativePath),
        )
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, fileName)
            put(MediaStore.MediaColumns.MIME_TYPE, "application/zip")
            put(MediaStore.MediaColumns.RELATIVE_PATH, mirrorRelativePath)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val uri = resolver.insert(collection, values) ?: return null
        try {
            val output = resolver.openOutputStream(uri)
                ?: throw IllegalStateException("無法寫入公有 Downloads")
            output.use { out ->
                source.inputStream().use { input ->
                    input.copyTo(out, 64 * 1024)
                }
            }
            resolver.update(
                uri,
                ContentValues().apply {
                    put(MediaStore.MediaColumns.IS_PENDING, 0)
                },
                null,
                null,
            )
            return "${Environment.DIRECTORY_DOWNLOADS}/Fodian/$fileName"
        } catch (error: Exception) {
            resolver.delete(uri, null, null)
            throw error
        }
    }

    @RequiresApi(Build.VERSION_CODES.Q)
    private fun publicZipLocation(fileName: String): String? =
        if (findPublicZipUri(fileName) != null) {
            "${Environment.DIRECTORY_DOWNLOADS}/Fodian/$fileName"
        } else {
            null
        }

    @RequiresApi(Build.VERSION_CODES.Q)
    private fun findPublicZipUri(fileName: String): Uri? {
        val collection = MediaStore.Downloads.EXTERNAL_CONTENT_URI
        val selection =
            "${MediaStore.MediaColumns.DISPLAY_NAME}=? AND " +
                "${MediaStore.MediaColumns.RELATIVE_PATH}=?"
        contentResolver.query(
            collection,
            arrayOf(MediaStore.MediaColumns._ID),
            selection,
            arrayOf(fileName, mirrorRelativePath),
            null,
        )?.use { cursor ->
            if (cursor.moveToFirst()) {
                return ContentUris.withAppendedId(collection, cursor.getLong(0))
            }
        }
        return null
    }

    @RequiresApi(Build.VERSION_CODES.Q)
    private fun copyPublicToPrivate(destPath: String, fileName: String): Boolean {
        val uri = findPublicZipUri(fileName) ?: return false
        val dest = File(destPath)
        dest.parentFile?.mkdirs()
        return try {
            val input = contentResolver.openInputStream(uri) ?: return false
            input.use { source ->
                dest.outputStream().use { out ->
                    source.copyTo(out, 64 * 1024)
                }
            }
            dest.exists() && dest.length() > 0
        } catch (error: Exception) {
            dest.delete()
            false
        }
    }

    private fun requestNotificationPermission() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            requestPermissions(
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                2001,
            )
        }
    }

    private fun dispatchDownloadService(
        action: String,
        call: MethodCall,
        result: MethodChannel.Result,
    ) {
        val intent = Intent(this, DownloadForegroundService::class.java).apply {
            this.action = action
            putExtra(
                DownloadForegroundService.EXTRA_TITLE,
                call.argument<String>("title") ?: "正在下載經文",
            )
            putExtra(
                DownloadForegroundService.EXTRA_TEXT,
                call.argument<String>("text") ?: "",
            )
            putExtra(
                DownloadForegroundService.EXTRA_PROGRESS,
                call.argument<Int>("progress") ?: 0,
            )
            putExtra(
                DownloadForegroundService.EXTRA_MAX,
                call.argument<Int>("max") ?: 1,
            )
        }
        try {
            if (action == DownloadForegroundService.ACTION_START &&
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
            ) {
                startForegroundService(intent)
            } else {
                startService(intent)
            }
            result.success(null)
        } catch (error: Exception) {
            result.error("download_service_failed", error.message, null)
        }
    }

    /**
     * 使用 PackageInstaller 工作階段安裝，來源明確為本 App，
     * 可避免系統以「未知來源」為由攔截。
     */
    private fun installWithPackageInstaller(apkPath: String) {
        val file = File(apkPath)
        if (!file.exists()) {
            throw IllegalArgumentException("APK 檔案不存在")
        }
        val installer = packageManager.packageInstaller
        val params = PackageInstaller.SessionParams(
            PackageInstaller.SessionParams.MODE_FULL_INSTALL,
        )
        val sessionId = installer.createSession(params)
        installer.openSession(sessionId).use { session ->
            FileInputStream(file).use { input ->
                session.openWrite("base.apk", 0, file.length()).use { output ->
                    input.copyTo(output)
                    session.fsync(output)
                }
            }
            val intent = Intent(this, InstallResultReceiver::class.java).apply {
                putExtra(PackageInstaller.EXTRA_SESSION_ID, sessionId)
            }
            val pendingIntent = PendingIntent.getBroadcast(
                this,
                sessionId,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE,
            )
            session.commit(pendingIntent.intentSender)
        }
    }

    private fun launchInstallerIntent(apkPath: String) {
        val file = File(apkPath)
        if (!file.exists()) {
            throw IllegalArgumentException("APK 檔案不存在")
        }
        val uri = FileProvider.getUriForFile(
            this,
            "$packageName.updateFileProvider",
            file,
        )
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            clipData = ClipData.newRawUri("apk", uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        startActivity(intent)
    }
}
