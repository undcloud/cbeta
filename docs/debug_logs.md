# Debug 日誌與 adb 取回

本文件說明 App 會寫哪些日誌、如何從裝置取回、以及每個檔案怎麼看。

**release 版預設不寫日誌**，但**可以開啟**——這點很重要，因為「啟動慢」這類
問題**必須在 release 上量才準**：debug 包帶著 79.7 MB 的 `kernel_blob.bin`
（Dart JIT 位元組碼），冷啟動要走完整個 JIT 流程，實測比 release 慢 4 倍以上。
也就是說，在 debug 包上追啟動耗時，追的其實是 debug 的假象。

開啟方式（實作見 `lib/common/perf_diagnostics.dart`）：

```bash
# 打一支專用的「診斷版 release」
flutter build apk --release --dart-define=BENCHMARK_LOGS=true
```

`BENCHMARK_LOGS` 是**編譯期常數**，這點很關鍵：關閉時 Dart AOT 能證明
`PerfDiagnostics.enabled == false`，把整套日誌分支、日誌字串、CSV 表頭全部
移除。實測差別（armeabi-v7a release）：

| | APK | `libapp.so` | `perf.log` 等字串 |
| --- | --- | --- | --- |
| 正式包（無旗標） | 49.59 MB | 9,634,396 | **0** |
| 診斷包（有旗標） | 49.88 MB | 9,945,692 | 有 |

**所以正式包不會因為這個功能變大或變慢。** 早期版本曾用「執行期標記檔」
（`files/logs/.enable-release-logs`）開關，那種做法需要可變狀態，AOT 無法
判死，實測**有無旗標的包位元組完全相同**（都 52,307,238 bytes），等於正式包
白白背著整套日誌程式碼——已移除。

debug 包不受影響，一律開啟。Android 原生 crash logger 仍只在
`FLAG_DEBUGGABLE` 安裝包掛載。

已做過的記憶體實驗與量到的效果（含已否定的方案）記在
[memory_experiments.md](memory_experiments.md)，動新實驗前先看那張表。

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
| `perf.log` | 毫秒粒度的「速度」時間線：啟動各階段耗時 ＋ 每秒繪製幀彙總（見第五節） | debug App 啟動時建立並一直追加；上限 2 MB，超過輪替為 `perf.log.1` |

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

**匯出位置依 Android 版本不同**（`MainActivity.saveExported`）：

- **Android 10+**：`MediaStore.Downloads` → 公有 `/sdcard/Download/xuefo_logs/`。
- **Android 9 及以下**（例如 TRT-AL00 Android 8.1）：沒有
  `MediaStore.Downloads`（該類別 API 29 才加入），改寫 App 專屬外部目錄
  `/storage/emulated/0/Android/data/io.gitee.undclouds.cbeta/files/Download/xuefo_logs/`。
  這個目錄 `adb pull` 可直接讀、不需 root 或儲存權限。
  **注意**：舊版程式碼把整個匯出用 `@RequiresApi(Q)` 包住，Android 9 及以下
  `main()` 的自動匯出會被整段跳過，`Download/xuefo_logs/` 永遠是空的——此時
  `adb pull` 拿到的會是同名的 shell 錯誤檔（`run-as: ... not debuggable`），
  不是日誌。已修正。

公有目錄會有**兩個分開的檔案**。
兩個檔案開頭都有一段 `===== xuefo logs export =====` 檔頭，記錄
`version`、`apkInstalledAt`、`logsDir` 與各私有日誌的大小（`missing`
表示該檔不存在），可先看它確認手機跑的是哪一版。檔頭之後，
`xuefo_memory_log.txt` 的主體是一張 CSV 表（上一輪在前、本輪在後），
可直接匯入表格軟體；用 `pandas` 時跳過檔頭、以 `sec,event,...` 那列為
欄名即可。

| 公有檔案 | 內容 | 用途 |
| --- | --- | --- |
| `Download/xuefo_logs/xuefo_memory_log.txt` | `memory.log.1` + `memory.log`（合併成一張 CSV，只有一個表頭） | 簡潔，Excel／Numbers 直接開，先看這個 |
| `Download/xuefo_logs/xuefo_debug_log.txt` | `app.log.1` + `app.log` + `native_crash.log` + `perf.log.1` + `perf.log` | 詳細，需要追事件與「哪一段慢」時看這個 |

adb 取回（Android 10+，公有 Download）：

```bat
adb pull /sdcard/Download/xuefo_logs/xuefo_memory_log.txt ./xuefo_memory_log.txt
adb pull /sdcard/Download/xuefo_logs/xuefo_debug_log.txt ./xuefo_debug_log.txt
```

**Android 9 及以下**（TRT-AL00 等舊機，匯出在 App 專屬外部目錄）：

```bat
adb pull /storage/emulated/0/Android/data/io.gitee.undclouds.cbeta/files/Download/xuefo_logs/xuefo_debug_log.txt
adb pull /storage/emulated/0/Android/data/io.gitee.undclouds.cbeta/files/Download/xuefo_logs/xuefo_memory_log.txt
```

若上面兩個位置都找不到檔案，先確認裝的是帶 `BENCHMARK_LOGS=true` 的診斷包
（正式 release 不寫日誌）。可用 `adb shell ls` 比對：

