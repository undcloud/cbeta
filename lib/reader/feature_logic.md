# reader 模块说明

> 最后核对：`lib/reader/reader_page.dart`、`reader_layout.dart`、
> `reader_citations.dart`、`reader_store.dart`。

## reader_page.dart

`ScriptureReaderPage`：单卷阅读页。

- 顶栏：卷切换（`JuanNavigation` / `JuanSelector`）、卷内搜索、书签、
  换经（`work_picker/showWorkPicker`）、显示设定（`ScriptDisplayButton`）；
- 正文上方经名下方有一行低对比度来源标记：联网为「線上經文」，离线为「離線經文」
  （`_ReaderSourceBadge`，长按有完整 tooltip），随模式切换即时更新；
- 卷数选择（`JuanSelector`）在**固定区域**第二行（来源徽章右侧）：描边胶囊样式，
  收起显示「卷 N」、展开菜单仍列「第 N 卷」（`widget_test` 依赖该文字）。
  不再位于 `ListView` 第一项：关键字命中跳入时正文会滚到命中处，若 selector 仍在滚动内容顶端就会被推出画面、
  用户看不到切卷入口。`ListView` 因此从正文区块起（`itemCount = blocks.length + 1`，
  `blockIndex = index`，末项为 `_JuanNavigation`）；固定区在 `ListView` 之外，
  不影响 `_scheduleReaderScrollTo` 依区块 key/段落实测算出的命中位移；
- **卷末版权信息**（`_CopyrightFooter`）：CBETA 每卷 HTML 末尾都带与 `#body` 平级的
  `<div id='cbeta-copyright'>`（线上 `/stable/juans` 与离线 zip 皆有，实测覆盖各藏）。
  `lib/scripture/copyright.dart` 的 `extractScriptureCopyright()` 用字符串级正则抽取
  （不起 DOM、约 0.03 ms），在**主 isolate** 的取卷路径（`_loadCachedJuan` / `_loadJuanImpl`）
  顺手调用，不进 parse isolate，避免 `Isolate.run` 返回值结构变动。
  取卷结果因此是 `(lines, copyright)` 记录（`JuanContent`）：`copyright` 走独立字段、
  **绝不进 `ScriptureLine` 列表**，所以 layout 位移、`buildScriptureSearchSource`、
  sidx 索引偏移与关键字跳转全部不受影响，也无需重建索引或重下旧卷。
  渲染在正文之后、`_JuanNavigation` 之前（`itemCount = blocks.length + (copyright == null ? 1 : 2)`），
  默认收起、点击展开（`_copyrightExpanded` 只放 State，`_releaseRenderedJuan` 换卷重置）；
  整块包在 `SelectionContainer.disabled` 里，不参与复制与选区→位移换算。
  列表末项的折叠展开只改自身高度，不影响前面区块的 layoutOffset；
  链接（版权宣告）由 `_CopyrightFooterState` 持有 `TapGestureRecognizer` 并在
  dispose/收起时释放，避免 ListView 回收重建泄漏。
