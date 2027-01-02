# CBETA App 功能逻辑记录

> 本文以当前代码为准，记录简繁转换、搜索候选、搜索入口、词典查询与阅读器高亮的实际行为、设计取舍和已知限制。
> 最后核对：`lib/search/*.dart`、`lib/main.dart`、`lib/dictionary/*`、`test/widget_test.dart`、`tool/check_hanzi_tables.py`。
> 文档与代码冲突时以代码为准；尚未实现的设计会明确标注为「未实现」。

## 代码位置

- `conversion.dart`：简繁单字/词组表加载、文字类型判定、双向候选生成、首选转换、显示转换；
- `candidates.dart`：候选面板行模型，历史/首选/原始输入的标记与去重；
- `history.dart`：搜索记录、原始输入到实际搜索词的选择记录、历史匹配、查询词解析；
- `goto.dart`：Goto 引文提取与行号规范化；
- `search_input.dart`：共享输入框、实时候选浮层、词典 key 命中数统计与提交；
- `feature_logic.md`：本文件；
- `lib/home/home_page.dart`：首页搜索、Goto、经目/作译者查询与词典查询的调用点；
- `lib/reader/`：卷内搜索与阅读器高亮的调用点；
- `lib/search/search_api.dart`：线上分页搜索请求（`SearchBatch`、`fetchSearchBatch`、`parseSearchResult`）；
- `lib/search/search_facets.dart`：结果筛选（facets）的本地统计与过滤纯函数（`buildFacetData`、`applyFacetSelection`、`facetMetaOf`）；
- `lib/search/facet_panel.dart`：结果筛选面板 UI（默认折叠、折叠时不 build chips 树）；
- `lib/search/passage_resolver.dart`：Goto/行号 → `ScripturePassage` 的本地与线上解析；
- `lib/search/full_text_search_page.dart`：旧全文搜索页（未被引用，见下）；
- `lib/dictionary/fodict_service.dart`：词典读取、按 key 匹配与 key 命中统计；
- `lib/scripture/offline_scan.dart`：离线正文连续扫描会话、背景 isolate 扫描与 KWIC 片段；
- `lib/download/catalog_cache.dart`：App 内建的全量经目 metadata（work/title/creators/juans）与 `searchWorks` 排序查询（只匹配 work 與 title），首页经目分区与经目查询入口都靠它回答；另提供 `workOrder`（work → CBETA 藏→部→经 名次），供离线正文结果按与线上一致的顺序排序；
- `tool/check_hanzi_tables.py`：四份简繁词表的结构与一致性检查脚本；
- `test/widget_test.dart`：转换、候选、各搜索入口、词典 key 与阅读器行为的测试。

当前没有被任何页面引用的旧实现：

- `lib/search/full_text_search_page.dart` 的 `FullTextSearchPage`（原 `_FullTextSearchPage`）；
- `lib/dictionary/dictionary_page.dart` 的 `DictionarySearchPage`。

实际全文搜索由首页完成，实际词典查询入口是「选择佛经 → 词典查询」。这两个旧页面不影响现行行为，修改逻辑时不要误把它们当作入口。

## 文档索引

1. 数据文件与加载
2. 文字类型判定
3. 候选生成
4. 候选面板交互
5. 搜索历史与选择记录
6. 各搜索入口
7. Goto
8. 繁 → 简显示转换
9. 词典查询
10. 阅读器高亮与锚点
11. 失败处理与缓存
12. 测试、实现状态与后续
13. 卸载后的数据保留

---

## 一、数据文件与加载

### 1.1 四份词表

| 文件 | 当前条数 | 用途 |
|---|---:|---|
| `assets/hanzi_simplified_to_traditional.json` | 4064 | 简 → 繁单字候选 |
| `assets/hanzi_traditional_to_simplified.json` | 4150 | 繁 → 简单字候选 |
| `assets/phrases_simplified_to_traditional.json` | 99 | 简 → 繁词组保护 |
| `assets/phrases_traditional_to_simplified.json` | 69 | 繁 → 简词组保护 |

四份文件的值都是**有序候选数组**，例如：

```json
{
  "发": ["發", "髮"],
  "干": ["干", "乾", "幹", "榦"],
  "后": ["后", "後"],
  "里": ["里", "裡", "裏", "哩"],
  "云": ["云", "雲"],
  "厂": ["廠", "厂"]
}
```

```json
{
  "乾": ["干", "乾"],
  "著": ["著", "着"],
  "乾闥婆": ["乾闼婆"],
  "乾淨": ["干净"]
}
```

规则：

- 数组第一项是首选；
- `_candidateList` 会去重、过滤空值，并在数组为空时回退为 key 本身；
- 词表当前全部是数组；代码仍兼容字符串值；
- 词组表当前每项都只有一个候选，单字表存在多项候选（简 → 繁约 270 项，繁 → 简约 1001 项）；
- 当前词组最长 3 个字符，加载时计算并缓存最大词组长度。

`["廠", "厂"]` 与 `["云", "雲"]` 的差异不是数据错误：

- `厂` 是真正的简体字，标准繁体写作 `廠`，把 `厂` 放在数组第二项是「转繁失败时回退原字」的兜底；
- `云` 本身也是合法繁体字（如「云何」），所以简 → 繁首选仍是 `云`，`雲` 只是另一种写法；
- 四份词表里类似的顺序差异共 70 项（简 → 繁 47 项、繁 → 简 23 项），属于长期编写约定，不是结构性损坏；
- 双向成员不完全对称（125 项）和首选往返不一致（1245 项）多来自异体字（藴/蘊、衆/眾）或分工不同的字（乾/干），同样以提示处理。

### 1.2 加载时机

`main()` 启动时直接 `await SimplifiedTraditionalConverter.load()`，然后才 `runApp`。四份词表在启动时一次性读入静态 `Map`，之后只读。

`load()` 没有捕获异常；资源缺失或 JSON 格式错误会中断启动流程，不会静默退回原文。

### 1.3 文字集合的推导

代码没有单独维护「简体字/繁体字/共用字」三张表，而是从两份单字表自动推导：

- `_simplifiedOnly`：简 → 繁表中，**第一候选与 key 不同**的 key；
- `_traditionalOnly`：繁 → 简表的 key 中，**没有出现在简 → 繁表**的 key。

因此：

- `厂`（`["廠", "厂"]`）、`发`、`国` 属于 `_simplifiedOnly`；
- `干`、`后`、`里`、`云`、`征` 的第一候选等于自身，**不算** `_simplifiedOnly`；
- 未出现在任何集合中的字符（包括共用字、数字、拉丁字母、标点）都按中性处理。

`_simplifiedOnly` 只用于**显示转换的开关**（`toTraditionalDisplay`）和文字类型判定，不再决定「是否生成候选」。例如 `厂` 被归为简体是因为默认显示要转成 `廠`；`云` 不归为简体，避免把「云何」显示成「雲何」。候选生成对两者都会给出 `廠/厂`、`云/雲`。

代码没有人工覆盖集合的机制。

### 1.4 词表检查脚本

```bash
python3 tool/check_hanzi_tables.py           # 只把结构性错误视为失败
python3 tool/check_hanzi_tables.py --strict  # 顺序/覆盖/往返提示也视为失败
```

检查内容：

1. **结构性**（默认失败）：文件缺失、JSON 顶层不是对象、key 为空、候选不是非空数组、空候选、重复候选、值仍是字符串；
2. **顺序提示**：原字出现在候选中但不是第一项；
3. **双向覆盖提示**：A 表 `key -> candidate`，但 B 表 `candidate` 的候选不含 `key`；
4. **首选往返提示**：A 表的首选在 B 表中回查时，首选不是原 key。

默认运行的当前结果：

```text
简→繁: 4064 项（原字第一 213，原字在后 47，原字缺席 3804）
繁→简: 4150 项（原字第一 929，原字在后 23，原字缺席 3198）
简→繁词组: 99 项；繁→简词组: 69 项
未发现结构性错误。
顺序疑点 70 项；双向覆盖提示 125 项；首选往返提示 1245 项。
```

第 2～4 类只作为人工复查清单，不代表程序错误；清理词表时可加 `--strict` 逐项确认。

---

## 二、文字类型判定

`classify(input)` 逐 code point 检查字符集合，返回 `ScriptKind`：

| 输入情况 | 判定 | 首选（第一候选） |
|---|---|---|
| 只含 `SIMPLIFIED_ONLY` 或共用/中性字符，且至少一个 `SIMPLIFIED_ONLY` | `simplified` | 简 → 繁转换的第一候选 |
| 只含 `TRADITIONAL_ONLY` 或共用/中性字符，且至少一个 `TRADITIONAL_ONLY` | `traditional` | 原始输入 |
| 同时含 `SIMPLIFIED_ONLY` 与 `TRADITIONAL_ONLY` | `mixed` | 简 → 繁转换的第一候选 |
| 不含上述两类字（含空输入） | `neutral` | 原始输入 |

重要推论：

- **文字类型只决定首选和组合顺序，不再决定是否生成候选。** 任何非空输入都会生成至少一个候选；
- 共用字/中性输入现在也会展开候选。例如 `云` 得到 `云 / 雲`，`干` 会展开 `干 / 乾 / 幹`（每段最多 3 个）；
- 纯共用字组成的词也会参与双向组合。例如 `以后` 虽然不触发显示转换，但候选面板仍可能给出词表允许的写法；
- 纯繁体输入也会生成 `fullSimplified` 与繁 → 简组合，因此 `五蘊` 会得到 `五蘊 / 五蕴`；
- 空输入在 `SearchInput` 中显示历史记录，提交空输入不会搜索；首页收到空输入会清空结果。

---

## 三、候选生成

入口：`SimplifiedTraditionalConverter.convertCandidates(input)`。函数不再接收 `historicalQuery`，精确历史只影响面板标记和最终查询词解析。

### 3.1 分段：双向词组优先，单字兜底

生成前先把输入按最长词组切分。简 → 繁和繁 → 简各做一次：

1. 用 runes 逐字处理；
2. 从当前位置尝试最长词组（当前最多 3 字），命中对应方向的词组表就采用该词组的候选数组，并跳过整个词组；
3. 未命中词组时，用对应方向的单字候选数组；
4. 单字表也没有该字时，保留原字。

词组分段和单字分段都允许一个分段携带多个候选。当前词组资产每项只有一个候选，单字表可能有多项。

### 3.2 首选与全简体候选

`_preferredText`：

- `simplified` / `mixed`：使用简 → 繁词表，逐段取第一候选；
- `traditional` / `neutral`：直接使用原始输入。

`fullSimplified = toSimplifiedAll(input)`：按繁 → 简词组优先、单字兜底，把输入中的每个字符都换成该方向的第一候选，得到「全部繁体字转简体」的候选。它与 `toSimplified` 的差别是：`toSimplified` 只在文本含 `_traditionalOnly` 字符时才转换，而 `toSimplifiedAll` 总是执行转换，用于候选集合。

### 3.3 组合与上限

- 每个分段最多取前 **3** 个候选；
- 所有分段做笛卡尔组合，组合过程中去重；
- 单次最多生成 **50** 个组合；
- 达到上限时设置 `truncated = true`，保留先生成的组合；
- 候选面板最多展示 **20** 行，历史列表最多展示 **8** 行。

### 3.4 候选顺序

`convertCandidates` 依次加入：

1. **首选**（`_preferredText`，即「原来命中的文字」）；
2. **原始输入**（如果与首选不同）；
3. **全简体候选**（`fullSimplified`，如果尚未出现）；
4. 组合候选：
   - `traditional` 输入先加繁 → 简组合，再加简 → 繁组合；
   - 其他类型先加简 → 繁组合，再加繁 → 简组合；
5. 全程去重，最多 50 个。

`pinnedCandidates = [首选, 原始输入（若不同）]`。这两项在候选面板中固定在最前，其余候选可以参与词典命中数排序。

示例（来自测试）：

```text
厂丑   → 廠丑 / 厂丑 / 廠醜 / 厂醜
厂     → 廠 / 厂
云     → 云 / 雲
五蕴   → 五蘊 / 五蕴
五蘊   → 五蘊 / 五蕴
简体经目发愿 → 簡體經目發願 / 简体经目发愿 / ...
```

`厂丑` 的 `pinnedCandidates` 为 `[廠丑, 厂丑]`，`fullSimplified` 为 `厂丑`；`五蘊` 的 `fullSimplified` 为 `五蕴`。

### 3.5 结果结构

```dart
class ConversionResult {
  final String rawInput;
  final ScriptKind scriptKind;
  final List<String> candidates;       // 已按固定优先项 + 组合顺序排序
  final List<String> pinnedCandidates; // [首选, 原始输入（若不同）]
  final String fullSimplified;         // 全部转简体后的候选
  final bool truncated;                // 是否因 50 个上限被截断

  bool get requiresChoice => candidates.length > 1;
}
```

### 3.6 同步首选接口

```dart
String convertPreferred(String input); // 返回 candidates.first
String convert(String text);           // convertPreferred 的旧别名
String toSimplified(String text);      // 含繁体字时才转简体（显示/词典回退用）
String toSimplifiedAll(String text);   // 总是转简体（候选生成用）
String preferredQueryFor(String rawInput, Map<String, String> selections);
Future<String> preferredQueryForInput(String rawInput);
```

- `convertPreferred` 不读取历史，只按词表顺序返回第一个候选；
- `preferredQueryFor` **先查精确历史选择**，只有原始输入与 `search_selections` key 完全相同时才返回历史选中的查询词；否则返回 `convertCandidates(...).candidates.first`；
- `preferredQueryForInput` 读取 `search_selections` 后调用 `preferredQueryFor`，读取失败时忽略历史；
- 首页和词典的最终查询词由 `resolveSearchQuery` 决定（见 5.4）：选中候选或精确历史优先，否则取候选框第一项；
- 「选择佛经 → 经目查询」按钮使用 `preferredQueryForInput`；
- 作译者输入框的 `onChanged` 使用 `convertPreferred` 即时过滤列表；
- AI 页面使用 `convert(input)`，即无历史的首选候选。

---

## 四、候选面板交互

### 4.1 数据加载

`SearchInput` 初始化及每次获得焦点时加载：

- `search_history`：最近搜索记录；如果调用方传入 `recentSearches`（首页），则使用传入值；
- `search_selections`：原始输入到实际搜索词的映射。

加载失败时按空列表/空映射处理，不影响搜索。

### 4.2 显示条件

`SearchInput` 只在同时满足以下条件时显示浮层：

- 输入框有焦点；
- 输入法当前没有未提交的组合（`controller.value.composing.isValid == false`）；
- 计算出的候选行数大于 0。

候选行来源：

| 输入框内容 | 显示内容 |
|---|---|
| 空 | `buildHistoryChoices`：最近搜索记录（不显示标题），最多 8 行 |
| 非空且 `showCandidates == true` | `buildSearchChoices`：实时转换候选，最多 20 行；完成后可追加繁体词典 key 候选 |
| 非空且 `showCandidates == false` | 不显示候选 |

`buildSearchChoices` 在以下情况返回空：

- 输入为空；
- 输入是 Goto 表达式；
- 最终候选行数小于等于 1（只有一行时面板没有选择意义）。

词典 key 补充候选独立于 `buildSearchChoices`：保留已有候选的展示与排序，防抖后异步查找当前范围内已安装的繁体词典；只读 key 索引，不载入释义。所有目标词典查完后才显示去重后的最多 100 条 key，按 key 字符数、输入匹配位置、字典顺序和字典内 key 顺序稳定排序。首页查全部已安装的繁体词典；词典查询页只查当前勾选的词典。候选行仅显示 key 本身。若 B 有独立候选，即使 A 原本只有一行，也会先显示该 A 行，再显示 B；没有 B 时仍保留原本单行候选不弹出的行为。

### 4.3 候选行顺序与标记

`buildSearchChoices` 的行顺序：

1. `conversion.candidates` 的全部候选（首选第一、原始输入第二、全简体候选与组合随后）；
2. 精确历史匹配到的查询词如果不在候选中，追加一行并标记为历史。

标记规则：

- `isDefault`：`conversion.candidates.first`；
- `isOriginal`：候选等于当前输入框原文；
- `isHistory`：候选等于精确 `matchHistoricalSelection` 的结果；
- `isSimplified`：候选等于 `fullSimplified` 且不等于原文；
- 相同文字合并为一行，并合并标记；
- **固定候选**（`isPinned`）只包括 `isDefault` 和 `isOriginal`。历史候选不固定，可以参与词典命中数排序。

界面实际显示的标签（`_buildChoiceTile`）：

- `簡體`：全简体候选；
- `原始輸入`：用户原始输入；
- `實際搜尋：<query>`：历史行的实际搜索词与显示文字不同时附加；
- `字典 N`：该候选在所选词典 key 中的命中次数（统计完成后才显示）。

界面**不显示**「預設」标签。`SearchChoice.labels` getter 仍然没有被 UI 直接使用，UI 在 `_buildChoiceTile` 中另行组装标签。

词典 key 补充候选位于普通候选之后，以分隔线区分；不显示区块标题或字典来源。点击时将该 key 直接作为实际查询词。用户修改输入或词典范围变化时，会取消防抖任务、使旧搜索失效；扫描期间分批让出 UI isolate，过期任务不会展示结果。

### 4.4 词典 key 命中数排序

只有调用方传入 `keyMatchCounter` 时才会统计和排序：

- 首页：已取得词典目录时传入，统计范围为**编号 028 之后的词典**（001–028 的词典 key 是简体，对繁体经文候选没有参考价值；当前实际只有内建 030 丁福保）；目录不可用时不统计；
- 词典查询：始终传入，同样只统计编号 028 之后的词典，`countScope` 只以词典目录为准；
- 卷内搜索、经目查询、作译者查询：不传入。

统计流程：

1. 候选面板每次刷新时，对尚未缓存的候选去重后收集；
2. 延迟 **180 ms** 防抖，避免每次按键都扫描词典；
3. 调用 `FodictService.countKeyMatches`（不传 `dictionaryIds`），按编号 028 之后的词典 key 统计包含匹配（大小写不敏感，计数单位是条目）；001–028 的简体 key 词典一律跳过；
4. 成功后把缺失候选补 0；失败时保留原有顺序且不显示次数；
5. 结果按候选 query 缓存；`countScope` 或 `keyMatchCounter` 可用性变化时清空缓存和防抖计时器；
6. 空输入的历史列表不统计。

排序规则（`_applyHitCounts`）：

- 固定候选（首选、原始输入）保持在最前；
- 其余候选只有在**全部**都有命中数时才重排；重排时**繁体／混排候选优先于简体／中性候选**，两组各自按命中数从大到小排序，同次数保持原顺序（`SimplifiedTraditionalConverter.ranksAsTraditional` 判定分组）；
- 任一非固定候选还没有命中数时，整个列表保持原顺序，避免闪烁；
- 命中数显示在候选副标题中，如 `字典 12`。

命中数**不参与实际查询词的决定**。用户未选择候选时，`resolveSearchQuery` 直接取候选框第一项（即首選候选），并把它同步到输入框显示；命中数只影响面板中非固定候选的排序与显示。

这些次数只来自**本地佛学词典的 key**，与经文正文统计无关。

### 4.5 浮层布局

- 浮层插入根 `Overlay`，通过 `CompositedTransformFollower` 锚定在输入框或宽度锚点下方；
- 首页传入 `widthAnchorKey`，使浮层宽度与整条搜索框（含图标/按钮）一致；其他入口使用输入框自身宽度；
- 最大高度 280，可滚动；
- 不做键盘避让；键盘可能遮挡浮层；
- 使用 `TapRegion` + 相同 `groupId` 与输入框保持焦点关联，点击浮层内部不会先触发失焦；
- 系统 Material 列表样式；普通候选与字典补充候选之间用分隔线区分，候选行不显示来源；
- `displayListenable` 变化时重建输入框和浮层，使标签跟随简繁显示。

