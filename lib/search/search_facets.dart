/// 結果篩選（facets）。
///
/// - **聯網**：候選與計數優先取伺服端 `facet` 區塊（`buildFacetDataFromServer`，
///   首搜／套用篩選的請求帶 `facet=1`，CBETA 網頁同模型），是**全域精確**值；
///   facet 尚未回來或失敗時退回本地統計（已載入頁近似）。篩選動作本身由
///   home_page 重發帶欄位參數的請求做全域過濾（`fq` 被忽略，但
///   `canon`/`category`/`dynasty`/`creator=A0xxxxx` 有效，組內逗號 OR、組間 AND）。
/// - **離線**：沒有服務端入口，由本模組從**全部命中**本地統計
///   （`buildFacetData`）並過濾（`applyFacetSelection`）。
/// UI 上兩種來源都要誠實標示（`FacetData.fromServer`）。
library;

import '../common/app_log.dart';
import '../download/catalog_cache.dart';
import '../scripture/models.dart';
import 'search_api.dart';

/// 四個篩選維度。新增只能加在末尾。
enum FacetGroup { canon, category, dynasty, creator }

/// 結果排序方式（單選，`none`＝維持原目錄／伺服器序）。
///
/// 只作用在**本地完整集合**（離線掃描／僅匹配經目標題／經目瀏覽／搜索前預覽）：
/// - `eraAsc/eraDesc`：按朝代起始年（本地 `dynasty-works` 的朝代粒度，無年代者
///   恆排末尾）；
/// - `hitsAsc/hitsDesc`：按每部經的正文命中數（只有離線掃描有這個資料）。
/// **聯網正文一律禁用四個排序**——伺服器是分頁返回的，未載入的作品命中數未知、
/// 年代序也只是「已載入部分」的局部序，不接受這種「僅對已載入頁排序」的語義。
enum ResultSort { none, eraAsc, eraDesc, hitsAsc, hitsDesc }

/// 排序對應的摘要文案（摘要條用；面板 chip 用更短的「年代↑」等）。
String resultSortLabel(ResultSort sort) => switch (sort) {
  ResultSort.none => '',
  ResultSort.eraAsc => '按年代升序',
  ResultSort.eraDesc => '按年代降序',
  ResultSort.hitsAsc => '按命中數升序',
  ResultSort.hitsDesc => '按命中數降序',
};

/// work → 朝代起始年（公元前為負）。無朝代的 work 不進表（呼叫端按缺值墊底）。
///
/// 純函式：遍歷 `dynasties` 各節點，`start` 已是帶符號年份字串（`_buildDynasties`
/// 從「唐 618 CE ~ 907 CE」抽出，公元前自帶負號），`int.tryParse` 即可。real
/// 節點間無重複 work（實測 0 跨節點），重複出現取更早者兜底。呼叫端按
/// `dynasties` 列表身分快取，經目重載才重建。
Map<String, int> buildWorkEraYear(List<DynastyEntry> dynasties) {
  final byWork = <String, int>{};
  for (final entry in dynasties) {
    final year = int.tryParse(entry.start.trim());
    if (year == null) continue; // unknown 節點 start 為空
    for (final work in entry.works) {
      final existing = byWork[work.work];
      if (existing == null || year < existing) byWork[work.work] = year;
    }
  }
  return byWork;
}

/// 一個可點選的篩選值與其命中筆數。
class FacetOption {
  const FacetOption(this.value, this.label, this.count);

  /// 比對用的規範值（與結果 metadata 完全相同）。
  final String value;

  /// 顯示名稱（藏別代碼會換成「大正藏」這類名稱）。
  final String label;

  /// 已載入結果裡出現的筆數。
  final int count;
}

/// 一輪統計的產出。列表按 count 降序、同數按名稱排。
class FacetData {
  const FacetData({
    required this.canons,
    required this.categories,
    required this.dynasties,
    required this.creators,
    this.creatorIdsByName = const {},
    this.fromServer = false,
  });

  static const empty = FacetData(
    canons: [],
    categories: [],
    dynasties: [],
    creators: [],
  );

  final List<FacetOption> canons;
  final List<FacetOption> categories;
  final List<FacetOption> dynasties;
  final List<FacetOption> creators;

  /// 作譯者名 → 服務端 A 編號**集合**（`creator=` 只認編號）。
  ///
  /// 同一個名字可能對應多個 `creator_id`（實測 q=一 的 facet 裡有 50 個同名
  /// 不同人：「法藏」有 A002450/A003668/A032738 三條），必須全收——只記第一
  /// 個會漏掉其餘作品的命中（chip 顯示 (72) 點下去卻應該有 96 部）。
  /// 離線結果沒有這個欄位，映射不到時在線套用會自動跳過該維度。
  final Map<String, Set<String>> creatorIdsByName;

  /// true＝來自伺服端 `facet` 區塊的全域精確計數；false＝本地從已載入／
  /// 已找到結果統計的近似值。面板文案與快取取用都以它分辨。
  final bool fromServer;

  bool get isEmpty =>
      canons.isEmpty &&
      categories.isEmpty &&
      dynasties.isEmpty &&
      creators.isEmpty;

  List<FacetOption> optionsOf(FacetGroup group) => switch (group) {
    FacetGroup.canon => canons,
    FacetGroup.category => categories,
    FacetGroup.dynasty => dynasties,
    FacetGroup.creator => creators,
  };
}

/// 使用者的選取：每組多選（組內 OR），組間 AND。
class FacetSelection {
  const FacetSelection({
    this.canons = const {},
    this.categories = const {},
    this.dynasties = const {},
    this.creators = const {},
  });

