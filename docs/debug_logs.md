# Debug 日誌與 adb 取回

本文件說明 debug 版 App 會寫哪些日誌、如何從裝置取回、以及每個檔案怎麼看。
**release 版完全不寫日誌**（`AppLog.initialize` 直接 return，Android 原生
crash logger 也只在 `FLAG_DEBUGGABLE` 安裝包掛載）。

## 一、日誌檔案

私有目錄：`files/logs/`（一般安裝為
`/data/user/0/io.gitee.undclouds.cbeta/files/logs/`，應用分身為
`/data/user/900/io.gitee.undclouds.cbeta/files/logs/`）。

| 檔案 | 內容 | 產生時機 / 輪替 |
| --- | --- | --- |
| `memory.log` | 記憶體時間線 CSV：App 啟動後每 5 秒一列，匯入期間 `event=tick`，上限 4 MB（實測每小時約 100 KB，夠跑 8 小時全量下載）；超過就地輪替 | debug App 啟動時建立；上一輪 session 或超過額度時改名為 `memory.log.1` |
| `memory.log.1` | 前一段記憶體時間線（含崩潰那輪；同輪匯入超過額度也會輪到這裡） | 下次啟動或下次輪替時覆蓋 |
| `app.log` | 一般事件、每部/每批明細、索引階段起止，上限 4 MB | App 啟動時追加；超過 4 MB 輪替為 `app.log.1` |
| `app.log.1` | 上一份 app.log | 再輪替時覆蓋 |
| `native_crash.log` | Kotlin 未捕獲例外 | 發生時追加；原生 OOM/SIGSEGV 通常沒有 |

`memory.log` 在 debug App 啟動後就會持續寫入（每 5 秒一列 CSV），不需要先跑
匯入；匯入開始／結束只是插入 `event=begin` 與 `event=end` 兩列。App 被殺掉後
重新啟動，崩潰那一輪會變成 `memory.log.1`；同一輪 session 內超過 4 MB 時也
就地輪替（新檔第一列是 `event=rotate`，`sec` 不會歸零），匯出時兩份都按順序
包含，所以時間線是接得起來的。

## 二、取回方式 A：公有目錄（推薦，分身也能用）

debug 版會**自動**把日誌寫到公有 `Download/xuefo_logs/`：

- App 每次啟動約 2 秒後自動匯出一次（含上一次崩潰的 `memory.log.1`）；
- 每次匯入結束（完成／失敗／取消）再自動刷新一次；
- App 退到背景時再刷新一次（操作軌跡因此可直接 pull）。

所以正常不需要點按鈕。面板的「存到 Download（debug）」只是手動立刻刷新一份。
公有目錄（Android 10+，寫入前先清空該目錄舊檔）會有**兩個分開的檔案**。
兩個檔案開頭都有一段 `===== xuefo logs export =====` 檔頭，記錄
`version`、`apkInstalledAt`、`logsDir` 與各私有日誌的大小（`missing`
表示該檔不存在），可先看它確認手機跑的是哪一版。檔頭之後，
`xuefo_memory_log.txt` 的主體是一張 CSV 表（上一輪在前、本輪在後），
可直接匯入表格軟體；用 `pandas` 時跳過檔頭、以 `sec,event,...` 那列為
欄名即可。

| 公有檔案 | 內容 | 用途 |
| --- | --- | --- |
| `Download/xuefo_logs/xuefo_memory_log.txt` | `memory.log.1` + `memory.log`（合併成一張 CSV，只有一個表頭） | 簡潔，Excel／Numbers 直接開，先看這個 |
| `Download/xuefo_logs/xuefo_debug_log.txt` | `app.log.1` + `app.log` + `native_crash.log` | 詳細，需要追事件時再看 |

adb 取回：

```bat
adb pull /sdcard/Download/xuefo_logs/xuefo_memory_log.txt ./xuefo_memory_log.txt
adb pull /sdcard/Download/xuefo_logs/xuefo_debug_log.txt ./xuefo_debug_log.txt
```

應用分身（user 900）：

```bat
adb pull /storage/emulated/900/Download/xuefo_logs/xuefo_memory_log.txt ./xuefo_memory_log.txt
adb pull /storage/emulated/900/Download/xuefo_logs/xuefo_debug_log.txt ./xuefo_debug_log.txt
```

若路徑沒權限，用 MediaStore 兜底（分身列可能對 shell 不可見，見下方注意事項）：

```bat
adb shell content query --uri content://media/external/downloads --projection _id:_display_name:relative_path | grep xuefo_memory_log
adb exec-out content read --uri content://media/external/downloads/<ID> > xuefo_memory_log.txt
```

## 三、取回方式 B：直接拉私有目錄（僅限非分身 debug 包）

分身的 `run-as` 不可用；非分身 debug 包可以：

```bat
adb exec-out run-as io.gitee.undclouds.cbeta cat files/logs/memory.log > memory.log
adb exec-out run-as io.gitee.undclouds.cbeta cat files/logs/memory.log.1 > memory.log.1
adb exec-out run-as io.gitee.undclouds.cbeta cat files/logs/app.log > app.log
adb exec-out run-as io.gitee.undclouds.cbeta cat files/logs/native_crash.log > native_crash.log
```

分身直接 `cat /data/user/900/...` 會被拒絕，只能走方式 A。

## 四、memory.log 怎麼看

匯出檔主體是一張 CSV 表，欄位固定：