### 4.6 点击、提交、焦点

- **点击转换候选**：输入框文字替换为该候选，记录待搜索的 `SearchSelection`（`isExplicit = true`），隐藏浮层并失焦，**随即提交搜索**（同一帧回调里调用 `onSearch`，效果与按搜索按钮等价）；
- **点击历史行**：输入框保留历史原始输入，待搜索 query 使用 `search_selections` 保存的实际搜索词；同样在填充后立即提交；
- **按搜索按钮/键盘搜索键**：
  - 如果当前输入等于待搜索选择的 `rawInput` 或 `query`，直接提交待搜索选择；
  - 否则用 `resolveSearchQuery` 重新解析（见 5.5），即取候选框第一项；
  - 实际查询词与输入框文字不同时，输入框同步显示实际查询词；
- **光标/选区变化**：只有文字没有变化时保留待搜索选择；
- **修改文字**：清除待搜索选择，并通知父组件 `onSelectionChanged(null)`；
- **清空输入**：如果仍有焦点且有历史记录，浮层切换为历史列表，而不是直接隐藏；
- **失焦/点击外部**：隐藏浮层；
- **输入法组合期间**：直接隐藏浮层，组合结束后重新计算；
- 选择候选时用 `_suppress` 避免程序性写入 controller 触发一次多余刷新；同时更新已同步的文字，避免后续光标事件被误判为文字修改。

### 4.7 不扫描本地经文

普通简繁候选生成是同步的字符串处理；字典 key 补充候选是单独的异步索引扫描。两者都明确不做以下事情：

- 不读取 `scriptureVolumeStore` 或任何已下载经文；
- 不扫描经文正文，不统计卷数、命中位置或出现次数；
- 不向 CBETA 服务器请求计数；
- 不为候选启动经文扫描 isolate 或后台任务。

首页和词典入口会异步统计**词典 key** 命中数，用于候选排序；新增的字典词条区也会扫描词典 key 索引。两者都是独立的防抖任务，不读取释义或经文，也不会阻塞普通候选首次显示。全文搜索在**用户提交之后**才可能扫描本地经卷（离线回退），这与候选生成无关。

---

## 五、搜索历史与选择记录

### 5.1 存储格式

| SharedPreferences key | 内容 | 上限 |
|---|---|---:|
| `search_history` | 最近输入的原始搜索文字数组，最新的在前 | 20 |
| `search_selections` | `rawInput -> selectedQuery` 的 JSON 对象 | 100 |

- `recordSearchQuery` 对 `search_history` 做大小写不敏感去重，新记录插入到最前面；
- `recordSearchSelection` 对 `search_selections` 先删除同 key 再插入，超过 100 条时删除最早插入的 key；
- 两个 key 的既有数据格式保持不变。

### 5.2 谁写入什么

| 入口 | `search_history` | `search_selections` |
|---|---|---|
| 首页关键字搜索 | 写入原始输入 | 写入 `rawInput -> query` |
| 首页 Goto | 写入 Goto 输入 | 写入 `rawInput -> rawInput` |
| 卷内搜索 | 不写 | 写入 |
| 经目查询 | 不写 | 写入 |
| 作译者查询 | 不写 | 写入 |
| 词典查询 | 写入原始输入 | 写入 `rawInput -> 实际查询词` |
| Goto 查询标签页 | 不写 | 不写 |

因此：

- 首页的「最近搜索」列表来自 `search_history`，主要由首页搜索和词典查询产生；
- 其他入口的输入会进入 `search_selections`，只有输入与历史 key 完全相同时才参与历史匹配，但不会出现在首页最近搜索列表；
- 词典查询写入的是 `raw -> actualQuery`：用户明确点选候选时，`actualQuery` 就是所选文字，不再做简繁回退；只有未明确选择时才可能因字体回退而变化（见 9.3），输入框随后也会显示该实际查询词；
- AI 页面内部的搜索（从首页进入后再次修改问题）目前不写入任何记录；
- 历史行显示的文字是 `search_history` 中的原始输入；实际搜索词从 `search_selections` 取，取不到时等于原文。

### 5.3 历史匹配

`matchHistoricalSelection(rawInput, selections)` 只接受精确匹配：

1. 对 `rawInput` 做 `trim()`；
2. 只在 `search_selections` 的 key 与它完全相同时返回对应 `selectedQuery`；
3. 不再使用包含关系、编辑距离、长度重叠率或最近插入顺序做模糊匹配；
4. 空值或空查询词返回 `null`。

历史匹配只用于两处：

- `buildSearchChoices` 把精确历史查询词追加到候选面板（不再显示「歷史」标签）；
- `resolveSearchQuery` / `preferredQueryFor` 在没有用户选中候选时决定实际查询词。

历史查询词**不再**由 `convertCandidates` 置顶；候选的固定顺序只由「首选 + 原始输入」决定。

### 5.4 查询词解析 `resolveSearchQuery`

首页和词典提交时使用：

```dart
Future<String> resolveSearchQuery(
  String rawInput, {
  String? selectedQuery,
  Map<String, String>? selections,
});
```

优先级：

1. `selectedQuery` 非空：直接使用（用户点击候选/历史后产生的选择）；
2. 精确历史匹配命中：使用 `search_selections` 中与原始输入完全相同 key 对应的值；
3. 否则取 `convertCandidates(rawInput).candidates.first`，也就是候选框第一项（首選候选）。

词典 key 命中数不参与查询词解析，只用于候选面板的排序与显示（见 4.4）。

`preferredQueryFor` 是第 1～3 步的同步版本（无用户选择、先精确历史后首选），供经目查询等入口使用。

---

## 六、各搜索入口

| 入口 | 输入组件 | 候选面板 | 实际查询 | 记录 | Goto |
|---|---|---|---|---|---|
| 首页关键字搜索 | `SearchInput` | 有，实时，含词典 key 命中数 | 选中候选 / 精确历史 / 候选框第一项 | history + selection | 转换前先判断并执行 |
| 首页全文/经目结果 | 同上 | 有，实时 | 选中候选 / 精确历史 / 首选 + key 命中统计 | 同上 | 同上 |
| 卷内搜索 | `SearchInput` | 有，实时 | 选中候选 / 精确历史 / 首选 | 仅 selection | 不执行；Goto 形状输入也会抑制候选 |
| 经目查询（选择佛经） | `SearchInput` | 有，实时 | 选中候选 / 历史 / `preferredQueryForInput` | 仅 selection | 不执行 |
| 作译者查询（选择佛经） | `SearchInput` | 有，实时 | 选中候选；输入时用 `convertPreferred` 过滤列表 | 仅 selection | 不执行 |
| Goto 查询（选择佛经） | 普通 `TextField` | 无 | `normalizeCbetaGotoLinehead` + `/juans/goto` | 不记录 | 始终执行 |
| 词典查询（选择佛经） | `SearchInput` | 有，实时，含词典 key 命中数 | 选中候选 / 精确历史 / 候选框第一项 | history + selection | 不执行 |
| 离线全文搜索 | 首页搜索框 | 与在线相同 | 与在线相同 | 与首页相同 | 同首页 |

补充：

- 首页搜索同时发起全文关键字、经目检索与字典 key 检索；三个来源由 `_runKeywordSearch` 以 `unawaited(...)` **并行、异步各自落地**（各自维护 `isKeywordSearchPending`／`isCatalogSearchPending`／`isDictionarySearchPending` 与 `setState`），任一方先完成就先显示，不必等其它方；结果页仍在首页，不存在独立的「全文搜索页」入口；实测服务端与 Dart 客户端都能并行处理这些请求（同一批三个查询并行约 2 秒、串行约 5.5 秒），慢的原因不是并发冲突；
- **輸入沒變的重複點擊直接無視**：`_executeSearch()` 在 `++requestToken` 之前先比 `rawInput` 與 `_lastSubmittedRawInput`，相同就 return（`_lastSubmittedRawInput` 只在真正送出全文搜尋時記錄，Goto 不記，所以同一條 Goto 連結可以再點）。不做這層攔截時，三條管線會全部重跑：結果先清空、字典分區要重解析整本（那就是「字典搜尋結果被重置」）、離線掃描還要重建會話，使用者看到的是卡好幾秒。改過輸入、`clearSearch()`（Logo／返回鍵清空）、空輸入才會真的重搜；「清空後再搜同一個字」是新搜尋，仍會發請求並先用 `FullTextSearchCache` 頂住畫面；
- 首页搜索结果显示为两个可折叠分区：字典搜尋結果、佛典搜尋結果（2026-12-11 起「經目搜尋結果」不再是独立分区，改由佛典分区筛选面板的「僅匹配經目標題」chip 驱动，见 11.6 节说明）；每个分区标题下的内容整体向右缩进（字典/佛典分组标题与卡片左右内边距 40/40，宽度与内容范围一致，不占满屏幕宽度；佛典分区再往內一層——卷級標頭左 48、卷內容卡左 56，右側維持 40），首页「上次閱讀位置／最近閱讀／我的書籤」列表内容同样左缩进 24，以形成层次；字典分区初始只显示 1 条，可展开全部；佛典分区按「作品（一级）→ 卷（二级）」分组：先由 `_groupResultsByWork` 把**同一部作品（work）跨卷的多笔结果合并成一筆**（结果以 passages 的 work 为分组键），因此一级只展示去重后的作品目录；一级 `ExpansionTile`（`_WorkResultGroup`）**默认折叠且懒惰渲染**（只在该作品第一次展开时才构建二级与命中片段，避免正文结果一次性渲染卡顿），二级卷分组在展开后默认展开并列出该卷命中片段；離線掃描的結果本來就一部經一筆，`groupResultsByWork` 遇到作品鍵全唯一時直接回傳原清單，不再複製命中清單與結果物件（掃描 UI 每 500 ms 發布一次）；
- 字典分区使用 `FodictService.searchByKey` 依次尝试提交词、全简体、全繁体的第一个有结果写法，命中后点击条目在**当前结果列表中就地展开/收起完整释义**（不再弹窗）；词条名、摘要与展开后的释义都使用 `_scriptureTextStyle(scriptureDisplaySettings)`，跟随显示设置的字号、字体与行高，展开前后字号一致；字典检索失败只影响该分区，不阻止关键字与经目结果；
- 首页经目分区**完全由本机回答**：先查 App 内建的完整经目（`CatalogCache.searchWorks`，只匹配书名与编号），没命中再看本地已储存经卷的经名，全程不发请求；「選擇佛經 → 經目查詢」分页才是「本地先铺 + 远端 `/search/toc` 合并」。两者都不搜正文（细节与理由见 11.6）；
- 作译者查询只过滤作译者元数据；
- 卷内搜索只搜当前卷，提交后才计算当前卷命中；
- 离线搜索是在网络请求失败后扫描本地经卷/经目，候选阶段仍然只看词表；离线正文命中用 `offlineKwicSnippet`（`lib/scripture/offline_scan.dart`）取关键词前后各一段（默认前 40、后 80 字，超出加省略号）作为上下文，而不是整行/整卷原文，避免像「发」这类高频字把整部经文塞进结果；离线扫描的细节见 11.4；
- 所有 `SearchInput` 入口共用同一套候选生成与「点击只填充、不搜索」交互；
- 首页搜索按钮传入的 `query` 为空，由待搜索选择或 `resolveSearchQuery` 决定；经目查询按钮由 `_searchToc` 使用待搜索选择或 `preferredQueryForInput`；
- **未選候選直接提交時，輸入框同步成實際查詢詞**：`_executeSearch()` 解析出 `query` 後，若它與框裡文字不同（例：輸入簡體、實際搜繁體），把 `searchController` 改寫成 `query` 並游標置尾，避免框裡還是簡體、結果卻是繁體而誤以為搜的是原本那幾個字（與點選候選後填充輸入框的行為一致）。與此同時 `_lastSubmittedRawInput` 記錄的是最終框裡文字（`query`）而不是原始輸入，否則轉換後再點一次搜尋會被上一條的重复点击拦截放过、三條管線重跑；
- 词典查询的候选与记录细节见第九章；词典输入即使形似 Goto 也不会执行 Goto，只会按词条 key 查询。

---

## 七、Goto

相关函数在 `goto.dart`：

1. `extractCbetaGotoQuery`：如果输入中包含括号包裹的 `CBETA ...` 引文，取括号内内容；否则取去除首尾空白的原文；
2. `normalizeCbetaGotoLinehead`：把 `CBETA 2026.R2, T01, no. 3, pp. 154c20` 之类的引文规范成 `T01n0003_p0154c20`；形態靠齊 CBReader2X `cbreader.js` 的 `_parser_linehead`：藏別前綴可多字母（`GA040`）、頁碼可帶字母前綴（`p. h17a2` → `ph017a02`）、經號可帶別本字母（`no. 1509A` → `1509A`，補零只補數字段，`3A` → `0003A`）；
3. `isCbetaGotoExpression`：用规范化后的正则判断是否命中 `卷号n经号_p页码行号` 形式。

不變式：閱讀器「複製引文」輸出的 `(CBETA ..., <卷>, no. <號>, p. <頁欄行>)` 再貼回首頁，必須被 `normalizeCbetaGotoLinehead` 還原成同一個行號（`reader_citations.dart` 的 `_stripCitationPadding` 去零與這裡的補零互為逆操作），兩側任一邊放寬規則時都要補一條往返測試。

执行规则：

- **仅首页关键字搜索**在简繁转换之前自动判断 Goto；命中就记录搜索记录并打开 Goto，不进入候选流程；
- 「选择佛经 → Goto 查询」是独立入口，使用普通 `TextField`，始终规范化并请求 `/juans/goto`，不做简繁候选；
- 卷内搜索、经目查询、作译者查询、词典查询都不会把输入自动解释为 Goto；
- 但 `buildSearchChoices` 对所有 `SearchInput` 都检查 Goto 表达式，因此这些入口输入 Goto 形状的文字时不会显示候选面板，提交后按普通关键字/元数据处理。
- **行號比本地錨點更細時落在之前最近的錨點**：下載壓縮檔的 HTML 只有段落級 `lineInfo` 錨點（《七佛經》卷一只有 `0150a05/0150a07/0150a11/…`），而 CBETA 引文是逐行行號（`p. 150a9` 的錨點根本不在檔內）。`passage_resolver.dart` 的 `nearestLocalLinehead` 先在每一卷取「目標之前最近的錨點」，`findLocalVolumeForLinehead` 據此選出該卷；送給閱讀器的仍是**原始逐行行號**，讓閱讀器的 `_resolveArchiveAnchorTarget` 在同一卷內再挑一次最近錨點——同一個段落錨點可能領頭好幾段（`0150a07` 出現兩次），帶細行號才能選到「共坐思惟」那一段而不是第一段。改成本地直接換成段落錨點會讓位置退回該錨點的第一段。
- 只有本地完全沒有任何 ≤ 目標的錨點（該經沒下載或目標在第一個錨點之前）才回報 `離線模式下，本地尚未儲存「…」所在的經卷`。

示例：

```text
CBETA 2026.R2, B22, no. 117, p. 5a1 → B22n0117_p0005a01
CBETA 2026.R2, B36, no. 198, p. h17a2 → B36n0198_ph017a02
CBETA 2026.R1, GA040, no. 0040, p. 1a1 → GA040n0040_p0001a01（雙字母藏別）
CBETA 2026.R1, T25, no. 1509A, p. 416c18 → T25n1509A_p0416c18（別本字母經號）
T02n0102_p0499c28 → 命中 Goto
博伽梵歌 → 不命中 Goto
```

---

## 八、繁 → 简显示转换

### 8.1 当前实际范围

显示转换由 `_displayText` 统一调用，跟随三态文字模式（繁 / 简 / 原样）：

```dart
if (scriptureDisplaySettings.showOriginalText) return text;
return scriptureDisplaySettings.showSimplifiedText
    ? SimplifiedTraditionalConverter.toSimplified(text)
    : SimplifiedTraditionalConverter.toTraditionalDisplay(text);
```

顶部文字按钮 `_ScriptDisplayButton` 在这三态之间循环（繁 → 简 → 原样 → 繁），图标显示**当前**模式：繁体态显示 `繁`、简体态显示 `简`、原样态显示 `原`（点击后切换到下一态）。模式存进 `scripture_display_settings` 的 `showOriginalText` 与 `showSimplifiedText` 两个布尔值；`showOriginalText == true` 时为「原样」，界面文字一律不做简繁转换。

当前它主要用于：

- 首页、阅读器顶部标题、按钮、提示等界面文字（`main.dart` 内自定义 `Text`/`_DisplaySelectableText` 会经过 `_displayText`）；
- 候选面板的「簡體 / 原始輸入 / 實際搜尋 / 字典」标签；
- 词典页面与词典查询结果的词条 key、词典名与释义 value（词典内容本身是简体，切到繁体时经 `toTraditionalDisplay` 转繁，切到原样时直接显示简体原文）。

**经卷正文不在转换范围内。** 阅读器的正文、卷题/作译者行和检索高亮都直接使用 CBETA 原文；切换简繁显示不会重新生成整卷简体正文。也就是说：

- 顶部界面可以显示简体，但正文仍可能显示繁体；
- 卷内搜索与全局搜索都在原文上进行，不会因为显示模式改变而改变匹配文字。

这是一个已知的产品/实现现状，不是文档遗漏；若要让正文也跟随简繁切换，需要单独设计与缓存策略。

### 8.2 转换算法

`toTraditionalDisplay(text)`：

1. 如果文本不含任何 `_simplifiedOnly` 字符，直接返回原文；
2. 否则按 `phrases_simplified_to_traditional` 做最长词组匹配；
3. 未命中词组时查 `hanzi_simplified_to_traditional`，取第一个候选；
4. 词表和单字表都没有的字保留原字。

`toSimplified(text)`：

1. 如果文本不含任何 `_traditionalOnly` 字符，直接返回原文；
2. 否则按 `phrases_traditional_to_simplified` 做最长词组匹配；
3. 未命中词组时查 `hanzi_traditional_to_simplified`，取第一个候选；
4. 词表和单字表都没有的字保留原字。

`toSimplifiedAll(text)` 与 `toSimplified` 使用相同的分段规则，但**跳过第 1 步的集合检查**，总是执行转换。它只用于生成 `fullSimplified` 候选，不用于界面显示。

因此：

- 词组优先于单字；
- 多候选时永远取第一个，不弹选择；
- `toSimplified` 会因第一步的集合检查跳过纯共用字文本；`toSimplifiedAll` 不会；
- 词表覆盖不到的字不会猜测，保持原样。

### 8.3 性能现状

当前实现对传入的整段文字逐位置做最长词组扫描（最长 3 字），没有 Trie、Aho-Corasick 或转换结果缓存。由于正文目前不经过显示转换，主要调用点是短界面文字，实际成本较低。

早期方案中讨论过的以下优化**尚未实现**：

- 只对歧义字附近做词组匹配；
- 用 Trie / Aho-Corasick 替代逐位置扫描；
- 以 `work:juan:mode:lexiconVersion` 为 key 缓存整卷转换结果；
- 词库版本变化时整体失效缓存。

如果以后把简繁转换应用到整卷正文，需要先补齐这些性能措施。

---

## 九、词典查询

入口是「选择佛经 → 词典查询」。输入组件已改为 `SearchInput`，提供与正文搜索相同的实时候选面板；候选排序依据是**字典 key 的命中数**，不是本地经文统计。

### 9.1 输入与候选