  static const empty = FacetSelection();

  final Set<String> canons;
  final Set<String> categories;
  final Set<String> dynasties;
  final Set<String> creators;

  bool get isEmpty =>
      canons.isEmpty &&
      categories.isEmpty &&
      dynasties.isEmpty &&
      creators.isEmpty;

  bool get isNotEmpty => !isEmpty;

  int get length =>
      canons.length + categories.length + dynasties.length + creators.length;

  Set<String> valuesOf(FacetGroup group) => switch (group) {
    FacetGroup.canon => canons,
    FacetGroup.category => categories,
    FacetGroup.dynasty => dynasties,
    FacetGroup.creator => creators,
  };

  /// 穩定序的簽名，給快取鍵與「已套用」比對用：同選取必得同字串。
  String get signature {
    if (isEmpty) return '';
    return [
      'c:${_sortedJoin(canons)}',
      'k:${_sortedJoin(categories)}',
      'd:${_sortedJoin(dynasties)}',
      'r:${_sortedJoin(creators)}',
    ].join('|');
  }

  static String _sortedJoin(Set<String> values) =>
      (values.toList()..sort()).join(',');

  /// 轉成服務端請求參數。作譯者選的是人名，必須靠 [creatorIdsByName] 換成
  /// A 編號；一名多編號（同名不同人）全部併入逗號 OR。映射不到的名字跳過
  /// （寧可少篩一維，也不能把整個查詢變成 0 筆）。
  FacetServerFilters serverFilters(Map<String, Set<String>> creatorIdsByName) =>
      FacetServerFilters(
        canons: canons,
        categories: categories,
        dynasties: dynasties,
        creatorIds: {
          for (final name in creators)
            ...creatorIdsByName[name] ?? const <String>{},
        },
      );

  /// 點一下某個值：已選就取消，未選就加入（回傳新物件，本身不可變）。
  FacetSelection toggled(FacetGroup group, String value) {
    final current = Set<String>.of(valuesOf(group));
    if (!current.remove(value)) current.add(value);
    return switch (group) {
      FacetGroup.canon => FacetSelection(
        canons: current,
        categories: categories,
        dynasties: dynasties,
        creators: creators,
      ),
      FacetGroup.category => FacetSelection(
        canons: canons,
        categories: current,
        dynasties: dynasties,
        creators: creators,
      ),
      FacetGroup.dynasty => FacetSelection(
        canons: canons,
        categories: categories,
        dynasties: current,
        creators: creators,
      ),
      FacetGroup.creator => FacetSelection(
        canons: canons,
        categories: categories,
        dynasties: dynasties,
        creators: current,
      ),
    };
  }
}

/// 一筆結果的篩選用 metadata（已拆好作譯者）。
class FacetMeta {
  const FacetMeta({
    required this.canon,
    required this.category,
    required this.dynasty,
    required this.creators,
    this.creatorIdsByName = const {},
  });

  static const empty = FacetMeta(
    canon: '',
    category: '',
    dynasty: '',
    creators: [],
  );

  final String canon;
  final String category;
  final String dynasty;
  final List<String> creators;

  /// 作譯者名 → A 編號集合（來自線上 `creators_with_id`；離線經目沒有編號，空表）。
  final Map<String, Set<String>> creatorIdsByName;

  bool get isEmpty =>
      canon.isEmpty && category.isEmpty && dynasty.isEmpty && creators.isEmpty;
}

/// `creators_with_id`（「佛陀耶舍(A000439);竺佛念(A000435)」）→ 名→編號集合。
/// 沒有編號括號的名字直接跳過。
Map<String, Set<String>> parseCreatorsWithId(String raw) {
  if (raw.trim().isEmpty) return const {};
  final map = <String, Set<String>>{};
  for (final match in _creatorIdPattern.allMatches(raw)) {
    final name = match.group(1)!.trim();
    final id = match.group(2)!;
    if (name.isNotEmpty) map.putIfAbsent(name, () => <String>{}).add(id);
  }
  return map;
}

final _creatorIdPattern = RegExp(r'([^;(；]+)[（(](A\d+)[)）]');

/// 藏別代碼 → 名稱。取自 CBETA `facet.canon` 的 `canon_name`，
/// 缺漏時退回顯示代碼本身（例如 work 前綴推出来的少見代碼）。
const canonDisplayNames = <String, String>{
  'T': '大正藏',
  'X': '新纂卍續藏',
  'B': '大藏經補編',
  'J': '嘉興藏',
  'Y': '印順法師集',
  'D': '國圖善本佛典',
  'TX': '太虛大師集',
  'G': '佛教大藏經',
  'YP': '演培法師全集',
  'GA': '佛寺志彙刊',
  'ZW': '藏外佛教文獻',
  'L': '乾隆藏',
  'P': '永樂北藏',
  'CC': 'CBETA 選集',
  'C': '中華藏',
  'N': '南傳大藏經',
  'LC': '呂澂著作集',
  'A': '趙城金藏',
  'F': '房山石經',
  'K': '高麗藏',
  'U': '洪武南藏',
  'ZS': '正史佛教資料',
  'M': '卍正藏',
  'GB': '佛寺志叢刊',
  'I': '北朝佛拓百品',
  'Ro': '日本續藏經',
};

String canonDisplayName(String code) => canonDisplayNames[code] ?? code;