```bat
adb shell ls /sdcard/Download/xuefo_logs/
adb shell ls /storage/emulated/0/Android/data/io.gitee.undclouds.cbeta/files/Download/xuefo_logs/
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

## 三、取回方式 B：直接拉私有目錄（**僅限 debug APK**）

`run-as` 依賴 `FLAG_DEBUGGABLE`，**release 包（含 `BENCHMARK_LOGS=true` 的診斷
版）一律被拒絕**，會得到這樣一行錯誤而非日誌：

```
run-as: Package 'io.gitee.undclouds.cbeta' is not debuggable
```

若把這行重定向存檔（`run-as ... > perf.log`），檔案裡就只有這 61 字節的錯誤，
很容易誤以為「日誌沒寫」。診斷版 release 請一律走**方式 A**（App 啟動 2 秒後
會自動匯出到公有 `Download/xuefo_logs/`，切到背景時再刷新一次）。

debug 包且非分身時可以用 `run-as`：

```bat
adb exec-out run-as io.gitee.undclouds.cbeta cat files/logs/memory.log > memory.log
adb exec-out run-as io.gitee.undclouds.cbeta cat files/logs/memory.log.1 > memory.log.1
adb exec-out run-as io.gitee.undclouds.cbeta cat files/logs/app.log > app.log
adb exec-out run-as io.gitee.undclouds.cbeta cat files/logs/perf.log > perf.log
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
| `n6` | `scan.postings` | 同上 | 維護／升級時預建段倒排 `.cpi` |
| `n7` | `scan.trim` | 同上 | 索引更新共用池時，掃描收尾清 worker 快取（不拆池） |
| `p1` | `scripture.parse` | `lib/scripture/parser.dart` | 整卷 HTML → `ScriptureLine`（同步入口 `tracedSync`） |
| `r1` | `reader.loadJuan` | `lib/reader/reader_page.dart` | 閱讀器取卷 |
| `h1` | `home.search` | `lib/home/home_page.dart` | 首頁搜尋調度 |
| `a1` | `search.fetchBatch` | `lib/search/search_api.dart` | 全文請求 |
| `a2` | `search.facets` | `lib/search/search_facets.dart` | 本地分面統計（離線面板展開時；聯網已有伺服端 facet 則跳過。同步入口 `tracedSync`） |
| `a3` | `search.facetFilter` | 同上 | 依選取過濾結果（同步入口 `tracedSync`） |
| `w1` | `picker.json` | `lib/work_picker/work_picker_page.dart` | 經目／選單 JSON 快取 |
| `f1` | `dictionary.search` | `lib/dictionary/fodict_service.dart` | 詞典查詢 |
| `f2` | `dictionary.warm` | 同上 | 詞典索引預熱 |
| `f3` | `dictionary.suggest` | 同上 | 候選詞典 key 掃描 |
| `f4` | `dictionary.loadFonts` | `lib/dictionary/dictionary_font_loader.dart` | 詞典隨包擴展字體註冊 |
| `f5` | `dictionary.syncFontPack` | 同上 | 公有字典字體包隱式下載同步 |
| `i1` | `ai.search` | `lib/ai/ai_search_page.dart` | AI 語意檢索 |
| `t1` | `catalog.load` | `lib/download/catalog_cache.dart` | 經目目錄載入 |
| `u1` | `update.downloadApk` | `lib/app_update/app_update.dart` | APK 下載 |

操作代碼（200ms 內相同代碼只記一次，避免多層 listener 重複）：

| 代碼 | 使用者操作 |
| --- | --- |
| `app.pause` / `app.resume` | App 切到背景 / 回到前景 |
| `panel.open` | 開啟下載／離線資料面板 |
| `search` / `search.more` / `search.retry` | 首頁搜尋、載入更多、重試 |
| `facet.open` / `facet.close` / `facet.pick` / `facet.apply` / `facet.clear` | 展開／收起篩選面板、暫存點選（`note` 記 `組=值+`／`組=值-` 區分選中／取消，作者維度再附映射後的編號 `creator=法藏(A002450|A003668)`）、按「套用篩選」發起全域重查（`note` 記選取數）、清除篩選 |
| `goto` | 首頁 Goto |
| `catalog.open` | 開啟經目查詢結果 |
| `workpick` / `reader.workpick` | 首頁／閱讀器選擇佛經 |
| `read.open` / `reader.open` | 首頁開啟經文 / 閱讀器載入 |
| `juan.change` / `juan.select` | 上一卷／下一卷、選卷 |
| `reader.search` | 卷內搜尋 |
| `bookmark.toggle` / `bookmark.list` / `bookmark.open` | 書籤新增/取消、列表、開啟 |
| `dict.lookup` / `copy` / `copy.cite` / `share` | 查詞典、複製、複製引文、分享 |
| `offline.toggle` / `offline.expand` / `offline.expand.done` | 離線模式切換、展開離線命中、展開完成（`note` 記 `passages` 數；點開一部經展開該部全部待展開命中） |
| `dl.start` / `dl.cancel` / `dl.resume` / `dl.clear` / `dl.remove` | 經文下載佇列操作 |
| `update.prompt` / `update.download` | App 更新提示／下載 |
| `update.catalog` / `update.pause` / `update.resume` / `update.delete` / `update.clear_orphaned` | 經目更新操作 |
| `mirror.start` / `mirror.local` / `mirror.resume` / `mirror.cancel` | 鏡像網路匯入、本機 ZIP、續跑、取消 |
| `zip.pick` | 選擇本機 ZIP |
| `index.clear` / `index.rebuild` | 清除／重建搜尋索引（debug） |
| `log.view` / `log.share` / `log.save` / `log.clear` | 查看／分享／存到 Download／刪除日誌（debug） |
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
避免測量本身把 RSS 修掉），用來分離排版快取與 Dart 堆。離線全文搜尋**不再**
每輪打 `post-scan`／`post-release`／`pre-overlay-release` 探針：`getAllocationProfile`
本身會在全量 GC 時把 worker 的臨時物件推到高水位，二十連搜實測反而讓 scudo
secondary 一路長大。現在掃完只在 `memory.log` 留兩行便宜樣本：`op=scan.done`
（`/proc/self/status`，不掃 smaps）與 `op=iso`（各 isolate 一次 `getMemoryUsage`），
同時釋放 worker 池並呼叫 `trimNativeMemory()`；逐輪的 I/O 與快取成本直接看
`SEARCH_DIAG offline workers`。
需要 worker 視角的堆時，啟動預建倒排那一次仍有 `pre-postings`／`post-postings`
兩刀（`gcAll=true`），那是每行程只跑一次的現場。`debugHeapProfile` 仍可用於
匯入（`pre-import`／`post-extract`／`post-index`／`pre-download`／`post-download`）。
App 從**內部**連自己的 VM service（`Service.getInfo().serverUri`），對每個
isolate 呼叫 `getAllocationProfile`，（至少）第一刀帶 `gc=true`（先做一次
完整 GC 再取樣）。目的是回答「RSS 地板是活物件還是碎片」——Dart 的 old-gen
標記清除後**不還頁給系統**，被收掉的垃圾仍算在 RSS 裡，光看 RSS 分不出來。

