# download 状态面板 UI 说明

> 最后核对：`lib/download/download_status_ui.dart`（下载逻辑本体见本目录
> `download_manager.dart` 等）。

## 职责

「下載管理」弹层与其入口按钮——把 `DownloadManager` 的进度状态可视化。

## 关键成员

- `showDownloadStatusPanel(context)`：全屏弹层；`_downloadStatusPanelOpen`
  全局单例标记，重复调用不会叠两层；
- `showOfflineDataManager(context)`：通过 `common/app_nav.dart` 的
  `navigatorKey` 取 rootContext 再打开面板（通知栏入口用）；
- `DownloadInfoButton`：首页工具栏图标，监听各下载 manager，
  进行中常亮绿色（不闪烁），点击打开面板；
- `DownloadStatusPanel`：CBETA 与镜像两种方式互斥，共用同一个
  「經文下載」进度区（暂停/继续/进度条）；CBETA 显示部/卷与当前经卷，
  镜像按下载字节或解压作品数显示，完成后显示镜像版本与 ZIP 位置。
  `formatDownloadBytes` 供各处格式化字节。
- 下载任务失败时显示失败作品编号，便于区分 CBETA 数据服务未提供的作品。
- 面板底部（非网页版）有「搜尋索引（除錯）」：清除索引只删派生档
  `cbeta_sidx/`（经卷 `.json` 不动），重建是逐卷增量重建，用来量测索引
  效果而不必重新下载经文；`searchIndexDebugEntriesVisible` 现为 const，
  取 `PerfDiagnostics.enabled`——debug 包与带 `--dart-define=BENCHMARK_LOGS=true`
  的诊断 release 才显示，正式 release 包一律隐藏。
- debug（Android）面板还会显示「從本機 ZIP 匯入」「匯出日誌」「查看日誌」「存到 Download」和日志路径：
  前者跳过镜像下载直接解压本地全量 ZIP；「匯出日誌」分享 `common/app_log.dart`
  写出的 `app.log`（含轮替档 `app.log.1` 与 `native_crash.log`）；
  「查看日誌」在 App 内显示 `memory.log` CSV 表与 `app.log` 最后 150 行，
  并附 `native_crash.log`；「存到 Download」用 MediaStore 分开写两个公有文件：
  简洁的 `Download/xuefo_logs/xuefo_memory_log.txt`（`memory.log.1` 在前、
  `memory.log` 在后，合并成一张只有单一表头的 CSV，旧格式自动转换）和
  详细的 `Download/xuefo_logs/xuefo_debug_log.txt`
  （`app.log`/`app.log.1`/`native_crash.log`）。Android 10+，写前先清空
  该目录旧档；debug 版启动约 2 秒后与每次导入结束时会自动刷新这两个公有
  文件，面板按钮只是手动立刻刷新；应用分身无法 `run-as`、分享或复制失败时
  用这个取回崩溃日志。
- 面板会显示 `IndexUpdateService` 的背景「搜尋索引更新」进度（准备中／
  重建中／完成／失败）。APP 升级后若代码索引版本高于本机
  `cbeta_sidx_index_version`，启动时会自动在背景重建；下載或經文更新
  进行中时暂停，两者结束后再继续。

## 注意

- **經目解析在背景 isolate 完成**（`catalog_cache.dart` 的
  `_buildCatalogPayload`）：主 isolate 只做五份 JSON 的非同步位元組讀取，
  `jsonDecode×5` + 兩棵目錄樹 + 年代/作譯者表 + `workOrder`/`allWorks` 全部
  在 `compute` 的 worker 裡建好，透過 `_CatalogPayload`（純 @immutable 資料）
  回傳一次。低端機實測這段同步工作在 ~2.5s，是啟動後互動卡頓的主因。
  開關 `catalogSupportsIsolate()` 沿用 `parse_runner.dart` 約定：`flutter test`
  （fake-async 推不动 isolate）與網頁退回主 isolate 內聯跑同一份函數；
  `catalogIsolateOverride` 可強制走 worker 以驗證 payload 可傳送。
  **注意回傳是一份深拷貝**：worker 內建的樹離開 worker，主 isolate 收到的是
  副本；瞬时會多一份 ~4.4MB 結構的記憶體，幾百毫秒後 worker 回收。
