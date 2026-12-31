# 作譯者篩選：同名異人拆分方案

> 狀態：**已實作**。作者 chip 使用 A 編號身份；顯示格式、零命中清理與作者快搜以目前程式為準。
> 資料核對基準：`assets/cbeta_catalog/creators-by-strokes-with-works.json`
> （2221 個作者節點）＋ `dynasty-works.json`，日期 2026-12-30。

## 0. 背景與現況

篩選面板（`facet_panel.dart`）的四個維度裡，**作譯者（creator）目前以「人名字串」
為鍵**：

- chip 的 `FacetOption.value` ＝ 人名，`label` ＝ 同一人名；
- 點選後 `FacetSelection.creators` 存的是人名；
- 聯網套用時 `serverFilters(_creatorIdRegistry)` 拿人名去 `_creatorIdRegistry`
  查 A 編號，**一名多編號全部 OR 併入**（`creator=A001204,A002000`）；
- 離線過濾 `_matches` 比 `meta.creators.contains(人名)`。

### 現況的兩類問題（本地經目實測）

**A. 同名異人**：同一個名字掛多個 A 編號（不同人）。本地經目 **47 個名字**有此情況。
以「作品所屬朝代」能否把這些人分開：

| 情形 | 組數 | 處置 |
|---|---|---|
| 朝代互不重疊 → 可分 | **15** | 拆成多顆 chip，label 加朝代 |
| 含查不到朝代（unknown）的作品 → 分不開 | **23**（涉及 27 個 name×id） | **不拆**，統一一顆 chip |
| 真·同朝代重疊（兩邊都確定且撞同一朝代） | **12** | 拆成多顆 chip，label 加序號 |

> 註：23 與 12 有交集，「分不開」合計 17 個名字。本地經目**沒有生卒年**欄位，
> 只有作品推定的朝代（朝代級粒度，如整個唐壓成 618），故「年代」實際是「朝代」。

**B. 同人異名**：同一個人不同署名（如節點「安清」A000366，55 部作品署名全是
「安世高」；「宗杲」A000475 與「大慧」A015856 各佔一條）。**本方案不處理 B**：
堅持「A 編號相同＝同一人」為唯一口徑，`宗杲`／`大慧` 各留各的 chip。
副作用（已確認接受）：111 個「節點名≠署名名」的作者，用戶按署名搜（如「安世高」）時
- 正文搜不到（署名行被排除在正文命中外）；
- 經目查詢能找到作品、chip 顯示規範名「安清」（計數正確）；
- 作譯者瀏覽 tab 因 `CreatorEntry.aliases` 恆空而列不出——僅影響瀏覽入口。

## 1. 方案核心：chip 的身份從「人名」改成「A 編號」

一句話：**value 一律用單個 A 編號，人名降級為純顯示（label）**。編號天然唯一，
不會撞 key，點擊即精确還原那一個人。

```
拆前：[慧遠 (12)]            value="慧遠"  → 送 A001204,A002000（混兩人）
拆後：[慧遠[東晉] (2)]      value="A001204"
      [慧遠[宋] (10)]       value="A002000"
```

### 為什麼不能只改 label 不改 value

現在整條鏈路以人名為鍵。若只把 label 改成「慧遠[東晉]」「慧遠[宋]」而 value 仍是
`"慧遠"`，兩顆 chip 的 value 相同 → 選取、`serverFilters`、`_matches` 全都分不清
點的是哪顆 → 兩顆 chip 送出相同編號集、結果一樣，拆分變成純視覺、計數與結果對不上。
**所以 value 必須唯一化＝用編號。**

## 2. 三類同名異人的 chip 產出規則

對某個名字 name，設其掛的編號集合 `ids(name) = {A1, A2, ...}`（來自經目正表
`CreatorEntry.id`，與服務端 facet 的 `creator_id` 同源）。

1. **可分（15 組）**：每個編號一顆 chip。
   - `value` ＝ 該編號；
   - `label` ＝ `name[朝代]`，朝代＝該編號名下作品的**最早朝代**（見 §3）；
   - `count` ＝ 僅該編號的作品命中數（不再和同名其他人相加）。