- ~~点击固定经名标题在卷首／卷末间来回跳~~（**2026-12-09 已整体移除**，见下）。
  `reader-fixed-title` 仍在（测试与视觉锚点用），但标题区不再包 `GestureDetector`，
  点击标题无任何动作。
  标题使用 `Noto Sans TC`，并回退到 `CBETA Supplement`，以正确显示经目标题中的
  CBETA 增补平面字（如 D8980 的「𡨋」）。
  - **移除原因（低端机跳转太慢，方案不彻底）**：阅读列表是**自订高度**的
    `ListView.builder`，`RenderSliverList.performLayout` 必须从当前第一个区块一路建到
    目标边界才能算出真实高度，所以 `jumpTo(0)`／`jumpTo(maxScrollExtent)` 会把**整卷**
    CJK 段落（含 `SelectionArea` 选取几何）塞进**同一帧**排版。TRT-AL00 实测
    `perf.log frames=1 buildMax≈8.6s`、raster 极小（跳首/跳尾两个方向都会，日志里每隔
    一次点击爆一次巨帧），表现为「点标题后卡死数秒」。
  - **曾尝试的分帧缓解（`_chunkReaderJump`，已删）**：每帧只推进约一个区块的估算高度
    （纯算术估、不排版），让每帧最多新增排版一两个区块。UI 不再冻结、可再点标题中止，
    但总排版量仍是 O(整卷)——「到达卷末」的绝对时间没有缩短，用户判定不达标。
  - **探针结论（供日后重做参考）**：逐块 span 构建仅 ~0.3ms/块（Dart 侧便宜），巨帧来自
    native 段落排版被挤进单帧；正常连续滚动 `frames=86 jank=1%` 说明单块布局本身便宜。
    彻底方案＝**高度表 + `itemExtentBuilder`**：每块高度先纯算术估（`_estimateBlockExtent`
    留下的高度估算逻辑可复用），前缀和即总高，`jumpTo` 变纯算术定位、只建可见块；
    块建出后量真实高度回填 + `jumpBy` 校正。注意 tight constraints 会裁切超高内容，
    且 SelectionArea 一次性挂载大量块可能接近平方级成本（未验证，重做前先测）。
  - 关键字命中跳转不受影响：走 `_scheduleReaderScroll` 的「估算→挂载→实测
    `getOffsetForCaret` 校正」路径，本次删除不动它。
- **换卷后的命中清单跟随当前卷**（`_activeSearchHits`）：`widget.searchHits` 是进入时
  固定传入的那一卷（首页只展开一卷的命中），换卷后若继续用它，底栏「k / N 筆」仍是
  进入卷的计数，点上一笔／下一笔会跳回最初进入的卷。修法：
  - `_changeJuan` / `_selectJuan` / `_reloadForSourceMode` / `_retryLoad` 调
    `_requestJuanHitRebuild(targetJuan)`：清 `_juanSearchHits`、登记 `_rebuildHitsForJuan`，
    底栏在重建落地前先隐藏（`_SearchResultNavigation` 条件加 `!_rebuildHitsForJuan`）；
  - 新卷 layout 在 build 内就绪时调 `_rebuildJuanHits`，**post-frame** `setState` 套用
    （不在 build 中 setState）；`_hitsRebuildToken` 防止快速连切时旧卷结果延迟落地盖掉新卷；
  - 重建走**来源文字**座标系（`buildScriptureSearchSource`，与离线扫描／卷内搜索同一个字串），
    每笔带准确 `sourceOffset` + 命中文字 snippet → 跳转复用 `resolveSearchTargetOffset`
    里「离线索引命中」那条既有路径（先验证位移＋snippet 再换算 layout 位移），
    同一行多笔命中也分得开；比对用同一个 `matchRangesIn`，故计数与高亮必然一致；
  - **回到进入卷时直接沿用 `widget.searchHits`**（`targetJuan == widget.passage.juan` 不重建）：
    索引清单可能含跨标点命中（`matchRangesIn` 是连续比对，检不到），原卷行为必须零变动；
  - `_juanSearchHits` 只是 State 字段，换卷即释放，不写 SharedPreferences；
    `_releaseRenderedJuan` 会一并清空并 `_hitsRebuildToken++`。
  - 底栏／上一笔／下一笔／`hitOccurrenceAtIndex` 全部改用 `_activeSearchHits`。
- 卷内搜索：`LocalSearchBar`，命中列表 `SearchResultNavigation` 上下跳，
  命中处高亮并居中滚动（复用 `search/conversion.dart` 查询形式）；
- 长文渲染：正文按段落拆成 `ReaderPassageBlock`，标题/脚注/偈颂各有分支；
  悉曇/蘭札字区间的字体替换逻辑在 `scripture/parser.dart` 产出的
  `ScriptureLine.scriptRuns`，此页负责套用；
