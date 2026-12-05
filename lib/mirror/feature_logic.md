# mirror 全量镜像说明

> 最后核对：`lib/mirror/`（服务器端见仓库 `server/`）。

## 职责

从自架 ECS 镜像（`/cbeta/html_full.zip`，内含全部 CBETA 作品的
`<WORK>.html.zip`）一次性下载并导入全部经卷，作为 CBETA 逐部下载的
替代路径；CBETA 逐部下载/更新仍保留并作为默认回退。

## 文件

- `mirror_config.dart`：Gitee `config/mirror_server.json` + 24h
  SharedPreferences 缓存；`loadCached()` 启动时无网读取，`load()` 强制刷新。
- `mirror_identity.dart`：持久化随机 device id（`mirror_device_id`）与
  每次导入的 session id，用于服务器按设备限流与去重统计。
- `mirror_models.dart`：`MirrorProbe`（HEAD 结果）、`MirrorLocalState`
  （prefs `mirror_local_state`）、导入阶段/进度与字节格式化。
- `mirror_service.dart`：HEAD 探测与断点续传下载（`Range` + 引号化
  `If-Range`、200 重启、416/429/503 处理、90s 无数据超时）。
- `mirror_storage.dart`：MethodChannel `xuefo/mirror_storage`，负责私有
  临时目录、剩余空间、MediaStore 导出 `Download/Fodian`、公有 ZIP 回拷。
- `mirror_stats.dart`：尽力上报 `start` / `download_complete` /
  `import_complete` / `failed` 到服务器 SQLite。
- `mirror_importer.dart`：单例 `mirrorImporter`，编排探测 → 续传下载 →
  流式解压 → 批量导入 → 导出 ZIP → 保存本地状态。

## 导入流程

1. `start({force})`：CBETA 下载/更新进行中则拒绝；刷新配置并 HEAD 探测。
2. `MirrorLocalState.matchesProbe`：先比 ETag+size，再比 release，最后比
   size；已是最新则直接返回。
3. 检查剩余空间（`probe.size * 5`，覆盖私有 ZIP + 解压 HTML）。
4. `_prepareZip`：优先复用私有 ZIP；否则尝试从公有
   `Download/Fodian` 回拷；最后才断点续传下载。503 人数满、429 重下过频
   会读 `Retry-After` 退避重试。
5. `_importZip`：`InputFileStream` + `ZipDecoder().decodeStream` 流式读外层
   ZIP，逐 `<WORK>.html.zip` 读入内存并 `clear()`；每 12 部或 8 MB 交给
   **整轮共用的常驻解压 isolate**（`_ZipExtractWorker`）解压/规范化，并在
   worker 内直接写成 `cbeta_scripture/*.json`，只把路徑与卷号回传主
   isolate，再 `downloadManager.registerImportedVolumes(..., queueIndex: false)`
   更新 `_versions`；**解壓階段不入索引隊列**（建索引留到第二階段）；每 256 部
   `flushImportProgress()`，全量重寫 `versions.json`。舊實現每次 flush 會同時存活「巢狀 Map 副本 +
   整份字串」，讓 RSS 跳 8～12 MB 且不回落，所以 `saveVersions`/`saveWorkJuans`
   改成逐條編碼、湊滿 64 KB 才落盤（輸出的位元組完全相同，有測試比對 4000 條
   記錄）。2026-11-23 的呼叫級日誌顯示：UI 凍結後，每 48 部 flush 一次仍會讓
   每次 flush 留下約 3.7 MB native 高水位（`d4` 60 秒 +210 MB，占同期 RSS
   增長的約 80%），因此間隔放寬到 256 部；卷檔早已落盤，崩潰最多丟 256 部的
   進度記錄、重導是冪等的。`_batchWorks`/`_flushEveryWorks` 現為 12/256。整轮结束（含异常/取消）都 dispose 该
   worker。**不要改回每批 `Isolate.run`**：整包數百批，每批都新开
   isolate 会留下十几 MB 堆積，debug build 的 RSS 会一路涨到 6 GB 被系统
   杀掉（2026-11-22 实测）。网页版仍走 isolate 内解压 + `importVolumes`。