- `note` 格式（每 isolate 一列）：
  `iso=<isolate 名> heap=<heapUsage>/<heapCapacity>MB
  ext=<externalUsage>MB top=<類別>=<MB>|<類別>=<MB>…`。
  **每個 isolate 都帶 `gc=true` 的只有 `post-postings`**（`gcAll: true`）：四個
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
- 離線搜尋池只在**一輪查詢內**存活：掃描 finished 後 2 秒（展開還在跑則順延，
  等展開的 `finally` 再排一次）整池釋放，下一輪搜尋或展開由
  `sharedOfflineScanPool()` 按需重建（冷啟四個 worker 實測 ~10ms；只展開一卷
  時 `runExpand` 只起一個 worker）。**連續換字（間隔 < 掃描+2s）時，上一輪的
  收尾計時會被 `_stopOfflineScan()` 提前兌現：立刻釋放＋補一組
  `scan.done`/`gc`/`iso`/`purge`**（展開在跑則仍交給計時器）。15:52 日誌第一
  段（一～九連搜）沒有這個接線，收尾計時每輪都被 cancel，池跨七輪常駐、
  一次 `scan.done` 都看不到，收尾水位 650→933MB；第二段（十連搜起使用者
  放慢節奏）每輪都有收尾，水位才回到 ~900MB。2026-11-26 13:03 的 20 連搜
  （每輪展開一卷、池全程不拆）收尾水位 `679→1793MB`（≈+58MB/輪），與拆池
  版本一樣；同一份內存在閱讀器蓋住結果頁、池被釋放後 10 秒內從 2.0GB 掉到
  0.86GB → 增量綁在活著的 worker 上，留池換不到斜率。
  「連續搜尋的 RSS 是否持平」直接看 `op=scan.done` 與 `tick` 的 `rss_mb`。
  正常每輪都會看到一次 `offline pool spawn`（搜尋四行；只點開經卷時一行）
  與一組收尾四行；若連續搜尋時成排缺 `scan.done`，代表接線又斷了。
  歷史見 `docs/memory_experiments.md` 實驗 8/9/12（留池）、13（按卷）、14
  （收尾釋放）、15（换字立即釋放＋展開快取 4→1）。
- `op=scan.done` 是掃完（含展開）2 秒後的便宜樣本（只讀 `/proc/self/status`）。
  同一輪收尾會先**釋放整池**（索引更新正在共用池時不能拆，改走
  `OfflineScanPool.trimCaches()`：只關段正文句柄、丟掃描緩衝），再打
  `op=scan.done`，請 VM 做一次完整 GC（`AppLog.forceFullGc`，
  `memory.log` 多一列 `op=gc gc=<前>-><後>MB`），**GC 之後**才打 `op=iso`
  （各 isolate 的 `getMemoryUsage` 摘要，
  `main=<used>/<cap>MB w=<n> <used>/<cap>MB ext=…`），最後
  `trimNativeMemory()`（`op=purge`）。`op=iso` 排在 GC 後才量得到常駐集；
  池已釋放的一輪 `iso` 只有主 isolate（`w=1`），worker 的殘留要看
  `purge` 的 `前->後`。GC 前量到的 `used` 含未回收垃圾（20:32 的
  `w=4 640–830MB` 就是這種，同輪 `op=gc` 只掉 10–20MB，兩者對不上）。
  - `op=iso` 的 `w=` 很大（post-GC）→ RSS 是 worker 的活物件；`w=` 很小而
    `main=` 也正常（160–210MB）→ 剩下的都在原生配置器／VM 保留區，不必再往
    Dart 物件找。
  - `gc` 掉很多 → 那些頁是「已死但還沒回收」的 old-gen 垃圾（換字把結果換掉
    後留下的）；`gc` 幾乎不掉、`purge` 也不掉 → 才是有真活物件或 scudo
    還握著，先看 `SEARCH_DIAG offline workers` 的 `meta`／`tb`／`rd`。
  - 完整 GC 不便宜，五秒內只做一次；被略過的那輪 `op=iso` 標成
    `scan.done.nogc`，別把它當常駐集。實驗 11 曾讓「展開過的查詢」在節流內
    也補做一次 GC（`op=gc` 標 `scan.done.expand`），2026-11-26 的 APK 復測
    顯示斜率不變（每次展開仍 +56MB），已撤掉：現在只有 `scan.done` 與
    `scan.done.nogc` 兩種標籤。
  - release 沒有 VM service，`forceFullGc` 與 `op=iso` 直接跳過，只剩 purge。