/// 經目派生的查表（work→朝代、work→作譯者）。只在需要補離線結果 metadata
/// 時建一次（幾十 KB）；經目重載後來源 list／map 身分改變才重建。
class _CatalogFacetIndex {
  Map<String, String>? _dynastyByWork;
  List<DynastyEntry>? _dynastySource;
  Map<String, List<String>>? _creatorsByWork;
  Map<String, Set<String>>? _creatorIdsByName;
  Map<String, CreatorEntry>? _creatorsSource;

  // ── chip 排序鍵（2026-12-29）：藏經/部類按目錄序、朝代/作譯者按年代 ──
  Map<String, int>? _canonRank;
  Map<String, int>? _categoryRank;
  CatalogNode? _treeRankSource;
  Map<String, int>? _dynastyYear;
  List<DynastyEntry>? _dynastyYearSource;
  Map<String, int>? _creatorYear;
  Map<String, CreatorEntry>? _creatorYearCreatorsSource;
  List<DynastyEntry>? _creatorYearDynastySource;
  Map<String, int>? _eraYearByWork;
  List<DynastyEntry>? _eraYearByWorkSource;

  /// work → 朝代起始年（公元前負值）。與 buildWorkEraYear 同結果，這裡多一層
  /// 按 `dynasties` 身分的快取，chip 排序與結果排序共用。
  Map<String, int> eraYearByWork(List<DynastyEntry> source) {
    if (identical(source, _eraYearByWorkSource) && _eraYearByWork != null) {
      return _eraYearByWork!;
    }
    final built = buildWorkEraYear(source);
    _eraYearByWork = built;
    _eraYearByWorkSource = source;
    return built;
  }

  /// 藏別代碼 → 目錄遍歷名次：按 cbetaTree 葉子遍歷序中各代碼**首次出現**的
  /// 次序（T→X→其他藏，與 workOrder 同源），未收錄的代碼由呼叫端墊底。
  /// 部類名 → 目錄名次：目錄樹第一層節點（標題「13 中觀部類 T30a,…」）的
  /// 出現順序。兩張表同來源同趟建。
  Map<String, int> canonRank(CatalogNode? tree) {
    _ensureTreeRanks(tree);
    return _canonRank!;
  }

  Map<String, int> categoryRank(CatalogNode? tree) {
    _ensureTreeRanks(tree);
    return _categoryRank!;
  }

  void _ensureTreeRanks(CatalogNode? tree) {
    if (identical(tree, _treeRankSource) && _canonRank != null) return;
    final canon = <String, int>{};
    final category = <String, int>{};
    if (tree != null) {
      var next = 0;
      for (final work in tree.collectWorkIds()) {
        final code = _canonCodeOfWork(work);
        if (code.isNotEmpty) canon.putIfAbsent(code, () => next++);
      }
      for (final department in tree.children) {
        final name = _cleanCategoryName(department.label);
        if (name.isEmpty) continue;
        category.putIfAbsent(name, () => category.length);
      }
    }
    _canonRank = canon;
    _categoryRank = category;
    _treeRankSource = tree;
  }

  /// 朝代名 → 起始年（BCE 負值）。unknown 節點 start 為空、不進表（墊底）。
  Map<String, int> dynastyYear(List<DynastyEntry> source) {
    if (identical(source, _dynastyYearSource) && _dynastyYear != null) {
      return _dynastyYear!;
    }
    final map = <String, int>{};
    for (final entry in source) {
      final year = int.tryParse(entry.start.trim());
      if (year == null) continue;
      map.putIfAbsent(entry.name, () => year);
    }
    _dynastyYear = map;
    _dynastyYearSource = source;
    return map;
  }

  /// 作譯者名 → 推定年代：**其作品的最早朝代起始年**（作者→works→work→年）。
  /// 近似值——粒度是朝代級（玄奘/義净同為 618），作品全無年代的作者不進表
  /// （墊底）。來源身分取 creators 與 dynasties 兩者。
  Map<String, int> creatorYear(
    Map<String, CreatorEntry> creators,
    List<DynastyEntry> dynasties,
  ) {
    if (identical(creators, _creatorYearCreatorsSource) &&
        identical(dynasties, _creatorYearDynastySource) &&
        _creatorYear != null) {
      return _creatorYear!;
    }
    final eraByWork = eraYearByWork(dynasties);
    final map = <String, int>{};
    for (final entry in creators.values) {
      int? best;
      for (final work in entry.works) {
        final year = eraByWork[work.work];
        if (year != null && (best == null || year < best)) best = year;
      }
      if (best != null && entry.name.isNotEmpty) {
        map.putIfAbsent(entry.name, () => best!);
      }
    }
    _creatorYear = map;
    _creatorYearCreatorsSource = creators;
    _creatorYearDynastySource = dynasties;
    return map;
  }

  void _ensureDynasties(List<DynastyEntry> source) {
    if (_dynastyByWork != null && identical(source, _dynastySource)) return;
    final byWork = <String, String>{};
    for (final entry in source) {
      for (final work in entry.works) {
        byWork.putIfAbsent(work.work, () => entry.name);
      }
    }
    _dynastyByWork = byWork;
    _dynastySource = source;
  }

  Map<String, String> dynastyByWork(List<DynastyEntry> source) {
    _ensureDynasties(source);
    return _dynastyByWork!;
  }