```
sec,event,phase,works,juans,rss_mb,peak_mb,op,note
0,session,idle,,,312,312,,start=2026-11-22 12:20:30.120
5,tick,idle,,,310,312,,
8,op,idle,,,311,312,panel.open,
11,op,idle,,,312,312,zip.pick,
12,begin,idle,,,312,312,,local
12,tick,extract,12,52,214,260,,
15,tick,extract,12,52,218,260,,b=12/1877050B
18,op,extract,24,101,225,260,search,
21,tick,extract,24,101,231,260,,b=done
...
1320,end,end,4899,22150,2142,2194,,done
1325,tick,idle,,,2142,2194,,
```

- `sec`：從本次 App 啟動（debug session）經過的秒數；`memory.log.1` 的列在
  前面。跨 session 時 `sec` 從 0 重新起算，以 `event=session` 列為界；同一
  session 內超過額度而輪替（`event=rotate`）時 `sec` **不**歸零，兩份照串。
- `event`：`session`（啟動）/ `begin`（匯入開始）/ `tick`（5 秒取樣）/
  `op`（使用者操作）/ `call`（模組呼叫統計，每 60 秒一輪，見下節）/
  `end`（匯入結束）/ `rotate`（同輪超過 4 MB 就地輪替，接在新一份的開頭）/
  `g1`（堆探針，匯入前後各一次，見下節）。
- `phase`：`probe` / `down` / `extract` / `index` / `export` / `end` / `idle`。
- `works` / `juans`：已完成作品數 / 卷數。
- `rss_mb`：目前 RSS；`peak_mb`：本次程序歷史峰值（只在重開 App 後歸零）。
- `b=12/1877050B`：本批 12 部、1.88 MB；`b=done` 表示這批處理完（在 `note`）。
- `op`：使用者操作代碼（見本節末的操作代碼表）；`event=call` 列放的是模組編號
  （見下面的編號表）。`note`：批次或階段附註，含逗號時會加引號。

舊版 APK 的 `memory.log.1` 仍是 `+12s ph=extract ...` 格式，匯出時會自動轉成
同一張表，所以更新 APK 後第一次匯出也不會混格式。

### `event=call`：各模組被呼叫時的記憶體帳

各模組入口都用 `AppLog.traced('模組.動作', …)` 包住（release 直接執行原函数，
不建 Stopwatch、不寫檔）。統計在記憶體裡按**模組編號**累計，每 60 秒（= 12 個
tick）才倒成一輪 `event=call` 列，匯入結束時再倒一次；`event=tick` 仍每 5 秒
一列，它是時間線與「被殺掉」的唯一判據。這樣一輪全量匯入只有約 220 列 call
（之前逐 tick 倒出 2671 列，396 秒就吃光當時 256 KB 的額度，尾巴連 `end` 列都沒了）。
`op` 欄不是巢狀路徑，而是下表那張固定編號表（`AppLog.callCodes`）裡的短碼：

```
200,call,extract,2163,9620,1111,1135,m5,calls=4 ms=330 maxms=120 d=+6.8 maxd=+2.2 p=m4
200,call,extract,2163,9620,1111,1135,m6,calls=48 ms=210 maxms=64 d=+3.1 maxd=+1.3 p=m5
200,call,extract,2163,9620,1111,1135,d4,calls=1 ms=576 maxms=576 d=+4.6 maxd=+4.6 p=m6 x2
200,call,extract,2163,9620,1111,1135,n4,calls=2 ms=790 maxms=460 d=+29 maxd=+27 p=q2 x4
```

- `op` 是模組編號（見下表）；統計只按入口本身分組，**不累加巢狀路徑**，所以
  `m5` 的量已經含它轉手給 `m6`／`d4` 的部分，比的是「自己吃的」與「交給別人的」
  差額。巢狀關係記在 `p=`：直接上層的編號，同一入口在視窗內有多個父級時用 `|`
  分開。父級由 Zone 傳遞，併發中的 async 呼叫不會串味。
- `calls` 次數、`ms` 總耗時、`maxms` 單次最久。
- `d` 是這批呼叫累計的 RSS 變化（MB，可為負），`maxd` 是單次最大變化。
- `x<N>` 只在 >1 時出現：這個作用域在 60 秒視窗內**重疊執行**的最大路數。
  RSS 是整程數字，同時在跑的幾條管線會互相算進對方的 `d`，所以 `x<N>`
  或 `ms` 很長的列，`d` 只能當參考值（越長的區間越容易把別人的分配記在自己頭上）。
  要找真兇，先看 `x` 缺省、`ms` 短而 `maxd` 穩定為正的列。
- 還沒結束的呼叫不會出現在這一輪（沒有次數也沒有耗時可報），它會被併到完成
  的那一輪或 `memoryEnd`。所以 `m3`／`m4` 這種「整輪匯入」級別的入口只在結束
  時寫一列，中途看不到——這是刻意的，之前先登记統計會倒出 279 列
  `calls=0 ms=0 d=+0.0` 的空行。
- `err` 拋出異常的次數（異常照常往外傳，統計只是順帶記錄）。
- RSS 是整程數字，所以被包住的這次呼叫期間、背景 isolate 配置的記憶體也算在
  同一列，不需要 worker 自己回報。反過來說，直接在 worker isolate 內部呼叫
  `traced` 不會進這張表：每個 isolate 有自己的計數，而只有主 isolate 持有日誌檔。

模組編號表（與 `AppLog.callCodes` 一一對應；`grep -rn "AppLog.traced" lib/`
是呼叫點清單，`test/app_log_trace_test.dart` 會掃這些字面量，兩邊不一致就直接
測試失敗）。新增入口時**編號固定往下補，不要複用或重排**，否則舊日誌會讀錯：