2. **含 unknown 分不開（23 組）**：**不拆**，一顆 chip 代表整個名字。
   - `value` ＝ 該名字的**全部編號**（內部鍵，見 §4 的編碼）；
   - `label` ＝ `name[不詳]`（不加朝代或人物序號，因為無法可靠區分）；
   - `count` ＝ 全編號命中之和（維持現況行為）。
3. **真·同朝代重疊（12 組）**：每個編號一顆 chip，但朝代相同無法靠朝代區分。
   - `value` ＝ 該編號；
   - `label` ＝ `name[一]`、`name[二]`…（**中文序號**，按 §3 的年代穩定序）；
   - `count` ＝ 僅該編號命中數。

> 判定「可分／unknown／重疊」需要 name→ids 以及每個 id 的作品朝代集合，
> 這正好是 §3 要建的查表，一次算好、按經目身分快取。

## 3. 需要新增的查表（`_CatalogFacetIndex`）

全部懶建、按來源 list／map 身分快取（與現有 `canonRank`／`creatorYear` 同一套模式），
經目重載才重建。計算量：遍歷一次 `cache.creators.values`，幾毫秒級。

### 3.1 `id → 最早朝代名`（給 label 括號用）

現有 `creatorYear` 是 **name → 年**（`search_facets.dart:381`），要改成 **id → 年**
並順帶記朝代名。來源鏈已是 `CreatorEntry.works → eraYearByWork`，只需把 key 從
`entry.name` 換成 `entry.id`，並存 `dynastyByWork[work]` 對應的朝代名。

```
Map<String, int>   creatorYearById   // A001204 → 334（東晉起始年）
Map<String, String> creatorDynastyById // A001204 → "東晉"
```

### 3.2 name → ids，以及「是否可分」的預計算

```
Map<String, List<String>> creatorIdsByNameSorted // name → [A1,A2] 按年代穩定序
// 分類：splittable(name) → 各 id 朝代集合互不重疊且無 unknown
//       hasUnknown(name)  → 有 id 的作品含 unknown 朝代
//       overlap(name)     → 兩 id 朝代集合相交（非 unknown）
```

判定順序：先判 `hasUnknown`（命中→§2.2 不拆）；否則 `overlap`（命中→§2.3 序號）；
否則 `splittable`（§2.1 朝代）。同一名字只需算一次，結果快取。

### 3.3 統一 label 產生器（三個出口共用）

**關鍵約束**：chip 有三個產出點（見 §5），三處必須調同一個
`creatorChipLabel(name, idOrIds)`，否則 `mergeFacetCounts` 時同 value 可能拿到
不同 label（`putIfAbsent` 只記第一個），出現「一會兒慧遠[東晉]一會兒慧遠」。

## 4. value 的編碼

`FacetOption.value` 是 `String`，要能裝：
- 單編號（§2.1、§2.3）→ 直接 `"A001204"`；
- 多編號一組（§2.2 不拆）→ 該名字全部編號，用**分隔符串起來**，如
  `"A001204|A002000"`（先 sort 再 join，保證同名每次得到同一字串）。

分隔符選 `|`（已驗證經目作者名與 A 編號都不含 `|`、`@`、`#`，不會撞）。

消費端解析：
- `serverFilters`：creator 的 value **不是人名、直接是編號（集）**，
  `value.split('|')` 即得編號清單，併入 `creatorIds`。**不再查 `_creatorIdRegistry`**
  （registry 降級為「經目補不到編號」時的兜底，見 §6）。
- `signature`：value 已是穩定字串，`_sortedJoin` 照舊可用。
- 離線 `_matches`：見 §5.3。

## 5. 各出口改動點

### 5.1 離線統計 `buildFacetData`（`search_facets.dart:670`）

`creatorCounts` 的 key 從 `meta.creators`（人名）改成 **`meta` 的 chip value**
（編號／編號組）。即每筆結果先算「它屬於哪顆 chip 的 value」，再計數。
一筆作品可能因多作者落進多顆 chip（維持組內 OR 語義）。