- `CatalogCache` 除了 work/title/creators/juans metadata，還會在載入經目時
  生成 **`workOrder`（work → CBETA 藏→部→經 名次）**：取 `category.json`
  目錄樹的葉子遍歷序（`T0001` = 0，`A`/`C`/`D`/`GA`/`N`/`B` 等藏外與新編在後，
  共 4899 條）。離線正文搜尋用它排作品，順序才與線上 API 一致；未收錄的
  work 不在表內（離線側落到末尾並退回字串序）。表約 480KB 常駐主 isolate，
  **不要把它傳進離線掃描的 worker 池**（每個 worker 都複製一份不划算，與上面
  「建樹用的臨時 worker」是兩回事）；細節見
  `lib/search/feature_logic.md`「作品的排序键」。
- 面板销毁时经 `onDisposed` 重置单例标记，并在 `showDownloadStatusPanel`
  结束处写 `panel.close` 日志（与 `panel.open` 配对判断面板是否一直开着）；
- 通知与角标遵循「无常驻闪爖动画」惯例，进度变化靠 `AnimatedBuilder`
  监听 manager notifier。
- 面板不再整张共用一个 `Listenable.merge`：标题/统计行、經目更新、經文下載、
  搜尋索引、下載隊列、詞典下載各自一个 `AnimatedBuilder`（`_section`），
  manager 通知时只重建对应区块。整张面板同时订阅五个 manager 时，任一
  500ms 字节通知都会重绘所有区块，debug 实测每秒吃掉 2MB 以上 native 高水位。
- 各下载器的面板刷新都按工作量推进：經文下載按每卷落盘/每部作品，經目更新
  按每部作品与每个端目文件，詞典下載按 1%（夹在 1–8MB）字节步进，镜像下载
  按 1%（夹在 8–32MB）字节步进，镜像解压每 256 部、建索引每 512 卷各刷新
  一次；传输中的字节只推原生通知栏（自带节流），不再按秒重绘面板。
  镜像导入的 `registerImportedVolumes` / `flushImportProgress` /
  `importVolumes` 不逐部 `notifyListeners()`，debug 与 release 行为一致，
  统一由 `MirrorImporter` 的工作量刷新驱动。
- 每卷经文写完（`_storeVolume`）就把索引建置工作交给
  `offlineIndexQueue`，下载/更新结束前 `flush()`；`.json` 仍是真相源，
  写档会让旧段记录因戳记不符而失效，由队列在背景追加新记录。首次离线
  搜索因此不再承担两万多卷的建索引成本。
- 导入/下载期间的建索引使用 `OfflineIndexQueue` 自己的 worker 池，不占用
  搜索的常驻池；匯入结束（成功、失败或取消）调用 `releaseWorkers()` 释放，
  避免全藏导入后 4 个索引 worker 的堆和缓存长期留在进程里。搜索池仍按需
  另建，互不影响。
- 背景索引重建与下载/更新共用段锁，不会互相破坏；但重建会在每批（64 卷）
  前检查 `DownloadManager`／`UpdateManager`，有下载或更新时先暂缓，避免
  抢 worker 与拖慢用户主动发起的下载。
- 索引重建进行中时，`scripture/index_update_notification.dart` 会沿用下载
  同一个前景服务显示「正在更新搜尋索引」，让 App 退到背景后进程较不易被
  回收；下载或经文更新正在使用通知时它完全不插手，避免互相覆盖或提早
  停掉前景服务。返回键改为 `moveTaskToBack`（见 `lib/home/feature_logic.md`），
  不会销毁 Activity，任务可在背景继续。
- 除錯「清除索引」不会重設版本標記；清空後由第一次搜尋逐卷補回，或按
  「重建索引」完整重建並寫回目前版本。
- 离线经文下载及内容更新优先使用每部作品一个压缩档，只有压缩档缺卷时才
  回退逐卷 API，避免对 CBETA 服务批量发起大量请求。压缩档内容可能落后于
  网页 `/stable/juans` 数据（例如 T0001 的卷题行标及 `star` 校勘锚点）；
  这是已知离线/网页差异，不要为追平网页而改成全量逐卷请求。

### 卷號以壓縮檔為準