| 編號 | 入口 | 檔案 | 涵蓋 |
| --- | --- | --- | --- |
| `m1` | `mirror.probe` | `lib/mirror/mirror_importer.dart` | 探測鏡像 ZIP |
| `m2` | `mirror.run` | 同上 | 網路匯入全流程 |
| `m3` | `mirror.runLocal` | 同上 | 本機 ZIP 匯入全流程 |
| `m4` | `mirror.importZip` | 同上 | 解開 ZIP 逐卷入庫 |
| `m5` | `mirror.batchExtract` | 同上 | 一批 12 部的解壓＋寫檔 |
| `m6` | `mirror.afterWork` | 同上 | 單部入庫後的統計／持久化 |
| `d1` | `download.item` | `lib/download/download_manager.dart` | 單卷下載 |
| `d2` | `download.importVolumes` | 同上 | 下載卷寫入快取 |
| `d3` | `download.registerVolumes` | 同上 | 註冊已匯入卷（不讀檔） |
| `d4` | `download.flushProgress` | 同上 | 進度落盤 |
| `s1` | `store.saveVersions` | `lib/download/download_store.dart` | 2.2 萬條版本記錄 |
| `s2` | `store.saveWorkJuans` | 同上 | 每部卷數統計 |
| `s3` | `store.writeJson` | 同上 | 逐條編碼寫 tmp＋rename |
| `c1` | `cache.read` | `lib/scripture/cache.dart` | 讀單卷快取檔 |
| `c2` | `cache.write` | 同上 | 寫單卷快取檔 |
| `c3` | `cache.list` | 同上 | 列出已快取卷 |
| `q1` | `index.queue.add` | `lib/scripture/offline_scan.dart` | 索引任務進佇列 |
| `q2` | `index.queue.batch` | 同上 | 取一批送建索引 |
| `q3` | `index.queue.flush` | 同上 | 佇列清空 |
| `n1` | `scan.prepare` | 同上 | 掃描前的檔案預備 |
| `n2` | `scan.chunk` | 同上 | 單 chunk 掃描 |
| `n3` | `scan.isolateRun` | 同上 | worker isolate 一回呼叫 |
| `n4` | `scan.build` | 同上 | 建索引池（並行最多 4 路） |
| `n5` | `scan.expand` | 同上 | 命中展開摘要 |
| `p1` | `scripture.parse` | `lib/scripture/parser.dart` | 整卷 HTML → `ScriptureLine`（同步入口 `tracedSync`） |
| `r1` | `reader.loadJuan` | `lib/reader/reader_page.dart` | 閱讀器取卷 |
| `h1` | `home.search` | `lib/home/home_page.dart` | 首頁搜尋調度 |
| `a1` | `search.fetchBatch` | `lib/search/search_api.dart` | 全文請求 |
| `w1` | `picker.json` | `lib/work_picker/work_picker_page.dart` | 經目／選單 JSON 快取 |
| `f1` | `dictionary.search` | `lib/dictionary/fodict_service.dart` | 詞典查詢 |
| `f2` | `dictionary.warm` | 同上 | 詞典索引預熱 |
| `i1` | `ai.search` | `lib/ai/ai_search_page.dart` | AI 語意檢索 |
| `t1` | `catalog.load` | `lib/download/catalog_cache.dart` | 經目目錄載入 |
| `u1` | `update.downloadApk` | `lib/app_update/app_update.dart` | APK 下載 |

操作代碼（200ms 內相同代碼只記一次，避免多層 listener 重複）：

| 代碼 | 使用者操作 |
| --- | --- |
| `app.pause` / `app.resume` | App 切到背景 / 回到前景 |
| `panel.open` | 開啟下載／離線資料面板 |
| `search` / `search.more` / `search.retry` | 首頁搜尋、載入更多、重試 |
| `goto` | 首頁 Goto |
| `catalog.open` | 開啟經目查詢結果 |
| `workpick` / `reader.workpick` | 首頁／閱讀器選擇佛經 |
| `read.open` / `reader.open` | 首頁開啟經文 / 閱讀器載入 |
| `juan.change` / `juan.select` | 上一卷／下一卷、選卷 |
| `reader.search` | 卷內搜尋 |
| `bookmark.toggle` / `bookmark.list` / `bookmark.open` | 書籤新增/取消、列表、開啟 |
| `dict.lookup` / `copy` / `copy.cite` / `share` | 查詞典、複製、複製引文、分享 |
| `offline.toggle` / `offline.expand` | 離線模式切換、展開離線命中 |
| `dl.start` / `dl.cancel` / `dl.resume` / `dl.clear` / `dl.remove` | 經文下載佇列操作 |
| `update.prompt` / `update.download` | App 更新提示／下載 |
| `update.catalog` / `update.pause` / `update.resume` / `update.delete` / `update.clear_orphaned` | 經目更新操作 |
| `mirror.start` / `mirror.local` / `mirror.resume` / `mirror.cancel` | 鏡像網路匯入、本機 ZIP、續跑、取消 |
| `zip.pick` | 選擇本機 ZIP |
| `index.clear` / `index.rebuild` | 清除／重建搜尋索引（debug） |
| `log.view` / `log.share` / `log.save` | 查看／分享／存到 Download |
| `clear.list` / `clear.recent` | 清除首頁記錄／最近閱讀 |
| `feedback` | 意見回饋 |
| `ai.search` | AI 語意搜尋 |

### `after.<label>`：互動操作落定後的取樣