### 5.2 聯網 facet `buildFacetDataFromServer` / `_creatorsFromServer`（:581, :616）

服務端 facet 每條帶 `creator_name` + `creator_id`。改成：
- 按 **`creator_id` 分組**（不再按 name 聚合）；
- 每個 id 一顆 chip，`value`＝id，`label`＝`creatorChipLabel(name, id)`；
- 若服務端把同一 name 的多 id 分開列（實測 q=一 有 50 個同名不同人），
  App 端用經目判定決定拆／不拆；經目查不到的 name（純線上、本地無經目條目）
  退回「按 name 一顆 chip、value＝該 name 全部 id 串」＝現況行為（保守兜底）。

### 5.3 離線過濾 `applyFacetSelection` / `_matches`（:921, :944）

`FacetMeta` 需帶**每筆結果的 chip value 集合**（編號集）。已加 `creatorIds`
（本部經全部作者編號展平）。比對：
```
selection.creators 每顆 chip 的 value（可能 "A1" 或 "A1|A2"）
  ↔ meta.creatorIds 是否有交集
```
缺編號的作品（經目也補不到）退回按 `meta.creators` 人名比對（§6 兜底）。

### 5.4 聯動剪枝 `buildFacetIndex` / `computeFacetDataContext`（:796, :848）

postings 的 creator 維度 key 從人名改成 chip value（編號／編號組）。
`_facetValueLabel`（:896）對 creator 組要回 `creatorChipLabel`，不能直接回 value
（value 現在是 A001204 這種編號，不能顯示）。

### 5.5 合併 `mergeFacetCounts`（:717）

creator 維度按 **value（編號）合併**：同 value 計數相加、不同 value 各自保留。
label 用 `creatorChipLabel` 現算（不要沿用 base 的 `putIfAbsent`，避免 §3.3 的不一致）。

### 5.6 排序 `FacetOrderKeys.creatorYear` / `compareFacetOptions`（:962, :1004）

`rank(FacetGroup.creator, value)` 現在查的是 `creatorYear[name]`。改成查
`creatorYearById[value]`（value 為單編號時）；多編號組取組內最小年（最老）。
這樣拆開的同名 chip 按各自年代排，不會同鍵乱跳。

## 6. 兜底：結果行只有名字、沒有編號

線上結果行有兩個欄位：`creators`（純名）與 `creators_with_id`（「名(A0xxxxx)」）。
chip 改編號制後，若某行 `creators_with_id` 空／解析失敗 → 只有名字 → 對不上任何
編號 chip → 該作品在作者維度**靜默漏計**（名字制不會漏，編號制才會）。

兜底（已在設計中，實作時落地）：
1. `facetMetaOf` 線上分支解析 `creators_with_id` 後，**缺編號的名字拿經目正表補**
   （`_catalogIndex.creatorIdsByName(catalog)[name]`）——經目覆蓋 4473 部有作者作品
   中的 4260 部，缺的 213 部（Ba*** 國圖善本等）現況名字制也不參與作者維度，不比現在差。
2. 補不到編號的名字：保留一顆「按名字」的 chip（value＝名字），`serverFilters` 遇到
   非 `A` 開頭的 value 才去查 `_creatorIdRegistry`。即 registry 不刪，退居兜底。

## 7. `_creatorIdRegistry` 的定位調整（`home_page.dart:251`）

現況：name→ids 的累積表，供 `serverFilters` 把選中人名換編號。
改後：chip value 已是編號，主路徑不再需要它；**僅在 §6.2 的「補不到編號、退回名字
chip」時**才查。保留欄位與 `_registerCreatorIds` 呼叫，註解改成「兜底映射」。

## 8. 使用者可見的變化（測試時注意）

1. **計數口徑變小**：拆開後「慧遠[東晉] (2)」「慧遠[宋] (10)」各自顯示，
   每顆比原合併的 (12) 小——這是拆分的意義，不是 bug。
2. **摘要條 label**：`_summaryLabels`（`home_page.dart:1927`）目前直接顯示 selection
   的 value；value 改成編號後**必須改顯示 label**（`creatorChipLabel`），否則摘要條
   會顯示「A001204」這種編號。