- 卷题与作译者都留在正文原位排版，页首不再抽取 metadata 行：`volumeTitle` 与卷末重复题
  `volumeTailTitle`（都是 `headingLevel: 2`）呈居中的绿色次级标题，`byline` 靠右、`0.8×` 字号、淡色；
  对齐都靠在行首插一个不可见 placeholder 达成（同一段文字才可整段选取）。`volumeTailTitle` 与
  `navigationAnchor` 依 `ScriptureLine.suppressesLineBeginning` **不显示行号标记**（卷末行号排在卷首
  标记之后会让校勘读序错乱），`volumeTailTitle` 也不当作卷名 metadata。layout 端由
  `_alignedBlockLeadingLength` 计入前导长度（卷题固定 2＝换行＋placeholder；作译者 2，
  若前一行已自带换行则只有 1），渲染端 `interactivePassageText` 必须调用同一函数；
  placeholder 宽度**不能刚好等于剩余宽度**：它会先被排版引擎换算，一进到设备像素就超过行宽，
  而 CJK 每个字都是断行点，作译者最后几个字会被挤到下一行。因此留白先向下取整到
  `1/devicePixelRatio`，再用 `RenderParagraph` 本身那条排版路径（带 `maxWidth` 约束、
  `maxLines: 1` 的 `TextPainter`，placeholder 尺寸用 `setPlaceholderDimensions` 喂进去）问一次
  会不会换行，会换行就按 1、2、4、8… 个设备像素一步步收回留白（最多 6 次）；收到 0 仍换行
  说明文字本身就放不下，退回自然换行。两个 TextPainter 都要先过 `displayInlineSpan()`，
  因为渲染端在 `interactivePassageText` 之后还会做一次简繁转换，量的必须是最终画出来的文字；
  卷题与作译者相邻时不再插空行（`_isFollowedByByline` → `_needsParagraphBreak`／
  `_needsVolumeTitleBreak`）。因此正文 layout 覆盖整卷，卷内搜索、离线摘要与书签位移
  都不需要再加减页首前进量；
- 相鄰正文段落之间加一行间距；该段落边界同时进入搜尋文字与位移換算，
  不在偈頌段落前重複插入間距；
- 长按/选择文字：复制、引文格式化、分享、全选（见 reader_citations）；
- 取源模式跟全域 `offlineMode` 走（`preferOnline = !offlineMode`），切换模式会清空
  `juanCache` 并按新来源重新取卷：
  - **联网**只读 CBETA；本地没有这卷时才留一份备份，已有下载不被覆盖。连不上时抛
    `ScriptureOnlineLoadFailure`，**不静默回退本地**，错误面板提供「重试」、
    「改用离线阅读」（本地有副本时）或「前往下载」；
  - **离线**只读本地已下载的卷，缺卷抛 `OfflineVolumeUnavailable`，面板提供
    「前往下载」／「切换到联网」；
  - 「前往下载」走 `showWorkPicker(context, autoStartDownloadFlow: true)`：开启
    「选择佛经」页并自动进入下载流程（先弹「选择下载方式」，CBETA 按部
    则进入勾选模式），**不是**打开「下载管理」进度面板（后者只由标题栏的
    `DownloadInfoButton` 与信息入口开启）；
  - `juanCache` 只保留当前一卷（`_juanCacheLimit = 1`）：换卷后旧卷立即从快取移除，
    回看上一卷会重新读档解析，用这一点重解析时间换最低的常驻内存。已翻走的卷
    若在解析完成前被替换，结果仍交还给即将卸载的 FutureBuilder，但会从快取移除；
  - 整卷 HTML 用 `scripture/parse_runner.dart` 的 `parseScriptureHtmlAsync` 在背景
    isolate 解析（`flutter test`／网页版回退主 isolate），避免主 isolate 的 DOM
    与暂存字串推高 heap 高水位；
  - 换卷（含换经、书签、来源模式、重试）会调用 `_releaseRenderedJuan` 丢掉旧卷的
    layout、行资料与区块 key，`FutureBuilder` 以 `ObjectKey(linesFuture)` 重建，
    旧 snapshot 不再持有上一卷经文；