- 输入框使用 `SearchInput`，支持拼音/简繁输入时的实时候选；
- 候选产生规则与第三章相同：首选、原始输入、全简体、双向组合；
- 候选面板为每个候选统计所选词典的 key 命中数，并按第四章的规则排序、显示 `字典 N`；
- 点击候选立即执行查询（与首页、经目、全文一致）；
- 键盘搜索键或「搜尋」按钮同样执行查询。

### 9.2 按 key 命中数统计

`FodictService.countKeyMatches(baseDir, candidates)`：

- 首页与词典查询都**不传 `dictionaryIds`**，但无论是否传，001–028 的简体 key 词典都会被跳过；只统计编号 028 之后的词典（当前即内建 030 丁福保）。`dictionaryIds` 参数用于在这个范围内进一步收窄（主要给测试使用）；
- 计数单位是**条目**，不是不重复术语：同一术语被两部词典各收一次算 2 笔（早期实现用 `Set` 合并 key，把这一条当成了隐含需求，既没有文档也没有测试支持，且逼着每次统计都物化整批词典的 key 并集）；
- 对每个候选统计 `key.contains(candidate)` 的条数（大小写不敏感），外层走一遍 key、内层比对全部候选；空候选直接给 0，否则 `contains('')` 会把全部 key 算进去；
- 返回 `candidate -> count`。

统计只读**词典 key 索引**（`lib/dictionary/fodict_key_index.dart`），不再解析辞典正文：内存 → `<词典目录>/_keys/<id>.keys` sidecar → 解析 `.dat` 重建，三条路径由便宜到昂贵。因此它不会再和字典分区抢那只有 2 条的正文 LRU（`test/fodict_key_index_test.dart` 用 `debugFodictFullDictionaryLoads` 断言统计一个字节都没碰释义）。细节与实测耗时见 `lib/dictionary/feature_logic.md`。

统计是异步的，由 `SearchInput` 做 180 ms 防抖；候选首次显示不等待统计，统计完成后再重排非固定候选。重排时繁体／混排候选优先于简体／中性候选，各组内部再按命中数从大到小（见 4.4）。

### 9.3 实际查询与字体回退

提交时按以下优先级决定查询词：

1. 用户选中的候选（`SearchSelection.query`）；
2. `search_selections` 的精确历史匹配；
3. 候选框第一项（`convertCandidates(rawInput).candidates.first`，即首選候选）。

如果用户**明确点选**了候选（`SearchSelection.isExplicit == true`），词典查询只使用所选文字本身，不再尝试简繁变体；即使该写法没有 key 命中，也不会静默改用另一种写法。这样「云 → 雲」的明确选择不会被回退成简体「云」，记录和输入框也保持「雲」。

未明确选择时，`_searchDictionaryKeys(query)` 依次尝试：

1. 原字符串；
2. `toSimplified(query)`；
3. `toTraditionalDisplay(query)`；

用 `searchByKey` 做 key 包含匹配，并过滤到当前选中的词典。使用第一个有结果的写法；如果发生了替换，结果提示会附带「已用「...」查询」。这个实际使用的写法就是写入 `search_selections` 的值，输入框也会同步更新为该写法。

`FodictService` 会缓存已加载的词典内容；这里扫描的是词典 key，不读取经文。查询前会先用 key 索引排除没有命中的词典，只有可能命中的词典才整本解析释义；打开侧栏时后台预建 `.keys` sidecar。

词典结果条目点击后在侧栏内就地展开/收起释义（不弹窗）。词条名与释义都使用 `_scriptureTextStyle(scriptureDisplaySettings)`，与首页字典结果一致跟随显示设置的字号、字体与行高。在展开的释义中选中文字会弹出自定义工具栏：**全選／查詞典／複製**；点「查詞典」会把所选文字写入输入框，并**立即以该文字执行查询**（等同按下「搜尋」按钮），侧栏结果列表随即更新为新词的搜索结果。

### 9.4 记录与 Goto

- 每次实际执行词典查询后写入：
  - `search_history`：原始输入；
  - `search_selections`：原始输入 → 实际查询词；
- 记录失败不影响查询结果；
- 词典查询不会执行 Goto，也不会打开阅读器；
- Goto 形状的输入不会显示候选面板（`buildSearchChoices` 的统一抑制），提交后仍按词典 key 查询。

### 9.5 字典目录

- 内建词典从 `assets/fodict/030.dila-dingfubao` 加载（`FodictService.assetDictionaryIds` 目前只有这一部）；
- 其余词典（含 001.dfb-j 佛學大辭典）都作为可下载词典，从 Gitee Release 清单取得，用户下载后存进应用文档目录下的 `fodict` 子目录；
- 首页与词典查询的**候选 key 命中计数器只统计编号 028 之后的词典**（001–028 是简体 key，跳过；当前实际只有内建 030），并按「繁体优先、各组按命中数从大到小」重排（见 4.4）；
- 如果系统无法提供文档目录，工作选择器仍会加载内建词典，并使用空目录字符串查询，不会因为 `path_provider` 失败而无法打开词典页；
- 内建词典以 App 的 `FodictService.assetDictionaryIds`（当前只有 030）为准，选择器不再相信远程清单的 `bundled` 栏位；012/013/014 已从内建改为可下载词典；
- 词典是否「可下載」由 `FodictCatalogService._parse` 只看**是否存在受信任（gitee/github）的 `download_url`** 判定（`available = trustedUrl`），**完全忽略遠端清單的 `bundled`／`available` 欄位**（这两个栏位在线上的清单曾出现与事实相反的情况）；「內建」一律以 App 的 `FodictService.assetDictionaryIds`（`fodictDownloadManager.isBundled`）为准；因此只要词典有有效下载链接就不会再显示「尚未上傳」，012/013/014 显示 尚未上傳 的根因是**仓库里部署的 `fodict_manifest.json` 是旧版**（把 012/013/014 标成 `bundled:true/available:false`），需要重新生成并 push 到 gitee origin 与 github 两个 remote；
- 经卷选择器抽屉里的词典入口标签为「詞典」，位置在「部類」之后、「冊別」之前；其右上角的下载按钮会展开字典选择面板、全选所有词典，并弹出「下载全部词典」的确认对话框，确认后一次性排队下载所有尚未安装的可下载词典。

### 9.6 阅读器选中文字查詞典

- 阅读页正文选中文字后的浮动工具列，在「全選」与「複製」之间新增「查詞典」按钮；
- 点击后以选中文字打开 `_SelectionDictionaryDialog`，用 `FodictService.defaultBaseDir()` 解析词典目录（失败时退回空目录，仅查内建 030）；
- **不再提供「繁體／简体」字体分段按钮，也不再放词典筛选 chips**；改为对**所有已安装／内建词典**同时检索，命中结果**按词典折叠、汇总到同一个可滚动清单**（每部词典是一个 `ExpansionTile`，默认展开第一部，标题显示词典名与條数，「让用户选择」通过展开/收起各词典实现）；
- 查询时对词条做**繁体与简体两种写法都搜**（`toTraditionalDisplay` 与 `toSimplified`），并按当前显示模式排序：简体界面（`scriptMode == 'simplified'`）时简体写法的结果排前，繁体与原样界面时繁体写法的结果排前；同一词典内的条目按加入顺序去重（`dictionaryId + keyword`），偏好写法先加入故自然靠前；
- 每个词典条目（词头＋释义合成一段）渲染为 `SelectableText.rich`，选中后弹出自定义工具列（`contextMenuBuilder`），提供**「查詞典」与「複製」两项**：複製写入系统剪贴板，查詞典则以当前选中的文字**就地再次检索**（更新弹窗内的 `_term` 并重跑查询）。**弹窗内不再有单独的搜索输入框**，继续查询完全靠「选中文字 → 查詞典」；
- 结果文字（词条名与释义）的大小与字体**跟随 APP 显示设置**（使用 `_scriptureTextStyle(scriptureDisplaySettings)`，与经文正文一致），颜色走主题 `colorScheme` / `_displayText`；
- 弹窗标题栏右侧有一个**下载按钮**，点击后关闭弹窗并经 `_showWorkPicker(context, initialTab: 詞典, autoOpenDictionarySelection: true)` 跳到左侧边栏的选择佛经「詞典」标签页（`_workPickerDictionaryTab = 1`），并**自动点击「字典选择」按钮**（`_WorkPickerPageState.initState` 在 `autoOpenDictionarySelection` 为真时于首帧后调用 `_openFodictDownloadPanel()`，即展开字典选择面板、全选词典并弹出下载全部确认）。

### 9.7 「分類＋全文」式词典的 key 推导

`011.fjrwz-j 佛教人物传` 与 `018.chanzongyulu-j 禪宗語錄辭典` 的 `fodict.dat` 是两段式（`FodictService._loadSpecialFormat`）：先是分类条（关键字后跟 `defLen == 0`），之后是**没有独立关键字字段**的全文区。

- 全文区按「标题条＋正文条」成对存放，标题条形如 `南山律师道宣《佛祖历代通载》`、`智果（隋东都慧日道场）《续高僧传》卷三十`；判定规则是 `_isTitleRecord`：长度 ≤ 40 且同时含 `《` 与 `》`；
- 配对成功时 **key = 标题条全文（含出处）**，definition = 下一条正文（保留正文开头的自称，与原始文本一致）；标题条本身不再成为条目；
- 没有标题条领头的正文，key 取开头到第一个句读的位置，句读集合是 `（ ( ： : 半形空格 全形空格 换行 《 。 ！ ？ ； ，`，上限 24 字（`_keywordMaxLength`）；正文前后的私人区装饰字（`U+E000–U+F8FF`）与空白先剥掉，否则会出现空 key；
- 同名条目（一人有多篇传）不互相覆盖：key 冲突时继续取到下一个句读再试，仍冲突才丢弃该条；
- 实测结果（本地 `cbeta-fodict/fodict`）：011 得到 3036 条、key 平均 15.4 字、最长 24 字；018 得到 10230 条、平均 14.5 字、最长 24 字。修改前 011 最长 key 是 14098 字（整篇《法显传》），搜「八戒」会命中昙延整篇传记作 key；
- 影响：`searchByKey` 与 `countKeyMatches` 只扫描 key，所以正文用词（如「八戒」）不再进入候选面板的 `字典 N` 统计；`FodictService.search` 仍匹配 definition，全文检索能力没有丢。候选统计走的 key 清单来自与 `searchByKey` **同一套解析规则**（`parseFodictKeys` 与 `parseFodictData` 共用 `_parseFodictEntries`），规则分叉会让统计和字典分区对不上，有测试钉住这件事。

标准格式词典（001–030 其余各部）走 `_loadStandardFormat`，key 就是词典自带的字段，不受本节规则影响。

---

## 十、阅读器高亮与锚点


搜索命中与卷内搜索共用一套「画面纯文字位移」系统：

- `_buildScriptureTextLayout` 依 `scriptureLines`、行首标记、校勘标记与直排/表格换行规则，产生实际渲染的文字与每行起始位移；
- 搜索结果与阅读页来源一一对应：**线上索引结果打开线上经卷，离线索引结果打开本地经卷**，两批结果不会合并，因此不需要去重。`ScripturePassage.fromOnlineIndex` 标示结果来源，`sourceOffset` 保存离线命中在整卷来源文字中的位移（含卷题／作译者行），`snippet` 保存命中字元本身；
- 线上结果以 `linehead` 定位；线上 `/stable/juans` 每行都有逐行锚点，因此行号能精确找到目标行。同一行号可能有多笔命中，以「同行第 N 笔」区分（`_hitOccurrenceAtIndex` + 行内 `indexOf`）；
- 离线扫描逐行比对时同时累计 `scriptureSourceAdvance`，把命中直接换算成整卷来源位移；卷题与作译者都留在正文原位，layout 覆盖整卷，所以命中位移不需要再减任何页首前进量，直接用 `_layoutEditableOffsetForSource` 映射到画面位移，不依赖段落锚点猜测，长段落内的重复词也能精确命中；
- 阅读前会以 `snippet` 验证 `sourceOffset`（`_locateSnippetOffset`）：原位移对得上就直接使用；对不上时优先在 ±600 字内找最近的相同字串，再退回全文最近命中。因此经卷改版、下载覆盖线上备份或书签旧位移都不会跳到错误位置；
- 离线／已下载经卷的 HTML 只带段落级 `lineInfo` 锚点（如 `0154c14`），若线上索引结果因断网退回本地、行号不存在，才使用 `_resolveArchiveAnchorTarget`：取目标之前最近的锚点，只在该锚点到下一个锚点的范围内比对关键词，并用 kwic 前文挑出段落内正确的那一处。简体查询会再用 `toTraditionalDisplay` 比对繁体正文；
- 找不到位移、行号且无法用段落锚点定位时退回卷首，不再阻止整卷阅读；
- 跳转后直接把**命中字元**置中（卷内搜索、线上行号命中、离线位移命中一致），长段落不会只显示行首而把命中推到画面外；`clamp(0, maxScrollExtent)` 会让卷首命中自动滑到最开头、卷末命中滑到最后面；
- 卷首卷题（`volumeTitle`）与卷末重复经题（`volumeTailTitle`）都留在正文，两者都带置中绿色次级标题样式并命中正文高亮；差别只在 `volumeTailTitle` 透过 `ScriptureLine.suppressesLineBeginning` 不显示行首标记（它的行号属于卷末，排在卷首标记之后会让校勘与行号读序错乱），也不被当成卷名 metadata。`byline`（作译者）同样按正文命中，靠右小字淡色渲染；
- 线上阅读时 `_cachedJuan` 先用 `/stable/juans` 取得线上全文；本地已有该卷就不写入、也不覆盖，本地没有才把线上内容留作离线备份。下载同一部经时，下载器写入压缩档内容并注册版本，自然覆盖线上备份；书签与最近阅读仍以本地优先打开，并用 `sourceOffset + snippet` 回位；
- 表格与图片仍以 `WidgetSpan` 呈现，在区块 `Text.rich` 的纯文字中各占 1 个 placeholder；`_buildScriptureTextLayout` 与渲染端必须使用相同的前进量，否则锚点与卷内搜索会整段偏移；
- 偈颂（`lg-row`）改以纯文字呈现（每格之间以不可见的 `WidgetSpan` 补足等宽置中间距），因此可以逐字选取；`_verseCellRenderedTexts` 同时供 layout 与渲染使用，两端的格内文字、校勘标记与 placeholder 数量必须一致；
- 偈颂段落前只在上一行没有自带换行时补一个换行（不额外留空行）；段落後补一个空行；偈字使用较大的行高。这些换行字符也必须同时写进 `_buildScriptureTextLayout` 与渲染端，`lineStarts` 以偈颂列本身为起点，搜索锚点才不会偏移；
- 阅读页不再抽取页首 metadata 行：卷题（置中）与作译者（靠右、`0.8×`、淡色）都在正文区块原位排版。两者都用不可见 `WidgetSpan` 留白达成对齐（同一段文字才能整段选取），留白与可能存在的段前换行都由 `_alignedBlockLeadingLength`（卷题 2、作译者 2 或 1）统一计数，`buildScriptureTextLayout` 的 `lineStarts` 与 `interactivePassageText` 必须用同一个函数，否则位移会整段偏一位；卷题与作译者相邻时不插空行（`_isFollowedByByline` → `_needsParagraphBreak`／`_needsVolumeTitleBreak`），两端规则也要一致。量测用的 spans 与真正渲染的 spans 同源，因此简繁显示模式下都会经 `displayInlineSpan` 转换且宽度不会量错；
- `WidgetSpan` 内的文字（当前主要是表格）不在纯文字位移系统中，改用 `highlightedWidget` 直接字符串比对来高亮（卷内搜索使用黄色、全局搜索使用绿色）；
- 关键字高亮以 `_matchRangesIn(layout.text, query)` 先算出所有命中范围，再与每个文字片段求交集；因此跨经文行、跨校勘标记的命中（如「四大五｜蕴迁变」的「五蕴」）也能正确高亮。
- 首页全域正文高亮与离线索引使用相同的空白／标点正規化，并兼容简体查询；像「慧，遠」命中「慧远」时，会分别高亮「慧」与「遠」，中间符号保持不高亮。卷内搜索仍采用连续文字匹配。

### 10.1 分块渲染与跨区块选取

- `lib/scripture/reader_blocks.dart` 的 `buildScriptureReaderBlocks` 把整卷切成区块（正文 4000 字 / 表格 12 行 / 偈颂 24 行为上限，表格与偈颂不跨块），阅读器用 `ListView.builder` 只构建画面内的块，大部头经卷首屏不再整卷排版；
- 全卷只有**一个** `SelectionArea` 包住 `ListView.builder`，块内用 `Text.rich`（不是 `SelectableText`）渲染，因此选取、复制、查词典与复制引文都能跨块；每块带 `GlobalKey`，`_blockParagraph` 从元素的子树取出真正排版的 `RenderParagraph`（`Text` 元素本身的 renderObject 是外层 `RenderMouseRegion`）；
- 选中文字来自 `SelectionArea.onSelectionChanged` 的 `SelectedContent.plainText`（存进 `_selectedContentText`），工具列按钮在**触发时**才读取，避免工具列重建时机决定到选不到的文字；
- 选取范围换算回整卷 layout 位移：`_selectedLayoutRange` 读 `SelectableRegionState.selectionEndpoints`（只有画面座标），用 `_layoutOffsetAtGlobalPoint` 找最近的块段落 `getPositionForOffset`，再加该块的 `offsetBase`（`_scriptureBlockOffsetBases`，即 `layout.lineStarts[startLine]` 扣掉行首标记前缀与卷题／作译者的对齐留白）；引文起止行号由 `_scriptureLineheadAtLayoutOffset` 依 `layout.lineStarts` 还原；
- 滚动定位同样改成区块制：`_scheduleReaderScroll` 以 `_estimateBlockExtent` 估算目标块位置，块被构建后再用 `RenderParagraph.getOffsetForCaret` 校正，`_scrollRequestId` 让新请求作废旧的重试链；设定改变（字体、简繁）先用 `_captureReaderScrollAnchor` 记下画面顶端的那一块与局部位移，回位时保持顶端文字。

---

## 十一、失败处理与缓存

### 11.1 候选生成与命中统计

- 候选生成是同步的最长匹配与组合，随输入即时完成；
- 候选首次显示不等待词典统计；统计为异步、防抖 180 ms，失败时保留原顺序；
- 不启动 isolate、不读取本地经文、不发送计数请求；
- 用户修改输入、取消浮层或离开页面时，只需丢弃当前候选结果。

### 11.2 词表与转换缓存

- 四份词表在启动时加载一次，之后只读；
- 当前没有候选缓存，也没有繁 → 简转换结果缓存；
- 词表加载失败会中断启动（见 1.2），不会退回原文搜索；
- 修改词表后需要重新启动 App 才能生效。

### 11.3 历史记录与词典

- `SearchInput` 加载 `search_history` / `search_selections` 失败时按空数据继续；
- `resolveSearchQuery` / `preferredQueryForInput` 读取 `search_selections` 失败时忽略历史；
- `keyMatchCounter` 抛异常时保留候选原顺序且不显示次数，不阻塞搜索；
- 首页加载首页区块失败时会显示 SnackBar（「載入閱讀記錄失敗」），但搜索本身仍可继续；
- 应用文档目录不可用时，工作选择器与首页字典分区仍使用空目录加载内建词典（见 9.5）；
- 首页字典分区检索失败时只在该分区显示错误，关键字与经目结果继续展示；
- `FodictService` 缓存已加载的词典内容，提供 `clearCache()` 供测试或数据变更后清理；
- 全文搜索有 `_FullTextSearchCache`，按 query 缓存搜索结果快照，与候选生成无关。

### 11.4 离线正文连续扫描（段式 .sidx 索引）