- 經目標題只提供「卷數」（`(N卷)`），`CatalogCache._juanList()` 因此只能推定
  `1..N`；但有 80 部作品沿用原書卷次（例如 `D8679` 標題 1 卷、壓縮檔是第 4 卷，
  `B0088` 標題 158 卷、實際卷號 55–212）。
- `DownloadManager` 下載完整部壓縮檔後，會用壓縮檔檔名解析出的真實卷號覆寫
  該作品的預期卷號，並持久化到 `DownloadStore` 的 `work_juans.json`；完成判定、
  待下載卷數與部分下載統計都以這份真實卷號為準。
- 真實卷號不在 `1..N` 內也能下載完成；逐卷 API 只補壓縮檔缺少的真實卷，
  不再對不存在的 `1..N` 卷號反覆請求。
- 尚未下載過的作品仍先用 `1..N` 粗估，第一次下載成功後即校正並保存。
- 壓縮檔下載改用「連續 90 秒沒有資料」判定斷線，不再限制整體時長；
  B0088（3.98 MB）在 23 KB/s 線路約需 173 秒，舊的整體 90 秒逾時會每次中斷。
- 壓縮檔失敗或回傳空包時，改用 `/stable/works/toc` 解析真實卷號再逐卷補齊，
  不會再對 `1..N` 的假卷號發請求。
- 統計口徑：`downloadedWorkCount` 是「至少一卷」的作品數；
  `completeWorkCount`（完整）與 `partialWorkCount`（部分）分開呈現，避免與
  未完成清單相加時重複計算部分下載作品（例如 4858 + 80 = 4938 的假象）。
- 兩個統計不再從 `_versions` 逐 key `split(':')` 重建集合：`_recordVersion`
  增量維護每部作品的已下載卷數與作品集合，面板每幀查詢只做一次 map 走訪。
  （2026-11-22 全量匯入實測：這一項與下面 flush 的改動合起來只讓結束 RSS
  從 2139 MB 降到 2001 MB，其餘漲幅尚未歸因；不再改參數猜原因，改用
  `event=call` 呼叫級日誌在模組入口量 rss/peak，見 `docs/debug_logs.md`。）
- `DownloadStore.saveVersions`/`saveWorkJuans` 逐條編碼後寫入 `*.json.tmp` 再
  rename，不再 `jsonEncode(整個 Map)`：後者在 2.2 萬條記錄時會同時存活
  「巢狀 Map 副本 + 數 MB 字串」，每次 flush 都把 debug VM 堆高水位推高
  8～12 MB 且不回落。字串只在累積滿 64 KB 時才交給 `IOSink`：第一版逐條
  `sink.write` 讓最後一次 flush 從 250 ms 變成 4664 ms（桌面實測 22150 次
  write 的 `close` 要 160 ms，湊成 15 次只要 0.6 ms）。檔名、欄位與 JSON
  結構完全不變（有測試逐字比對 4000 條記錄與 `jsonEncode` 的輸出）。

### 經目更新（只差分清單，不猜測經文內容是否變動）

- 面板按鈕為「更新經目」，只刷新部類、冊別、作譯者、朝代四份清單
  （`CatalogUpdateService`），不再逐部請求 `/stable/changes`。
- 更新後以作品 id 做集合差分：新增的作品靜默下載，下架且本機曾下載的作品
  只寫入提示、不刪除本機經卷。
- 新增作品先 `HEAD` 一次 `html/<work>.html.zip`：404 代表 CBETA 沒有 HTML 版，
  記為「無 HTML 版」略過；其餘錯誤記為失敗並繼續下一部。差分只相信集合，
  作品在部類間移動不會被誤判成新增／下架。
- 舊經目為空時不做差分，避免把整份清單誤判成新增而觸發全藏下載。
- 下架提示保存在 `cbeta_orphaned_works`，使用者按「知道了」才清除。
- 新增作品下載失敗會記在 `cbeta_update_retry_works`；下次更新即使經目清單
  沒變，也會先重試這批作品，成功後自動移除記號。
- 更新任務 schema 升到 v2；舊版「重新檢查全部已下載作品」的任務會被丟棄，
  避免升級後重下既有經卷。