`AppLog.tickLater(label)` 會在操作後 0.8–1.5 秒補一列 `event=tick`，`note` 以
`after.<label>` 開頭並附 `heap=used/capMB`（VM service `getMemoryUsage`，不帶
GC，成本低）。`op` 行記的是**點下去那一刻**的 RSS；字體切換、側欄展開、
搜尋結果套用這些分配發生在之後的重建幀，只有落定樣本看得到。

- 同一 label 在延遲內重複呼叫只留最後一次：字體滑桿一次拖動會連續觸發十幾次
  `ScriptureDisplaySettings.update`，只寫一列；不同 label 各自計時，互不覆蓋。
  顯示設定不再寫 `op` 行（每幀一次太吵），以 `after.settings.display` 的
  `note` 為準；滑桿本身也改成松手才 `update()`。
- 目前標記：
  - `settings.display`：字體大小／行距／字族／配色／校勘顯示／簡繁模式，
    `note` 帶變更欄位（`font=21 lh=2.0 fam=kai mode=simplified`）；
  - `search.keyword` / `search.catalog` / `search.dict`：首頁三條搜尋管線各自
    的 `finally`，`note` 帶查詢詞；
  - `reader.juan`：整卷讀檔＋解析完成後，`note` 帶 `作品:卷`；
  - `hit.open`：點擊搜尋命中跳轉，`note` 帶 `index`。連續翻命中（真機曾一分鐘
    174 次）只在下一次停頓後記一列，不再逐次寫 `op`；
  - `read.close`：閱讀器整頁退出、回到首頁後；
  - `workpick.open` / `workpick.close`：左側選經欄展開（1.5 秒後）與關閉後；
  - `picker.tab` / `picker.catalog`：選經欄切頁、目錄下鑽後。
- 判讀：連續操作（例如字體 14→32→14）後，`after.settings.display` 列的
  `rss_mb` 應回到原水位；若一階一階往上不回落且 `heap=` 同步變大，才是真的
  留存。`heap=` 只有 usage 逼近 capacity 時才是活集合；差很多是高水位／碎片，
  回到原設定後仍偏高可用 `g1` 的 `purge=` 再確認一次。
- release 不寫；測試或拿不到 VM service 時 `heap=` 為空，其餘欄位照記。

### `[flutter-error]` / `[flutter-error:detail]`：框架例外

`FlutterError.onError` 在 debug 版把例外寫進 `app.log`（前綴 `[flutter-error]`），
同時 `debugPrint` 一行 `SEARCH_DIAG flutter-error …`。佈局類的錯誤（例如
`A RenderFlex overflowed by 1.1 pixels on the bottom`）本身不帶 widget 位置，
所以每場除錯另外留**前兩筆**完整診斷（截斷 3000 字）為
`[flutter-error:detail] …`：內含 `DiagnosticsDebugCreator` 的 widget 鏈與
檔案行號，可直接定位是哪個 `Column`／`Row` 溢出。連續大量重複的溢出只留
`[flutter-error]` 行，避免單一問題灌滿 4 MB 的 `app.log`。

### 解壓階段的細分取樣（`IMPORT batch extract done` / `IMPORT extract sample`）

這兩行只寫進 `app.log`（前綴 `IMPORT`），僅在本機 ZIP 匯入的解壓階段出現，
用來把「解壓為什麼吃記憶體」拆成可對時的步驟，不必再靠事後猜。

- `batch extract done volumes=N wait=Xms unzip=Xms write=Xms json=X.XMB wrss=YMB …`
  每批（12 部或 8 MB）一列，時間全部來自 `Stopwatch`：
  - `wait`：主 isolate `await worker.run(...)` 的全程（含 worker 排隊、解壓、寫檔）；
  - `unzip`：worker 內逐卷解 inner ZIP 的累計耗時；
  - `write`：worker 內 `jsonEncode` + `writeAsStringSync(flush: true)` 的累計耗時；
  - `json`：本批寫出的 JSON 位元組總量；`wrss`：worker isolate 當下的 RSS
    （`ProcessInfo.currentRss`，整程數字，只能當參考）。
- `extract sample works=a/b juans=c batches=n read=Rms wait=Wms unzip=Ums
  write=Kms reg=Gms flush=Fms json=JMB <memory> heap=used/capMB native=…`
  每 5 秒一列（解壓收尾再強制一列），統計的是**上一個窗口**，寫完即歸零：
  - `read`：主 isolate 讀外層 ZIP entry（`entry.readBytes()`）並 `clear()`；
  - `wait` / `unzip` / `write` / `json`：窗口內各批的 worker 側累計（見上）；
  - `reg`：`registerImportedVolumes` + 每部收尾（含每 256 部一次的
    `flushImportProgress`，其中落盤時間另計在 `flush`）；
  - `heap`：VM service `getMemoryUsage` 取**主 isolate** 的 used/capacity（不帶
    GC，成本低）；`native`：`/proc/self/status` + `/proc/self/smaps` 的
    RSS 拆分，格式同 `event=g1` 的 `native=` 行。
  - 判讀：`read+wait` ≈ 主 isolate 這段被佔住的牆鐘時間；`unzip+write` ≈ worker
    真正在算的時間，兩者差距大表示主 isolate 在等。`heap` 小而成長落在
    `native=` 的 `[anon:scudo:*]` 時，就不該往 Dart 堆或解壓緩衝找；`reg`／
    `flush` 若同步放大且 `rss` 跟著跳，則嫌疑在持久化而非解壓。
  - 取樣本身（VM service HTTP + smaps 解析）只在 debug 執行；拿不到 VM
    service 時 `heap=` 為空，其餘欄位照記。