**为什么要sidecar**

- 实测 600 卷：读档 106 ms、`jsonDecode` 再加 185 ms、`parseScriptureHtml` 再加 2239 ms —— 九成以上的时间花在把 HTML 解析成 DOM。离线全文要的只是「一串可比对的文字」，所以扫描第一階段改读预先建好的正規化字节档，命中集合与旧实作完全一致，速度约 40～140 倍；
- 索引目录是 `<支援目录>/cbeta_sidx/`，与经卷 `cbeta_scripture/{work}-{juan}.json` 同层。每卷仍编码成一份 `.sidx` blob，但落地时按作品哈希写进固定 256 个段档 `seg-XXXX.csb`，旁边一份追加式清单 `seg-XXXX.csm` 记录每卷的戳记、blob 偏移与字符集。**`.json` 是真相源，整个 `cbeta_sidx/` 是派生物**，可随时删除重建；旧版一卷一档的 `{work}-{juan}.sidx` 会在首次扫描时被搬进段并删除。
- **下载/更新完成时就建索引**：`DownloadManager._storeVolume()` 写完 `.json` 立刻把 `(work, juan, path)` 交给 `offlineIndexQueue`（批 32 卷、最多 4 批在飞），`replaceDownloadedVolumes()` 与下载结束前 `flush()`；这样第一次离线搜索不再边扫边逐卷重建（两万多卷时那是最大的卡顿来源），`index_maintenance.dart` 的 `rebuildIndexes()` 也能在「删光索引但不重下经文」的情况下重建；
- 索引读取有**有界内存缓存**（段清单按 16 MB 字节预算 LRU、每 isolate 复用段 blob 的读取句柄与一块上限 32 MB 的扫描缓冲）：同一字重搜、或换字重扫同一批卷时不再重复打开段档；预读直接把区块读进共用缓冲、当场解码扫完，只留下命中数／行首／标题，不保留正文视图（旧版缓存卷视图会钉住整个区块，2 万卷一轮把 scudo 高水位推到 GB 级）；清空索引会同时清掉清单缓存、扫描缓冲并关闭句柄，避免删掉索引后仍读到旧字节；
- 扫描专用解码走 `decodeSidxForScan`（`SidxSearchVolume`）：不验整档 crc32、不建 `SidxLine` 对象与行首字串、不展开 charset `Set`，只保留标头、字节正文与行表／行首集的偏移，`title` 与 `lineheadAt(byteOffset)` 都延迟到真正用到时才解码；卷缓存按编码后字节数（`byteLength`）计费，视图会钉住整份 blob 来源；
- worker isolate 内的段档读取走**同步 API**（`blockingIo: true`，`statSync`／`setPositionSync`／`readSync`）：worker 本来独占 isolate，异步档 I/O 每卷一次事件回圈往返，2 万卷实测慢一个量级；主 isolate 的兜底路径必须保持异步，否则会卡住画面；
- **段内合并区块读**：字符集筛选后同一段仍要读 ≥6 卷、且这些卷占偏移区间的一半以上时，`prefetchScan` 一次读完整个区间、在共用缓冲上直接解码与比对（`debugSidxRangeReads` 计数），把 2 万次小读压到约 256 次，并只把命中摘要带回扫描循环；零星几卷仍走逐卷读，不为几 KB 拉一个整段；
- **经卷世代标记**：每次 `ScriptureVolumeStore.write()`／`clearAll()` 先往 `<经卷目录>/.generation` 追加一个字节；一趟扫描**完整成功且没有任何缺索引**后才把当时的世代写进 `<支援目录>/cbeta_sidx/volumes.gen`。之后扫描只要世代相符就直接信任段清单里的戳记，省掉每卷一次 `stat`（2 万卷约 250 ms）；任何写入都会推进世代，标记自然失效，不会误信过期索引；
- **会话固定开销也压到最低**：`listRefs()` 按经卷世代缓存目录清单（两万卷重扫目录约上百毫秒，`write()`／`clearAll()` 会清掉缓存）；结果列表每块只做合并、重建限流到 300 ms 一次（画面每 500 ms 才发布，会话内部重建更密也只留最后一份）；作品键插入时就按经号排好，每部经的结果物件也缓存在合并桶里，只有命中数或展开内容变了才重建，两万部经不必每块重排重配一遍，扫完时补一次完整重建；

**作品的排序键：与线上一致的 CBETA canonical 顺序**

- 线上 `/stable/search/all_in_one` 的顺序由**服务端**决定（CBETA 藏→部→经：`T0001, T0002, …` 打头，`X` 等续藏在中段，`A`/`C`/`D`/`GA`/`N`/`B` 等藏外与新编在后）。离线是**并行分段扫描**，命中顺序天然不等于作品顺序，必须自己排。
- 旧实现用 `work.compareTo`（UTF-16 码点序）作排序键，于是 `'A'`(0x41)…`'B'`…`'C'`…`'D'`…`'G'`…`'I'`…`'K'`…`'L'`…`'N'`…`'P'`…`'S'` 全排在 `'T'`(0x54) 前面 —— 用户看到离线结果「从 A 开始」而线上「从 T 开始」。
- 现在 `CatalogCache` 在加载经目时额外生成 `workOrder`（`Map<String,int>`，取 `category.json` 目录树 `collectWorkIds()` 的叶子遍历序，共 4899 条；`T0001` rank=0，`A` 系首现 rank≈1032，`X0001`≈1605）。`OfflineScanSession` 构造时接收这份快照（`workOrder:` 参数），`_compareWorks` 用它排序：
  - 双方都有 rank → 比 rank；
  - 只有一方有 rank → 有 rank 的排前面（本地新下载但经目未收录的作品落到末尾）；
  - 都没有 → 退回旧的字符串序（行为不变）。
- `refs.sort`（扫描派工顺序）与 `_insertOrderedWork`（结果顺序）都用同一个 `_compareWorks`，所以「边扫边看」的早期发布也和最终顺序接近，列表不会跳。
- 成本：rank 表 ≈480KB 常驻主 isolate（复用已有 `CatalogCache` 数据），两个比较器各 ≈3 万次比较、毫秒级；**不入 worker isolate**（避免每个 worker 复制一份表）。`workOrder` 为空时（未加载经目／测试）自动退化为原字符串序。
- 落点：`lib/download/catalog_cache.dart`（`_workOrder`／`workOrder` getter）、`lib/scripture/offline_scan.dart`（`_compareWorks`）、`lib/home/home_page.dart`、`lib/search/full_text_search_page.dart`（构造会话时注入）。

**正規化规则（写死并版本化：`sidxNormVersion`）**

- `NFC → 删掉所有空白（含 U+3000 与换行）→ 删掉标点 → 繁体原样 → ASCII 转小写`；
- CBETA HTML 本身已是 NFC 组合形，所以这一步实测是恒等变换，但仍然留在规则里并计入 `sidxNormVersion`，改任何一条都要递增，旧索引会被判过期重建；
- 标点是**删掉**而不是保留：使用者输入有没有标点、有没有空格，都归一化到同一串，才可能匹配得上（标点闭集目前有 191 个码位，`sidxPunctuationCount` 被测试钉住，改动会直接改变命中集合）；
- 索引侧**零简繁转换**：正文本来就是繁体。查询侧才做「原字 ∪ 每字簡→繁候補」（`SimplifiedTraditionalConverter.traditionalCandidateRunes`，绝不用 `toSimplified`），4064 条映射里 3794 个字只有一个候補，270 个字多义，所以绝大多数查询仍是单趟字节比对。

**文件格式**（little-endian，`lib/scripture/sidx_store.dart` 的 `encodeSidx`／`decodeSidx`）

- 64 字节标头：magic `CSDX` | u16 `formatVersion` | u16 `normVersion` | u32 `flags` | u32 `sourceStamp` | u32 行数 | u32 区分数 | u32 字符数 | 各段长度… | u32 `headerSize=64` | u32 书名长度；
- 段落顺序：`charset | lineTable | runTable | lineheadPool | refPool | title | text | crc32`，行记录 20 B、区段记录 16 B；末尾是整档 crc32，magic、版本、长度或 crc 任一不符就回传 null 让调用端重建；
- 段文件 `seg-XXXX.csb` 只是上面这些 blob 的追加串接（不额外加头）；清单 `seg-XXXX.csm` 由 16 B 头（magic `CSXH`、版本、`sidxFormatVersion`、`sidxNormVersion`）加若干追加记录组成：magic `CSXR`、work/juan 长度、`sourceStamp`、blob 偏移与长度、字符集长度、work、juan、字符集、crc32。尾部写了一半的记录直接忽略；同一卷出现多次以最后一笔为准，因此更新只要追加，不必重写整段；
- 新鲜度用 `sidxSourceStamp(jsonPath)`（来源 `.json` 的「大小 + 修改时间」摘要）：扫一卷只要一次 `stat` 就能判定索引新旧，不必读 25 KB 正文去比内容版本；档案不存在时 `stat` 不抛异常而是 `type = notFound`，一律当过期处理；
- 正文用 UTF-8 字节保存，但 CJK 一个字符就 3 字节，字节位移可能超过 UTF-16 个数，所以 `NormedSource.toSource` 是「每个正规字节 → 所属字符的原始 UTF-16 位移」的密集表（最后一项是 `source.length`），摘要与 `sourceOffset` 都靠它换回原文；
- 比对是字节层 Boyer-Moore-Horspool（`Uint16List(256)` skip 表）：槽位全唯一就整串 BMH；有多义槽就挑候補最少的当锚点，再向左向右逐字节验证；命中允许重叠，匹配后窗口只前进 1。

**第一階段只扫索引，第二階段才解析 HTML**

- `runOfflineScan` 只产出 `(work, juan, linehead)`，不带正文；**每卷只生成一笔命中，出现次数另记在 `hitCount`**（同卷多處命中只留第一处的行号），否则常用字 2 万卷会产出几十万个命中对象与其行号字串。卡片按 `hitCount` 显示「找到 N 處命中」；一部经的命中先以 `pendingHits` 发布，卡片展开时才调 `expandOfflineWork()` 用 `.json` 的 HTML 重比一次（实测约 4 ms/卷），摘要与 `sourceOffset` 都取自**带标点的原文**，再点其中一条才进阅读页；展开同样派给常驻池（`runExpand`），按来源 `.json` 的戳记做**整卷解析缓存**（`_expandedVolumes`，每個 isolate 只留 1 卷）：换字重开同一部经不会重解析最近一卷；上限从 24→4→1 一路压低，是因为展开结果含正規化正文与显示位移表，大部头一卷十几 MB。15:54 日誌顯示每輪展開後收尾（池已死、`iso w=0`）水位仍 +55MB／輪，增量綁在每次解析的配置量上，先收到 1 卷換掉每個 worker 的常駐；`releaseSharedOfflineScanPool()` 释池时也会清掉主 isolate 这份缓存（阅读器盖住首页后不留整卷展开结果）；池已释放、网页版（`path` 为空）或测试环境退回 `runOfflineExpandInline`，主 isolate 一卷一卷做、卷间让出一帧，并由呼叫端传 `shouldAbort`（`!mounted || 會話已被換掉`）——點開一部長的經再跳走，不會出現「頁面已經換了還在一卷卷解析」；
- 首页的接線是 `WorkStickyHeader.onExpansionChanged` → 展開該部經並默認打開卷號最小的一卷（用戶點經名才展開，並自動展示命中清單的第一卷），`onJuanTap` → 同一部經內切卷（收起先前卷、展開點的卷）。**同一時刻全畫面最多只有一部經的一卷是展開的**，所以每輪搜尋最多為「展開中的那一卷」付一次 HTML 解析（實驗 15：解析一卷的原生高水位 ≈+50MB，展開整部經會乘以卷數）。展開用 `_expandingOfflineWorks`（key=`work:juan`）防重複，按卷走 `session.pendingHitsForJuan` + `applyJuanPassages`，只解析點開那一卷，其餘卷留在待展開清單；還沒展開完時該卷列顯示「找到 N 處命中，正在載入經文摘要…」占位。**新搜尋結果默認全部折疊**（只列經名清單，2026-11-27 改）：不再自動展開第一部經第一卷（原 `_maybeAutoExpandFirstWork`／`_autoExpandForQuery` 已移除），用戶點開某部經才展開並默認展示它命中的第一卷。**換卷／收起卷後 `WorkStickyHeader` 會自行把卡片捲回頂部**（`_handleJuanTap` 在點擊當下用「目前」幾何同步 `jumpTo`，目標＝群組頂＋經級標頭內縮＋選中卷前的摺疊卷列高；**標頭高/卷列高都乘系統字級**，寫死 60/80/44 在大字級下會溢出表頭蓋住命中、跳轉位置偏掉，見 `lib/widgets/feature_logic.md`）：先跳再改狀態、且用 `jumpTo` 不用 `animateTo`，才不會先畫一幀跳下去的其他經名（闪烁）、也不會讓選中卷排在前面幾條摺疊卷列之下；
- 上下文摘要 `offlineKwicSnippet()` 会停在卷题／作译者／校勘夹注的边界（`SidxSource.excluded`）：被结构边界挡住时不加省略号，因为省略号表示删掉的是经文，不是标题；
- 命中一律排除：卷题、作译者、校勘夹注（`inlineNotes`）、以及卷首那行就在 `#body` 裡的 `No. 1092 [cf. Nos. 1093-1099, 901(Fasc. 5)]`，否则 cf 引用会污染正文结果。

**扫描执行体与节奏**

- `OfflineScanPool` 常驻最多 `min(4, max(2, 处理器数))` 个 isolate，`Isolate.spawn` + `RawReceivePort` 握手、UI 侧共用一个 `ReceivePort`，单块 120 s 逾时就当空结果放过；
- 池是**模块级共用**（`sharedOfflineScanPool()`／`releaseSharedOfflineScanPool()`），扫描、展开与索引建置共用同一批 worker；扩容要排队（`_growing`），否则两个会话同时 `_ensureWorkers` 会拿到同一个 worker。池的寿命以「一輪查詢」為單位：掃描（與後續展開）都結束後 2 秒整池釋放並收尾量測（`_schedulePostScanCleanup`）；**換字開始下一輪時若上一輪的收尾計時還在等，`_stopOfflineScan()` 會立刻釋放而不只是取消**——15:52 日誌第一段（一～九連搜，間隔 < 掃描+2s）就是被 cancel 掉導致池跨輪常駐、7 輪等不到一次 `scan.done`，收尾水位 650→933MB；展開還在跑時不拆，留給計時器的 finally 再排。結果頁被上一页盖住、離開頁面（`dispose`）同樣立即釋放；`clearSearch()` 不拆池（那一輪可能還有掃描塊在 worker 上跑），由收尾計時處理。背景索引更新共用池時不能拆，收尾改走 `trimCaches()` 只關段正文句柄與掃描緩衝。worker 的堆在掃描與展開中會長到數百 MB 且 VM 不把頁還給系統，跨查詢沿用會把高水位逐次疊加；冷啟四個 worker 低水位實測 0–36ms（實驗 8），拆池換池的成本遠比多留幾百 MB 常駐划算；
- 块大小跟着每帧预算走：主 isolate 兜底从 `volumesPerChunk = 24` 起步、预算 16 ms、块间让出 4 ms；常驻池从 512 卷起步、预算 150 ms、块间不插固定等待（池在背景跑，不占 UI），上限都是 2000 卷。2 万卷在池路径下约 40 块，派发开销从几千次降到几十次；
- worker isolate 的元数据与正文都用同步档 I/O（`blockingIo: true`）；`flutter test` 的 fake-async 不会推进真实 isolate 的回覆，网页版也没有档案，所以 `offlineScanSupportsIsolate()` 在这两种情况下走同一份同步实作（只少了 isolate 跳板）；经卷 ref 没有 `path` 时（网页版存 SharedPreferences）由主 isolate 用 `scanOfflineVolume` 逐卷读，也不会去建 `cbeta_sidx/`；
- 扫描按段分组：同一段的卷只读一次 meta、并复用同一个 blob 读取句柄；池派工**按 `segmentId % workerCount` 固定分配**，一整段永远由同一个 worker 处理——不能按每块负载重新分配，否则同一段清单会被不同 worker 轮番重读（2 万卷时清单约 31 MB，小块扫描能放大成 GB 级读）；段号只由作品名决定，所以同一部经的卷永远在同一段，结果里的卷序不会被打乱；
- 清单里的字符集**不展开成 `Set<int>`**：`SidxSegmentEntry` 只持有 `encodeRuneSet` 的字节视图，`canSkip`／`canSkipSlots` 串流解 LEB128 并与查询候补比对，2 万卷的清单解码从数百毫秒降到约一百毫秒，也省掉上百 MB 的 Set 常驻；
- 任何「只能在 UI isolate 上扫这一块」的兜底（池已释放、卷数太少、派工失败）都走 `runOfflineScanInline()`，它与 `runOfflineScan()` 共用 `_runOfflineScan` 但**每卷之间让出一幀**。自适应后一块可长到 2000 卷，同步扫完整块会把整个 App 顶死（Android 直接报「没有响应」），这条路径绝不能再用不分段的 `runOfflineScan`；
- 缺索引或索引过期就在扫描的 isolate 内从 `.json` 重建；旧版 `.sidx` 还在时优先解码复用，避免升级后重扫整藏。新 blob 追加进对应段，meta 在该段写完后一次提交；下载流程已经提前建好，这里只剩「下载中／旧版留下的卷」与调试删档后的兜底回填。之后每卷只剩「内存字符集判跳 →（可能命中才）按偏移读 blob」，罕见字查询连 blob 都不用打开；
- 进度透过 `ValueNotifier<OfflineScanProgress>` 回报，页面把通知合并成最多每 500 ms 一次写入（`_offlinePublishInterval`，2026-11-29 由 300ms 放宽）；只有「从载入中切到结果页」与「扫描结束」两次动整页 `setState`，中途的 publish 只改会变的字段并 `_offlineResultsTick.value++`，由正文分区的 `ValueListenableBuilder` 单独重建。经目与字典两个分区在扫描期间是静止的，不该跟着每轮的进度重排那约 130 张卡（每张一 `Text` 排版，正是原生内存爬升的来源）；`_groupedSearchResults()` 在离线时直接回传原清单并缓存列表身份，扫描期间不再每次重建都扫全表拼签名。这套「中途 publish 只重建正文分区」的方案（实验 7）2026-11-26 曾随正文搜索 UI 一并回退，同日 15:52 APK 复测发现回退后扫描期间 heap 从 200MB 抬到 280MB、每轮 publish 的字符串垃圾也回来后再度接回（内存效果从未被证伪，回退原因只是 UI 方案撤销）；`loadMore()` 在离线模式直接返回，卷动不会再触发扫描；
- **低端机「搜索结果上下滑动卡顿」**（2026-11-29，perf.log `at=search.scroll` 的 `buildMax` 冲到 120–309ms，扫描一结束 `search.done` 就恢复流畅）：真凶都在 UI 线程的 build，逐一修掉——
  1. `WorkStickyHeader.build()` 原本每次都算 `_juanSections()`（遍历这部经全部待展开命中、建 Map、排序），可折叠状态下卷清单根本不渲染，这份计算纯属白工；命中多的作品一次就能顶爆一帧。改成 `widget.isExpanded && _childrenBuilt` 才算，折叠时回传 `const []`。
  2. 卷动到底放行下一页的 `_revealMoreKeywordGroups()` 原本走整页 `setState`，连带重画经目／字典两个静止分区；改成只 `_offlineResultsTick.value++`，与扫描 publish 同一条只重建正文分区的路径。（曾做过「滑动中暂缓发布、停手 250ms 补发」，用户否决——滑动时进度该照常走，改为直接降低发布频率，见下。）