- 結果頁被閱讀器完全蓋住時會立刻**釋放**整個池（不必等 2 秒），回到結果頁
  再重新 spawn；離開頁面（`dispose`）同理。`clearSearch()` 與換字都不拆池
  （那一輪可能還有掃描塊在 worker 上跑），池由整輪結束後的
  `_schedulePostScanCleanup` 釋放。13:03 的日誌顯示：閱讀器蓋住後 RSS 在
  10 秒內從 2.0GB 掉到 0.86GB，這是「增量綁在活著的 worker 上」最直接的
  一筆證據，見 `docs/memory_experiments.md` 實驗 14。
- 早期每輪 `post-scan`／`post-release`／`pre-overlay-release` 的 `g1` 探針
  已移除：二十連搜實測它們本身（全量 GC＋逐 isolate 取樣）就把 scudo
  secondary 從 12MB 推到 654MB，量測污染大於資訊量。現在的 `op=gc` 只做
  一次 GC、不取逐 isolate 的 allocation profile（回傳值直接丟棄），不會
  再生成那批 class 表。需要 worker 視角的堆時仍看啟動預建的
  `pre-postings`／`post-postings`。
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

- `SEARCH_DIAG offline chunk … read=RMB`：這一 chunk 所有 worker 從段檔實際
  讀出的位元組總和（合併區塊讀＋逐卷讀＋命中卷的標題欄）。用來分辨掃描峰值
  是 I/O 撐出來的，還是解析結果撐出來的。
- `SEARCH_DIAG offline workers rr= rb=MB br= bb=MB pg= pv= pb=MB pbuild= tr= tb=MB meta=MB scratch=MB rd=N | …`：
  每個 worker 一組、以 ` | ` 串接。`rr`／`rb` 是合併區塊讀的次數／位元組，
  `br`／`bb` 是逐卷讀的次數／位元組，`pg`／`pv` 是用段級倒排 `.cpi` 回答的
  段數／卷數，`pb` 是讀 `.cpi` 的位元組數，`pbuild` 是本輪現場建置倒排的
  段數，`tr`／`tb` 是命中卷補標題的讀取次數／位元組，`meta` 是該 worker 的
  `.sidx` 段清單快取佔用，`scratch` 是共用的掃描區塊緩衝（上限 32MB），
  `rd` 是 reader 快取條目數。判讀：
  - 單字或詞組查詢第二次以後（`pbuild=0`）應該看到 `rb`／`bb`／`tr`／`tb`
    幾乎為 0、`pb` 只有幾百 KB～幾 MB，`pv` 等於命中卷數；若 `pg>0` 但
    `rb`／`bb` 仍大，代表倒排只覆蓋了一部分卷（新下載或內容更新），逐卷退回
    是預期行為；
  - `.cpi` v3 把每字拆成「摘要 + 位置」兩段：單字查詢只讀摘要（每卷 3 個
    varint），所以常用字的 `pb` 不再隨位置數暴增；詞組查詢才讀整段位置。
    檔案結構壞掉時 `collect` 回 null，該段本輪直接走 `rb`／`bb` 的逐卷掃描，
    不會把「讀不到」誤判成「沒命中」；
  - 第一次查询会看到 `pbuild` 大于 0、`br`／`bb` 接近整段大小：那是在
    用 `readVolumeForPostings` 读正文建 `.cpi`（计入逐卷读），一次性成本；
    同一段之后不该再出现 `pbuild`。建置改成逐卷串流（`SidxPostingsBuilder`），
    峰值只剩压缩后的摘要＋位置与最终档案，不再是整段位置阵列的 4 倍；
  - 启动预建（`n6`）现在固定 2 个 worker，前后各打一次 `g1`：
    `pre-postings`／`post-postings`。若 `post-postings` 的 worker `heap`
    仍高，先看是不是 `pb`／`meta` 没释放，而不是 worker 数量；
  - `rb` 大且 `pg=0` → 走兜底路径（网页版／测试／抢不到段锁／`.cpi` 版本不符）；
  - `bb` 大 → 逐卷路径在跑，检查段档是否缺块或版本戳记不符；
  - 倒排命中的卷只補標題（`titleFacts`）：讀標頭與標題欄兩次小讀，不碰行
    定位表／行首池，並按「卷＋戳記」在 worker 內快取 8192 條；結果卡不顯示
    行首，所以省掉的正是舊 `prefixFacts` 每卷幾十 KB 的隱形 I/O。這類讀取
    計入 `tr`／`tb`（也計入 `read=`）。同一字連搜兩次時第二輪 `tr=0` 就是
    標題快取命中的證據；
  - `meta` 貼近預算（16MB）→ 段清單吃滿，是設計值，不是洩漏；`scratch`
    正常應該停在單一區塊大小（幾 MB），若貼近 32MB 表示有大段被整塊讀入；
  - `read` 很小而 `tick` 的 RSS 仍逐輪上升 → 記憶體在解析結果／段清單／
    標題快取，不在檔案位元組。