3. **搜尋快取失效一次**：`signature` 內容從名字變編號，舊 `FullTextSearchCache`
   條目自然 miss，一次性、無害。
4. **`feature_logic.md` 第 11.7 節**那段「creator 按名字聚合、一名多編號全收、
   套用时逗號 OR」的描述要同步改寫成編號制。

## 9. 驗收測試例子（用戶手測）

> 這些是本地經目實測過的真實案例，拿去搜尋／開篩選面板核對 chip。

### 9.1 同名異人·可分（應拆成多顆、各帶朝代）
- 搜「**般若**」以外的可分名字——先在篩選面板作者組找**同名出現兩顆、朝代不同**的例子。
  已知可分 15 組，例（需面板展開確認）：`慧遠`（東晉 A001204 / 宋 A002000）、
  `法雲`、`智嚴`（劉宋/唐，跨代可分部分）。
- 預期：點「慧遠[東晉]」→ 結果**只有東晉那位**的作品，不含宋·慧遠的 10 部。

### 9.2 同名異人·含 unknown（應保持一顆 chip、不拆）
- `文煥`（兩 id 作品皆無朝代）、`道隆`（unknown+宋）：預期**只有一顆「文煥」**，
  計數＝兩人合計，點下去兩人都在（維持現況）。

### 9.3 同名異人·真重疊（應拆成多顆、帶序號）
- `至善`（清/清）、`般若`（唐/唐）、`智周`（唐/唐）、`超源`（清/清）、
  `廣和`、`遵式`、`法藏`（唐/宋/明/清 部分重疊）：預期「**至善[一]**」「**至善[二]**」
  這類帶序號的多顆 chip，各自只搜出一人。

### 9.4 誤會排查點（容易以為壞了、其實正常）
- **chip 數字變小**：同 9.1，拆分後每顆 < 原合併值，正常。
- **摘要條/面板顯示 A0xxxxx**：若看到編號而非中文名 → 是 §8.2 的 label 沒接上，**這是 bug**。
- **經目瀏覽 chip 與聯網搜尋 chip 對不上同一人的朝代括號**：§3.3 統一 label 器沒做好，
  兩個出口各算朝代 → **bug**。
- **點「慧遠[東晉]」卻出現宋·慧遠的經**：value 沒唯一化／`serverFilters` 仍送整組編號 →
  §1 的核心沒落地，**bug**。
- **某作者作品憑空從 chip 消失**：§6 兜底沒生效（該行既無 creators_with_id、經目又補不到）
  → 檢查是否該走名字兜底 chip。
- **翻頁/載入更多後同名 chip 順序跳動**：§5.6 排序鍵沒改到 id，同鍵退回計數序會抖 →
  **bug**。

## 10. 影響檔案清單（實作時）

- `lib/search/search_facets.dart`：主戰場（FacetMeta.creatorIds、三個出口、
  `_CatalogFacetIndex` 新表、`creatorChipLabel`、`serverFilters`、`_matches`、
  `rank`、`_facetValueLabel`）。
- `lib/home/home_page.dart`：`_summaryLabels`（:1927）顯示 label；`_creatorIdRegistry`
  註解與定位（:251）；`_retainStillAvailable`（:1889）比對值隨 value 語義變。
- `lib/search/facet_panel.dart`：一般不需改（用 option.label 顯示），確認 chip 顯示 label 即可。
- `lib/search/feature_logic.md`：11.7 節同步改寫。

## 11. 未涵蓋 / 明確不做

- **同人異名合併**（B 類）：不做（見 §0 末）。要做得引入外部別名表
  （`tool/.catalog_cache/api/all-creators-with-alias.json`，不在 App assets 內，
  需併表重新生成打包），超出本方案範圍。
- **生卒年細分**：本地無此欄位，朝代粒度即上限。
- **經目缺條目的純線上作者**：退回名字 chip 兜底，不強求拆。

## 12. 實測覆核（2026-12-31，隨包資料）

