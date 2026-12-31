# widgets 模块说明

> 最后核对：`lib/widgets/display_text.dart`、`lib/widgets/result_widgets.dart`。

## display_text.dart（重要约定）

- 自定义 `Text` / `Text.rich` 与 Flutter 的 `Text` **同名**。拆分前整个
  `main.dart` 靠顶层声明遮蔽 material 的 `Text`；拆分后所有使用裸 `Text(`
  的文件必须：
  1. `import 'package:flutter/material.dart' hide Text;`
  2. `import '../widgets/display_text.dart';`
- `displayText(text, [context])`：按 `scriptureDisplaySettings.showSimplifiedText`
  做简繁显示转换；`displayInlineSpan` 递归转换 span 树。自定义 `Text`
  内部即调用它们，因此**新增 UI 一律用本文件的 `Text`，不要用 material 的**，
  否则文字不跟随简繁设定。
- `DisplaySelectableText`：可选中版本，同样走显示转换。

## result_widgets.dart

搜索结果展示层的共享 widget，被首页、全文搜索、AI 搜索、阅读器复用：

- `HomeBrand`：品牌头（首页与阅读器顶栏）；
- `SearchField` / `SearchPrompt` / `NoResults`：搜索输入行、提示与空结果；
- `CatalogSearchMatch`：经目查询单条命中；
- `WorkStickyHeader` + `_WorkStickyHeaderDelegate`：结果列表按作品分组的吸顶标题；
  展开态由父层给 `expandedJuan`，本部按卷列出卷级标头（`_JuanHeaderDelegate` 钉选
  当前卷、其余卷用普通 `_JuanHeaderRow`）——**同一时刻最多只有一部经的一卷展开**，
  卷内命中列分頁（`resultSectionPageSize`）由本 state 持有，换卷重置。
  **卷序维持数字序**（卷1、卷2、…），选中卷**不**挪到最前；点靠后的卷时靠
  **往下滑**把它前面的折叠卷列推到不透明的经级标头后面藏起来，只留经级标头＋
  选中卷标头＋紧接其下的命中内容。
  **所有标头/行高随系统字级放大**（2026-11-27 修「跳转位置不正确」）：
  `_textScale = MediaQuery.textScalerOf(context).scale(1.0).clamp(1,3)`，经级
  标头 `minExtent=60*s`/`maxExtent=(60或80)*s`，卷列 `40*s+4`。旧版写死
  60/80/44：装置字级 >1 时标题+描述 Column 装不下（日誌 `RenderFlex overflowed
  by 9.0 pixels`，result_widgets 标头 Column），钉选后更高的不透明表头盖住
  选中卷/命中首列，跳转变相「过顶」；同时 `_revealRawTarget` 的常数与实高
  不符，目标越算越偏。字级 1.0 时新旧数值完全相同（1044/1352 等回归数字不变）。
  delegate 要接 `scale` 参数并加进 `shouldRebuild`，否则字级变了不重排。
  **经名过长换行完整显示**（2026-12-30 修长经名显示成「…」）：经级标头是固定
  高度的 pinned `SliverPersistentHeader`，标题原本 `maxLines: 1` + ellipsis。现改成
  build 时用 `_measureTitle()`（TextPainter，宽度＝萤幕宽减标头列固定内缩）量出经名
  实际排几行，把多出的行高 `(行数−1)×单行高` 存进 `_titleExtraExtent`，同时加进
  delegate 的 `minExtent`／`maxExtent`（经级高度基准 60/80 不变）与标题 `maxLines`；
  `_workHeaderExtent`／`_workHeaderPinExtent` 一并加同一个值，`(maxExtent−minExtent)`
  与换卷捲动目标不受影响。量得的行数作 `maxLines`，故简繁转换等边界多一行时退回
  ellipsis 而非溢出裁切。结果按（标题、可用宽、字级、titleOnly）缓存，捲动每帧
  重建不重量。description 仍单行 ellipsis。
  **換卷／收起當前卷時會自動把卡片釘回視窗頂部**（`_revealTargetFor` 算目標＝群組頂
  ＋（經級標頭 maxExtent−minExtent）＋選中卷前的摺疊卷列數×卷列高，再
  `scrollController.jumpTo`）：展開內容是高矮不一的區塊，換卷時高度驟變但捲動
  位置保留，會落到無關經文（「跳到下面、看不到選中卷、頂部沒標頭」）。五個要點：
  - **目標只加「經級標頭 maxExtent − minExtent」（無描述 0、有描述 20×字級），不加整個
    標頭高**：經級標頭 pinned 後只佔 `minExtent`（60×字級）且不透明（`Material(cardColor)`
    蓋滿 0..60），選中卷之前的 44px 卷列捲進來後落在 0..60 已被它遮住。選中卷標頭的
    自然群組內頂部＝`maxExtent + N*44`，要釘到經級標頭下緣（螢幕 y=60），捲動量只要
    `groupTop + (maxExtent−60) + N*44`。舊版加整個 `_workHeaderExtent`（60/80）會**多捲
    一個標頭高（~60px≈一兩行）**：卷級標頭看起來仍釘在 y=60，但命中首列（y≈73）和
    卡片頂（y≈44）藏進不透明的釘選卷級標頭（y 60..104）後面，用戶要再往下滑一兩行
    才看到第一筆命中（用戶回報「上滑過頭」，不限最後一卷、中間卷也必現）。實測
    （卷2、無描述）：舊目標 1104 → hit@73（藏進標頭）；新目標 1044 → hit@133、Card 頂@104
    緊貼標頭下緣。`activeKey==null`（整部經收起）＝群組頂（不加標頭內縮）。
  - **換卷在 `onTap`（`_handleJuanTap`）同步跳、再呼叫 `onJuanTap` 改狀態**——群組上方內容
    不隨換卷改變，群組頂在換卷前後相同；選中卷之前的卷列也永遠是「N 條 44px 卷列」，
    與哪一卷展開無關，所以能用「目前」幾何在重建前就跳到位。若改成 post-frame，會先畫一幀
    「舊位置＋新高度」露出下面的其他經名再折回，就是闪烁。`jumpTo`（瞬間）而非 `animateTo`
    （掃過中間內容）同理。
  - **不能用經級標頭的 `_headerKey`**：pinned 標頭子節點可能不在繪製範圍（context 為 null，
    `ensureVisible` 靜默不動）；掛在 `SliverMainAxisGroup` 上的 `_groupKey` 一定有 geometry。
  - **摘要非同步落地後要補滑一次**（`_pendingReveal`／`_finishPendingReveal`）：選中卷的
    命中列由 `_expandOfflineJuan` 非同步解析，點擊當下它下方往往只有幾十 px 的「載入中」
    佔位，捲動目標（如 1352）超過群組驟短後的 `maxScrollExtent`（如 892）會被 clamp 回來，
    1~8 卷仍露在選中卷上方。`didUpdateWidget` 在每次重建後 post-frame 重算目標再 `jumpTo`，
    摘要／更後的卷列陸續補齊、目標變得可達時就滑到位（用戶回報：選卷9 時 1~8 卷還在上面）。
    三個細節：① 判定「用戶已自己滑走」要同時容忍 Flutter 的 clamp-back（`pixels≈maxScrollExtent`
    不算用戶動過），否則第一幀就被誤判放棄；② 只往目標方向補滑、每幀更新停靠點；
    ③ 目標已可達（`target≈raw`）才清 pending，未可達就留著等下批內容。
  - **點經名（`onToggle`）展開也要釘頂**（2026-11-27 修「点 header 没有置顶／定位
    不准」）：舊版只收起時跳、展開不搶捲動——若經名原本在中間，展開後仍停在中間，
    看起來就是沒置頂。現在展開與收起一律用 `_revealTargetFor(activeJuan)` 同步跳
    （展開取新卷清單的第一條卷標頭位置，收起取群組頂），群組上方內容不隨展開変，
    所以同步跳不會闪；`didUpdateWidget` 在 `!old.isExpanded && isExpanded` 時再
    post-frame `_finishPendingReveal` 補滑一次（卷清單本次才建立／摘要未落地時
    可能被 clamp）。
  - **收起釘頂只認「自己點的收起」**（2026-12-31 修「點下部經被拽回上一部經置頂」）：
    同一時刻只有一部展開，A 展開時點 B 的標頭，父層把 A 一起收起；舊版 A 的
    `workCollapsed` 兜底無條件 post-frame `_revealActiveJuan()`，把畫面從剛跳到的 B
    拽回 A 的群組頂。現在 `onToggle` 收起分支登記 `_collapseByToggle`，
    `didUpdateWidget` 只在 selfCollapse 時釘回群組頂；被動收起（展開別部經／模式切換／
    清空搜尋）改為清掉 `_pendingReveal`，不搶捲動也不留補滑。
  - 回歸測試：`test/sticky_header_geometry_test.dart`
    「switching juan reveals the work card top」（卷2 第一幀到 1044；**第一筆命中要落在
    卷級標頭下緣之後**——舊的 1104 目標會把命中藏進釘選標頭，這條 `≥標頭+40` 斷言直接 fail）、
    「late juan re-reveals after its passages load asynchronously」（卷9 摘要延後落地：
    先被 clamp，`rebuild` 補進 passages 後必須補滑到 1352、1~8 卷被蓋住、命中首列可見）。
- `PassageResultTile` / `SearchResultCard`：段落条目与结果卡片；
  （旧 `JuanResultGroup` 已并入 `WorkStickyHeader` 的按卷结构。）
- `resultWorkKey` / `groupResultsByWork`：把同一部作品跨卷的结果合并为一组
  （以 `T0001n0001` 形式的工作 id 分组，见 `common/text_patterns.dart`）。

## 注意

- 显示文字一律跟随简繁设定（见根目录 AGENTS.md「搜尋功能規則」）。