- 經文內容更新暫停：清單檔沒有逐部修改時間；ZIP 頁尾的「發行日期」是
  整包重蓋（所有作品同一月份），不能用來判斷單部是否修訂。`LocalVersion`
  仍記錄下載當下的 etag 與 release，等 CBETA 提供可靠時間來源再接內容更新。

### 搜尋索引的 dirty 記號

- 下載或經目更新寫入新經卷後呼叫 `IndexUpdateService.requestUpdate()`，
  持久化 `cbeta_sidx_dirty`。下次 `startIfNeeded()` 即使索引格式版本沒變，
  也會做一次逐卷增量核對（已符合戳記的卷會跳過），完成後由
  `markCurrentVersion()` 清除記號。
- 逐卷 `.sidx` 仍由 `offlineIndexQueue` 即時建立；dirty 標記只保證離線重啟後
  不會漏掉「格式版本未變但內容已新增」的情況。

### 数据源限制：`[＊]` 星号校勘

- 网页 `/stable/juans` 的 HTML 带 `<a class="noteAnchor star">`，阅读器会
  显示 `[＊]`；可下载 ZIP（`x2h_for_download.rb` 管线）与文本下载 ZIP 会把
  `<app type="star">` 整体去掉，因此离线经卷的对应位置（如 T01, no. 1,
  p. 2a17 / 2a21）没有星号，只有带正文的 `<note type="star">` 可能保留。
  这是数据源本身的差异，不是解析器丢字。
- 文本下载 ZIP 的差异**不在本 App 内修正**：不要改动该数据源，也不要按
  「疑似校勘位置」重建 `[＊]`。星号锚点没有可靠的行内定位，启发式补回会
  产生假标记；因此离线阅读、离线索引都只呈现压缩档实际带有的内容。
- 若以后需要离线星号，只能依赖 CBETA 在压缩档里补回 `<app type="star">`，
  或改走逐卷 `/stable/juans`；后者会批量请求 CBETA 服务，不采用。

### `normalizeArchiveHtml()` 會改寫離線 HTML 的存儲形態

下載器把壓縮檔內每一卷的 HTML 存進 `ScriptureVolumeStore` 之前做兩件事：

- `<span class='lineInfo' line='X'></span>` → `<span class="lb" id="<prefix>_pX">…</span>`，
  讓只有段落級錨點的離線檔案也能有行首標記與行號跳轉；
- 壓掉 `>\s*\n\s*<` 的標籤間空白，避免每個換行都變成多出來的空行。

即使標籤間的格式換行已折疊，解析器仍把 `<li>` 視為獨立區塊並保留列表項目邊界；
巢狀列表開始前會先結束父項目已累積的文字。這不會補回離線檔案未提供的逐行 `lineInfo`。

副作用（改這裡要知道）：原本的 `lineInfo` 常常是 `<p class="byline">` 等段落的**第一個子節點**，
改寫後就變成段落內部的 `lb`；解析器遇到 `lb` 會先 `flushLine()`，
所以 `flushLine()` 必須只在「真的產生了行」時才重置 `role`／`headingLevel`／`paragraphEnd`，
否則離線經卷的卷題與作譯者會退化成普通正文行（靠左、黑色、字同正文）。
相關回歸：`test/scripture_render_test.dart` 的
`keeps the paragraph role when a line anchor heads the paragraph`、
`test/widget_test.dart` 的 `styles the byline of a downloaded volume`；
樣本與由來登記在 `test/html_conflict_cases.md` 的 C-16。

### CBETA API 下載的記憶體記錄（debug 專用）

`DownloadManager.startDownload()` 開頭寫 `AppLog.memoryBegin('cbeta-api')` 並把
`phase` 設為 `down`；每卷落盤與每部收尾更新 `works/juans`，每部另外留一列
`note=w=<work>` 的 tick，方便把 RSS 跳升對到當時下載的作品。結束時（成功、取消
或例外）在 `finally` 裡打 `post-download` 堆探針並寫 `end` 列。

這條路徑以整部作品 ZIP 為單位全量讀進記憶體，再解壓成全部卷的 HTML 字串逐卷
落盤，峰值取決於單部最大作品，與 `apiRateLimiter` 的並發無關。`memory.log`
上限 4 MB（實測每小時約 100 KB），8 小時長跑不會途中輪替；所有呼叫在 release
下都是空操作。
