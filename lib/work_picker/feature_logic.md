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
- 經目查詢 / Goto tab 的线上请求走 `search/search_api.dart` 与
  `search/passage_resolver.dart`；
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