  /// work → 作譯者規範名清單，直接反查 `creators-by-strokes` 正表
  /// （`CreatorEntry{name, works[]}`）。
  ///
  /// 不再解析標題 `【…】` byline：那要剝朝代（「後漢」不在年代表 token 裡就會
  /// 漏成作者）、剝「譯／編」後綴（「失譯」會剩碎片「失」），實測離線 chips
  /// 混進過「後漢／失」。正表覆蓋 4473 部有作者作品中的 4260 部，缺的
  /// （Ba*** 國圖善本等 213 部）乾脆不参与作者維度——寧可少選項，不要髒值。
  Map<String, List<String>> creatorsByWork(Map<String, CreatorEntry> source) {
    if (_creatorsByWork != null && identical(source, _creatorsSource)) {
      return _creatorsByWork!;
    }
    final byWork = <String, List<String>>{};
    // 同一趟順帶建「作者名 → A 編號集合」：經目派生的離線/卡片結果只有名字、
    // 沒有線上那串 `creators_with_id`，缺這張表時联网套用作者篩選會因映射不到
    // 編號而靜默跳過該維度。`CreatorEntry.id` 就是 CBETA 的 creator 編號，與
    // 伺服端同源；一名對多編號（同名不同人／別名條目）全收，套用時逗號 OR。
    final idsByName = <String, Set<String>>{};
    for (final entry in source.values) {
      if (entry.name.isNotEmpty && entry.id.isNotEmpty) {
        idsByName.putIfAbsent(entry.name, () => <String>{}).add(entry.id);
      }
      for (final work in entry.works) {
        final names = byWork.putIfAbsent(work.work, () => <String>[]);
        // 同名出現在多個 CreatorEntry（別名條目）時只記一次，避免計數膨脹。
        if (!names.contains(entry.name)) names.add(entry.name);
      }
    }
    _creatorsByWork = byWork;
    _creatorIdsByName = idsByName;
    _creatorsSource = source;
    return byWork;
  }

  /// 作者名 → A 編號集合（與 [creatorsByWork] 同一趟建好，來源身分相同）。
  Map<String, Set<String>> creatorIdsByName(Map<String, CreatorEntry> source) {
    creatorsByWork(source); // 確保已建（同一個 identity 判斷）
    return _creatorIdsByName ?? const {};
  }
}

_CatalogFacetIndex _catalogIndex = _CatalogFacetIndex();

/// 結果物件 → 經目派生 metadata 的記憶化。
///
/// 掃描期間結果物件會隨 revision 重建（`_MergedWork.resultFor`），舊實例失去
/// 引用後跟著回收，所以用 [Expando] 而不是 Map：既不會把上一輪的幾千筆釘在
/// 記憶體裡，也不必每 500ms 發布都重拆一次 `【姚秦 佛陀耶舍 共 竺佛念 譯】`。
/// 線上結果欄位直讀、無需解析，不進這個快取。
final _catalogMetaCache = Expando<FacetMeta>('facetCatalogMeta');

/// 取得一筆結果的篩選 metadata。
///
/// 線上結果自己帶齊四個欄位，直接讀；離線結果（只有 `workId`）才查內建經目。
/// [useCatalog] 關掉時完全跳過經目查詢（經目未載入或測試環境）。
///
/// 篩選是 AND：缺 metadata 的作品在該組有選取時會被過濾掉，這是預期行為
/// （篩選結果是「確定符合條件的作品」，不是「可能符合」）。
FacetMeta facetMetaOf(ScriptureSearchResult result, {bool useCatalog = true}) {
  if (result.canon.isNotEmpty ||
      result.category.isNotEmpty ||
      result.dynasty.isNotEmpty ||
      result.creators.isNotEmpty) {
    return FacetMeta(
      canon: result.canon,
      category: result.category,
      dynasty: result.dynasty,
      creators: splitCreatorNames(result.creators),
      creatorIdsByName: parseCreatorsWithId(result.creatorsWithId),
    );
  }
  if (!useCatalog) return FacetMeta.empty;
  final work = result.workId;
  if (work.isEmpty) return FacetMeta.empty;
  final cached = _catalogMetaCache[result];
  if (cached != null) return cached;
  final cache = CatalogCache.instance;
  final entry = cache.lookupWork(work);
  final dynasties = cache.dynasties;
  final dynasty = dynasties.isEmpty
      ? ''
      : _catalogIndex.dynastyByWork(dynasties)[work] ?? '';
  final creatorsMap = cache.creators;
  final creatorNames = creatorsMap.isEmpty
      ? const <String>[]
      : _catalogIndex.creatorsByWork(creatorsMap)[work] ?? const <String>[];
  if (entry == null && dynasty.isEmpty && creatorNames.isEmpty) {
    return FacetMeta.empty;
  }
  // 經目派生的作者編號：與 creatorsByWork 同一趟建好的 name→A 編號表，
  // 只取本部經作者名對應的部分（同名多編號全收，联网套用時逗號 OR）。
  final allIds = creatorsMap.isEmpty
      ? const <String, Set<String>>{}
      : _catalogIndex.creatorIdsByName(creatorsMap);
  final meta = FacetMeta(
    // 經目沒有獨立的藏別欄位；CBETA 的 work 編號前綴就是藏別代碼。
    canon: _canonCodeOfWork(work),
    category: _cleanCategoryName(entry?.category ?? ''),
    dynasty: dynasty,
    creators: creatorNames,
    creatorIdsByName: {
      for (final name in creatorNames)
        if (allIds[name] != null) name: allIds[name]!,
    },
  );
  _catalogMetaCache[result] = meta;
  return meta;
}

