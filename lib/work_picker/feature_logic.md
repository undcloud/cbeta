# work_picker 模块说明

> 最后核对：`lib/work_picker/work_picker_page.dart`、
> `creator_collation.dart`、`work_picker_state.dart`。

## work_picker_page.dart

「選擇佛經」全屏对话框，`showWorkPicker(context, initialTab: …)` 返回
`ScripturePassage?`（选中即跳阅读器）。七个 tab：
`部類 / 詞典 / 冊別 / 作譯者 / 年代 / 經目查詢 / Goto 查詢`。

- 每个 tab 的状态持久化在 `work_picker_state.dart`（SharedPreferences，
  保留既有 key）；
- `_WorkPickerResponseCache`：同一请求在对话框生命周期内只发一次，
  `resetWorkPickerResponseCache()`（`@visibleForTesting`）供测试重置，
  **跨测试污染多因忘记调用它**；
- 詞典 tab：查词结果经 `dictionary/dictionary_sticky_headers.dart` 的
  `DictionaryStickyHeader` 吸顶展示，可下载/删除词库
  （`dictionary/fodict_download_manager.dart`）；
- 词典列表不显示启用勾选框；所有已安装词典自动参与查询，下载后自动纳入、
  卸载后不再参与；符合繁体范围的词典也自动参与候选与排序。右侧下载管理旁的
  “下载”按钮仍按原流程下载所有可下载词典；
- 經目查詢 / Goto tab 的线上请求走 `search/search_api.dart` 与
  `search/passage_resolver.dart`；
- **開卷卷號解析**（`_openWork` → `_resolveRealJuans`）：經目標題 `(N卷)` 只是
  卷數、推定 `1..N`，但部分作品（國圖善本 D8680「存卷七」）沿用原書真實卷次，
  拿卷 1 打 `/stable/juans` 回空、誤報「CBETA 未回傳經卷內容」。現在優先取真實
  卷號：聯網查 `/stable/works/toc`（經 `_getJson` 快取）併入本機已下載卷；離線
  用本機卷號（versions 無記錄時補掃 `scriptureVolumeStore.listRefs()`，覆蓋聯網
  閱讀存下的備份卷）；都拿不到才退回經目推定值。TOC 明確回 `num_found=0` 且
  本機無卷（J 系／部分 X 系在 stable 資料庫未收錄）時直接提示「尚未收錄」，
  不再讓推定卷號打 API 產生誤導性的載入錯誤；
- **離線模式**（`search/offline_preference.dart`）下經目查詢只查內建
  `CatalogCache`，不發 `/stable/search/toc`；Goto 只查本地已下載經卷，找不到
  直接提示下載或切換聯網，不會先等遠端逾時。
- AppBar 右側下載入口是**文字按鈕「下載」**（非圖標，方便使用者找到入口；
  詞典分頁顯示「下載」走詞典面板，其餘分頁走經文下載流程），進入下載模式後
  變為「取消下載」；旁邊保留「下載管理」圖標按鈕不變。

## creator_collation.dart

作译者名单排序：`creatorStrokeGroup` 按姓氏笔画分组（繁简归并），
组内用 `IcuCollator`（`icu_kit`）拼音/笔画次序比较
`compareCreatorNames`；collator 懒加载去重（`ensureCreatorCollator`）。

## 注意

- 页面较大（约 2.4k 行），新功能优先拆成独立 widget 文件放入本目录；
- 显示文案沿用 `widgets/display_text.dart` 的 `Text`。