### 控制變數：已移除的 `kFreezeImportUi`

2026-11-23 最後一輪驗證後已刪除 `lib/common/debug_switches.dart` 與
`kFreezeImportUi`。原因是它只在 debug 生效：debug 靠它壓掉匯入期逐部通知，
release 仍會每部作品 `notifyListeners()`，兩種模式行為不一致，release 的面板
開銷無法用 debug 曲線預測。現在 `registerImportedVolumes` /
`flushImportProgress` / `importVolumes` 在兩種模式下都不逐部通知，統一由
`MirrorImporter` 按工作量刷新（下載每 1%／8–32MB、解壓每 256 部、索引每
512 卷）；通知欄是原生更新（每秒最多一次）不受影響，下載圖示也已改成工作中
常亮綠色、不再有 60fps 閃爍動畫。解壓、落盤、建索引流程完全不變。

2026-11-23 那輪曾用「匯入期間 1Hz 強制刷新」解掉索引進度僵住的問題，但
同一份 ZIP 峰值從 737MB 漲回 1288MB：`memory.log` 顯示 27 秒打開下載面板後
RSS 以約 2~2.5MB/s 爬升，索引階段 `n4` 每 60 秒 `d=+110~115MB`，兩個階段
速率相同但工作量單位不同（按秒而非按部/卷）。原因是面板的 `AnimatedBuilder`
合併了五個 listenable，每通知一次就重建**整張**下載面板（幾十個原生文本段落）。
改成按工作量刷新：解壓每 256 部、索引每 512 卷（索引回調本身是每 64 卷一次，
約 2 次/秒，不能每次回調都刷），其餘回調只更新計數與通知欄。進度仍會走動，
重建次數從約 270 次降到約 60 次。

面板本身也拆成按區塊訂閱（標題統計、經目更新、經文下載、搜尋索引、下載隊列、
詞典下載各自一個 `AnimatedBuilder`），任一 manager 通知只重建自己那一塊。
同一原則套用到其他下載器：經文下載按每卷落盤/每部作品刷新（移除 500ms 字節
通知），經目更新按每部作品/每個端目文件（字節只推通知欄），詞典下載按 1%
（1–8MB）步進，鏡像下載按 1%（8–32MB）步進。面板開關現在有配對的
`panel.open` / `panel.close` 日誌，可從 `app.log` 直接判斷某次匯入期間面板
是否一直開著，避免再誤判 A/B 結果。

### `event=g1`：堆探針（活集合 vs 高水位）

debug 版在本機 ZIP 匯入的兩個階段邊界各打一次：解壓開始前（`pre-import`）、
解壓＋落盤結束後（`post-extract`）、索引建完後（`post-index`）。匯入已改成
「先全部解壓落盤，再統一建索引」，兩段不交錯，所以這三個點能把成長歸到其中
一段。網路經文下載（CBETA API）則在 `DownloadManager.startDownload()` 開始前
（`pre-download`）與索引 flush 後（`post-download`）各打一次。顯示設定連續變更
停止 3 秒後也會打一次 `post-settings`（每 session 最多 3 次，`purge=false`，
避免測量本身把 RSS 修掉），用來分離排版快取與 Dart 堆。離線全文搜尋在掃描
結束時打 `post-scan`（每 session 的前 3 輪與之後每 5 輪各一次；`purge=false`、
`gcAll=true`，每個 worker 都先 GC），因為 worker 池在掃描結束 3 秒後就釋放，
之後那四個 isolate 的堆再也量不到。結果頁被其他路由完全蓋住、正要拆 worker 池
時再打一對 `pre-overlay-release`（拆池前、`gcAll=true`）與
`post-overlay-release`（拆池 2 秒後、`purge=true`），用來分辨「離開結果頁時
掉下去的那 1GB」是 worker 堆還是 scudo。App 從**內部**連自己的 VM service
（`Service.getInfo().serverUri`），對每個 isolate 呼叫 `getAllocationProfile`，
（至少）第一刀帶 `gc=true`（先做一次完整 GC 再取樣）。目的是回答「RSS 地板
是活物件還是碎片」——Dart 的 old-gen 標記清除後**不還頁給系統**，被收掉的
垃圾仍算在 RSS 裡，光看 RSS 分不出來。

- `note` 格式（每 isolate 一列）：
  `iso=<isolate 名> heap=<heapUsage>/<heapCapacity>MB
  ext=<externalUsage>MB top=<類別>=<MB>|<類別>=<MB>…`。
  **每個 isolate 都帶 `gc=true` 的只有 `post-scan`**（`gcAll: true`）：四個
  worker 的垃圾不清掉就分不出活物件與高水位，代價是每個 isolate 各做一次完整
  GC；其餘探針只對第一個 isolate 帶 `gc=true`。VM service 的
  `getAllocationProfile` 不接受 `gc=false`（會回 `Invalid params`），逐個傳
  布林值會讓 worker 的列整批消失，只剩下 `iso=main`——2026-11-22 那輪就是
  這樣漏掉四個索引 worker 的。
- `heapUsage` 是 GC 後的活位元組，`heapCapacity` 是堆高水位：
  - `usage` 遠小於 `capacity`（例如 300/1900 MB）→ 高水位／碎片，活集合其實
    不大，去修 batch churn 或週期性重建 worker 就夠；
  - `usage` 貼近 `capacity` → 真活物件，照 `top=` 的前幾大類別追持有者。