- `SEARCH_DIAG offline pool spawn n=N ms=X totalMs=Y`：worker 冷啟動一行。
  池只在**一輪查詢內**存活（收尾釋放，見下），正常每輪搜尋都會再看到四行
  （`n` 從 1 起）；只點開經卷時 `runExpand` 只起需要的一個 worker，只有一行。
  `ms` 是單次 spawn（含 handshake）的耗時，`totalMs` 是整程累計（20:32+13:03
  實測每次 0–36ms，四行合計 9ms 級）。
- 區塊讀現在直接讀進每個 worker 共用的一塊緩衝，解碼掃完就覆蓋，只把命中數／
  行首／標題帶回掃描循環。舊版把每卷 `sublistView` 放進 24MB 卷快取，視圖釘住
  整個區塊，一輪全藏約 800MB 的區塊配置全進 scudo high-water；現在常駐的只有
  幾 MB 的 `scratch`。若 `scan.done` 的 RSS 仍高，先看 `meta` 與 `read`，
  而不是期待 `scratch` 變大。

掃描池的生命週期：`finished` 後排一個 2 秒收尾計時器
（`_postScanCleanupDelay`），到點（展開還在跑則等展開的 `finally` 再排一次）
**釋放整池**，再打 `op=scan.done`，debug 下補一次完整 GC，GC 後打 `op=iso`，
最後 `AppLog.trimNativeMemory()`（`op=purge`，release 也生效）。因此展開過的
查詢會看到兩組 `scan.done`：第一組是掃描完、第二組是展開完；只有第二組是
展開後的常駐集。索引更新正在共用池時不能拆，改用
`OfflineScanPool.trimCaches()`（只關段正文句柄、丟掃描緩衝）。
換字時（`_stopOfflineScan()`）只換會話、不拆池——那一輪可能還有掃描塊在
worker 上跑；池交給整輪結束後的收尾釋放。下一輪搜尋或點開經卷時由
`sharedOfflineScanPool()` 按需重建（搜尋四行、只展開一卷時一行）。
結果頁被閱讀器完全蓋住（`_onRouteTransitionChanged` 轉場完成）或離開頁面
（`dispose()`）時也會立刻釋放池。
13:03 的日誌是這條結論的證據：池全程不拆的那一段，20 連搜展開後水位
`679→1793MB`；閱讀器蓋住、池被釋放後 10 秒內 `1998→862MB`。展開改成按需
拉起 worker 後，不能再退回主 isolate——主 isolate 解析整卷的增量不會隨池
消失（實驗 10 的 `n5 d=+58`）。

**先數 `offline.expand`／`n5` 再比較水位。** 同日 A/B（同一個 APK，各 20 連搜）：
沒有 `offline.expand`／`n5` 的一輪，收尾後 RSS 在 969–1035MB 間來回、20 次後
持平（HWM 1241）；每次點展開的一輪，20 行 `offline.expand`、`n5` 20 次共 3.0s
（平均 150ms，max 527ms），收尾後從 608 爬到 1776MB（約 +55–60MB/次），
`anon` 同幅上升而 `file` 全程 173–179MB。`n7 scan.trim` 的 d 只有 0.3–4MB，
不能再拿它當「已清乾淨」的證據；展開結束排的第二次收尾也可能被下一次搜尋的
`_stopOfflineScan()` 取消，所以不是每輪都有第二組 `scan.done`。

**這四行 worker 的 `heap=` 不能相加。** 四個 `cbeta-offline-scan` 與主 isolate
在同一個 isolate group，`getAllocationProfile` 回報的是同一個群組堆在不同
時刻的數字；`sum=` 裡根本沒有獨立的「Dart heap」標籤，Dart 堆只能落在
`[anon]` 的總量裡（早期二十連搜 `post-scan` 的 `[anon]` 只有 339MB）。所以
「4 × 248MB ≈ 1GB 的 worker 堆」是誤讀：真正該追的是 `sum=[anon:scudo:primary]`
那條（同輪 1483MB），不是 worker 的 `heap=`。

掃描期間的 UI 重建曾收窄到「只有正文分區重建」（`_offlineResultsTick` +
`ValueListenableBuilder`），2026-11-26 已隨正文搜尋 UI 回退一併撤掉：現在
每次 publish（最多每 300ms 一次）都整頁 `setState`，`SEARCH_DIAG offline
publish` 與 `render sections`／`building dictionary section` 的行數會同步。
分區重建的實驗紀錄見 `docs/memory_experiments.md` 實驗 7。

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

## 五、perf.log 怎麼看（啟動慢／滑不動）

`memory.log` 只看得出「記憶體有沒有漲」，看不出「哪一段慢」。`perf.log` 是
毫秒粒度的速度時間線，專門回答低端機的兩個問題：**白屏十秒花在哪**、
**關鍵字搜尋時是掉幀還是真的在算**。release 不建立這個檔案。

CSV 欄位固定：