- **发布节奏**（2026-11-29 拍板，2026-12-04 简化）：
  - 扫描进度发布间隔 300ms → **500ms**（`_offlinePublishInterval`）。
  - **首屏放行组数 20 → 10**（`initialKeywordVisibleGroups`；后续每页仍 +20）：首建 10 组卡一帧 300ms+，减半首帧成本，其余靠滚动放行。
  - **卡片分帧泵**（2026-12-04，取代「首屏卡片延后一帧」）：`keywordVisibleGroups` 是目标组数、`_keywordBuiltGroups` 是实际渲染组数，build 时 `take(built)`，落后就 `addPostFrameCallback` 逐帧补，追平即停。低端机实测一次建 10–20 张新卡单帧要 **165–332ms**（首屏 `at=search.firstResult` 每搜一次顿一帧；扫完后连续滑到底每放行 20 组顿一帧）。已建卡片走 workKey 缓存，泵帧不重画旧卡；「剩餘 N 部」按目标算不按 built 算，泵的过程中按钮数字不跳。线上结果全部渲染、不分泵。
  - **泵步长（用户定案：固定 2 张/帧）**：曾实现「滑动中 1 张、停手后 6 张」的自适应步长（17:59 复测发现快速甩动时固定 2 张追不上、`jank` 连续 90–100%），但用户认为固定 2 张已足够、不想加复杂度，已**撤回**。已知残留：低端机快速连续甩动长列表时，追赶期间每帧 ~50ms（33fps 的粘滞，非冻结）；高端机本就不是问题。**将来若要按机型加大步长，候选方案（均未做）**：A＝帧反馈自调节（泵用 `SchedulerBinding.addTimingsCallback` 读上一泵帧的 buildDuration，<10ms 翻倍、>24ms 折半，免机型检测、自动收敛，同 `_adaptBatch` 思路；帧时间戳是引擎顺手记的，正式包多挂一个最小回调，开销可忽略）；B＝读 `/proc/meminfo` 分档（简单但档位拍脑袋）；C＝设备评分插件（引依赖，不必要）。
  - **目标 clamp 到实际组数**：捲动放行可能把目标推得比当前结果还多（日志 `groups=150/139`），那样泵永远追不平、白刷好几帧；`targetGroups = min(wanted, groupedResults.length)`。
  - **新搜索重置 `_keywordTotalGroups`/`_keywordBuiltGroups`**：上一轮留下的总数（如 4166）会让 `_revealMoreKeywordGroups` 的 `>= _keywordTotalGroups` 闸门对新搜索（实际才 153 组）失效，捲到底一路放行到 `groups=230/153`，配合发布重建出 1008–1123ms 的巨帧。三处重置点（重跑、`_runKeywordSearch`、`clearSearch`）。
  - **整页 spinner 只在三条管线都空时显示**：`isLoading` 但经目/字典已有结果就直接画分区（正文区显示自己的「關鍵字搜尋中…」），不再让 1.5–2.8s 的全文首屏挡住已就绪的结果。
  - 曾实现过「进度行挂 `_offlineProgressTick` 每发布刷新、卡片区挂 `_offlineResultsTick` 每 2 秒节流」（`_progressBound`/`_lastResultsTickAt`/`_expandedResultAtLastTick`），2026-12-04 改成按 workKey 缓存卡片后**全部移除**——卡片重建成本已与「变化组数」成正比，每次发布直接重建整段正文分区即可，进度数字照常每 500ms 跳，代码更简单。
- **2026-11-29 第二轮 → 2026-12-04 修正**：停手后的扫描 publish 仍单帧 build 200–433ms（贵的是发布本身——重建整串 `WorkStickyHeader`）。第一版缓存**按位置**逐位比对 `identical(oldSource[index], result)`，但 2026-12-04 的十连搜日志暴露致命缺陷：扫描把每块按段分给多个 worker（`_bucketTargetsBySegment`），回来的顺序**不是** canonical 序，`_insertOrderedWork` 会往有序表**中间**插入新作品、把后面每组的位次整体挪动，于是插入点之后的卡片全部判为「变了」而重建——放行 170 组时实测单帧 **1637ms**（`at=search.scroll`）。改成 **按 workKey 索引**：`_keywordGroupCacheByWork: Map<String, WorkStickyHeader>`，值直接存卡片 widget（`result`／`isExpanded`／`expandedJuan` 都是它的公开栏位，足以判断要不要重建）。位置挪动不影响命中；展开状态**逐条比对、不进 key**，所以点开一部经只重建受影响的那一两张卡，而不是画面内全部 170 张。卡片 key 也从 `work:$workKey:$index` 改成 `work:$workKey`（`groupResultsByWork` 保证 workKey 唯一，且扫描插位时 index 会变）。key 只含查询词／模式／字级，变动时整串作废；`_stopOfflineScan()` 清空缓存，避免钉住上一轮结果物件图。**维护约束**：缓存正确性押在「`ScriptureSearchResult` 不可变 + revision 纪律」上，将来若有人原地改 result 内容而不换对象，卡片会静默显示旧数据。
  - 搜索首帧慢的另一半：`search.dispatch → search.firstResult` 2.8s，大头是冷 `listRefs()`（两万多档案的目录扫描 ~2s）串在 `_hasLocalVolumes()` 与扫描 `prepare()` 上各跑一次。修：`ScriptureVolumeStore.listRefs()` 加 **in-flight 去重**（有扫描在跑就共用同一 future，**不因世代推进另起一轮**——用户拍板：宁可清单短暂偏旧、刚下载完就搜要再搜一次刷新，也不多扫一遍目录）；`main.dart` 延后初始化里离线模式预热 `refsWarm`，第一次搜索多半直接命中缓存。
  - **清单持久化（2026-12-04，取代「每次启动重扫目录」）**：见下方「11.4.3 经卷清单持久化」。有了清单档后 `refsWarm` 不再是 4s 磁盘遍历，而是一次 ~220KB 顺序读（几十毫秒），启动代价基本消失。
  - 复测确认（18:13 会话）：`dispatch→firstResult` 2796ms→1500ms（去重生效，搜索与 `refsWarm` 共用 future）；扫描中后期 publish 降到 ~40ms；`search.done` 后滑动 `jank 2%→0%`、`buildMax=2.3ms`。残余：首建卡片 540ms/394ms 两帧——由「首屏 10 组＋延后一帧」消掉。
  - 复测确认（2026-12-04 17:19 会话，workKey 缓存版）：扫描 publish 稳定 **30–40ms**（上一版按位置的 1637ms 巨帧消失）；`refsWarm took=1514ms`（世代推进后重建清单，仍远好于扫目录 3971ms；清单命中时 560ms）；`dispatch→firstResult` 498–720ms。新暴露的两处——首屏 `at=search.firstResult` 241–332ms（一次建 10 张）与扫完后连续 `search.more` 每放行 20 组 165–315ms（sec 116–140 持续掉帧）——由**卡片分帧泵**消掉；`groups=230/153` 的失控放行由**重置 `_keywordTotalGroups`** 修掉。
  - 复测确认（2026-12-04 17:59 会话，固定 2 张/帧的泵版）：巨型帧（1637/1123/1008ms）彻底消失、扫描 publish 30–40ms 维持；但**快速甩动**时目标每次触底 +20、泵每帧只补 2 张追不上，追赶期间每帧 55–75ms、`jank` 连续 90–100%（18:01:54–18:02:20 段，`groups=270→1110`）。当时曾改**自适应步长**（滑动中 1 张/帧、停手 6 张/帧）+ 目标 clamp——步长部分用户复核后撤回（见上「定案」），**目标 clamp 保留**（修 `groups=150/139` 空转）。
- 中断方式：换新搜索、`clearSearch()`、离开页面（`dispose`）都会 `_stopOfflineScan()`；App 进入后台时 `didChangeAppLifecycleState` 自动 `pause()`，回前台自动 `resume()`；用户可用正文分区的「暫停掃描／繼續掃描」按钮就地暂停（暂停只管「不再排下一块」，已交出去的那一块仍会跑完）；
- **「看不見結果頁」等於取消 + 釋放**：結果頁被上一頁完全蓋住（`_ownRoute.secondaryAnimation.status == completed`）就 `pause()` 並 `releaseSharedOfflineScanPool()`，回到結果頁（`dismissed`）才 `resume()`，worker 由下一块掃描惰性重建；`clearSearch()` 同樣釋放池。代價是開一趟閱讀器回來要多等一次 worker 冷啟動（幾百毫秒），換來的是「使用者在讀經文時主執行緒不再被一批批經卷排著」；
- 只在主 isolate 上跑的兩條兜底路徑一定要能被叫停，否則 dispose 只是「不再排下一塊」，手上那一塊（自適應後可達 2000 卷）照樣把主執行緒排死：`runOfflineScanInline(request, shouldAbort: ...)` 在每卷之間檢查（會話傳入 `_disposed`；`OfflineScanPool.run` 那三個退回主 isolate 的分支把同一個閉包接力傳下去），`searchOfflineCatalog(query, shouldAbort: ...)` 在每部經之前檢查（呼叫端傳 `!mounted || token != requestToken`）；後者的讓幀計數也從「只有命中才算」改成「讀幾部就讓」，沒命中時不再從不讓幀；
- **同一个字再点一次搜索不会重建扫描会话**（輸入完全沒變時更早就被 `_executeSearch()` 攔掉了，见 §4；這裡管的是「换了写法但解析出同一個 query」，例如先搜簡體再搜同一個繁体词）：`_runKeywordSearch()` 先问 `offlineSearchSession?.query == query`，相同就留着会话、把它的现有进度直接画回去（`_publishOfflineScan(session.current)`），只重发线上请求；线上仍失败时 `_applyOfflineKeywordResults()` 也走同一判断，沿用会话而不建第二个。重建会话等于把两万多个卷从卷 0 重扫一遍，还顺带把已排定的工作全作废——离线时反复点搜索就是靠这条卡住的；换字、`clearSearch()`、离开页面才会真的 dispose。

**跳卷过滤**

- 每卷存精确的码位集合（`charset`，delta + LEB128 压缩，一卷通常小于 64 B）；段清单把它一起载入内存，跳卷判定按查询槽位逐槽检查（`SidxSegmentEntry.canSkipSlots`）：
  - 单字查询退化為「候補与本卷字符集有无交集」，完全无交集才整卷跳过；
  - 多字词组的每个槽位都必须至少有一个候補字出现在本卷；**任一槽位全缺**就跳过该卷。词组要命中，四个字都要在同一卷里，缺一个字的结构性条件已经足够判死，比旧版「任一候補有交集就讀」剪掉更多卷——像「五蘊解脫」这种包含「五」「解」「脫」等高频字的查询，旧版几乎整藏都读，新版会把没有「蘊」或「脫」的卷整批跳掉；
  - 字符集是繁体侧、且取该槽位全部候補的并集，所以简体输入不会被误跳；
- 判定发生在**读 blob 之前**：先读段清单（可缓存），字符集不足就直接跳过，连段 blob 文件都不用打开；预读（`prefetchScan`）也用同一个逐槽判定，不会把已判死的卷先读进来；
- 过期的索引（`sourceStamp` 与 `.json` 的 stat 不符）不参与跳卷判定 —— 内容换了字集可能变大，拿旧字符集跳卷会漏命中，所以直接走重建路径；没有档案路径的经卷（网页版）也一律实读；
- 顺序本身是有测试盯住的：`test/offline_scan_test.dart` 的「罕見字查詢靠字符集跳卷，正文一個字節都不讀」用 `debugSidxBodyReads`（段读取器的计数）先断言罕见字扫描读到 0 次正文、再对照常见字读到 4 次；「詞組查詢只要有一个槽位全缺就跳卷，不必讀正文」用「般若解脫」验证四卷正文一次都不读，再用「蜜多般」（每字都在卷内、只是顺序不对）验证仍然要读四卷，防止跳卷条件过宽漏命中。

**已知限制**

- 偈颂（`div.lg-row`/`lg-cell`）与表格列不在 `buildScriptureSearchSource` 里（那一行只贡献一个换行），所以偈颂文字离线搜不到——这是阅读页卷内搜索同样的既有行为，要改得先动搜索源本身；
- 悉曇／蘭札字目前只以「形似漢字壳字」进索引，按 `code`（如 `SD-A5A9`）或罗马转写的别名检索还没做，但 `runTable` + `refPool` 从第一版就写进档案，将来加别名层不必重建索引；
- 離線掃描的**主執行緒工作全部可叫停**了，但線上請求本身仍斷不掉：`fetchSearchBatch` 以 `createCbetaHttpClient()` 建立請求（測試靠 `http.runWithClient` 注入 MockClient），`Future.timeout` 只是放棄 await，socket 與那幾十萬位元組的 `bodyBytes` 还在跑。影響只剩带宽与一次 `jsonDecode`（在背景解析，不堵 UI），要真的取消得在逾時時主動 `close()` client 並同步改所有測試的注入方式。

### 11.4.1 结果分页与显示

- **已知测试影响（2026-12-04，未改测试，等用户决定）**：`test/widget_test.dart`
  的「offline search scans local volumes incrementally」在首屏放行组数 20→10
  之后**必失败**（`Some tests failed`，唯一一条）。原因不是 bug：该测试用一次
  `drag(0, -10000)` 离散拖到底，然后断言「測試經21」出现在树上——旧版首屏 20 组
  时，第 21 组正好是放行后的第一张新卡、紧贴视口下缘，落在 sliver cacheExtent
  内会被构建；首屏 10 组后，一次拖动的视口停在第 10 组末尾，放行到 30 组时第
  21 组在视口下方约 700px，超出 cacheExtent，尚未 layout 所以找不到。实测插桩
  确认放行与重建都正常（`cards built n=30 vis=30`），纯粹是断言依赖旧的 20 组
  几何。处理选项（由用户挑）：测试里改成拖两次／`scrollUntil`／先
  `ensureVisible`，或断言改成「第 11 组」；Agent 不自行改测试。

- 离线结果不分页：每次发布的是会话累计的全部命中快照（`progress.results`），`hasMore` 表示「还没扫完」；统计列固定用「已找到 N 部、V 卷，共 M 處出現」的口径（`totalFound` = 命中作品数，`hitVolumes` = 命中卷数），扫描中再追加「（已掃描 X/Y 卷）」。「已載入全部 N 筆結果」页尾只属于线上模式；线上/本地计数口径与历史快照见 `lib/search/count_alignment.md`；
- 作品卡片上限**只作用于离线扫描模式**：扫描会自己累积几百部作品，所以正文分区只渲染前 `keywordVisibleGroups` 部（每页 `_resultSectionPageSize = 20` 部）；线上结果是使用者一頁一頁主动要来的，全部渲染，否则「載入更多結果」换来的新一批会被上限挡住、看起来像没反应；
- 两种分页按钮互斥，不重复出现：离线模式只有「顯示更多作品（剩餘 N 部）／收合多顯示的作品」，线上模式只有「載入更多結果」；按钮排在清单尾端，画面内没有卷到底时不会被构建；
- 向下卷动是两种模式的主要推进方式（`_onResultsScroll`）：离线模式到底就 `_revealMoreKeywordGroups()` 再放行一页卡片，线上模式到底就 `loadMore(fromScroll: true)` 发下一批请求；扫描期间每 500 ms 发布一次快照，若几百张卡片全部挂在一棵 `Column` 上，点击最后一卷时整串卡片会跟着重画而卡死；
- 页面被其它路由盖住时（`_ownRoute.secondaryAnimation` 监听 + `isCurrent` 判断），进度只存进 `_pendingOfflineProgress`，等转场结束（`dismissed`）再一次性 flush，避免打开阅读器动画期间还在重建整页。

### 11.4.2 全域離線模式與索引除錯入口

- 首頁 AppBar 的雲朵按鈕切換 `offlineMode`（持久化 key `search_offline_only`，`lib/search/offline_preference.dart`）：這不是只影響搜尋的開關，而是整個 App 的取源模式，首頁搜尋與閱讀器（含最近閱讀、書籤）一起切換；
- **聯網模式**：正文搜尋只請求 CBETA，**不再先跑本地掃描**；連線階段用 `createCbetaHttpClient()` 建立 `connectionTimeout = 5 秒` 的 client（`lib/common/cbeta_http_client.dart`），5 秒連不上就顯示連線失敗卡——本地有經卷時提供「改用離線搜尋／重試」，一卷都沒有時引導下載，**不會自動改掃本地**。這裡卡的是 TCP／TLS 建立，不是回應：常用字伺服端算十幾秒仍屬正常。連線成功但超過 5 秒還沒回來時，只顯示「伺服器較慢」提示，請求繼續跑到 45 秒上限；
- 聯網正文若回傳 0 筆且沒有篩選、已下載至少一卷時，會在 0 筆結果後補掃本地段索引；此回退只為增補平面字（如 `𡨋`）等遠端索引可能漏掉的關鍵字，經目匹配也使用 rune-safe 精確／前缀／包含比較。
- **離線模式**：搜尋完全不發請求，只掃本地段索引；一卷都沒有時顯示「前往下載／切換到聯網」引導。閱讀器在離線模式只讀本地已下載的卷，沒有就顯示同樣的引導，不會退回去請求伺服器；引導裡的「前往下載」開啟選擇佛經頁並自動進入下載流程（`showWorkPicker(..., autoStartDownloadFlow: true)`，先彈「選擇下載方式」，選 CBETA 按部即進入原本的勾選下載模式），而不是「下載管理」進度面板；
- 模式切換的當下若已有 `submittedQuery`，首頁會立刻用新模式重跑一次；閱讀器也會清掉 `juanCache`、按新模式重新取卷。重跑會延到閱讀器轉場結束後才做，避免在背景重建整頁；
- 全文快取以模式為 key（`online:<q>`／`offline:<q>`），切模式後不會拿另一邊的結果頂替；
- 下載管理面板底部有除錯用的「清除索引／重建索引」按鈕（`searchIndexDebugEntriesVisible`，現為 const，取 `PerfDiagnostics.enabled`：只在 debug 或 `--dart-define=BENCHMARK_LOGS=true` 的診斷 release 顯示，正式包隱藏）：清除只刪 `cbeta_sidx/` 的段檔與舊 `.sidx`，不動 `.json`；重建是逐卷增量（戳記相符的卷會跳過），可以用來量測「索引到底省下多少時間」而不用重下兩萬多卷。
- **APP 升級後自動補索引**：`lib/scripture/index_update_service.dart` 把 `sidxFormatVersion`、`sidxNormVersion`、`sidxFlagsApplied` 組成 `currentIndexVersion`，完成版本記在 SharedPreferences `cbeta_sidx_index_version`（只在完整走完全部經卷後才寫）。啟動時若本機標記缺失或較低，等第一幀後在背景用 `rebuildIndexes(batchSize: 64)` 逐卷增量重建；single-flight，且每批前若 `DownloadManager`／`UpdateManager` 正在跑就暫緩。沒有本地經卷時只記版本、不顯示進度。重建期間下載管理面板顯示「搜尋索引更新」卡片，首頁入口按鈕也会随之显示进行中状态；
- **離線全文搜尋遇到索引更新會等待**：`_loadKeywordResults` 在離線分支先看 `indexUpdateService`。版本落後就先啟動更新；若更新進行中，頁面顯示同一張進度卡（不建立 `OfflineScanSession`、不查舊索引），`waitForCompletion()` 後自動續跑原本的查詢。切換查詢、模式或清空搜尋時，舊的等待因 `requestToken` 不符而不再寫回畫面。重建失敗時仍會續跑搜尋，索引缺漏由掃描端逐卷補建。

### 11.4.3 经卷清单持久化（`.refs_manifest`）