- `top=` 只列大於 512 KB 的前五大類別（shallow size；類別參照欄位是
  `classRef`、位元組欄位是 `bytesCurrent`，舊 SDK 的 `class`／`bytes` 已不存在，
  讀錯鍵會整段空白）；`_Uint8List`
  ／`_List` 這類底層類別要按 isolate 用途解讀（解壓 worker 的位元組緩衝、
  索引池的解析結果、主 isolate 的持久化表…）。
- `native=` 列（每輪最後一列）：`/proc/self/status` + `/proc/self/smaps` 的
  整程 RSS 拆分 `vmRss=… anon=… file=… shmem=… swap=… data=…MB`，`top=` 是
  RSS 前五大映射（`[anon]`／`[heap]`／`/system/...`／`/data/...`），
  `sum=` 是按映射標籤聚合的總量（`[anon:scudo:primary]=1234MB(37)` 表示該
  標籤 37 個映射合計 1234MB；`file` 是所有檔案映射之和）。各 isolate heap
  加起來遠小於 `vmRss` 時，就看這裡：`anon` 大是 native malloc 或 VM 不還
  的頁，`file` 大是檔案映射。**只看 top5 會被騙**：scudo 可能散在幾十個
  映射裡，每個都不大、總和卻是 GB 級。
- `tree=` 列：VM service `getProcessMemoryUsage` 的整程保留樹。`DartVM=`
  是 VM 自己統計的總量，方括號內是每個 `IsolateGroup` 的 heap 容量與
  `Used/Free`、`Page Cache`、`Timeline` 等子項；其餘是映射檔（版本號、
  `kernel_blob.bin` 等）。判讀：`DartVM` 小於 RSS 時，差額就是 VM 統計不到
  的 native 映射（scudo 等），不是 Dart 堆高水位。
- 同一列尾端還有 `isos=<數量>` 與 `purge=<前>-><後>MB rc=<a>/<b>`：取樣後
  立刻用 FFI 呼叫 bionic 的 `mallopt(M_PURGE_ALL/M_PURGE)`，把 scudo 裡
  「已釋放但沒還給系統」的分頁強制釋出。`rc` 是兩次呼叫的回傳值（成功通常
  是 `1`；`-1`/`0` 表示這個 Android 版本不吃這個參數）。`purge` 掉很多 →
  RSS 是 malloc 高原（churn 造成），不是活物件；幾乎不掉且 `rc` 正常 →
  那些頁仍被配置器視為在用，才可能是真的洩漏。非 Android／查不到符號時
  沒有 `purge=`。
- 同一個 purge 也接在匯入結束的 `finally`（網路與本機 ZIP、成功/失敗/取消
  都算）：`AppLog.trimNativeMemory()` 在 release 也會執行，收尾時回收
  worker 池與 scudo 空白頁，`memory.log` 會多一列 `op=purge`。
- 拿不到 VM service（release、測試環境）時靜默跳過，不寫任何列。

判讀重點：

- RSS 平穩（只有小幅升降）→ 沒有泄漏。
- RSS 隨作品數持續上升且 `peak` 同步攀升 → 找開始上升的批次。
- 最後一列停在 `event=tick`、`phase=extract` 且沒有 `event=end` → App 在解壓
  途中被系統殺掉。
- 重開 App 後，崩潰那一輪會變成 `memory.log.1`，新 session 寫新的
  `memory.log`；兩份都會被匯出，所以先匯出再重試最穩。
- 想知道記憶體帳記在誰頭上：把 `event=call` 各編號的 `maxd` 對照同一秒的
  `tick` 列 `rss_mb` 斜率。`x` 缺省、`ms` 短而 `maxd` 穩定為正的編號才是真兇；
  `x≥2` 的列（例如 `n4` 建索引池最多 4 路並行）的 `d` 含別條管線的分配，只能當參考。
- 想知道匯入後的 RSS 是活物件還是收不回的高水位：看 `event=g1` 的
  `heap=usage/capacity`（見上節）；RSS 本身分不出這兩種。
- 分步匯入後先比 `post-extract` 與 `post-index`：RSS 在 `post-extract`
  就到位、`post-index` 幾乎不變 → 成長在解壓／寫檔階段；反之才往索引池找。
- `post-scan` 的 worker 列用來回答「離線掃描峰值是不是 worker 撐的」：四個
  `cbeta-offline-scan` 的 `heap=usage/cap` 都遠低於 `cap` → 高水位（churn），
  把池提早收掉最有效；`usage` 貼近 `cap`、`top=` 是 `_Uint8List`／`String`
  → 解析結果或 `.sidx` 快取真的活著，對照下一節的 `read`／`rb`／`meta`／`vol`。
- `pre-overlay-release` 與 `post-overlay-release` 是同一現場的前後對照：前者
  `isos=5`、有四個 worker 的 `heap=used/cap` 與 `native` 拆解，後者拆完池只剩
  `main`。兩者的 `vmRss` 差＝worker 池＋可回收頁；若差額大而 `purge` 只掉一點，
  代表這些頁只有 isolate 死亡時才還給系統，提早拆池就能拿回來。
- `post-release` 是掃描結束 4 秒後（3 秒拆池＋1 秒 purge）的補採樣，前 3 輪與
  之後每 5 輪各一次：`post-scan` 拍的是池還活著的現場，兩者相減就是四個
  worker 與其快取的實際成本；池其實早於開閱讀器就拆掉時，這個探針仍會留下資料。