6. 匯入分成**解壓**與**建索引**兩個不再交錯的階段：
   - 解壓收尾：`flushImportProgress()` 落盤版本與卷號，
     `offlineIndexQueue.releaseWorkers()` 釋放本輪專用池；debug 打
     `post-extract` 堆探針。
   - 建索引：全部經卷落地後，`scriptureIndexMaintenance.rebuildIndexes(
     batchSize: 64, pool: ...)` 統一對磁碟上的經卷建 `.sidx`；用的是匯入專用
     `OfflineScanPool`（結束立刻 `dispose`，worker 的索引快取不跨階段殘留）；
     進度寫進 `_indexDone/_indexTotal`，面板與通知欄顯示「正在建立搜尋索引：
     x/y 卷」；完成後 `indexUpdateService.markCurrentVersion()` 清掉 dirty，
     失敗或取消則保留 dirty 由下次啟動續建。匯入一開始就先 `requestUpdate()`，
     避免解壓途中被殺而下次啟動不知道索引還缺。debug 打 `post-index` 堆探針。
   - 兩階段都結束後才把私有 ZIP 導出到公有目錄並刪除私有副本，最後上報
     `import_complete`。
   - `finally` 統一收尾：`releaseWorkers()` 之後呼叫
     `AppLog.trimNativeMemory()`（網路與本機、成功/失敗/取消都走同一條），
     讓 scudo 把已釋放的分頁還給系統；release 也生效，實測可回收約 40–70MB。

## 入口与状态

- `work_picker/work_picker_page.dart`：在部类、册别、作译者、年代、经目
  等入口点击「下載」按钮（AppBar 文字按钮，非图标）时都会弹窗，让用户选择「CBETA 按部」或
  「一鍵下載全部」；CBETA 进入原来的勾选流程，镜像则立即下载全部佛典，
  与勾选数量无关。镜像不可用或已是最新时，「一鍵下載全部」置灰并给出
  原因；取消弹窗不会启动任何下载。
  - 可用时的说明文案为「版本 · 大小」＋「從鏡像站一次取得全部佛典（約 4,900 部），
    最快約半小時即可完成；同一時段下載的人數有限，可能需要排隊等待。」
    后半句對應服務端的並發限流（`MIRROR_MAX_GLOBAL`／`MIRROR_MAX_PER_IP`，
    滿載回 503 + `Retry-After`），不要只写优点而让人以为随到随下；
    改文案时注意这几段是相邻字符串字面量拼接，别在引号之间留下全形逗号。
- `download/download_status_ui.dart`：CBETA 与镜像互斥，面板只保留一个
  「經文下載」进度区，共用暂停/继续按钮与进度条；镜像模式按下载字节
  或解压作品数显示进度，完成后在空闲状态显示全量镜像版本、卷数与 ZIP
  位置。导入期间禁用经目更新与 CBETA 续传。
- 中断快照：下载/解压期间每 3 秒（及每次阶段切换）把 release、总字节、
  已下载字节、作品/卷数写入 `mirror_pending_state`；APP 被系统杀掉或
  手动退出后，`mirrorImporter.initialize()` 会把它恢复成 `cancelled`
  状态，下载面板直接显示进度与「繼續下載」。旧版没有快照时，会从私有
  目录的 `.part`/ZIP 大小和 `MirrorLocalState` 兜底恢复。成功完成后清除
  快照。
- `main.dart`：启动 `initialize()`；`indexUpdateService.isBusy` 与
  `indexUpdateNotification.otherTaskActive` 纳入 `mirrorImporter.isImporting`。