/// 經目目錄節點標題 → 乾淨部類名。
///
/// `departmentForWork` 給的是 `category.json` 的原標題，形如
/// 「13 中觀部類 T30a,42,45,85, X46,54 etc.」（真機日誌抓到现场：離線 chips
/// 整串顯示，且值含逗號，萬一送進 `category=` 會被組內 OR 拆壞）。
/// 線上 facet 的 `category_name` 是乾淨的「中觀部類」，這裡提取同名單一格式，
/// 讓離線 chips 與線上詞表一致。對不上模式的退回原值 trim，不發明文。
String _cleanCategoryName(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return '';
  final match = _categoryNamePattern.firstMatch(text);
  return match?.group(1)?.trim() ?? text;
}

final _categoryNamePattern = RegExp(r'^\d+\s+(\S+?部類)');

/// `T0001` → `T`、`TX0001` → `TX`（兩字母藏代碼優先，否則取首字母）。
String _canonCodeOfWork(String work) {
  final match = RegExp(r'^([A-Za-z]+)').matchAsPrefix(work);
  final code = match?.group(1)?.toUpperCase() ?? '';
  if (code.isEmpty) return '';
  if (code.length >= 2 && canonDisplayNames.containsKey(code.substring(0, 2))) {
    return code.substring(0, 2);
  }
  return code.substring(0, 1);
}

/// API 的 `creators` 以逗號分隔（「佛陀耶舍,竺佛念」），直接拆。
List<String> splitCreatorNames(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return const [];
  final parts = text
      .split(RegExp(r'[,;、]'))
      .map((part) => part.trim())
      .where((part) => part.isNotEmpty)
      .toList();
  return parts.length <= 1 ? [text] : parts;
}

/// 把伺服端 `facet` 區塊解成精確的全域計數（CBETA 網頁端同一來源）。
///
/// 只取四個用到的維度，**跳過 `work`**（單字查詢實測 4876 項、佔回應體一大半，
/// 本 App 不用）。計數用 `docs`（命中作品數），與網頁端 chip 的口径一致。
///
/// **creator 按名字聚合**：同一個名字可能掛多個 `creator_id`（實測 q=一 有
/// 50 個同名不同人，如「法藏」= A002450(72)＋A003668(23)＋A032738(1)），
/// 逐條出 chip 會重複顯示、`putIfAbsent` 又只記第一個編號，點下去漏掉其餘
/// 命中。聚合後一個名字一顆 chip，計數求和、編號全收（套用時逗號 OR）。
FacetData? buildFacetDataFromServer(Map<String, dynamic>? facetRaw) {
  if (facetRaw == null) return null;
  final keys = currentFacetOrderKeys();
  return FacetData(
    canons: _fromServer(
      facetRaw['canon'],
      group: FacetGroup.canon,
      keys: keys,
      value: (e) => '${e['canon'] ?? ''}',
      label: (e) {
        final name = '${e['canon_name'] ?? ''}';
        return name.isEmpty ? '${e['canon'] ?? ''}' : name;
      },
    ),
    categories: _fromServer(
      facetRaw['category'],
      group: FacetGroup.category,
      keys: keys,
      value: (e) => '${e['category_name'] ?? ''}',
      label: (e) => '${e['category_name'] ?? ''}',
    ),
    dynasties: _fromServer(
      facetRaw['dynasty'],
      group: FacetGroup.dynasty,
      keys: keys,
      value: (e) => '${e['dynasty'] ?? ''}',
      label: (e) => '${e['dynasty'] ?? ''}',
    ),
    creators: _creatorsFromServer(facetRaw['creator'], keys),
    creatorIdsByName: _creatorIdsFromServer(facetRaw['creator']),
    fromServer: true,
  );
}

/// 同名 creator 條目合併：docs 求和，按固定序（推定年代）重排。
List<FacetOption> _creatorsFromServer(Object? raw, FacetOrderKeys keys) {
  if (raw is! List) return const [];
  final counts = <String, int>{};
  for (final entry in raw) {
    if (entry is! Map<String, dynamic>) continue;
    final name = '${entry['creator_name'] ?? ''}';
    if (name.isEmpty) continue;
    counts[name] =
        (counts[name] ?? 0) + ((entry['docs'] as num?)?.toInt() ?? 0);
  }
  final options = [
    for (final e in counts.entries) FacetOption(e.key, e.key, e.value),
  ];
  options.sort(
    (left, right) => compareFacetOptions(keys, FacetGroup.creator, left, right),
  );
  return options;
}

Map<String, Set<String>> _creatorIdsFromServer(Object? raw) {
  if (raw is! List) return const {};
  final map = <String, Set<String>>{};
  for (final entry in raw) {
    if (entry is! Map<String, dynamic>) continue;
    final name = '${entry['creator_name'] ?? ''}';
    final id = '${entry['creator_id'] ?? ''}';
    if (name.isEmpty || id.isEmpty) continue;
    map.putIfAbsent(name, () => <String>{}).add(id);
  }
  return map;
}

List<FacetOption> _fromServer(
  Object? raw, {
  required FacetGroup group,
  required FacetOrderKeys keys,
  required String Function(Map<String, dynamic> entry) value,
  required String Function(Map<String, dynamic> entry) label,
}) {
  if (raw is! List) return const [];
  final options = <FacetOption>[];
  for (final entry in raw) {
    if (entry is! Map<String, dynamic>) continue;
    final key = value(entry);
    if (key.isEmpty) continue;
    options.add(
      FacetOption(key, label(entry), (entry['docs'] as num?)?.toInt() ?? 0),
    );
  }
  options.sort((left, right) => compareFacetOptions(keys, group, left, right));
  return options;
}