```
ms,kind,label,rss_mb,peak_mb,detail
1840,phase,launch,142,142,wall=09:12:03.451 dt=0ms procOffset=1840ms
1892,phase,binding,148,148,wall=09:12:03.503 dt=52ms
2106,phase,logging,150,150,wall=09:12:03.717 dt=214ms
3310,phase,services,268,275,wall=09:12:04.921 dt=1204ms
3320,phase,runApp,268,275,wall=09:12:04.931 dt=10ms
3651,frame,window,301,312,wall=09:12:05.262 frames=18 slow=6 jank=33% buildMax=94.2ms rasterMax=41.0ms at=runApp
3720,phase,firstFrame,305,315,wall=09:12:05.331 dt=400ms
9820,phase,search.submit,392,410,wall=09:12:11.431 dt=0ms mode=offline q=菩提
```

- `ms`：**從行程啟動**算起的毫秒，不是從 Dart `main()`。`main()` 第一行的
  `PerfLog.start()` 會讀 `/proc/self/stat` 的 `starttime` 與 `/proc/uptime`
  反推「行程已跑多久」，所以第一列 `launch` 的 `ms` 就是使用者看到白屏的
  實測時長（引擎載入＋Dart VM 起跑都算在裡面）。讀不到 `/proc` 時退回 0 起算，
  第一列的 `procOffset=` 會顯示帶進來的前置時間（0 表示沒量到）。
- `services` 的 `dt=1204ms` 是第一列之後最大的 `dt`：`converter`（簡繁表）等
  初始化是**逐一**列出的，哪一步慢看它自己的 `took=`。
- `kind=phase`：一個時間點，`label` 是節點名，`detail` 有 `dt=`（距上一節點）。
- `kind=frame`：每約 1 秒把這段時間的繪製幀彙總成一列，出現 `phase` 列時
  也會先強制刷一列，所以卡頓窗口會剛好落在節點之前。
  `frames` 幀數、`slow` 超過 33ms 的幀數、`jank` 比例、`buildMax`／`rasterMax`
  最大耗時、`at=` 這個窗口結束時所在的節點名（用來對應是「掃描中」還是
  「首屏出結果」在掉幀）。
- `kind=rotate`：同輪超過 2 MB 就地輪替，新檔開頭會有一列。
- `kind=session`：每次啟動插一列分界。`perf.log` 跨多次啟動累積
  （只有超過 2 MB 才輪替），而 `ms` 每輪都重新從行程起點算，所以看到
  `session` 就表示下一列的 `ms` 重新起算，別把新舊兩輪接成同一條時間線。

啟動節點順序（正常應依序出現）：

| label | 意思 |
| --- | --- |
| `launch` | Dart `main()` 第一行；它的 `ms` 就是（讀得到 `/proc` 時的）白屏時長 |
| `binding` | `WidgetsFlutterBinding.ensureInitialized()` 完成 |
| `logging` | `AppLog` 就緒（`perf.log` 也在這之後才落盤，之前只存在記憶體） |
| `trust` / `settings` / `offlineMode` | 憑證、顯示設定、離線模式載入（仍在首幀前） |
| `firstFrameDeps` | 首幀需要的依賴都好了，緊接著 `runApp` |
| `runApp` | widget 樹交出去 |
| `firstFrame` | 第一幀**真的 raster 上螢幕**（白屏結束）；`launch → firstFrame` 就是使用者體感 |
| `idle` | 延後初始化前的讓幀（`Future.delayed(Duration.zero)`），讓首幀先畫 |
| `converter` / `downloadManager` / `updateManager` / `fodictDownload` / `mirrorImporter` / `indexUpdate` | 首幀之後並行跑的各項初始化 |
| `services` | 上面這些都完成（`_initializeDeferredServices` 結束） |

搜尋節點：`search.submit`（送出）→ `search.dispatch`（三條管線發出）→
`search.firstResult`（離線首屏有結果）／`search.online`（線上回覆）→
`search.done`（離線整輪掃完）／`search.error`。捲動結果列表時每 2 秒標一次
`search.scroll`，點開某部經展開命中時標 `search.expand` / `search.expand.done`
——這兩個是「上下滑不動」最常被怪罪的動作，`at=` 對得上就能立刻判斷。`search.scroll` 只在開始捲動時標
一次（節流 2 秒），本身不做任何運算，不會干擾量測。

**build 路上的同步重活（篩選／分組）**：`search.group`（`groupResultsByWork`
＋位置簽名）、`search.facets`（面板展開時的四維統計）、`search.facetFilter`
（依選取過濾）。這三個只在**單次耗時 ≥16ms（一幀預算）**時才寫一列 `phase`
並帶 `took=`、`n=`（結果數），低於門檻不寫，免得把額度淹掉。所以：
- 看不到這三個 label ＝ 分組／篩選每幀都在預算內，不是變慢的原因；
- 看到 `search.facets`/`search.facetFilter` 的 `took=` 很大 ＝ 面板展開時的
  統計／過濾在拖幀（離線結果要查經目補 metadata，這是最可能變慢的一條）；
- 看到 `search.group` 的 `took=` 很大 ＝ 線上結果數多、每批都在重併分組。