- 離線搜尋前要先把「手機裡存了哪些經卷」列成 `List<ScriptureVolumeRef>`，做法是
  掃 `cbeta_scripture/` 目錄；兩萬多檔在低端機要 ~4s，是首屏慢的大頭。經卷只在
  下載／匯入時變動，所以把清單存成檔（`cbeta_scripture/.refs_manifest`），下次
  直接讀檔，不再掃目錄（`lib/scripture/cache.dart` `_loadPersistedRefs`／
  `_persistRefs`）；
- 格式：第一行是建清單時的**經卷世代**（`.generation` 檔長度），之後每行一個
  `WORK-JUAN` key。只存 key 不存路徑——路徑一律由目錄拼回（`_loadPersistedRefs`
  重組時用 `directory.path`，與 `pathFor()`、`write()`、鏡像匯入的落盤路徑同一個
  規則），2 萬條約 220KB，順序讀幾十毫秒；
- 讀取時**世代必須對得上**才採用；對不上、檔不存在、任何一行解析失敗，一律
  退回掃目錄，掃完補寫一份。所以繞過 `write()` 的建檔（鏡像匯入自己寫 `.json`
  後 `bumpVolumesGenerationSync`）會讓舊清單自動失效，**不會漏卷**；
- `write()`／`clearAll()` 都先推進世代，等於宣告清單作廢——下次 `listRefs()`
  重掃目錄並重寫清單。代價是「下載完就搜」那一趟仍要掃目錄（用戶已拍板：這種
  邊緣情形不必增量維護清單，宁可多掃一次，也不要清單與檔案不一致）；
- 掃目錄期間剛好卡在 `write()` 的「世代已前進、檔案還沒出現」空檔時，清單會少
  這一卷卻標著新世代。`_scanRefs` 寫完清單後再讀一次世代，動過就刪掉清單，下次
  重掃（殘餘的極窄窗口留給下一次寫入自動失效）；
- `clearAll()` 另外顯式刪清單檔（它不以 `.json` 結尾，刪卷檔的迴圈不會碰到它）；
  `.refs_manifest.tmp` 是寫入用的暫存檔，`rename` 是原子的，不會留半截檔；
- 網頁版（`kIsWeb`）沒有檔案系統，`listRefs()` 仍走 SharedPreferences key 遍歷，
  與清單檔無關；
- **與既有 `work_juans.json` 的關係（兩份清單並存，職責不同）**：
  `cbeta_downloads/work_juans.json`（`DownloadManager._workJuans`，
  `download_store.saveWorkJuans`）早就存在，但它記的是「**各作品的真實卷號清單**」
  （經目只給卷數 N，實際卷號要從壓縮檔解析），用途是下載完整性判斷
  （`isWorkDownloaded`／`_expectedJuans`／`_isItemComplete`），**不是**「磁碟上有
  哪些檔案」的帳本，所以搜索不能拿它頂替 `.refs_manifest`：
  - 更新範圍：`_adoptWorkJuans` 共四個呼叫點——下載流程兩處
    （`download_manager.dart:541/558`，分别是經目卷號與壓縮檔卷號），匯入流程兩處
    （699/762，在 `importVolumes`／`registerImportedVolumes` 內部）。所以鏡像匯入
    **會**更新 `work_juans.json`；
  - **唯一不更新它的是閱讀器聯網回讀存本地**（`reader_page.dart:1061/1139` 直接
    `scriptureVolumeStore.write()`，不經 `downloadManager`）。後果只是下載面板把
    那卷當成「未下載」（可能重複下載一次），**不影響搜索**——因為 `write()` 會
    推進世代，`.refs_manifest` 自動失效、下次 `listRefs()` 重掃目錄補上；
  - 用戶已拍板：這兩條路徑**不改**（不為統一帳本去動閱讀器與匯入流程）。
- 有了清單檔，`main.dart` 的 `refsWarm` 預熱從「4s 目錄掃描」降成「讀一個小
  檔」，啟動代價基本消失，保留它是為了讓第一次搜索完全不用等 I/O。

### 11.5 在线全文延迟

- `_fetchSearchBatch` 發 `q`、`start`、`rows`、`around`（`withFacet: true` 時再加 `facet=1`，見 11.7）。**2026-12-05 複核修正**：舊記錄「facet=1 讓同一查詢慢 2～6 倍」是**傳輸假象**——回應自帶的 `time` 欄位（伺服端碼錶）顯示帶不帶 facet 都只有 10～300ms，facet 彙總本身近乎免費；多出來的是 180～520KB 的回應體（gzip 後 65～171KB），開發容器到 cbdata 的鏈路實測僅 ~9KB/s，才把牆鐘拉到 20～60 秒。真機網路下這筆成本主要是流量，不是等待；因此現在首搜／套用篩選的請求都帶 facet，分頁不帶。
- 单字查询仍有服务端下限（约 3.5～4 秒），这是移除 `facet` 后剩下的时间，客户端无法再压缩；
- 因此 `_loadKeywordResults` 采用 stale-while-revalidate：先发 `_searchAllInOne`，但只要 `FullTextSearchCache.get(query, offline: false)` 有上次的線上快照就立刻用它的 `results` / `nextStart` / `totalFound` / `totalTermHits` / `hasMore` 顶住画面（并把 `isLoading` 关掉），API 回来后整批取代并重新 `remember`；同一个字再查第二次时不再面对空白转圈；
- `FullTextSearchCache` 最多保留 **3 份快照**（LRU，`get` 也算一次使用）：离线发布虽每 500ms 一次，但快照只在扫完或距上次 ≥2 秒才写入。超出上限淘汰最旧查询——十连搜时十份 4000+ 结果与待展开命中不能全部钉在内存里，代价是再查更早的词要重扫；
- `_FullTextSearchCache` 是静态 Map，测试之间会互相污染，所以提供 `debugReset()`，并由档案外的 `resetFullTextSearchCache()` 在 `setUp` 调用；
- 词典候选统计（`countKeyMatches`）已改为只读 key 索引：首次建 sidecar 约 278 ms、之后重启约 30 ms、同进程重复统计约 12 ms（9 部词典、去重后 75302 条 key 实测；改写前冷启动约 435 ms）。它从来不是搜索慢的原因，改的理由是省掉「统计把辞典正文挤出 LRU → 字典分区重解析」这笔互相拖累的账。
- 字典分区查询（`searchByKey`）同样先用 key 索引预筛：41 部词典里没有 key 命中的不再整本解析。28 部真实词典实测，无命中/冷门词从「所有词典整本解析」降到 49 ms（重启后，sidecar 已存在）/ 6 ms（同进程），命中 1 部的冷门词 38 ms；命中多部、凑满 200 笔的常见词仍需解析命中的几部（约 230–260 ms）。

### 11.6 逾时语义与经目本地回答

**逾时与断线分开处理，都不自动改扫本地**

- 旧版 `_isNetworkFailure` 里包含 `TimeoutException`，网络上明明通、只是伺服端慢（单字「來」的 `all_in_one` 实测 26.3 秒）时会在第 20 秒悄悄切去本地扫描，使用者看到的就是「等了二十多秒才出结果」；
- 现在 `isRequestTimeout` 排在 `isNetworkFailure` 之前，且**模式语义严格**：聯網模式下無論是伺服器慢（45 秒回應逾時）還是連線失敗，都不會自動掃描本地。逾時顯示「全文搜尋逾時」並保留現有結果（「載入更多」逾時只提示重試）；連線失敗且本地有經卷时显示「改用離線搜尋／重試」卡，没有本地经卷时引导下载。连接阶段本身由 `createCbetaHttpClient()` 的 5 秒 `connectionTimeout` 控制，`asCbetaConnectionException` 只包裝 `SocketException`／`ClientException`／`HandshakeException`，**不能把 `TimeoutException` 包成連線失敗**，否则伺服器单纯慢也会被引导切离线；
- 離線模式的掃描結果发布时同一个 `setState` 里清掉 `isLoading`，避免全螢幕转圈盖住已就绪的本地结果；聯網模式不再启动背景本地扫描，所以不存在「线上回来整批取代本地」的时序；
- 有線上快取时仍然先画快取（只取 `offline: false` 的 key）、不启动本地扫描；
- 全文的超时上限从 20 秒调到 `keywordSearchTimeout = 45 秒`（`fetchSearchBatch` 与「載入更多」都用它），单字查询的服务端下限（约 3.5～4 秒）与慢查询的二十几秒都落在上限内；
- `_buildKeywordContentSlivers` 的空结果分支加了 `keywordSearchError == null`、`connectionFailurePrompt`、`offlineVolumesMissing` 条件，请求失败时不再同时宣称「找不到『X』相關經文」。

**首页经目分区改成纯本地回答**

- `/stable/search/toc` 只有 `q` 参数，**完全忽略 `rows`／`start`／`limit`／`top`／`facet`**：实测一个常见单字回传 1177 笔、769 KB、耗时 56～79 秒，等它分页没有意义；
- `_searchLocalCatalog(query)` 直接用 `lib/download/catalog_cache.dart` 的 `CatalogCache.instance`（内建全量 work/title/creators/juans metadata，解析 5 份 JSON 约 4.4 MB）做 `searchWorks(needle, limit: 200)`，**零流量、即时**；`initState` 里 `unawaited(CatalogCache.instance.load())` 先暖好，第一次搜索才不用等解析；
- `searchWorks` **只按 `work`（編號）與 `title`（書名）匹配**，不再匹配 `creators`：目錄的 `creators` 是 `【…】` 裡的「朝代 + 譯者」（如「姚秦 佛陀耶舍 共 竺佛念 譯」），拿它参与匹配會讓人名與朝代變成經目結果裡的命中項（行尾顯示為「經目匹配 · 姚秦 佛陀耶舍譯」）；找翻譯者本來就有側欄的「作譯者」分頁（走 `CatalogCache.creators`），朝代有「年代」分頁，所以經目查詢不需要重複這件事。分檔：完全同名（rank 0）→ 前綴（rank 1）→ 連續包含（rank 3）→ **保序子序列（rank 4，新增）**。rank 4 用 `isOrderedSubsequence`（`lib/download/catalog_cache.dart`）判定：查詢的每個字按出現順序在書名中找到即命中，允許中間隔字，讓「地藏經」這類口語簡稱能命中《地藏菩薩本願經》。只對書名做（編號的子序列無意義），單字查詢時子序列等價於包含、不會多產出。**rank 4 命中不做特殊排序**，沿用既有 `(rank, 標題字典序)` 比較器；按譯者年代排序留待後續（多數作品缺朝代/译者，見對話記錄）。返回行仍保留 `byline`／`creators` 欄位供顯示與詳情使用；離線經目回退 `_searchOfflineCatalog` 的本地經卷匹配同樣是「書名 + work 編號」的連續包含優先、再試保序子序列（共用 `isOrderedSubsequence`），不含 byline；
- `_loadCatalogSearchResults` 已经**完全不发网络请求**：`_searchLocalCatalog`（内建全量目录）没命中时，再看本地已储存经卷的 `_searchOfflineCatalog`，两步都是本机的；`_fetchCatalogSearchResults`、`_catalogSearchTimeout` 与 `catalogSearchIsLocal` 标记都已删除；
- **首页不再有独立的「經目搜尋結果」分区**（2026-12-11 合并）：经目命中改由筛选面板顶部的「**僅匹配經目標題（N）**」chip 驱动——勾选后正文分区直接展示经目命中列表（`_titleOnlyResults`，rank 0/1/3 → rank 4 顺序），不混入正文结果；`_runKeywordSearch` 在该模式下**跳过全文请求与离线扫描**（省电省流量），点卡片经目结果直接开卷（`_openTitleOnlyResult` → `resolveCatalogWorkPassage`，本地已有走本地、否则取线上首卷）。**未收录经的提示（2026-12-31）**：J 系／部分 X 系（如 JA141）在经目里有条目、但 CBETA stable 資料庫的 `works/toc` 明确回 `num_found=0`（不同於「收录了但无卷」），`resolveWorkPassageOnline` 抛 `CbetaWorkNotListed`（`passage_resolver.dart`），`_openTitleOnlyResult` 直接显示统一文案 `cbetaNotListedMessage`（「CBETA 線上資料庫尚未收錄…等待官方補齊資料或向開發者反饋情況。」），不再套「無法開啟經目結果：…」前綴、也不誤報成「此作品沒有可讀取的卷」；`resolveWorkPassage` 捕获该异常时先试本機備份卷（鏡像匯入／聯網備份）再重抛。侧栏 `_openWork` 的 `_resolveRealJuans` 用同一措辞（`work_picker_page.dart`）。开关的两个方向都**不重发请求**：切到经目时把正文 `results`/计数备份到 `_keywordResultsBackup`，切回时原样还回（离線扫描会话也不拆，切回继续显示已扫到的部分；若切过去后换了查询词导致无备份，切回时补发一次 `_loadKeywordResults`）；
- **chip 形态与持久化（2026-12-12）**：开关是一枚复用 `_FacetChip` 的 chip（与其他筛选值同风格，选中态带 ✓ 与高亮底色），标签为「僅匹配經目標題」、计数 `（N）`＝`catalogSearchResults.length`（勾选前就能看到书名命中数）；它是**模式切换**不是筛选值——不进 `FacetSelection`、不参与联动剪枝、不触发「套用」。面板不再显示 scopeLabel 范围说明行（`_facetScopeLabel` 已删，数目信息并入 chip）。勾选状态写入 SharedPreferences `search_title_only`（`lib/search/title_only_preference.dart`，独立于 `search_offline_only`）：**首次使用（key 尚未写过）默认开启**——新用户第一次搜索即走经目，不打全文、不扫本地；之后一律沿用上次选择（`loadSearchTitleOnly` 读不到 key 或异常都回 true）。`initState` 读回作为 `titleOnlySearch` 初值（若读回时已有搜索结果则走 `_onTitleOnlyToggled` 同步画面），**清空搜索与新查询都不重置该模式**，只有再点 chip 才改（改即写回）；下次启动/搜索沿用。
- **切换开关保留筛选值（2026-12-13）**：`_onTitleOnlyToggled` 两个方向都不再把 `_facetSelection` 清成 empty，改由 `_retainStillAvailable(previous, newSource)` 过滤——只保留**切换前后都还选得到**的值（用 `buildFacetData(newSource)` 查新模式数据源的选项集；被选值切换前必然可选，只需查切换后），新模式数据源里消失的值丢弃，避免残留"筛掉全部结果"的死条件；顺带 `_registerCreatorIds` 让作者→A 编号映射继续可用。生效后：**經目模式與離線** staged=立即生效，列表按保留筛选即时过滤（纯本地视图刷新，不重扫、不重发请求）；**聯網正文**回填的是暂存选取，要按「套用篩選」或下次搜索才发请求。特例：切回正文但无备份（切过去后换了查询词）时结果还没回来、无从检查可用性，旧选取原样带到新搜索（联网直接作 applied 让首请求带筛选参数，离线由 staged 过滤扫描结果）。
- **切换在线/离线模式也保留筛选（2026-12-13，12-31 补强）**：`_restartKeywordSearchForMode` 旧实现 `_resetFacetState()` 后直接清掉选取（理由：两边 metadata 来源不同）。实际四个维度的取值是同一套词表（canon 取 work 前缀、category 经 `_cleanCategoryName` 对齐线上 facet、dynasty/creator 反查经目正表），跨模式可沿用。reset 前保存 staged/applied/排序/`_creatorIdRegistry`；**切到离线**时保留在线已 applied，staged 立即用于本地过滤；**切回在线正文**时把离线实际生效的 staged 提升为 applied，使自动重跑的首个 `all_in_one` 请求携带完整筛选参数（快取键也含筛选签名）。**titleOnly 模式例外**：经目列表与联网/离线无关，换模式不重跑全文管线，只把经目列表放回并保留筛选，面板即时刷新。
- **已生效筛选摘要条（2026-12-29）**：面板收起时在搜索框下方（字典分区之上）显示不可点的摘要标签条（`_buildAppliedFilterSummary`）：`IgnorePointer` 包裹的小胶囊，每枚带漏斗图标。**首枚标签恒为模式指示——「僅匹配經目標題」与「僅匹配正文」互斥、必出现其一**；其后依序是**生效选取**值（`_effectiveFacetSelection`：本地过滤模式（离线/经目/浏览/搜索前预览）用 staged，联网正文用 applied——摘要与画面数据一致，未套用的暂存只由「篩」按钮徽标提示）；不分组、无移除入口（要改条件重开面板）。显示时机：有已提交关键字、或经目浏览模式；欢迎页（两者皆无）不挂。**按搜索键一律先收合面板**：`_executeSearchImpl` 开头 `if (_facetsExpanded) setState(() => _facetsExpanded = false)`——放在最前，所以即使这次点击被「输入没变」拦截、或走联网「再点＝套用」路径，面板也收合、摘要条紧接着在同一位置出现。
- **chip 常显与空输入语义（2026-12-29）**：「僅匹配經目標題」chip 在面板里**任何状态下都显示**（不再按预览/浏览隐藏）。行为：
  - **空输入按搜索**：有篩選 → 進經目瀏覽並**自動選擇「僅匹配經目標題」**（`_enterCatalogBrowse` 置 `titleOnlySearch=true` + 寫持久化）；空篩選 → 回歡迎頁，**不因搜尋模式持久化為經目就展示全量經目**。
  - **浏览态点 chip＝无效**（c 暂不改）：列表本来就是经目，取消勾选没有可切回的正文结果，也不该把持久偏好翻成"关"——`_onTitleOnlyToggled` 开头 `if (catalogBrowseMode) return;`。浏览态 chip 计数显示 `_browseMatchedCount`（当前筛选命中数）。
  - **搜索前预览态点 chip＝只翻模式旗标+持久化**，保留已暂存的筛选条件（绕过备份/切换逻辑——那会因新数据源为空把选区清掉），之后带关键字搜索按此模式执行。
  - 离线+空输入+勾选后点筛选：浏览态 staged=生效，本就实时过滤，无需新代码。