/// 統計四個維度的命中數。O(結果數)，只在面板展開且結果變動時跑。
FacetData buildFacetData(
  List<ScriptureSearchResult> results, {
  bool useCatalog = true,
}) => AppLog.tracedSync('search.facets', () {
  final canonCounts = <String, int>{};
  final categoryCounts = <String, int>{};
  final dynastyCounts = <String, int>{};
  final creatorCounts = <String, int>{};
  final creatorIds = <String, Set<String>>{};
  for (final result in results) {
    final meta = facetMetaOf(result, useCatalog: useCatalog);
    if (meta.isEmpty) continue;
    if (meta.canon.isNotEmpty) {
      canonCounts[meta.canon] = (canonCounts[meta.canon] ?? 0) + 1;
    }
    if (meta.category.isNotEmpty) {
      categoryCounts[meta.category] = (categoryCounts[meta.category] ?? 0) + 1;
    }
    if (meta.dynasty.isNotEmpty) {
      dynastyCounts[meta.dynasty] = (dynastyCounts[meta.dynasty] ?? 0) + 1;
    }
    for (final creator in meta.creators) {
      creatorCounts[creator] = (creatorCounts[creator] ?? 0) + 1;
      final ids = meta.creatorIdsByName[creator];
      if (ids != null) {
        creatorIds.putIfAbsent(creator, () => <String>{}).addAll(ids);
      }
    }
  }
  return FacetData(
    canons: _sortedOptions(canonCounts, canonDisplayName, FacetGroup.canon),
    categories: _sortedOptions(categoryCounts, null, FacetGroup.category),
    dynasties: _sortedOptions(dynastyCounts, null, FacetGroup.dynasty),
    creators: _sortedOptions(creatorCounts, null, FacetGroup.creator),
    creatorIdsByName: creatorIds,
  );
});

/// 两份 facet 统计按维度合并：同值计数相加、新值追加、编号映射取并集。
///
/// 联网编号查询时，置顶的经目卡片不在服务器 facet 的统计口径里，chips 会
/// 出现「卡片是玄奘译，但『玄奘』chip 没算它」甚至缺项的分裂；把卡片的本地
/// 统计（`buildFacetData(pinnedCards)`）并进来，计数即「服务器全域命中 +
/// 置顶卡片」，与套用后实际看到的列表一致。排序沿用固定序（藏经/部類按目錄、
/// 朝代/作譯者按年代）；`fromServer` 以 base 为准（主体仍是伺服端精确值）。
FacetData mergeFacetCounts(FacetData base, FacetData extra) {
  if (extra.isEmpty) return base;
  if (base.isEmpty) return extra;
  final keys = currentFacetOrderKeys();
  List<FacetOption> mergedGroup(
    FacetGroup group,
    List<FacetOption> a,
    List<FacetOption> b,
  ) {
    final counts = <String, int>{};
    final labels = <String, String>{};
    for (final option in [...a, ...b]) {
      counts[option.value] = (counts[option.value] ?? 0) + option.count;
      labels.putIfAbsent(option.value, () => option.label);
    }
    final options = [
      for (final entry in counts.entries)
        FacetOption(entry.key, labels[entry.key] ?? entry.key, entry.value),
    ];
    options.sort(
      (left, right) => compareFacetOptions(keys, group, left, right),
    );
    return options;
  }

  final creatorIds = <String, Set<String>>{};
  base.creatorIdsByName.forEach(
    (name, ids) => creatorIds.putIfAbsent(name, () => <String>{}).addAll(ids),
  );
  extra.creatorIdsByName.forEach(
    (name, ids) => creatorIds.putIfAbsent(name, () => <String>{}).addAll(ids),
  );
  return FacetData(
    canons: mergedGroup(FacetGroup.canon, base.canons, extra.canons),
    categories: mergedGroup(
      FacetGroup.category,
      base.categories,
      extra.categories,
    ),
    dynasties: mergedGroup(FacetGroup.dynasty, base.dynasties, extra.dynasties),
    creators: mergedGroup(FacetGroup.creator, base.creators, extra.creators),
    creatorIdsByName: creatorIds,
    fromServer: base.fromServer,
  );
}

List<FacetOption> _sortedOptions(
  Map<String, int> counts,
  String Function(String value)? labelOf,
  FacetGroup group,
) {
  if (counts.isEmpty) return const [];
  final keys = currentFacetOrderKeys();
  final options = [
    for (final entry in counts.entries)
      FacetOption(
        entry.key,
        labelOf == null ? entry.key : labelOf(entry.key),
        entry.value,
      ),
  ];
  options.sort((left, right) => compareFacetOptions(keys, group, left, right));
  return options;
}

/// 離線聯動剪枝的倒排索引：組 → 值 → 命中下標清單（按 results 順序追加）。
///
/// 建一次 O(n)，由 home_page 按 results 身分快取；點選後重算候選只要走
/// 一遍 posting 清單（4800 部約 2.1 萬個 int），亞毫秒級，掃描發布幀不受
/// 影響。記憶體 ≈ 條目數 × 4B ＋ Map 攤銷（幾百 KB），`_resetFacetState`
/// 與結果集更換時重建。
class FacetIndex {
  const FacetIndex(this.count, this.postings, this.creatorIdsByName);

  /// 參與統計的結果數（下標 0..count-1；缺 metadata 的筆不進任何 posting，
  /// 但計入全集）。
  final int count;
  final Map<FacetGroup, Map<String, List<int>>> postings;
  final Map<String, Set<String>> creatorIdsByName;
}