**聯網篩選＝暫存＋套用後服務端重查**：點 chip 只改暫存選取（不發請求）；按
「套用篩選」按鈕後發**一筆**帶欄位參數＋`facet=1` 的請求，節點
`search.facetApply`（送出，`sel=` 選取數）→ `search.facetApplied`（套用完成，
`results=`/`total=`）。它**不佔用 requestToken**，經目／字典不受影響；一段
`facetApply→facetApplied` 的 `dt=` 就是伺服端帶篩選的查詢時間。

判讀要點：

- **白屏十秒**：看 `launch` 的 `ms`。它很大表示時間花在引擎／VM 起跑（與
  Dart 程式碼無關，要往 APK 大小、abi、dex 驗證、首幀之前的原生初始化找）；
  它很小而 `firstFrame` 很大，則是首幀之後的同步初始化在拖（逐一
  看那幾個 `took=`／`dt=` 就能指名）。

  2026-11-28 的低端機基線（`TRT-AL00`，armeabi-v7a），**改動前**：
  `launch=118ms`、`runApp=6968ms`、`firstFrame=15585ms`。三個真凶：

  - `downloadManager took=4530ms`——里面几乎全是 `CatalogCache.load()` 的
    4.4MB `jsonDecode`（同步、卡主 isolate）。**把 `catalog.load()` 挪到
    `runApp` 之后反而更糟**，因为首页 `initState` 会在首帧 build 期间触发它。
    正确做法是等 `endOfFrame` 之后才 `load()`（见 `ScriptureSearchPage.initState`）。
  - `runApp → firstFrame` 差 8617ms，两版 APK 都约 8.5s（改完是 8512ms），
    与任何 Dart 初始化无关。**根因是 `runApp()` 末尾同步调用的
    `scheduleWarmUpFrame()`**：它用 `lockEvents` 把事件循環鎖到第一幀畫完，
    而 warm-up frame **不計入 `FrameTiming`**——所以 `frame` 行看到的
    `buildMax=0.0ms` 是第二幀，誤導性極強。`idle`（`Future.delayed(zero)`）
    之所以花 8 秒，就是被這把鎖擋住，`took=` 等於「主執行緒被首幀佔用多久」。

    **2026-11-28 探針結論（第三次驗證，這次有直接證據）**：

    ```
    runApp.enter      1552ms
    runApp            1589ms   +37ms    ← Dart 建樹完成，極快
    probe.microtask   1632ms   +43ms    ← 微任務立刻執行
    probe.zeroTimer   9928ms   +8296ms  ← timer 等了 8.3 秒
    firstFrame       10874ms
    ```

    微任務 43ms 就跑 ⇒ **Dart 主執行緒是空閒的**，沒有同步程式碼在佔用它。
    0ms timer 等 8.3 秒 ⇒ `scheduleWarmUpFrame` 的 `lockEvents` 鎖住事件佇列
    （只鎖 timer／手勢／`scheduleTask`，不鎖微任務），直到首幀 raster 完成。
    **所以這 8 秒是引擎／GPU 在做首幀 raster，不是 Dart 慢。**
    字體（已證偽，`fonts` 節點在 `firstFrame` 之後）、JSON 解析、`ColorScheme`
    （實測 1–2ms）全都不是原因。

    要量「進程啟動 → Dart main()」這段（引擎載入 `libflutter.so` 31MB＋
    `libicu_capi.so` 20MB、dex 驗證），靠原生側：`XuefoApplication.onCreate`
    記 `SystemClock.elapsedRealtime()`，Dart 用 `xuefo/startup` channel 取回，
    **fire-and-forget** 補寫一列 `label=procOffset`（`beforeDart=` 是關鍵數字）。
    **不能 `await`**：實測在 `runApp()` 之前 await 這個 MethodChannel，平台訊息
    要等引擎就緒才回應，白卡 4.4 秒（`logging → trust` 的 `dt=4423ms`）。

    `label=nativeFirstFrame` 是原生 `FlutterUiDisplayListener` 記的首幀時刻
    （`sinceProcessStart=`）。和 Dart 的 `firstFrame` 對照：
    - 原生明顯早於 Dart → 引擎早就畫完，Dart 的 `FrameTiming` 被拖後
    - 兩者相近 → 慢在引擎 raster 內部

    **2026-11-28 最終實測（含 `procOffset` 與 `nativeFirstFrame`）**：

    debug 包（`BENCHMARK_LOGS` 前的基線）：

    ```
    procOffset        beforeDart=3891ms
    Dart firstFrame   14651ms
    nativeFirstFrame  14733ms   （與 Dart 差 82ms，無合成器問題）
    ```

    **release 診斷包實測（`--dart-define=BENCHMARK_LOGS=true`，TRT-AL00）**：

    ```
    procOffset        beforeDart=243ms
    runApp            334ms
    probe.zeroTimer   434ms      （debug 是 8209ms）
    firstFrame       2075ms
    nativeFirstFrame 2068ms
    啟動 RSS          59MB       （debug 203MB）
    ```

    | 指標 | debug | release |
    | --- | --- | --- |
    | 進程啟動 → main() | 3891ms | 243ms |
    | runApp → firstFrame | ~9100ms | 1741ms |
    | **總白屏** | **14651ms** | **2075ms** |

    ⇒ **「白屏十秒」是 debug 假象**：`kernel_blob.bin` 79.7MB 的 JIT 解析與
    首幀期間的即時編譯佔了絕大部分。release 使用者實際看到約 2 秒。
    release 剩餘的 1.4 秒（converter 629ms → firstFrame 2075ms，期間
    `buildMax=0.0ms rasterMax=275ms`）是引擎首次 raster 冷啟動，Dart 側無解。
    首幀後 `downloadManager took=2903ms`（CatalogCache 4.4MB 同步 jsonDecode）
    會造成啟動後幾秒的互動卡幀（4.8–6.4s 窗口 buildMax 127–170ms），
    這是下一個可優化點。

    **2026-11-29 複測（經目解析挪進 worker isolate 之後）**：

    ```
    firstFrame        768ms   （2075 → 768）
    probe.loop maxLag 141ms / 57ms   （1693 → 兩位數）
    啟動窗口 frame     jank=2% buildMax=12.2ms   （原 jank=25% buildMax=126.8）
    downloadManager took 2063ms（牆鐘，含等 worker；主 isolate 不再被佔）
    fodict took        1394ms（同上，塌縮一半）
    ```

    白屏也順帶降了 1.3s：舊包 UI 線程被 jsonDecode 佔住時，首幀的
    `FrameTiming` 回調要等 UI 線程空出來才能投递、raster 線程還要在 4×A53
    上和它搶核；JSON 進 worker 後兩條路都順了（native 與 Dart 首幀時間
    這次同步在 ~767ms）。

    **教訓**：`took=` 是牆鐘，單核設備上把活挪到 worker 不一定讓牆鐘變短，
    判據要看 `probe.loop maxLag` 與 `frame` 窗口——這正是埋它們的原因。

    **剩餘已知項**（21:24 session 實測）：離線搜尋掃描期間
    `frame jank=31–60% buildMax=203–408ms、rasterMax 小`——主 isolate 被
    掃描發布的整頁重建佔住，屬於「搜索卡頓」條目，與啟動無關。

  - `procOffset=0ms` 表示拿不到進程起點（`/proc/self/stat` 受限、或原生 channel
    未就緒），此时 `ms` 只是 Dart 内相对时间，真实白屏还要加上引擎启动那段。