- 阅读位置记录（「上次阅读位置」/「最近阅读」用）：
  - 除进入时的搜索命中位置外，也会在「使用者自己捲动后停下」时，把
    当下**视窗顶端那一行**记为阅读锚点（`_updateReadingAnchorFromViewportTop`
    经 `_layoutOffsetAtGlobalPoint` → `_lineIndexForLayoutOffset` →
    `scriptureLineheadAtLayoutOffset`，再依 `lineSourceStarts` 算出整卷来源位移，取该行前 24 字作 `snippet`）；
  - 只在 `UserScrollNotification`（真正的拖拽／惯性滑动）之后才触发，
    程序化的 `jumpTo`（跳到搜索命中、切卷）不算「换了阅读位置」；
    `ScrollEndNotification` 后延迟 400ms 才写一次，避免惯性滑动每一格
    都存取；
  - 应用切到背景／非活动（`didChangeAppLifecycleState`）时也会立刻记下
    当前位置，不必等防抖计时器；`dispose` 只取消防抖计时器，不再补写
    （同步生命周期里排 unawaited 的异步存檔，回调会在 widget 销毁后才
    跑到，反而污染下一笔测试）；
  - 切换命中、切卷、换经（`_goToHit`/`_changeJuan`/`_selectJuan`/
    `_openBookmark`/`_selectWork`）都会先清除旧锚点，重新以进入位置计算；
  - 重新进入时不需要新逻辑：`_positionedPassage()` 存的还是
    `linehead`/`sourceOffset`/`snippet`，走的仍是
    `resolveSearchTargetOffset`；
  - **联网重开最近阅读／书签时以验证过的位移为主**：先拿存档 `sourceOffset` 与 24 字
    `snippet` 在线上卷内核对（±600 字窗口），对得上就用位移；离线压缩档的行号可能只标到
    段首，位移通常更精确。位移／摘要对不上（或只有行号没有摘要）时才退回逐行行号；
  - 最近阅读／书签这类非搜索命中入口，目标行会贴到视窗顶端
    （`_archiveAnchorTopInset`，预留 12px），因为离开时记录的正是视窗顶端的行；
    搜索命中仍置中，卷内搜索也按命中置中。

## reader_layout.dart

原文偏移 ⇄ 可编辑文本 layout 的换算层（阅读器最复杂的一层）：

- `ScriptureTextLayout` / `buildScriptureTextLayout`：把 `ScriptureLine`
  列表拼成单一可搜索字符串，记录每段 offset 基址
  （`scriptureBlockOffsetBases`）、行首前缀、偈颂格渲染文本；
- `resolveSearchTargetOffset` / `resolveArchiveAnchorTarget`：把搜索命中或引文锚点定位回
  layout offset。`archiveAnchor` 为 true（最近阅读／书签）时，只有 `sourceOffset` 附近的
  ±600 字内能核对到 `snippet` 才采用位移，否则改走行号；没有摘要且行号存在时直接走行号。
  layout 覆盖整卷（卷题与作译者都在正文内），所以來源位移不必再加减页首
  前进量：先以 `_locateSnippetOffset` 驗證 `sourceOffset`（原位對上就用，對不上先在
  ±600 字範圍找最近的相同文字，再退回全文最近命中），換算走
  `layoutEditableOffsetForSource`；沒有來源位移時才用逐行行號，行號也找不到才退回
  段落錨點搭配 kwic 比對。卷题、卷末尾题与作译者都按正文定位；
- `highlightedPassageText` / `interactivePassageText`：
  全域搜尋高亮使用与索引相同的空白／标点正規化，逐字映回原文并兼容简体查询，因此
  「慧，遠」搜尋「慧远」会分别高亮命中字符、保留中间标点原样；卷内搜尋仍用
  `matchRangesIn` 连续匹配，避免改变其命中范围与定位；