/// 建離線分面倒排索引（含作者 name→A 編號映射）。
FacetIndex buildFacetIndex(List<ScriptureSearchResult> results) =>
    AppLog.tracedSync('search.facets', () {
      final postings = <FacetGroup, Map<String, List<int>>>{
        for (final group in FacetGroup.values) group: <String, List<int>>{},
      };
      final creatorIds = <String, Set<String>>{};
      for (var i = 0; i < results.length; i++) {
        final meta = facetMetaOf(results[i]);
        if (meta.canon.isNotEmpty) {
          postings[FacetGroup.canon]!.putIfAbsent(meta.canon, () => []).add(i);
        }
        if (meta.category.isNotEmpty) {
          postings[FacetGroup.category]!
              .putIfAbsent(meta.category, () => [])
              .add(i);
        }
        if (meta.dynasty.isNotEmpty) {
          postings[FacetGroup.dynasty]!
              .putIfAbsent(meta.dynasty, () => [])
              .add(i);
        }
        for (final creator in meta.creators) {
          postings[FacetGroup.creator]!.putIfAbsent(creator, () => []).add(i);
          final ids = meta.creatorIdsByName[creator];
          if (ids != null) {
            creatorIds.putIfAbsent(creator, () => <String>{}).addAll(ids);
          }
        }
      }
      return FacetIndex(results.length, postings, creatorIds);
    });

/// 聯動剪枝的產出：候選集 + 全部已選條件一起套用後的命中數。
class FacetContextResult {
  const FacetContextResult(this.data, this.matchedCount);

  final FacetData data;

  /// 實際要渲染的清單長度（含自身組的完整 AND 交集）。
  final int matchedCount;
}

/// 依目前選取算「聯動剪枝後」的候選集（自排除式，主流搜索面板口径）。
///
/// 組 G 的候選＝套用「除 G 以外所有已選條件」後仍有命中的值，括號計數是
/// 該上下文下的命中數（未選任何條件時即全集，與 `buildFacetData` 同口径）。
/// 每個組都保留自己的已選值——所以選了「大正藏」後藏經組不會塌縮掉 X，
/// 還能加選組成組內 OR；其他組則被剪到與大正藏有交集的值。
///
/// 已選但在上下文裡 0 命中的值**保留並計 0**（面板灰顯 (0)），再點一次
/// 取消；靜默移除會讓選項憑空消失、結果空白卻不知原因。
FacetContextResult computeFacetDataContext(
  FacetIndex index,
  FacetSelection selection,
) {
  final keys = currentFacetOrderKeys();
  final options = <FacetGroup, List<FacetOption>>{};
  for (final group in FacetGroup.values) {
    // 自排除：算 G 組候選時無視 G 自己的選取。
    final ctx = _contextOf(index, selection, group);
    final picked = selection.valuesOf(group);
    final list = <FacetOption>[];
    index.postings[group]!.forEach((value, indices) {
      // ctx==null＝沒有其他條件限制，計數直接是 posting 長度，不必掃。
      var count = 0;
      if (ctx == null) {
        count = indices.length;
      } else {
        for (final i in indices) {
          if (ctx.contains(i)) count++;
        }
      }
      if (count > 0 || picked.contains(value)) {
        list.add(FacetOption(value, _facetValueLabel(group, value), count));
      }
    });
    list.sort((left, right) => compareFacetOptions(keys, group, left, right));
    options[group] = list;
  }
  final fullCtx = _contextOf(index, selection, null);
  return FacetContextResult(
    FacetData(
      canons: options[FacetGroup.canon]!,
      categories: options[FacetGroup.category]!,
      dynasties: options[FacetGroup.dynasty]!,
      creators: options[FacetGroup.creator]!,
      creatorIdsByName: index.creatorIdsByName,
    ),
    fullCtx == null ? index.count : fullCtx.length,
  );
}

String _facetValueLabel(FacetGroup group, String value) =>
    group == FacetGroup.canon ? canonDisplayName(value) : value;

/// 除 [exclude] 外各組已選條件的下標交集（組內併集＝OR、組間交集＝AND）；
/// 沒有任何限制時回 null（＝全集，呼叫端省掉逐個判定的開銷）。
Set<int>? _contextOf(
  FacetIndex index,
  FacetSelection selection,
  FacetGroup? exclude,
) {
  Set<int>? ctx;
  for (final group in FacetGroup.values) {
    if (group == exclude) continue;
    final picked = selection.valuesOf(group);
    if (picked.isEmpty) continue;
    final hits = <int>{};
    final table = index.postings[group]!;
    for (final value in picked) {
      final list = table[value];
      if (list != null) hits.addAll(list);
    }
    ctx = ctx == null ? hits : ctx.intersection(hits);
    if (ctx.isEmpty) return const <int>{};
  }
  return ctx;
}

/// 依選取過濾結果。組內 OR、組間 AND；某組沒選就不參與判斷。
///
/// 選取為空時**原樣回傳同一個 list 實例**，讓呼叫端的 `identical` 快取命中。
/// 過濾後的列表只複製指針，結果物件不動，卡片快取仍按 workKey 復用。
List<ScriptureSearchResult> applyFacetSelection(
  List<ScriptureSearchResult> results,
  FacetSelection selection, {
  bool useCatalog = true,
}) {
  if (selection.isEmpty) return results;
  return AppLog.tracedSync('search.facetFilter', () {
    final filtered = <ScriptureSearchResult>[];
    for (final result in results) {
      if (_matches(facetMetaOf(result, useCatalog: useCatalog), selection)) {
        filtered.add(result);
      }
    }
    return filtered;
  });
}