- **關鍵字卡頓**：只看 `kind=frame` 的 `jank=`／`slow=`／`buildMax=`。
  `buildMax` 很高表示主 isolate 被佔住（重建整頁結果卡），`rasterMax` 很高
  才是繪製太重。配合 `at=` 與上面幾個 `search.*` 節點，就能判斷是「掃描發布
  整頁重建」還是「展開某部經解析整卷」在卡。
- 只有 `slow=0 jank=0%` 但使用者仍說卡，通常是 UI 之外的等待（網路／磁碟），
  這時回頭看 `search.submit` 到 `search.online` 的 `dt=`。

`perf.log` 不會自動出現在公有目錄，它併進 `xuefo_debug_log.txt` 的
`===== perf.log（啟動耗時與卡頓幀）=====` 區塊（`.1` 前 400 行、本輪後 2000 行）。
App 內「查看日誌（debug）」也會把 `perf.log` 放在最前面；「刪除日誌（debug）」
會一併清掉。

## 六、常見問題

- **只有 `xuefo_debug_log.txt`、沒有 `xuefo_memory_log.txt`**：新版匯出一定
  會產生兩個檔案；缺檔表示安裝的還是拆分前的舊 APK，請重新安裝 debug 包。
- **`xuefo_memory_log.txt` 裡只有「memory.log 不存在」**：這版 App 啟動後
  就會建立 `memory.log`；看到這行表示檔案根本不存在，通常是舊 APK 或日誌
  初始化失敗，請把檔案開頭的 `version` / `apkInstalledAt` 檔頭一起回報。
- **找不到日誌**：確認開關有開——debug 包一律開；release 包必須是用
  `--dart-define=BENCHMARK_LOGS=true` 打的診斷包（見本文件開頭）。
  正式 release 包裡日誌程式碼已被 AOT 移除，不建立 `files/logs/`。
- **日誌檔只有 `run-as: Package ... is not debuggable` 一行**：那是**取回指令**
  的錯誤被重定向進檔案，不是 App 寫的內容。release／診斷版 release 都不能用
  `run-as`，改用方式 A：從公有 `Download/xuefo_logs/` pull（App 會自動匯出）。
- **`xuefo_debug_log.txt` 裡沒有 `perf.log` 區塊**：`perf.log` 只從
  `PerfLog.initialize()` 之後才落盤；若啟動極早期就被殺掉，`launch`／
  `binding` 那幾列會留在記憶體緩衝裡而沒寫進檔案。
- **重開 App 後上一輪不見**：`memory.log` 會輪替成 `memory.log.1`，匯出包含
  兩者；`app.log` 不會清除，只有超過 4 MB 才輪替。
- **原生 OOM 沒有堆疊**：`native_crash.log` 通常為空，判斷依據是
  `memory.log` 最後幾行與 `app.log` 最後一個 `IMPORT` 事件。
- **MediaStore 查不到分身檔案**：shell 是 user 0，分身是 user 900，
  `content query` 可能看不到；改用 `/storage/emulated/900/...` 路徑，或
  在裝置上用檔案管理器把 `Download/xuefo_logs/` 複製出來。

## 七、回報時要給什麼

「啟動慢／滑不動」這類速度問題看 `xuefo_debug_log.txt` 末尾的 `perf.log`
區塊；一般記憶體問題只需要 `xuefo_memory_log.txt`。若問題與事件順序、網路錯誤或
索引有關，兩份都附。三者都只有幾十 KB 到幾百 KB。