- **编号查询置顶合并（2026-12-12）**：佛典模式下输入**编号形状**（`^[A-Za-z]+\d+[A-Za-z]*$`，trim 后全匹配；实测 5713 个经目编号 100% 满足此形状、与 Goto 表达式零交集、无大小写折叠碰撞）时，`_pinnedCatalogCards` 把经目命中（`_titleOnlyResults`，`searchWorks` 对编号串只会命中 workId，天然无书名 rank3/4 噪音）**置顶**到正文分组列表之前：按正文结果的 work 去重，渲染时再按生效筛选（联网 applied／离线与经目 staged）过一轮 `_visiblePinnedCards`，卡片按"无片段"渲染成书本图标+点击开卷（同经目卡片形态）。**全文管线照常跑**——全量实测（tool/cbeta_all 4899 部/22047 卷）正文含任一编号的卷仅 0.08%、含自身编号的作品仅 2 部，但**不做拦截、不做精确查表**：半截编号（T018）与错号（T99999）也照常发全文请求/扫描，经目 0 命中时列表自然退化为纯正文。
- **置顶卡片参与筛选统计（2026-12-12）**：`_facetDataFor(grouped, pinned: ...)` 把未过筛的置顶卡片并入 chips 口径，避免「卡片是玄奘译但『玄奘』chip 没算它／缺项」的分裂——**離線**：`_combinedWithPinned` 生成 `[...pinned, ...grouped]` 的稳定身份列表（同一对来源不重建，扫描发布不受影响）走既有联动剪枝；**聯網**：`mergeFacetCounts`（`search_facets.dart`）把 `_serverFacet` 与 `buildFacetData(pinned)` 按维度合并（同 value 计数相加、新 value 追加、作者编号按拆分后的 chip value 合并，`fromServer` 以服务器为准），按「服务器身分 × 卡片身分」缓存。作者编号来源补全：`_CatalogFacetIndex` 建 `creatorsByWork` 的同一趟顺带产出 `name → Set<A 編號>`（`CreatorEntry.id` 与伺服端 `creators_with_id` 同源），`facetMetaOf` 的经目分支填入 `FacetMeta.creatorIdsByName` 与平铺 `creatorIds`，联网与离线都能按拆分后的 A 编号精确匹配同名异人。统计行在正文为空但有置顶卡时显示「經目編號命中 N 部（全文搜尋中／全文無命中）」；经目模式不走此合并（列表本身就是经目）。Goto 判定仍最先，两种模式都生效；
- **经目模式下筛选（藏经／部类／朝代／作译者）线上线下都即点即生效**：经目集合是本地全量（≤200），走与离线同一套联动剪枝（`_facetLocalFilter`、`_facetDataFor` 的 titleOnly 分支），**没有「套用篩選」按钮**（`deferApply` 为 false），facet 统计来源固定为 `buildFacetData`/`computeFacetDataContext` 而非 `_serverFacet`；
- 经目结果转成 `ScriptureSearchResult`（`_catalogRowsToResults`）时只带 title/workId/byline，`passages` 留空＝「僅經目匹配」卡片；筛选用的 canon/category/dynasty/creators 由 `facetMetaOf` 按 `workId` 回查内建经目补齐，因此不需新数据源；
- 正文 0 命中时筛选面板（含开关）也要显示（否则「地藏经」这类正文搜不到、需要勾经目开关的场景永远点不到）；
- **本地查完也必须走完 `finally`**：整段包在外层 `try/finally` 里清 `isCatalogSearchPending`，因为 `_updateCombinedSearchError()` 与 `isLoading` 要等两个 pending 都结束才更新，卡在 `true` 会让全文逾时的提示信息完全不被显示（这是先前本地经目抢答后错误信息消失的原因）；
- `/stable/search/toc` 只剩「選擇佛經 → 經目查詢」分页的 `_runTocSearch` 还在用：它先本地 `searchWorks` 铺满，再合并远端 `type == 'work'` 的行（远端优先、按 work 去重），请求失败时保留本地结果。要按人名／朝代查，用侧栏的「作譯者」「年代」分页，而不是首页搜索框。

实测数据（供后续调整参考）：单字查询的服务端下限约 2.4～9 秒（`time` 码表 60ms 级，其余是排队＋传输）；「來」`all_in_one` 26.3 秒；「法」`toc` 56～79 秒／1177 笔；三个搜索请求并行约 2 秒、串行约 5.5 秒。`facet=1` 的额外成本＝响应体从 ~7KB 涨到 65～171KB（gzip），伺服端计算只多 ~15ms；开发容器 ~9KB/s 的慢链路上会放大成 7～19 秒墙钟，真机流量敏感但延迟增加有限。

### 11.7 结果筛选（facets）

首页的「篩選」面板，仿 CBETA 网页版（藏经／部类／朝代／作译者四维）。

**搜尋範圍二選一（2026-12-31）**：以「僅匹配經目標題」和「僅匹配正文」兩枚互斥 chip 取代單一開關，任一時刻恰有一枚選中；首次使用預設經目標題，既有 `search_title_only` 偏好仍映射到相應模式。選經目標題沿用 `_titleOnlyResults`，按經目標題／編號匹配，不發全文請求、不掃描離線正文；選正文沿用現有線上全文 API 或離線全文掃描。空關鍵字時切換只記錄模式、不啟動正文空查詢；在經目瀏覽中選正文會離開瀏覽並回到空結果。`_filterBadgeCount` 固定計入當前模式 1 項，再加排序與生效 facet，所以按鈕徽標至少為 1。

**入口位置（2026-12-12 迁到按钮，12-13 定稿为内嵌，12-29 徽标改摘要数）**：筛选面板**内嵌在搜索框与字典搜索结果之间**，由**搜索框左边、搜索键旁的「篩」按钮**（`result_widgets.dart` 的 `SearchField.onFilterTap`）开合（`_facetsExpanded`）；按钮右上角徽标（`filterCount: _filterBadgeCount`）至少计入当前互斥搜尋模式 1 项，再加排序与生效筛选值；摘要条和徽标采用同一份状态。搜尋模式为「僅匹配經目標題」或「僅匹配正文」二选一，預設經目標題。再点一次收起。搜索前就能点开设置筛选，不依赖结果出现。面板展开时直接显示 chips 树（`SearchFacetPanel` 的 `showHeader:false` 跳过折叠标题列）。**不用抽屉/对话框**：曾试过 `showModalBottomSheet` 与左滑入 `showGeneralDialog`（2/3、3/4 宽侧板），但路由会触发首页「被整页盖住」保护（`_onRouteTransitionChanged` completed 分支 → 离线扫描 `pause()` + 拆 worker 池），**搜索期间点筛选会中断扫描**；内嵌方案不推路由，搜索/扫描完全不受打断，也顺带免掉遮罩透明度/滑关手势那类问题。旧的 `_buildFacetPanel` 方法与 `_SwipeLeftToClose` 已删除。

**搜索前的面板预览（2026-12-12 补）**：尚未搜索时（`submittedQuery` 为空、未进入浏览）面板若仍以空的 `results` 为 chips 来源，用户点不到任何筛选条件、「空输入+筛选」就无从触发。解法：面板用 `previewBrowse = catalogBrowseMode || submittedQuery.isEmpty` 把**全量经目**（`_browseCatalogResults`）当候选/联动统计来源，`_facetDataFor` 的联动剪枝分支同步纳入 `submittedQuery.isEmpty`（否则预览态走普通 `buildFacetData`，chip 计数不随已选条件收窄）。预览态 `deferApply=false`（本地口径、无请求可发），点 chip 即暂存并实时刷新「符合 N 部」；此时隐藏「僅匹配經目標題」开关（还没有关键字可比对标题）。按搜索键时空输入分支据 `_facetSelection` 是否非空决定进浏览或回欢迎页。

- **搜索前设置筛选（需求 2）**：面板在**尚未搜索**（`submittedQuery` 为空、未进入浏览）时也要能选筛选项——否则 chips 数据源是空的 `results`，用户根本点不到条件、无法触发「空输入+筛选」。解法：面板用 `previewBrowse = browse || submittedQuery.isEmpty` 把**全量经目**（`_browseCatalogResults`）当作候选/统计来源（与浏览模式同源，`localFilter` 一并按 preview 走本地口径），点 chip 只暂存 `_facetSelection`（不发请求），「符合 N 部」实时反映暂存选取对全量经目的过滤数；`_facetDataFor` 会 `_registerCreatorIds` 把作者名→A 编号填进注册表，供之后搜索映射。搜索时 `_runKeywordSearch` 在 `_resetFacetState()` 前存下 staged/applied/排序/注册表，reset 后**无条件原样带回**（2026-12-29 改）——换关键字重搜保留上次筛选条件与排序（用户诉求：搜完一个词换另一个词，筛选不该被清空）；首次搜索时若面板已预选（staged 非空），把 staged 提升为 applied 让联网首请求直接带筛选参数。**只有「清空搜尋」（clearSearch／Logo／返回鍵）才把篩選/排序 reset 回預設**，单纯换词与切在线/离线都沿用。
- **搜索后改筛选（需求 3）**：联网仍走「暂存→套用」两步（点 chip 只改暂存、按「套用篩選」或再按搜索键才发请求），面板保持展开方便继续调整；离线／经目／浏览模式即点即生效，无套用按钮。**联网再按搜索键＝套用（2026-12-13）**：`_executeSearchImpl` 的「输入没变再点搜索就忽略」拦截（`_lastSubmittedRawInput` 比对）加了一个例外——联网正文模式下若暂存选取 ≠ 已套用（`_facetSelection.signature != _appliedFacetSelection.signature`），再点搜索键不当没发生，而是转去 `_onFacetApplyPressed()` 用当前关键字带筛选参数重发全域请求（等价点「套用篩選」）。条件用 `!_facetLocalFilter` 排除离线/经目/浏览（那些模式 staged=生效，本无需套用）。
- **空关键字 + 筛选 = 经目浏览模式（需求 4，`catalogBrowseMode`）**：输入框为空但选了筛选条件时按搜索键，进入浏览模式——数据源是内建全量经目（`_browseCatalogResults()`：`CatalogCache.allWorks` 转卡片、按 `workOrder` 藏→部→经序，按经目列表身份缓存），不发全文请求、不跑扫描。`_facetLocalFilter` 含此模式，走联动剪枝（`_facetDataFor` 的 offline/browse 分支）；分区标题「經目瀏覽結果」、计数与统计行用 `_browseMatchedCount`（当前筛选命中数，非全量 5713）。首屏上限 `browsePageSize`（200），「顯示更多作品」每次再加 200。浏览模式下「僅匹配經目標題」chip 隐藏（`onToggleTitleOnly` 传 null，本来就是经目）。面板「清除篩選」在浏览模式下＝退出浏览回欢迎页。`submittedQuery` 仍为空，靠 `catalogBrowseMode` 驱动正文分区渲染；清空搜索／输入关键字搜索／返回键都会退出浏览（`titleOnlySearch` 是持久偏好不受影响）。**空关键字 + 空筛选**维持原行为：回欢迎页。
- **筛选后的部/卷/笔统计（2026-12-13）**：统计行与分区标题的计数跟随生效筛选。**聯網**：套用筛选是服务端重查，`num_found`/`total_term_hits` 已是筛后全域值，直接沿用。**離線**：`totalFound`/`totalHitVolumes`/`totalTermHits` 是整轮扫描口径，筛选生效后由 `_offlineFilteredCounts(filtered)` 对筛后列表做一次 O(n) 求和（部＝筛后组数；卷＝每部 pendingHits/passages 的卷号去重；筆＝hitCount 相加），统计行改显「離線搜尋（已篩選）：N 部、N 卷，共 N 處出現」，分区标题用 `_offlineFilteredWorkCount`。走 `_filteredResultsCache` 恒等缓存，只有列表或选取变了才重算。**瀏覽模式**：部数＝`_browseMatchedCount`，卷/筆不适用（无正文命中）。
- **chips 固定序（2026-12-29）**：四组筛选 chip 不再按命中数降序，改**按经目派生的固定键排序**（联网/离线/经目/浏览统一生效）：藏经＝`category.json` 目录树叶子里各藏别代码**首次出现**的次序（T→X→其他藏）；部类＝目录树第一层节点出现顺序（标题自带「13 中觀部類」编号即天然序，`_cleanCategoryName` 后入表）；朝代＝`DynastyEntry.start` 起始年**从老到新**（unknown 无 start、垫底）；作译者＝**推定年代**（作者→其作品的最早朝代起始年；朝代粒度近似，玄奘/义净同为 618，作品全无年代的作者垫底）。同键再按计数降序、名称兜底。实现：`_CatalogFacetIndex` 新增 `canonRank/categoryRank/dynastyYear/creatorYear/eraYearByWork` 五张按来源身分缓存的查表（懒建，~几毫秒），`currentFacetOrderKeys()` 组表、`compareFacetOptions(keys, group, a, b)` 统一比较器——`buildFacetData`（`_sortedOptions`）、`buildFacetDataFromServer`（`_fromServer`/`_creatorsFromServer`，联网 facet 同样过比较器）、`computeFacetDataContext`（联动剪枝）、`mergeFacetCounts`（编号置顶并入）四个出口全部接入。面板"已选值恒可见"逻辑不变（年代序下已选值计数 0 也不会被"更多"藏起来）。代价：命中最多的值不再自动排最前（如搜「菩萨」的「唐」不再置顶），换来的是可预期的浏览顺序；作译者上千值时主要命中可能落在"更多"后面——已确认接受。
- **结果排序（2026-12-29）**：面板「排序」子区域四枚 chip——`年代↑`/`年代↓`/`命中↑`/`命中↓`（`ResultSort`，`search_facets.dart`），**单选、全不选＝原目录/服务器序**（点已选中的＝取消）。仅作用在**本地完整集合**：`applyResultSort(displayResults, sort, eraYearByWork)` 在 `_filteredSearchResults` 之后、渲染之前做一次稳定排序（带索引装饰子兜底，同朝代/同命中数维持原序，翻页不抖）。
  - **联网正文两个维度都禁用**（chip 置灰、点了没反应）：服务器分页返回，未载入作品的命中数未知、年代也只是"已载入部分"的局部序，不接受"仅对已载入页排序"的语义误导。`eraSortEnabled: localFilter`、`hitsSortEnabled: offlineSearchActive`——仅匹配经目标题／浏览／预览只有本地经目卡片（无正文命中数），故只放开年代、命中置灰。渲染处再兜一道：非 `_facetLocalFilter` 时忽略 `_resultSort`。
  - **年代粒度＝朝代级**：`buildWorkEraYear(dynasties)` 把各朝代节点的 work 平铺成 `work→起始年`（`DynastyEntry.start` 已是带符号年份，公元前负值；实测无跨朝代重复 work）。**无年代者升/降序都恒排末尾**（先按"有无年代"分组再组内比年）；整个唐（618–907）压成一个 618，朝代内不再细分（作者生卒年需外部年表，本版不做）。索引首次点年代排序时懒建、按 `dynasties` 列表身分缓存（亚毫秒，不进 initState 暖机）。
  - **不持久化但跨搜索保留**：排序不写 SharedPreferences，但跨关键字／跨模式都带过去（`_runKeywordSearch`／`_restartKeywordSearchForMode` 在 reset 前后存取 `_resultSort`）；只有「清空搜索」（clearSearch→`_resetFacetState`）或手动点掉排序 chip 才回默认。选了排序时摘要条在模式标签后追加一枚全称标签（`resultSortLabel`：「按年代升序」等）。

- **联网＝服务端全局过滤（2026-12-05 升级）**：实测 `all_in_one` 虽忽略 `fq`，但**直接字段参数生效**——`canon=T`（5091→1671）、`category=阿含部類`（→63）、`dynasty=唐`（→734，复合值「後秦/姚秦」整串传→170）、`creator=A023393`（→152，**只认 `creators_with_id` 的 A 编号，传人名被忽略**）；组内逗号＝OR（`canon=T&canon=X` 是覆盖只留最后一个，必须 `canon=T,X`），组间＝AND，带筛选不比基础查询慢（念佛 2～6 秒）。**联网勾选走 CBETA 网页的两层流程**：`searchStagedFilters`/`searchActiveFilters` 对应这里的 `_facetSelection`（暂存）／`_appliedFacetSelection`（生效）——点 chip 只改暂存、**不发请求**，按「套用篩選 (N)」按钮才发**一**次带全部参数的请求（`_applyFacetSelection`），避免多条件逐个点各打一次几秒的全域查询；套用成功后 `results`/`nextStart`/`totalFound` 换成服务端过滤结果并**自动收合面板**（网页同行为），「載入更多」带同组参数续页。它**不占用 requestToken**（经目／字典分区不受影响），改用独立 `_facetToken`，新搜索／换模式／清空都会让旧套用失效。「清除篩選」把暂存与生效都清空并重发一次无筛选请求。
- **chips 计数＝服务端 `facet=1`（2026-12-05 对齐网页端）**：扒了 CBETA 网页 `/mobile/js/app.js` 的 `doSearch`/`doFilteredSearch`——它把 `facet=1` **搭在新搜索与套用筛选的首屏请求同一响应**里回传（分页「載入更多」不带），一次往返同时拿结果与全局计数。我们照做：`fetchSearchBatch(withFacet: true)` 只用于首搜与套用筛选；`buildFacetDataFromServer` 解析 `canon`/`category`/`dynasty`/`creator` 四维（**跳过 `work`**——单字实测 4876 项、占响应体一大半且本 App 不用），计数用 `docs`，creator 条目自带 `creator_id` 顺带建 name→编号映射（比从结果行 `creators_with_id` 累积更完整）。`_serverFacet` 为联网 chips 的第一优先来源，未回来／失败时退回本地统计近似（面板文案区分两者，`FacetData.fromServer`）。代价＝首搜与套用各多 ~65～171KB（gzip）——伺服端算 facet 只要 ~15ms，旧记录「慢 2～6 倍」是本仓库开发容器 ~9KB/s 慢链路的传输假象（见 11.5 复核）。
- **离线＝本地过滤＋联动剪枝（2026-12-06）**：离线扫描没有服务端入口，勾选后在 `_groupedSearchResults()` 之上做一次 `where`（组内 OR、组间 AND），不重扫、不改 `results`；视图按 `(分组来源 identity, selection identity)` 缓存，选取为空时回传同一实例让缓存命中。卡片仍按 workKey 复用（`_keywordGroupCacheByWork`）。**联动剪枝采用自排除式**（主流搜索面板口径，比 CBETA 网页的"所选组塌缩"更可用）：`buildFacetIndex` 建一次倒排索引（组→值→下标清单，O(n)，按 results 身份缓存，扫描发布换列表才重建），`computeFacetDataContext` 每次点击对每组用「除本组外所有已选条件的下标交集」过滤 posting——**组 G 的候选＝其他条件套完后仍有命中的 G 值**，本组自身不塌缩（选了 T 还能加选 X 组成 OR）。括号计数是上下文计数（比全集计数更贴近"点下去会得到什么"）。**已选但上下文 0 命中的值保留、计 0、灰显**（不静默移除，否则选项凭空消失、结果空白不知原因）；面板保证已选值始终进可见清单（不被「更多」藏起来）。性能：索引一次 O(n)（走 `tracedSync('search.facets')`），点击重算＝一遍 posting 遍历（4800 部约 2.1 万 int，亚毫秒），收起面板零成本。联网不做剪枝——两层流程下暂存期间没有服务端数据可剪，套用后 `_serverFacet` 本身就是筛选上下文的分布（等价全局版）。
- **候选集的稳定性**：联网套用服务端筛选后返回结果只剩被选维度（选 T 就看不到 X），若 chips 跟着新结果重算会缩成一个、用户无法改选。解法与网页端相同：**套用筛选的请求也带 `facet=1`**，`_serverFacet` 每次整体替换，chips 候选与计数始终来自服务端全局分布（筛选上下文内的）。facet 尚未回来／失败时，`_facetDataFor` 退回本地统计（已载入页近似），联网且已有 server facet 时**不再跑本地 O(n) 统计**。作译者名→A 编号优先取 facet 响应里的 `creator_id`（全量），`_creatorIdRegistry` 跨来源累积兜底。
- **同名異人 chip 與作者快搜（2026-12-31）**：作者 chip 的 value 是 A 编号或 `|` 编号组；显示为「人名[朝代]」或「人名[一]」「人名[二]」，未知朝代合并时标「[不詳]」，命中书目数由 chip 计数显示。作译者标题右侧的小搜索框按规范名过滤候选，支持简繁输入，不扫描经文；输入清空恢复候选。在线／离线切换后，待新来源计数就绪，四组已选 facet 中 count=0 的值会从暂存与已套用选择中移除；在线使用 facet 计数，离线在完整扫描结束后统计，避免把扫描中途的暂时 0 当成无命中。
- **facet 的取舍（2026-12-05 定案）**：新搜索与套用筛选的首屏请求带 `facet=1`（一次往返、非额外请求；分页不带），chips 计数即服务端全局精确值。11.5 旧记录「facet=1 慢 2～6 倍」已复核为**传输假象**——伺服端码表只有 12～19ms，多出的只是 65～171KB（gzip）响应体；开发容器到 cbdata 的链路实测 ~9KB/s 才显得要几十秒。网页端「筛选秒出」同理：算得便宜＋搭同一次往返＋带宽正常＋热门词有服务端响应缓存（`cache_key`）。
- **数据来源**：`all_in_one` 每行本来就带 `canon`/`category`/`time_dynasty`/`creators`/`creators_with_id`，`parseSearchResult` 原样存进 `ScriptureSearchResult`（`dynasty=='unknown'` 归零）。线上结果四个维度**全部直读，零解析**（chips 计数与作者 A 编号则来自同响应的 `facet` 区块）。离线结果（只有 `workId`）由 `facetMetaOf` 查内建 `CatalogCache` 补齐：canon 取 work 编号前缀、category 取 `lookupWork().category` **经 `_cleanCategoryName` 提取**（目录原标题是「13 中觀部類 T30a,42…etc.」——带编号前缀与藏号范围后缀，真机日志抓到脏 chip 现场；提取 `^\d+\s+(\S+?部類)` 后与线上 facet 的 `category_name` 词表一致，也消除值含逗号送服务端会被组内 OR 拆坏的隐患。对不上模式退回原值 trim）、dynasty 反查 `dynasties`（dynasty-works），**creators 反查 `CatalogCache.creators` 正表**（`CreatorEntry{name, works[]}`，即侧栏「作譯者」分页同一数据源，名字是规范名——如安世高显示为其正名「安清」，与侧栏一致）；作者 A 编号按 `work→作者名→A编号` 取用，不使用全局 `name→A编号` 集合，避免同名异人被错误地同时归到每部作品。旧实现解析标题 `【…】` byline 的做法已删除：它会漏出朝代（年代表没有「後漢」条目）与碎片（「失譯」剥「譯」剩「失」），真机日志抓到过；正表覆盖 4473 部有作者作品中的 4260 部，缺的（Ba*** 等 213 部）不参与作者维度——宁缺毋脏。经目派生的 `FacetMeta` 用 `Expando` 按结果对象记忆化——扫描每 500ms 重建结果对象，旧实例随 GC 释放，既省重复解析又不钉住上一轮。
- **默认折叠且不渲染**：`facet_panel.dart` 收起时只 build 一列标题（`_HeaderTile`），chips 树完全不进 build；展开后才跑一次统计（联网优先用 server facet 则零计算；离线建一次倒排索引 + 上下文计算，见上条）。每组默认只列前 8 个值，「更多」每次再放 60 个（离线作译者可达 2000+，一次铺满 Wrap 会把单帧 build 推到秒级；实测 4500+ 结果首次展开 23–36ms、带 chips 树的那一帧 ~100ms）。
- **出现条件**：联网＝**首搜的 `facet=1` 一回来就显示**（`_serverFacet != null`），哪怕当前只载入 1 部作品——真机案例：搜「一」首屏 20 行全是 T0001 的 20 卷，`groupResultsByWork` 合并后只剩 1 组，旧的 `length>1` 门槛让筛选按钮不出现、要「载入更多」凑够两组才有；但联网套用是服务端全局重查、候选与计数都是全局的，1 组也有意义（facet 未回／失败时退回旧门槛）。离线＝维持「已分组 ≥2 部」（候选与过滤都是本地数据，1 部筛选无意义；且多一列标题会把唯一卡片推出滚动缓存区，小屏实测卡片不 inflate）。两者共通：已有套用的筛选时总是显示（保证筛成 0～1 部时仍有「清除/重新套用」入口，不会锁死在空结果）。套用中（`busy`）标题显示「套用中…」，但 **chips 保持可点**：单字查询要等好几秒，期间用户理应继续改选暂存条件；并发请求由「独立 `_facetToken`（每次套用 ++，旧请求回来发现 token 不符即丢弃）」挡住，不靠不可点防呆。换字／换模式／清空都 `_resetFacetState()`。
- **耗时日志**：`_groupedSearchResults` 的签名+合并、`_facetDataFor` 的统计、`_filteredSearchResults` 的过滤三条路径各包了 `Stopwatch`，**单次 ≥16ms（一帧预算）才写一行 `perf.log` phase**（label `search.group`／`search.facets`／`search.facetFilter`，带 `took=`/`n=`），低于门槛不写，避免淹掉 2MB 额度；联网套用另有 `search.facetApply`→`search.facetApplied` 一对节点（`dt=`＝服务端带筛选查询时间）。`PerfDiagnostics.enabled` 是编译期常数，不带 `BENCHMARK_LOGS` 的正式包整段被 tree-shaking 移除。面板展开/收起另记 `facet.open`/`facet.close` 操作码，与 `search.submit`→`search.online`/`search.done` 的既有节点对齐即可判断慢在哪段。
- 入口 `search.facets`／`search.facetFilter` 用 `tracedSync`（编号 `a2`／`a3`），release 模式直接执行原函数。