以 `assets/cbeta_catalog/creators-by-strokes-with-works.json`（2178 個單編號名
＋ 49 個同名多編號）＋ `dynasty-works.json` 逐檔跑過一遍 `creatorChipValues`／
`creatorChipLabel` 的等價邏輯，覆核 §0／§2 的分類與本節結論：

- **`dynasty-works.json` 有一個 literal `unknown`（「朝代未知」）節點，掛 2064 部作品。**
  `_ensureDynasties` 把這段 work→`"unknown"`（**非 null**）存進 `dynastyByWork`，
  只 `creatorYear`／`eraYearByWork` 因 `start` 為空而跳過它（見 `search_facets.dart:50`）。
  ⇒ `creatorNameHasUnknown` 的兩個 true 條件（`dynastiesForId` 為空、或
  `dynastyByWork[work]==null`）在本地經目**永遠不成立**：每個作者節點的 works 至少
  落在某個朝代節點（含 unknown）下，`dynastyByWork` 必不為 null。
- 因此 §2.2「含 unknown → 不拆、合併成 `A1|A2`」分支**目前是死路徑**：49 個同名異人
  **全部走拆分**，无一合併。分類實測：
  - **朝代可分（§2.1，label 加朝代）：32 組**（如 `慧遠`→`慧遠[晉]`／`慧遠[隋]`、
    `法海`→劉宋／唐）。
  - **同朝代重疊（§2.3，label 加中文序號）：17 組**（如 `至善[一]`／`至善[二]`、
    `法藏[一..三]`、`般若[一]`／`般若[二]`）。
  - **含 unknown 不拆（§2.2）：0 組。**
- **「unknown」不會汙染 label**：`dynastyById`／`_creatorDynastyById` 只在作品**有實際
  年份**時才寫入（`earliestDynasty` 與 `earliestYear` 同步設定），unknown 節點 `start`
  為空、`int.tryParse` 失敗，故 `_creatorDynastyById` **永遠不會等於 `"unknown"`**。
  純 unknown 作者在 `!overlap` 分支拿不到朝代 → 顯示 `名[不詳]`（實測單編號純 unknown
  作者 **585 個**走此路）。所以不會出現 `名[unknown]` 這種脏括號。
- **§9.2 的例子過時**：`文煥`（兩 id 作品皆在 unknown 節點）與 `道隆`（unknown＋宋）
  在現行實作下**不會**合併成一顆，而是按 §2.3 拆成 `文煥[一]`／`文煥[二]`、
  `道隆[一]`／`道隆[二]`——因為 `dynastiesById` 把 `"unknown"` 當成一個朝代值參與重疊
  判定（兩顆都含 unknown → 判定「重疊」→ 序號）。原設計意圖（unknown 分不開 → 不拆、
  合併一顆）與實作不符，但**結果仍可用**（序號 chip 各自只搜出一人，計數正確，無脏 label）。

### 12.1 待辦（資料驅動，暫不擋發版）

1. **§2.2「合併」分支為死路徑**：`creatorNameHasUnknown` 的兩個 true 條件都要求
   `dynastyByWork[work] == null` 或 `dynastiesForId` 為空，但本地每個作品至少落在 unknown
   節點下（非 null），故恒 false。要讓「同名且作品全無朝代」真正合併成一顆，需在
   `_ensureCreatorChips` 建 `dynastiesForId` 時**過濾掉 `"unknown"`**（不計入朝代集合），
   並讓 `creatorNameHasUnknown` 據此判定。目前不改，因序號拆分結果也正確、只是多幾顆 chip。
2. **§0／§9 的 15／23／12 舊數字作廢**，以本節 32／17／0 為準；§9.2 的「合併一顆」預期
   需連同 §12.1.1 一起改實作才會成立。
3. **`creatorChipValues` 的 `ids.length==1` 早返回**：因 §2.2 目前是死路徑，早返回與完整
   邏輯結果一致（都出單編號），**現況無 bug**；僅在 §12.1.1 修好、unknown 真正觸發合併時，
   才需回看這句會不會繞過合併。屬潛伏邊界，資料變更後回歸此處。