bool _matches(FacetMeta meta, FacetSelection selection) {
  if (selection.canons.isNotEmpty && !selection.canons.contains(meta.canon)) {
    return false;
  }
  if (selection.categories.isNotEmpty &&
      !selection.categories.contains(meta.category)) {
    return false;
  }
  if (selection.dynasties.isNotEmpty &&
      !selection.dynasties.contains(meta.dynasty)) {
    return false;
  }
  if (selection.creators.isNotEmpty &&
      !meta.creators.any(selection.creators.contains)) {
    return false;
  }
  return true;
}

/// 測試用：清掉經目派生的索引快取，避免案例間互相污染。
void debugResetFacetCaches() {
  _catalogIndex = _CatalogFacetIndex();
}

/// 依經目建一組「chip 排序鍵」查表（藏經/部類名次、朝代年、作者推定年）。
/// 經目未載入時各表為空＝全部同鍵，退回計數/名稱序，不會報錯。
class FacetOrderKeys {
  const FacetOrderKeys({
    this.canonRank = const {},
    this.categoryRank = const {},
    this.dynastyYear = const {},
    this.creatorYear = const {},
  });

  final Map<String, int> canonRank;
  final Map<String, int> categoryRank;
  final Map<String, int> dynastyYear;
  final Map<String, int> creatorYear;

  /// 該組值的排序鍵（越小越前）；查不到給一个大數墊底。
  int rank(FacetGroup group, String value) => switch (group) {
    FacetGroup.canon => canonRank[value] ?? 0x7FFFFFFF,
    FacetGroup.category => categoryRank[value] ?? 0x7FFFFFFF,
    FacetGroup.dynasty => dynastyYear[value] ?? 0x7FFFFFFF,
    FacetGroup.creator => creatorYear[value] ?? 0x7FFFFFFF,
  };
}

/// 從全域 CatalogCache 讀當前經目，組出排序鍵。四個維度都改成**固定序**
/// （藏經/部類按目錄、朝代/作譯者按年代從老到新），不再按命中數降序。
/// 每次呼叫都現取經目引用（載入後自然生效）；查表本身在 `_CatalogFacetIndex`
/// 內按身分快取，重複呼叫便宜。
FacetOrderKeys currentFacetOrderKeys() {
  final cache = CatalogCache.instance;
  final dynasties = cache.dynasties;
  return FacetOrderKeys(
    canonRank: _catalogIndex.canonRank(cache.cbetaTree),
    categoryRank: _catalogIndex.categoryRank(cache.cbetaTree),
    dynastyYear: _catalogIndex.dynastyYear(dynasties),
    creatorYear: _catalogIndex.creatorYear(cache.creators, dynasties),
  );
}

/// 兩顆 chip 的固定序比較：先比排序鍵，同鍵再按計數降序、名稱升序兜底。
/// `keys` 為 null 時退回純計數降序（無經目可參考的極端情況）。
int compareFacetOptions(
  FacetOrderKeys? keys,
  FacetGroup group,
  FacetOption a,
  FacetOption b,
) {
  if (keys != null) {
    final byRank = keys
        .rank(group, a.value)
        .compareTo(keys.rank(group, b.value));
    if (byRank != 0) return byRank;
  }
  final byCount = b.count.compareTo(a.count);
  if (byCount != 0) return byCount;
  return a.label.compareTo(b.label);
}

/// 結果對應的 work id（優先 `workId`，退回首個 passage 的 work）。
String resultWorkIdOf(ScriptureSearchResult result) {
  if (result.workId.isNotEmpty) return result.workId;
  final work = result.passages.isEmpty
      ? ''
      : (result.passages.first.work ?? '');
  return work;
}

/// 按 `sort` 對本地結果列表排序，回傳**新列表**（不改傳入）。
///
/// - `none` 或元素 <2 直接回傳原清單（同一實例，讓上層 identity 快取照常命中）。
/// - 年代：有年代的按起始年排（升/降），**無年代者不受升/降影響、恆排末尾**；
/// - 命中：按 `hitCount` 升/降。
/// 兩者同值時都維持原序（用帶索引的裝飾子做穩定排序——Dart 的 `List.sort`
/// 不稳定，不兜底會導致同朝代/同命中數的經每次翻頁亂跳）。
List<ScriptureSearchResult> applyResultSort(
  List<ScriptureSearchResult> input,
  ResultSort sort,
  Map<String, int> eraYearByWork,
) {
  if (sort == ResultSort.none || input.length < 2) return input;
  final decorated = [
    for (var i = 0; i < input.length; i++) (index: i, result: input[i]),
  ];
  final ascending = sort == ResultSort.eraAsc || sort == ResultSort.hitsAsc;
  final byEra = sort == ResultSort.eraAsc || sort == ResultSort.eraDesc;
  int compare(
    ({int index, ScriptureSearchResult result}) a,
    ({int index, ScriptureSearchResult result}) b,
  ) {
    if (byEra) {
      final ya = eraYearByWork[resultWorkIdOf(a.result)];
      final yb = eraYearByWork[resultWorkIdOf(b.result)];
      // 無年代先分組墊底（升/降都放最後），有年代的組內再比年份。
      if (ya == null && yb == null) return a.index.compareTo(b.index);
      if (ya == null) return 1;
      if (yb == null) return -1;
      final byYear = ascending ? ya.compareTo(yb) : yb.compareTo(ya);
      if (byYear != 0) return byYear;
    } else {
      final byHits = ascending
          ? a.result.hitCount.compareTo(b.result.hitCount)
          : b.result.hitCount.compareTo(a.result.hitCount);
      if (byHits != 0) return byHits;
    }
    return a.index.compareTo(b.index);
  }

  decorated.sort(compare);
  return [for (final d in decorated) d.result];
}