- `op=pool.teardown`／`op=pool.released` 各附一行 `vmRss`／`anon`／`swap`／
  `data`：前者在新查詢把舊池殺掉前拍，後者在拆池 1 秒後、`purge` 之前拍。
  兩者與 `post-scan` 三點連起來，就能分辨「池活著的高水位」與「主 isolate
  這趟查詢自己留下的原生記憶」。`op=pool.reclaimed` 是拆池 15 秒後的便宜樣本：
  isolate 被 kill 後 VM／allocator 不會立刻還頁，2026-11-24 那輪實測拆池
  1 秒時 scudo primary 仍有 1541MB，約 15～20 秒後才落到 400MB 級。
  這三行只讀 `/proc/self/status`（幾 KB），不用完整 smaps——smaps 解析本身
  就有配置，放在每輪都跑的節點上會污染要量的原生水位。
- 二十連搜實測：`post-scan` 的 scudo primary 從 243MB 爬到 1515MB，但
  `pool.released`（+1s）幾乎不變，`post-settings`（池已死約 80 秒）只剩
  408MB。多數頁要等 isolate 解體完成才還，`purge` 在 +1s 收不到。
- `after.hit.open`（閱讀器跳搜尋命中）與 `op=juan.select`／`juan.change` 的
  note 附 `img=live/cached pending=N imgMB=`（ImageCache 活躍張數／快取張數／
  待載入數／快取位元組）。`after.reader.juan` 另附 `imgs=N`（該卷解析出的
  `<img>` 總數）。三者一起看：命中跳轉時 RSS 直線上升、Dart 堆卻持平，
  而 `imgs` 很大、`imgMB` 同步逼近上限 → 原生記憶體在圖片解碼，不在經文。
  2026-11-24 那輪：T1579 與 A1057 都是 `imgs=0`、`img=1/1 imgMB=0.3`，
  圖片已排除，原生成長要往排版／結果列表找。
- 若 `purge=` 一口氣掉回接近 `pre-import` 的 `vmRss`，那些頁只是 scudo
  還沒還給系統；真正的活物件不會被 purge 收走。
- 網路下載路徑先比 `pre-download` 與 `post-download`：RSS 增量幾乎全在
  `post-download` 的 `heap`／`native` 裡、且同一部作品（`note=w=`）的 tick 同步
  跳升 → 峰值來自整部 ZIP 與全部卷 HTML 同時存活，下一步應改流式解壓；若
  `native` 的 `[anon:scudo:*]` 才是大頭，則先看寫檔／索引的 churn。
- 探針的第一刀 `gc=true` 已經做過完整 GC，之後 `vmRss` 仍高、`heap` 很小，
  且 `isos=1`（worker 全死）→ 不是 Dart 堆高水位，也不是 worker 沒收尾；
  先看 `tree=` 的 `DartVM` 是否只佔一小塊，再看 `sum=` 把剩額記在哪個
  native 標籤（通常是 `[anon:scudo:primary]`）。2026-11-23 修復前那輪：
  `post-extract` vmRss 1992 / `DartVM` 約 300 / 主 heap 137MB，
  其餘約 1.7GB 在 scudo，`purge` 只掉 25MB。同日修掉逐部 UI 刷新、圖示
  改常亮並把 flush 放寬到 256 部後：解壓期 RSS 全程 502~601 且不再隨作品數
  上升，`post-extract` 533、`post-index` 576、結束 625、峰值 737；`d4` 每
  60 秒的 `d` 從 +210MB 降到 +39MB。

### 離線全文掃描：worker 讀取量與池生命週期

離線全文搜尋的四個 worker（isolate 名 `cbeta-offline-scan`）在 debug 掃描
期間多印三類 `debugPrint`（只進 debug console，不寫 `memory.log`）：

- `SEARCH_DIAG offline chunk … read=RMB`：這一 chunk 所有 worker 從 `.sidx`
  段檔實際讀出的位元組總和（合併區塊讀＋逐卷讀）。用來分辨掃描峰值是 I/O
  撐出來的，還是解析結果撐出來的。
- `SEARCH_DIAG offline workers rr= rb=MB br= bb=MB meta=MB scratch=MB rd=N | …`：
  每個 worker 一組、以 ` | ` 串接。`rr`／`rb` 是合併區塊讀的次數／位元組，
  `br`／`bb` 是逐卷讀的次數／位元組，`meta` 是該 worker 的 `.sidx` 段清單
  快取佔用，`scratch` 是共用的掃描區塊緩衝（上限 32MB），`rd` 是 reader
  快取條目數。判讀：
  - `rb` 大 → 命中的卷散落在不同段，區塊合併吃不到，往段配置或查詢字集找；
  - `bb` 大 → 逐卷路徑在跑，檢查段檔是否缺塊或版本戳記不符；
  - `meta` 貼近預算（16MB）→ 段清單吃滿，是設計值，不是洩漏；`scratch`
    正常應該停在單一區塊大小（幾 MB），若貼近 32MB 表示有大段被整塊讀入；
  - `read` 很小而 `g1 post-scan` 的 worker `heap` 仍大 → 記憶體在解析結果／
    段清單，不在檔案位元組。
- `SEARCH_DIAG offline pool spawn n=N ms=X totalMs=Y`：每個 worker 冷啟動
  一行。每換一次字就拆池、下一趟重拉，`ms` 是單次 spawn（含 handshake）
  的耗時，`totalMs` 是整程累計。I/O 只有十幾 MB 而 spawn 動輒數百毫秒時，
  「每查詢重建池」本身就是該量的固定成本。
- 區塊讀現在直接讀進每個 worker 共用的一塊緩衝，解碼掃完就覆蓋，只把命中數／
  行首／標題帶回掃描循環。舊版把每卷 `sublistView` 放進 24MB 卷快取，視圖釘住
  整個區塊，一輪全藏約 800MB 的區塊配置全進 scudo high-water；現在常駐的只有
  幾 MB 的 `scratch`。若 `post-scan` 的 worker `heap` 仍高，先看 `meta` 與
  `read`，而不是期待 `scratch` 變大。