---

## 十二、测试、实现状态与后续

### 12.1 当前测试覆盖

`test/widget_test.dart` 中与搜索相关的主要测试：

- `homepage toggles persisted simplified text display`：`convert`、`convertCandidates`、`toSimplified`/`toSimplifiedAll`、`toTraditionalDisplay` 的典型结果与简繁显示切换；
- `live search input shows history and candidate choices`：空输入历史、实时候选、原始输入标记、标签随显示模式转换、点击候选立即提交、光标变化后按搜索键仍提交原始输入；
- `candidate rows show and sort by dictionary key hits`：词典命中数显示、固定候选保持前两位、其余按次数排序；
- `search query resolution prioritizes selection, exact history, and the first candidate`：选中候选 > 精确历史 > 候选框第一项（词典命中数不参与）；全简体候选标记；
- `searches are saved and can be selected again`：首页写入 `search_history`、清空后重新聚焦显示历史、点击历史立即再次搜索；
- `homepage ambiguous simplified input offers candidates`：多候选面板、点击候选立即搜索；
- `multi-character ambiguous input offers cross-product candidates`：`厂丑` 的四个组合与延迟提交；
- `work picker converts simplified text before TOC search`：经目查询点击候选后使用转换结果；
- `dictionary tab offers live candidates and records the query`：词典页实时候选、命中数、点击候选立即查询、按钮查询、写入 history + selection、不执行 Goto；
- `dictionary explicit traditional selection is not converted back`：词典页明确选择「雲」后按搜索，仍以「雲」查询与记录，不回退成「云」；
- `homepage groups results into collapsible sections`：首页经目 / 字典 / 正文三个分区、经目与字典初始各 1 条与展开全部、各分区折叠/展开；
- `dictionary key matches keep simplified candidates`：词典 key 统计与简繁候选；
- `Goto extracts CBETA citations from surrounding copied text`、首页/离线 Goto 测试：Goto 解析与打开；
- `offline search ...`：离线全文/经目回退；`offline search scans local volumes incrementally` 验证不需要任何卷动就会一路扫完 70 卷（统计列变成「已找到 70 部、70 卷，共 70 處出現」），且先只渲染前 20 部作品（第 21 部看不到），卷到底才自动放行第二页；
- `repeat keyword search paints cached results before the API`：第二次同字查询用 `_FullTextSearchCache` 先出结果（API 被 `Completer` 挡住时画面已有结果）；并按 11.7 的新口径守住 facet——**新搜尋的首頁請求帶 `facet=1`**（`firstPageAskedFacet isTrue`）、**「載入更多」的分頁請求不帶**（`pagedRequestAskedFacet isFalse`）。分頁是靠 mock 回 `num_found=2`（> 已載入 1 筆）讓 `hasMore` 成立、再直接呼叫 `pageState.loadMore()` 觸發的，不捲動也不點按鈕，免得 auto-load 攪動 `keywordRequests` 計數。（舊斷言「完全不帶 facet」是 11.5 決策的殘留，2026-12-05 依使用者決定改成上述口徑。）
- `catalog section is answered locally without toc request`：经目分区由内建目录直接回答，统计 `/stable/search/toc` 请求数为 0；
- `homepage searches keyword and catalog concurrently and keeps keyword order`：用 `CatalogCache.debugLoad` 造 11 部测试经目，全文请求还被 `Completer` 挡住时经目分区已经出结果且 `toc` 请求数为 0；全文回来后全文分区保持 API 回传顺序（经目命中不再被拉到前面，两者已在各自分区呈现），以及展开后的分页行数；
- `keyword search timeout keeps results instead of going offline`：`all_in_one` 抛 `TimeoutException` 时只显示「全文搜尋逾時」，不出现「找不到…」／离线扫描提示，经目分区仍由本地回答；
- `offline search shows local catalog matches separately`：离线经目命中显示「經目搜尋結果」并可展开更多；
- `online search keeps loading batches while scrolling`：线上第一批全部渲染、没有「顯示更多作品」按钮，卷到底自动发 `start=2` 的下一批并渲染新一部作品；
- `scrolling reveals the next offline result groups`：离线扫描先只渲染 20 部（第 25 部看不到），卷到底自动放行第二页；因为新放的卡片会把尾端按钮挤出画面，要多卷到底一次才会出现「收合多顯示的作品」；
- `test/offline_scan_test.dart`：端到端的离线扫描 —— `OfflineScanSession` 的分块扫描、自行连续推进到全部卷、暂停后不再排下一块（已交出的那一块仍会跑完）、恢复后从中断处继续、没有本地经卷时立即结束；索引侧覆盖「首轮建索引、次轮直接重用段索引」「经卷内容更新后戳记失效并重建」「罕见字靠字符集跳卷，不读正文」「段清单追加往返与半截记录容错」「同一段写入互斥」「旧版 `.sidx` 搬进段后删除」；第二段覆盖「用 HTML 展开摘要，`snippet`/`sourceOffset` 与原文对得上、上下文不会把卷题扫进来」「展开完成后摘要取代待展开命中」；查询侧覆盖简体输入匹配繁体正文、查询有无标点空格都一样命中，以及 KWIC 摘要的省略号；没有档案路径的经卷（网页版）也在当前 isolate 扫，且不会去建 `cbeta_sidx/`；
- 重送搜索与「看不见结果頁」後的取消：`test/offline_scan_test.dart` 的「常駐池跨掃描會話重用，離開頁面釋放後才重建」盯住池的生命周期（会话换了不等于 isolate 该杀）；「主 isolate 的兜底掃描能被叫停，不會把整塊掃完」斷言 `shouldAbort` 跳起後 `scannedVolumes` 小於請求卷數（同一請求不叫停仍是全部）；「經目兜底查詢能被叫停，不會讀完全部本地經卷」同理盯 `searchOfflineCatalog`；「展開摘要時換了搜尋就停手」斷言 `expandOfflineWork(shouldAbort: () => true)` 回空而不是一卷卷解析完；`test/widget_test.dart` 的 `re-tapping the same offline search keeps the running scan` 用 300 卷本地经卷扫到中途再点一次搜索，断言 `offlineSearchSession` 仍是同一个对象、`scannedVolumes` 没有退回第一块（把 `_runKeywordSearch()` 的同字重用去掉，这条就红）；`repeat keyword search paints cached results before the API` 同時盯住輸入沒變的重複點擊——再點一次不發新請求（`keywordRequests` 仍是 1）、結果不動，而要等清空後再搜同一個字才算新搜尋，那時先用快取頂住畫面、不等 API 回覆；
- `test/sidx_test.dart`：正規化规则（空白与标点闭集 191 码位、ASCII 小写）、跨行与重叠命中、`.sidx` 序列化往返（书名与悉曇 `code` 区间）、crc／版本不符判失效、字符集 delta+LEB128 往返、卷题/作译者/夹注/`No. xxxx [cf. ...]` 的排除、行定位表把命中换回 linehead、跳过区间重叠先合并，以及 `sidxSourceStamp` 隨檔案大小或修改時間改變；
- `test/index_update_service_test.dart`：索引版本標記缺失／落後時觸發重建並寫回版本、版本相符時跳過、沒有本地經卷只記版本、下載進行中暫緩到結束、並發 `startIfNeeded` 只跑一輪、失敗不寫版本以便下次重試；`test/widget_test.dart` 的 `offline search waits for the background index update` 盯住離線搜尋在更新期間不建立掃描會話、顯示進度，完成後自動續跑並出結果；
- `test/fodict_key_index_test.dart`：候选统计的新语义与 sidecar 生命周期 —— 同一术语在两部词典各算一笔（计数单位是条目）、大小写不影响命中、`.keys` 编解码往返（含带换行的 key）、戳记不符或档案截断判为不存在、`parseFodictKeys` 与整本解析抽出同一批 key、统计过程不载入含释义的整本（`debugFodictFullDictionaryLoads` 为 0）且重启后靠 sidecar 不再解析 `.dat`（`debugFodictKeyParses` 不增加）、sidecar 损坏时只有那一部回退重建、词典被删后重新列目录会清掉孤儿 `.keys`；
- `in-volume search highlights ...`、`reader centers ...`、`reader clamps ...`、`reader aligns hits ...`：卷内搜索位移、跨校勘标记、偈颂与滚动对齐；`reader locates hits inside archive paragraph anchors` 用段落级锚点模拟离线下載经文，验证同段多处的关键词依 kwic 上下文定位，且「上一筆／下一筆」会分别置中不同命中；`reader jumps to the exact offline source offset` 验证离线 `sourceOffset` 直接命中第二处重复词、书签存下位移与 snippet；`online search results read the online volume without overwriting the downloaded copy` 验证线上结果优先读线上、且不覆盖本地已下载经卷；`offline scan offsets match the layout source across verse lines` 验证偈颂行之后的 `sourceOffset` 与 layout 来源一致。

- 阅读页分块与跨块选取：`test/scripture_reader_blocks_test.dart` 覆盖 `buildScriptureReaderBlocks` 的 4000 字 / 12 行表格 / 24 行偈颂上限与「表格、偈颂不跨块」；`reader builds a table-heavy volume in lazy blocks` 验证首屏只构建画面内的块、滚出画面后回收；`lazy blocks concatenated reproduce the whole volume text` 验证逐块文字串起来与整卷 layout 完全一致；`reader selection spans lazy blocks for copy and citation` 用「全选 → 复制 / 复制引文」验证一次选取横跨首末两块，复制文字含两端、引文起止行号为 `p. 1a1-60`；

### 12.2 尚未覆盖或建议补充

- 历史匹配只做精确输入相同，不再做包含或编辑距离模糊匹配；
- 混合输入原文置顶与历史候选不固定；
- 50 个组合上限、20 行面板上限、8 行历史上限；
- AI 页面使用首选候选而非原始输入；
- 词典统计失败、词典目录不可用时的降级；
- 非首页入口对 Goto 形状输入抑制候选但不执行 Goto；
- `_FullTextSearchPage` 与 `DictionarySearchPage` 若恢复使用，需要重新接入测试。

### 12.3 实现状态

已完成：

- 四份词表的加载、文字类型判定、双向词组优先 + 单字兜底的候选生成；
- 任何非空输入都生成候选；首选 = 原来命中的文字，原始输入第二，全简体候选随后；
- `pinnedCandidates`、`fullSimplified`、`resolveSearchQuery`；
- 词典 key 命中统计、180 ms 防抖、缓存、面板排序与「字典 N」显示；
- 共享 `SearchInput` 实时候选浮层、历史列表、标记合并、点击只填充、提交/输入法处理；
- 首页、卷内搜索、经目查询、作译者查询、词典查询的候选接入；
- 首页与词典查询使用「选中候选 / 精确历史 / 首选 + key 命中统计」；
- 共享候选面板在普通候选之后异步追加繁体词典 key 候选（复用 key 索引、最多 100 条、输入变化可取消）；
- 首页结果分为字典 / 佛典两个可折叠分区（2026-12-11 起经目不再是独立分区，改由佛典分区筛选面板的「僅匹配經目標題」chip 驱动）；字典初始 1 条可展开全部；佛典分区按作品（一级，默认折叠且懒惰渲染）→ 卷（二级）分组；
- 词典查询记录 history + selection，且不执行 Goto；
- 用户明确点选的词典候选不再做简繁字体回退；
- 离线正文连续扫描（isolate 分块、300 ms 合并发布、暂停/恢复、路由转场期间抑制重建）与离线模式下才生效的作品卡片上限（见 11.4）；
- 线上全文的 `facet` 移除、stale-while-revalidate 快照顶屏，以及「逾时 ≠ 离线故障」的分支与 45 秒上限（见 11.5、11.6）；
- 正文结果上方的筛选面板（藏经／部类／朝代／作译者），默认折叠不渲染；联网走「暂存＋套用筛选按钮」再发一次带参请求做服务端全局过滤，离线走本地视图过滤（见 11.7）；
- 首页经目分区改成纯本地回答：内建全量目录 + 本地已储存经卷，全程不发请求，标题固定为「經目搜尋結果」（见 11.6）；
- 阅读器关键字高亮与卷内搜索锚点；
- 词表检查脚本与 `厂`/`云` 顺序说明。

未实现：

- Trie / Aho-Corasick 词表匹配；
- 整卷转换缓存；
- 正文的简繁显示转换（当前只转换界面文字）；
- 按使用频率或模糊相似度排序的历史匹配；
- 候选生成中的任何本地经文统计。

### 12.4 与早期方案的差异

| 早期方案 | 当前实现 |
|---|---|
| 按字组合并统计本地经文命中 | 候选生成不扫描经文；首页/词典只统计词典 key |
| 等待计数后再排序 | 候选立即展示；命中数异步返回后只重排非固定候选 |
| 纯繁体/共用字不生成候选 | 任何非空输入都生成候选，并提供全简体候选 |
| 历史选择参与候选置顶 | 精确历史只作为候选标记与查询词优先级，固定项只有首选和原文 |
| 点击候选只填充，必须再按搜索按钮/搜索键 | 点击候选立即提交搜索，与按搜索按钮等价 |
| 文本编辑下拉框 | 根 Overlay 中的只读 Material 列表 |
| 只判断“全简体/全繁体” | 增加 mixed / neutral 与共用字处理 |
| 所有入口都做 Goto | 只有首页自动判断；另有独立 Goto 查询标签页 |
| 卷内/经目/作译者使用首选转换 | 三者都接入共享候选面板 |
| 经目/作译者搜索正文 | 只查经目/作译者元数据 |
| 历史按使用频率优先 | 只允许原始输入完全相同的精确历史匹配 |
| 整卷简繁转换 | 只转换界面文字；正文保持原文 |
| 词典查询用候选对话框 | 词典页直接使用 `SearchInput` 实时候选面板 |
| 首页结果混排 | 字典 / 佛典两个可折叠分区（字典初始 1 条可展开）；佛典一级作品默认折叠并懒惰渲染，展开后显示卷分组与命中片段；经目命中改由「僅匹配經目標題」chip 在佛典分区内展示（见 11.6） |
| 词典查询总是尝试简繁回退 | 明确点选候选时只查所选文字；未明确选择才回退 |

### 12.5 后续如果要扩展

1. 让正文跟随简繁显示切换：先补转换缓存与词表匹配性能，再改阅读器渲染；
2. 修正纯共用字词组（如「以后」）的显示转换触发问题；
3. 根据实际搜索记录补充词组表；
4. 为精确历史匹配、候选上限、AI/词典交互补充测试；
5. 清理未接线的 `_FullTextSearchPage` / `DictionarySearchPage`，或重新接入并补测试。

---

## 十三、卸载后的数据保留

Android 端启用系统自动备份与卸载保留提示：

- `android:allowBackup="true"`；
- `backup_rules.xml` 与 `data_extraction_rules.xml` 包含 `sharedpref`、`file`、`database`、`external` 域，覆盖搜索记录、设置与离线经文；
- `android:hasFragileUserData="true"`：卸载时系统会询问是否保留应用数据。

注意：自动备份依赖设备的备份开关与云端配额，不能保证在所有设备上跨卸载恢复；卸载对话框中是否勾选保留数据也由用户决定。