- debug 本機 ZIP 匯入：下載面板在 `kDebugMode` 時顯示
  「從本機 ZIP 匯入（debug）」。原生 `xuefo/mirror_storage` 的
  `pickZip` / `copyZipToLocal` 用系統檔案選擇器把 ZIP 複製到
  `mirror/local_import.zip`；`mirrorImporter.startLocal` 跳過探測與下載，
  直接走 `_importZip` 的串流解壓與批量寫入，不寫中斷快照、不上報統計。
  同一份 ZIP 可用「重新匯入上次的 ZIP」重跑；中斷後面板的「繼續」會優先
  重跑本機 ZIP（`resume()`），避免誤觸網路下載。
- debug 日誌：release 完全不建立日誌檔（`AppLog.initialize` 直接 return，
  Kotlin 的 crash logger 也只在 `FLAG_DEBUGGABLE` 安裝包掛載）。debug 時
  `common/app_log.dart` 把 `debugPrint` 與匯入流程事件寫到 App Support 的
  `logs/app.log`（Android 為 `files/logs/`），每個 entry
  記檔名/大小、每批記記憶體與剩餘空間、索引階段各記起止並適時 `flush`；
  本機 ZIP 解壓階段另有兩行細分取樣：每批一列 `batch extract done`
  （`wait/unzip/write/json/wrss`），以及每 5 秒一列 `extract sample`
  （`read/wait/unzip/write/reg/flush/json` + 主 isolate 堆 + smaps 標籤），
  欄位與判讀見 `docs/debug_logs.md` 第四節；匯入期的 UI 刷新在 debug 與
  release 完全一致：`registerImportedVolumes`／`flushImportProgress`／
  `importVolumes` 都不逐部通知，面板改為各區塊獨立訂閱，只由 mirror importer
  在工作量點刷新——下載每 1%（夾在 8–32MB）、解壓每 256 部（flush 後）、
  索引每 512 卷，其餘回調只更新計數與原生通知欄；索引回調本身約 2 次/秒，
  不能每次回調都重建面板；
  另有一份獨立的 `logs/memory.log`：debug App 啟動時把上一輪 session 改名為
  `memory.log.1`（只留一份），然後從啟動起每 5 秒追加一列 CSV
  （`sec,event,phase,works,juans,rss_mb,peak_mb,op,note`），匯入開始／結束只是
  插入 `event=begin` / `event=end` 兩列，所以不必先跑匯入就有時間線；上限
  256 KB。匯出時 `memory.log.1` 與 `memory.log` 會合併成一張只有單一表頭的
  CSV，舊版 key=value 格式的 `.1` 也會即時轉換，不會混格式。面板
  「匯出日誌（debug）」會把日誌分享或存到公有 Downloads；存檔時會分成
  簡潔的 `xuefo_memory_log.txt`（memory.log CSV）與詳細的
  `xuefo_debug_log.txt`（app.log、輪替檔與 native_crash.log），兩者不混在
  同一個檔案；debug 版啟動約 2 秒後與每次匯入結束會自動刷新這兩個公有檔，
  不必手動點「存到 Download」。

## 约束

- 不申请存储权限：Android 10+ 用 MediaStore，旧版用应用私有外部目录；
  需要额外导出时走 SAF。
- 明文 HTTP 依赖 `AndroidManifest.xml` 的 `usesCleartextTraffic="true"`。
- 服务器单进程 gthread，内存中的令牌桶与并发计数因此全局有效（默认
  300 KB/s、全局 2、单 IP 2、单设备 1、10 分钟内最多 3 次全新开始）。
- 私有 ZIP 与公有 ZIP 的版本以 `MirrorLocalState` 与逐卷
  `LocalVersion.release` 记录，不依赖服务器 manifest。
- 从探测成功开始就启动 Android 前台服务（`DownloadForegroundService`），
  下载、解压、建索引、导出全程持续更新通知；只在完成、暂停或失败时停止。
  这样切到后台或熄屏后进程仍受前台服务保护，不会在解压中途被系统回收。