掃描池的生命週期：`finished` 後 3 秒（且沒有展開在跑）主動
`_releaseOfflineScanPool()`，再過 1 秒 `AppLog.trimNativeMemory()`（`op=purge`，
release 也生效），把 worker 的 Dart old-gen 與 scudo 空白頁還給系統。若 3 秒
到點時還有展開在跑，計時器會自己再等一輪，而不是就此放棄；最後一次展開結束
時也會重新排程。這點很關鍵：使用者常常一看到結果就點開卡片，展開拖過 3 秒
的話，舊行為會讓池一路活到下一次搜尋或離開頁面——二十連搜實測閒置 RSS 因此
停在約 2.1GB，開閱讀器拆池後才掉回 750MB。展開單部命中時若池已釋放，退回
主 isolate（`maybeSharedOfflineScanPool()`），不會為了展開再拉起四個 isolate。
`post-scan` 探針一定在池釋放前打，否則四個 worker 的列會整批消失（`isos=1`），
所以有探針的那一輪拆池會晚 1～2 秒（debug 限定）。

**這四行 worker 的 `heap=` 不能相加。** 四個 `cbeta-offline-scan` 與主 isolate
在同一個 isolate group，`getAllocationProfile` 回報的是同一個群組堆在不同
時刻的數字；`sum=` 裡根本沒有獨立的「Dart heap」標籤，Dart 堆只能落在
`[anon]` 的總量裡（二十連搜 post-scan 的 `[anon]` 只有 339MB）。所以
「4 × 248MB ≈ 1GB 的 worker 堆」是誤讀：真正該追的是 `sum=[anon:scudo:primary]`
那條（同輪 1483MB），不是 worker 的 `heap=`。

掃描期間的 UI 重建也收窄了：只有第一次與掃完那一次會整頁 `setState`，
中途每 300ms 的 publish 只改欄位並 bump `_offlineResultsTick`，由正文分區的
`ValueListenableBuilder` 單獨重建。日誌上的差別是 `SEARCH_DIAG offline publish`
照樣每 300ms 一行，但夾在中間的 `render sections`／`building dictionary section`
會大幅變少——如果還跟 publish 一樣密集，代表有別條路徑在整頁重建（例如
經目／字典載入完成），要另外找。順帶一提，publish 的節流原本有個漏洞：
定時器發完之後，緊接的下一筆進度事件會立刻再發一次，二十連搜實測同一秒
可看到 6 行 publish（應為 3～4）；現在會補足剩餘間隔，publish 與正文分區的
重建次數都減半。

### CBETA API 經文下載路徑（8 小時長跑）

`DownloadManager.startDownload()` 以「整部作品的 ZIP」為單位：ZIP 全量讀進
記憶體、解壓成該作品所有卷的 HTML 字串後才逐卷落盤（`work_archive.dart`），
所以峰值取決於單部最大作品，與 `apiRateLimiter` 的並發數無關。debug 版會寫：

- `begin` 列 `note=cbeta-api`、`phase=down`；5 秒 `tick` 的 `works`／`juans`
  隨每部／每卷更新（`_storeVolume` 落盤後同步）；
- 每部作品收尾一列 `event=tick … note=w=<work>`，可把 RSS 跳升對到當時下載的
  作品；
- `pre-download` / `post-download`（`event=g1`）各一刀，用來分辨成長是 Dart 堆、
  scudo 原生頁還是檔案映射；
- `end` 列 `note=cbeta-api` 帶最終 `works`／`juans`；取消或例外也會寫（`finally`）。

`memory.log` 上限 4 MB、每列 `flushSync`：長跑途中不輪替；即使程序被系統殺掉，
重開 App 時 `main()` 會自動匯出，`memory.log`（或已被輪替的 `.1`）都能取出。

## 五、常見問題

- **只有 `xuefo_debug_log.txt`、沒有 `xuefo_memory_log.txt`**：新版匯出一定
  會產生兩個檔案；缺檔表示安裝的還是拆分前的舊 APK，請重新安裝 debug 包。
- **`xuefo_memory_log.txt` 裡只有「memory.log 不存在」**：這版 App 啟動後
  就會建立 `memory.log`；看到這行表示檔案根本不存在，通常是舊 APK 或日誌
  初始化失敗，請把檔案開頭的 `version` / `apkInstalledAt` 檔頭一起回報。
- **找不到日誌**：確認安裝的是 debug APK；release 不建立 `files/logs/`。
- **重開 App 後上一輪不見**：`memory.log` 會輪替成 `memory.log.1`，匯出包含
  兩者；`app.log` 不會清除，只有超過 4 MB 才輪替。
- **原生 OOM 沒有堆疊**：`native_crash.log` 通常為空，判斷依據是
  `memory.log` 最後幾行與 `app.log` 最後一個 `IMPORT` 事件。
- **MediaStore 查不到分身檔案**：shell 是 user 0，分身是 user 900，
  `content query` 可能看不到；改用 `/storage/emulated/900/...` 路徑，或
  在裝置上用檔案管理器把 `Download/xuefo_logs/` 複製出來。

## 六、回報時要給什麼

只需要 `xuefo_memory_log.txt`（簡潔時間線）。若問題與事件順序、網路錯誤或
索引有關，再附 `xuefo_debug_log.txt`。兩者都只有幾十 KB 到幾百 KB。