- 偈颂校勘注统一由 `_verseCellIndexForNote` 归属到唯一一格：优先用解析器
  记录的 `verseCellIndex`，旧数据按位移推导，位移正好落在格尾时归前一格。
  `_verseCellRenderedTexts`、`layoutEditableOffsetForSource`、
  `interactivePassageText` 共用这个判断，避免同一注在相邻格重复渲染
  （如 `[6][6]`）以及后续格的位移多算；
- `scriptureTextStyle`：依 `ScriptureDisplaySettings` 生成正文样式。
- 已知限制：偈頌以 WidgetSpan 呈现，不套 Siddam/Ranjana 字体。
- 插圖（`<img class="graphic">`）：純圖片行的 `text` 在解析階段被清成空字串
  （只剩 `<p>` 收尾換行時），使 `images.isNotEmpty && text.isEmpty` 的
  「純圖片行」判定在分塊、widget-only 位移、來源位移補換行三處一致命中；
  該換行仍由 `scriptureSourceAdvance` 補出，layout 與 source 位移逐字對齊，
  關鍵字跳轉不受圖片影響（每張圖在 layout 純文字佔 1 個 `\uFFFC` placeholder）。
  渲染走 `lib/widgets/scripture_figure_image.dart`：線上圖（GitHub raw，
  App 直連常被擋）先試 jsDelivr 鏡像再退回原址；離線 ZIP 的圖是
  `data:image/...;base64` 內嵌（`Image.network` 不認 `data` scheme），解 base64
  後走 `Image.memory`；兩者都帶 `cacheWidth`（顯示寬×dpr）縮小解碼，避免整卷
  掃描圖把 `ImageCache` 撐爆。

## reader_citations.dart

- `formatSelectedPassageForCopy`：把选区拼成 CBETA 引文格式
  （页/栏/行，如 `T01n0001_p0001a01`，起止同页同栏时折叠）；行号解析用
  `citationLineheadPattern`（`lib/common/text_patterns.dart`），形態靠齊
  CBReader2X `cbreader.js` 的 `_parser_linehead`
  `/([A-Z]+\d{2,3})n([AB]?\d{3,4}[a-z]?)_?p([a-z]?\d{3,4})([a-z])(\d\d)/gi`：
  藏別前綴可多字母（`GA040n0040_p0002a01`）、`_p` 的底線可省
  （`T54n2133Ap1190a13`）、頁碼可帶字母前綴（`B36n0198_ph017a02`）、
  **經號可帶字母前後綴**（`J01nA001`、`T02n0128a`、`ZW01na001`）。
  最後一項是 2026-12 才補的：App 早期把經號寫成 `\d+[A-Z]?`，J/JB/ZWa/GAa/Ia
  等 852 部作品複製引文時整段退回只有 `(CBETA 2026.R1)`，而 CBReader2X 本來
  就解析得出來（見 `test/html_conflict_cases.md` 的 C-20）。
  頁碼與行號用 `_stripCitationPadding` 去前導零（字母留在零之前，才與
  `normalizeCbetaGotoLinehead` 的補零往返一致）。
  解析不到時整段引文退回只有 `(CBETA 2026.R1)`，卷號/經號/頁碼一併遺失，
  所以新增藏別或頁碼形態只要正則沒放寬就會默默變成「沒有編號」；
- `copySelectedPassage` / `loadSelectionLineheads` / `loadSectionTitle`：
  选区行号与品名读取；`decodeCitationHtml` 清 `<br>`/标签。

## reader_store.dart

- `ReaderBookmark` 与 SharedPreferences 持久化：key `reader_bookmarks`、
  `reading_history`（**保留旧格式**）；
- `loadBookmarks` / `saveBookmarks`（首页历史区共用）、
  `recordRecentReading`（进入经卷、使用者捲动停下、应用切到背景时都会
  回写，见「阅读位置记录」）；`reading_history` 上限
  `maximumReadingHistory = 50` 笔，同一部经重复写入只保留最新一筆。
