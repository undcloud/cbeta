import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;

import '../common/app_log.dart';
import '../common/cbeta_linehead.dart';

@immutable
class CatalogNode {
  const CatalogNode({
    required this.label,
    required this.query,
    this.children = const [],
    this.works = const [],
    this.totalWorks,
  });

  final String label;
  final String query;
  final List<CatalogNode> children;
  final List<CatalogWork> works;

  /// 子樹中不重複的經文數量；未提供時即時計算。
  final int? totalWorks;

  int get workCount => totalWorks ?? collectWorkIds().length;

  Iterable<String> collectWorkIds() sync* {
    for (final work in works) {
      yield work.work;
    }
    for (final child in children) {
      yield* child.collectWorkIds();
    }
  }
}

@immutable
class CatalogWork {
  const CatalogWork({
    required this.work,
    required this.label,
    this.title = '',
    this.creators = '',
    this.file = '',
    this.juanStart,
    this.juans = const [],
  });

  final String work;
  final String label;
  final String title;
  final String creators;
  final String file;
  final int? juanStart;
  final List<String> juans;

  int get totalJuans => juans.isNotEmpty
      ? juans.length
      : (juanStart == null ? 1 : (juanStart! < 1 ? 1 : juanStart!));

  Map<String, dynamic> toItemMap() {
    final displayTitle = title.isNotEmpty
        ? title
        : label.replaceFirst(RegExp('^${RegExp.escape(work)}\\s+'), '');
    return {
      'work': work,
      'label': label,
      'title': displayTitle,
      'byline': creators,
      'creators': creators,
      'file': file,
      'juan': totalJuans,
      'juan_start': juanStart ?? 1,
      if (juans.isNotEmpty) 'juans': juans,
    };
  }
}

@immutable
class AllWorksEntry {
  const AllWorksEntry({
    required this.work,
    required this.title,
    required this.juans,
    this.creators = '',
    this.category = '',
    this.file = '',
  });

  final String work;
  final String title;
  final List<String> juans;
  final String creators;
  final String category;
  final String file;
}

@immutable
class CreatorEntry {
  const CreatorEntry({
    required this.id,
    required this.name,
    this.aliases = const [],
    this.works = const [],
    this.strokeGroup = '',
  });

  final String id;
  final String name;
  final List<String> aliases;
  final List<CreatorWork> works;
  final String strokeGroup;
}

@immutable
class CreatorWork {
  const CreatorWork({
    required this.work,
    required this.label,
    this.title = '',
    this.creators = '',
    this.file = '',
    this.juanStart,
    this.juan,
  });

  final String work;
  final String label;
  final String title;
  final String creators;
  final String file;
  final int? juanStart;
  final int? juan;

  Map<String, dynamic> toMap() => {
    'work': work,
    'label': label,
    'title': title,
    'byline': creators,
    'creators': creators,
    'file': file,
    'juan': juan ?? juanStart,
    'juan_start': juanStart,
  };
}

@immutable
class DynastyEntry {
  const DynastyEntry({
    required this.name,
    required this.start,
    required this.end,
    this.works = const [],
    this.period,
  });

  final String name;
  final String start;
  final String end;
  final List<DynastyWork> works;
  final String? period;

  Map<String, dynamic> toMap() => {
    'name': name,
    'start': start,
    'end': end,
    if (period != null && period!.isNotEmpty) 'period': period,
    'count': '${works.length}',
    'works': works.map((w) => w.toMap()).toList(),
  };
}

@immutable
class DynastyWork {
  const DynastyWork({
    required this.work,
    required this.label,
    this.title = '',
    this.byline = '',
    this.file = '',
    this.juan,
  });

  final String work;
  final String label;
  final String title;
  final String byline;
  final String file;
  final int? juan;

  Map<String, dynamic> toMap() => {
    'work': work,
    'label': label,
    'title': title,
    'byline': byline,
    'file': file,
    'juan': juan,
  };
}

class _WorkMeta {
  _WorkMeta({required this.work, required this.label, required this.title});

  final String work;
  final String label;
  String title;
  String creators = '';
  int? juan;
}

/// 一份經目檔的兩個來源位元組（本地已下載覆蓋／安裝包 asset）。
/// 在主 isolate 非同步讀好後一起送進 worker，由 [_decodeCatalogSource]
/// 決定優先級與損壞回退。
typedef _CatalogSource = ({Uint8List? local, Uint8List? asset});

/// [_buildCatalogPayload] 的產出。全部欄位都是可跨 isolate 傳送的純資料
/// （@immutable 節點樹＋Map/List/String），worker 回傳時整份深拷貝一次。
class _CatalogPayload {
  const _CatalogPayload({
    required this.cbetaTree,
    required this.origTree,
    required this.allWorks,
    required this.workFiles,
    required this.creators,
    required this.dynasties,
    required this.workDepartments,
    required this.workOrder,
  });

  final CatalogNode cbetaTree;
  final CatalogNode origTree;
  final Map<String, AllWorksEntry> allWorks;
  final Map<String, String> workFiles;
  final Map<String, CreatorEntry> creators;
  final List<DynastyEntry> dynasties;
  final Map<String, String> workDepartments;
  final Map<String, int> workOrder;
}

/// 經目解析是否可以交給背景 isolate。
///
/// 沿用 `parse_runner.dart`/`offline_scan.dart` 的既有約定：`flutter test`
/// 的 fake-async 綁定不會推進真實 isolate 的回覆（直接上 `compute` 時實測
/// 掛 11 個 widget 測試），網頁版也沒必要；兩種情況都在主 isolate 直接跑
/// 同一份 [_buildCatalogPayload]，行為完全一致。
bool catalogSupportsIsolate() =>
    catalogIsolateOverride ??
    (!kIsWeb && !Platform.environment.containsKey('FLUTTER_TEST'));

@visibleForTesting
bool? catalogIsolateOverride;

/// 判斷 [query] 是否為 [title] 的保序子序列：查詢的每個字都按出現順序在
/// 標題中找到即命中，允許中間隔字（如「地藏經」命中「地藏菩薩本願經」）。
///
/// 用 runes 逐字比較而非字串索引，避免「𡨋」這類增補平面字被 surrogate pair
/// 拆壞。呼叫端傳入前應已 lowercase 歸一。空 query 由呼叫端自行擋掉。
bool isOrderedSubsequence(String title, String query) {
  if (query.isEmpty) return true;
  final needle = query.runes.toList();
  var i = 0;
  for (final rune in title.runes) {
    if (rune == needle[i]) {
      i++;
      if (i == needle.length) return true;
    }
  }
  return false;
}

/// Rune-safe string helpers for catalog titles containing supplementary-plane
/// characters such as 𡨋. Dart String is UTF-16, so substring-based matching
/// can split the character even though the character itself is complete.
bool runeEquals(String left, String right) {
  final leftRunes = left.runes.toList();
  final rightRunes = right.runes.toList();
  if (leftRunes.length != rightRunes.length) return false;
  for (var i = 0; i < leftRunes.length; i++) {
    if (leftRunes[i] != rightRunes[i]) return false;
  }
  return true;
}

bool runeStartsWith(String text, String prefix) {
  if (prefix.isEmpty) return true;
  final textRunes = text.runes.toList();
  final prefixRunes = prefix.runes.toList();
  if (prefixRunes.length > textRunes.length) return false;
  for (var i = 0; i < prefixRunes.length; i++) {
    if (textRunes[i] != prefixRunes[i]) return false;
  }
  return true;
}

bool runeContains(String text, String needle) {
  if (needle.isEmpty) return true;
  final textRunes = text.runes.toList();
  final needleRunes = needle.runes.toList();
  if (needleRunes.length > textRunes.length) return false;
  for (var start = 0; start <= textRunes.length - needleRunes.length; start++) {
    var matches = true;
    for (var i = 0; i < needleRunes.length; i++) {
      if (textRunes[start + i] != needleRunes[i]) {
        matches = false;
        break;
      }
    }
    if (matches) return true;
  }
  return false;
}

/// 優先本地已下載的版本，解碼失敗或為空時退回安裝包內的資產。
///
/// 「本地檔損壞」的判定依據是解碼結果，所以這個判定跟著解碼一起放進
/// worker；主 isolate 的 `_readCatalogSource` 只負責把兩份位元組讀出來。
List<Map<String, dynamic>> _decodeCatalogSource(_CatalogSource source) {
  final local = source.local;
  if (local != null) {
    final list = _decodeCatalogBytes(local);
    if (list != null && list.isNotEmpty) return list;
  }
  final asset = source.asset;
  if (asset == null) return const [];
  return _decodeCatalogBytes(asset) ?? const [];
}

/// 背景 isolate 入口：五份經目原始位元組 → 完整資料結構。
///
/// 頂層函式才能傳給 [compute]。內容就是原本 `CatalogCache._load()` 除位元組
/// 讀取之外的全部同步邏輯（jsonDecode×5 → metas → 兩棵目錄樹 → 年代/作譯者
/// 表 → 部類/名次/allWorks），語義不變；只是產出改為可傳送的
/// [_CatalogPayload]。`_WorkMeta` 是可變類別但只在本函式內存活，不會離開
/// worker。builder 群都已是 static，可直接以 `CatalogCache._xxx` 呼叫。
_CatalogPayload _buildCatalogPayload(List<_CatalogSource> sources) {
  final raws = [for (final source in sources) _decodeCatalogSource(source)];
  final categoryRaw = raws[0];
  final volumeRaw = raws[1];
  final creatorsRaw = raws[2];
  final dynastiesRaw = raws[3];
  final workFilesRaw = raws[4];

  final workFiles = <String, String>{
    if (workFilesRaw.isNotEmpty)
      for (final entry in workFilesRaw.first.entries)
        if (entry.value is String)
          entry.key: canonicalCbetaFilePrefix(entry.value as String),
  };

  final metas = <String, _WorkMeta>{};
  CatalogCache._collectWorkMeta(categoryRaw, metas);
  CatalogCache._collectWorkMeta(volumeRaw, metas);
  CatalogCache._collectWorkMeta(creatorsRaw, metas);
  CatalogCache._collectWorkMeta(dynastiesRaw, metas);

  final cbetaTree = CatalogCache._buildScopeTree(
    categoryRaw,
    rootQuery: 'CBETA',
    metas: metas,
  );
  final origTree = CatalogCache._buildScopeTree(
    volumeRaw,
    rootQuery: 'orig',
    metas: metas,
  );
  final dynasties = CatalogCache._buildDynasties(dynastiesRaw, metas);
  final creators = CatalogCache._buildCreators(creatorsRaw, metas);

  final workDepartments = <String, String>{};
  for (final department in cbetaTree.children) {
    final label = department.label;
    for (final work in department.collectWorkIds()) {
      workDepartments.putIfAbsent(work, () => label);
    }
  }

  // CBETA 藏→部→經 的 canonical 順序：整棵 category.json 目錄樹的葉子
  // 遍歷序（T 開頭 → X → 其他藏）。離線正文結果用它排序，才會和線上
  // API（服務端已按此順序返回）一致；見 OfflineScanSession.workOrder。
  final workOrder = <String, int>{};
  var rank = 0;
  for (final work in cbetaTree.collectWorkIds()) {
    workOrder.putIfAbsent(work, () => rank++);
  }

  final allWorks = {
    for (final meta in metas.values)
      meta.work: AllWorksEntry(
        work: meta.work,
        title: meta.title,
        juans: CatalogCache._juanList(meta.juan),
        creators: meta.creators,
        category: workDepartments[meta.work] ?? '',
        file: workFiles[meta.work] ?? '',
      ),
  };

  return _CatalogPayload(
    cbetaTree: cbetaTree,
    origTree: origTree,
    allWorks: allWorks,
    workFiles: workFiles,
    creators: creators,
    dynasties: dynasties,
    workDepartments: workDepartments,
    workOrder: workOrder,
  );
}

/// 解碼一份經目 JSON，回傳統一後的根清單。
/// 頂層函式才能傳給 [compute]；回傳 null 表示格式不對或解析失敗。
List<Map<String, dynamic>>? _decodeCatalogBytes(Uint8List bytes) {
  try {
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is Map<String, dynamic>) return [decoded];
    if (decoded is List) {
      return decoded.whereType<Map<String, dynamic>>().toList();
    }
    return null;
  } catch (_) {
    return null;
  }
}

class CatalogCache extends ChangeNotifier {
  CatalogCache._();

  static final CatalogCache instance = CatalogCache._();

  /// 經目更新後，下載檔案會放在應用程式支援目錄；由 App 啟動時注入讀取器。
  /// 測試未注入時一律使用安裝包內的資產。
  Future<Uint8List?> Function(String fileName)? localFileLoader;

  CatalogNode? _cbetaTree;
  CatalogNode? _origTree;
  Map<String, AllWorksEntry>? _allWorks;
  Map<String, String> _workFiles = {};
  Map<String, CreatorEntry>? _creators;
  List<DynastyEntry>? _dynasties;
  Map<String, String> _workDepartments = {};

  /// work → 在 CBETA 藏／部／經 目錄裡的名次（`category.json` 葉子遍历序）。
  /// 離線正文結果靠它和線上 API 的順序對齊；未收錄的作品不在表內。
  Map<String, int> _workOrder = {};
  bool _loaded = false;
  Future<void>? _loading;

  bool get isLoaded => _loaded;

  Future<void> load() => AppLog.traced('catalog.load', _loadImpl);

  Future<void> _loadImpl() async {
    if (_loaded) return;
    final loading = _loading;
    if (loading != null) return loading;
    final future = _load();
    _loading = future;
    try {
      await future;
    } catch (_) {
      _loading = null;
      rethrow;
    }
  }

  /// 重新讀取經目檔（可能已被更新服務覆寫），並通知側邊欄重建目錄。
  Future<void> reload() async {
    final loading = _loading;
    if (loading != null) {
      try {
        await loading;
      } catch (_) {}
    }
    _resetState();
    await load();
    notifyListeners();
  }

  Future<void> _load() async {
    // 主 isolate 只做非同步的位元組讀取（asset／磁碟讀不佔 UI 執行緒），
    // jsonDecode ×5 與整棵目錄樹的建構交給背景 isolate——低端機實測這段
    // 同步工作 ~2.5s，是啟動後互動卡頓的主要來源（perf.log 的
    // `downloadManager took=2903ms` 与 4.8–6.4s 窗口的 buildMax 127–170ms）。
    // 測試／網頁環境退回主 isolate 內聯跑同一份 [_buildCatalogPayload]。
    final sources = await Future.wait([
      _readCatalogSource('category.json'),
      _readCatalogSource('vol.json'),
      _readCatalogSource('creators-by-strokes-with-works.json'),
      _readCatalogSource('dynasty-works.json'),
      _readCatalogSource('work_files.json'),
    ]);
    final payload = catalogSupportsIsolate()
        ? await compute(_buildCatalogPayload, sources)
        : _buildCatalogPayload(sources);
    _cbetaTree = payload.cbetaTree;
    _origTree = payload.origTree;
    _allWorks = payload.allWorks;
    _workFiles = payload.workFiles;
    _creators = payload.creators;
    _dynasties = payload.dynasties;
    _workDepartments = payload.workDepartments;
    _workOrder = payload.workOrder;
    _loaded = true;
    _loading = null;
  }

  CatalogNode? get cbetaTree => _cbetaTree;
  CatalogNode? get origTree => _origTree;

  AllWorksEntry? lookupWork(String workId) => _allWorks?[workId];

  List<AllWorksEntry> get allWorks => _allWorks?.values.toList() ?? const [];

  /// work → CBETA 藏／部／經 目錄名次（越小越靠前，T 系列在 X 与藏外之前）。
  ///
  /// 供應給離線正文搜尋排序：離線是並行分段掃描，命中序不等於作品序，必須
  /// 自己排；用這張表和線上 `/stable/search/all_in_one` 的返回順序對齊。
  /// 未載入經目時回空表（呼叫端退回字串序）。
  Map<String, int> get workOrder => _workOrder;

  /// 以本地內建的完整經目搜尋作品編號、經名與作譯者。
  List<Map<String, dynamic>> searchWorks(String rawQuery, {int limit = 200}) {
    final query = rawQuery.trim().toLowerCase();
    final works = _allWorks;
    if (query.isEmpty || works == null) return const [];
    final matches = <(int, AllWorksEntry)>[];
    for (final entry in works.values) {
      final workId = entry.work.toLowerCase();
      final title = entry.title.toLowerCase();
      // 經目查詢只按編號與書名匹配；作譯者／朝代有獨立的分頁入口。
      var rank = 3;
      if (runeEquals(workId, query) || runeEquals(title, query)) {
        rank = 0;
      } else if (runeStartsWith(title, query) ||
          runeStartsWith(workId, query)) {
        rank = 1;
      } else if (!runeContains(workId, query) && !runeContains(title, query)) {
        // 連續包含也沒命中時，放寬為保序子序列（rank 4）：查詢的每個字按
        // 順序出現在書名中即可，允許中間隔字，讓「地藏經」這類口語簡稱能
        // 命中《地藏菩薩本願經》。只對書名做，編號的子序列沒有意義。
        // 命中結果不做特殊排序，沿用既有 (rank, 標題) 順序；按年代排序留待後續。
        if (!isOrderedSubsequence(title, query)) continue;
        rank = 4;
      }
      matches.add((rank, entry));
    }
    matches.sort((left, right) {
      final byRank = left.$1.compareTo(right.$1);
      if (byRank != 0) return byRank;
      return left.$2.title.compareTo(right.$2.title);
    });
    return matches.take(limit).map((match) {
      final work = match.$2;
      return <String, dynamic>{
        'work': work.work,
        'label': '${work.work} ${work.title}'.trim(),
        'title': work.title,
        'byline': work.creators,
        'creators': work.creators,
        'juan': work.juans.length,
        'juan_start': 1,
        if (work.category.isNotEmpty) 'category': work.category,
        if (work.file.isNotEmpty) 'file': work.file,
      };
    }).toList();
  }

  Map<String, CreatorEntry> get creators => _creators ?? const {};

  List<DynastyEntry> get dynasties => _dynasties ?? const [];

  String? lookupWorkFile(String workId) => _workFiles[workId];

  String? departmentForWork(String workId) => _workDepartments[workId];

  Set<String> workIdsInNode(CatalogNode node) => node.collectWorkIds().toSet();

  CatalogNode? findNode(String query) {
    if (_cbetaTree == null && _origTree == null) return null;
    if (query == 'CBETA') return _cbetaTree;
    if (query == 'orig') return _origTree;
    return _findInTree(_cbetaTree, query) ?? _findInTree(_origTree, query);
  }

  CatalogNode? _findInTree(CatalogNode? root, String query) {
    if (root == null) return null;
    if (root.query == query) return root;
    for (final child in root.children) {
      final found = _findInTree(child, query);
      if (found != null) return found;
    }
    return null;
  }

  List<Map<String, dynamic>> nodeToItems(CatalogNode node) {
    final items = <Map<String, dynamic>>[];
    for (final child in node.children) {
      items.add({
        'n': child.query,
        'label': child.label,
        'count': child.workCount,
      });
    }
    for (final work in node.works) {
      items.add(work.toItemMap());
    }
    return items;
  }

  /// 讀一份經目檔的兩個來源位元組（本地覆蓋＋安裝包 asset），解碼與優先級
  /// 判定由 worker 端的 [_decodeCatalogSource] 完成。
  ///
  /// 本地檔讀失敗視同不存在（下載檔損壞時退回安裝包，不讓整個側邊欄無法
  /// 使用）；asset 讀失敗則直接抛出，和舊版 `_loadAssetJsonArray` 的語義
  /// 一致（讓 `load()` 失敗可被呼叫端感知，下次重試）。
  Future<_CatalogSource> _readCatalogSource(String fileName) async {
    Uint8List? local;
    final loader = localFileLoader;
    if (loader != null) {
      try {
        local = await loader(fileName);
      } catch (_) {
        local = null;
      }
    }
    final data = await rootBundle.load('assets/cbeta_catalog/$fileName');
    return (
      local: local,
      asset: data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    );
  }

  static String _titleOf(Map<String, dynamic> node) =>
      '${node['title'] ?? ''}'.trim();

  static String? _keyOf(Map<String, dynamic> node) {
    final key = '${node['key'] ?? ''}'.trim();
    return key.isEmpty ? null : key;
  }

  static List<Map<String, dynamic>> _childrenOf(Map<String, dynamic> node) =>
      (node['children'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .toList();

  // 經目標題只提供卷數，這裡先推定 1..N；實際卷號以下載壓縮檔為準
  // （部分作品使用原書卷次，例如標題 1 卷、壓縮檔其實是第 4 卷）。
  static List<String> _juanList(int? count) =>
      List.generate(count == null || count < 1 ? 1 : count, (i) => '${i + 1}');

  static _WorkMeta _parseWorkMeta(String key, String rawTitle) {
    var rest = rawTitle;
    if (rest.startsWith(key)) rest = rest.substring(key.length).trim();

    var creators = '';
    final bylineMatch = RegExp(r'【(.*)】\s*$').firstMatch(rest);
    if (bylineMatch != null) {
      creators = bylineMatch.group(1)!.trim();
      rest = rest.substring(0, bylineMatch.start).trim();
    }

    int? juan;
    final volumeMatch = RegExp(
      r'[\(（]\s*(\d*)\s*卷\s*[\)）]\s*$',
    ).firstMatch(rest);
    if (volumeMatch != null) {
      juan = int.tryParse(volumeMatch.group(1) ?? '');
      rest = rest.substring(0, volumeMatch.start).trim();
    }
    if (rest.isEmpty) rest = rawTitle;
    final meta = _WorkMeta(work: key, label: rawTitle, title: rest);
    meta.creators = creators;
    meta.juan = juan;
    return meta;
  }

  static void _collectWorkMeta(
    List<Map<String, dynamic>> roots,
    Map<String, _WorkMeta> metas,
  ) {
    void walk(Map<String, dynamic> node) {
      final children = _childrenOf(node);
      if (children.isNotEmpty) {
        for (final child in children) {
          walk(child);
        }
        return;
      }
      final key = _keyOf(node);
      if (key == null) return;
      final parsed = _parseWorkMeta(key, _titleOf(node));
      final existing = metas[key];
      if (existing == null) {
        metas[key] = parsed;
        return;
      }
      if (existing.creators.isEmpty && parsed.creators.isNotEmpty) {
        existing.creators = parsed.creators;
      }
      if (existing.juan == null && parsed.juan != null) {
        existing.juan = parsed.juan;
      }
      if ((existing.title.isEmpty ||
              existing.title.contains('卷)') ||
              existing.title.contains('卷）')) &&
          parsed.title.isNotEmpty) {
        existing.title = parsed.title;
      }
    }

    for (final root in roots) {
      walk(root);
    }
  }

  static String _workLabel(_WorkMeta meta, String fallback) {
    final title = meta.title.isNotEmpty ? meta.title : fallback;
    return title.startsWith(meta.work) ? title : '${meta.work} $title';
  }

  static CatalogNode _buildScopeTree(
    List<Map<String, dynamic>> roots, {
    required String rootQuery,
    required Map<String, _WorkMeta> metas,
  }) {
    final root = roots.isEmpty ? <String, dynamic>{} : roots.first;
    return _buildScopeNode(root, query: rootQuery, metas: metas);
  }

  static CatalogNode _buildScopeNode(
    Map<String, dynamic> raw, {
    required String query,
    required Map<String, _WorkMeta> metas,
  }) => _buildScopeNodeCounted(raw, query: query, metas: metas).node;

  /// 由下往上一次算出子樹的經文數（**跨層去重**）。
  ///
  /// 舊寫法在每個節點都呼叫 `child.collectWorkIds()` 重建整個 Set，等於每個
  /// 節點都把整棵子樹再走一遍（深度 4–5 層就是 4–5 倍走訪，加上大量短命的
  /// Set 與 `sync*` 生成器）。這裡改成後序：子節點回傳自己的 work 集合，父
  /// 節點只做一次聯集，每個節點只走一次。
  ///
  /// 注意**不能**改成「數量相加」：同一部經會出現在不同部類／冊別下
  /// （實測 vol.json 5949 筆葉子只有 4899 部不重複），`totalWorks` 的語義是
  /// 「子樹中不重複的經文數」，所以必須保留去重。
  static ({CatalogNode node, Set<String> workIds}) _buildScopeNodeCounted(
    Map<String, dynamic> raw, {
    required String query,
    required Map<String, _WorkMeta> metas,
  }) {
    final children = <CatalogNode>[];
    final works = <CatalogWork>[];
    final workIds = <String>{};
    final rawChildren = _childrenOf(raw);
    for (var index = 0; index < rawChildren.length; index++) {
      final child = rawChildren[index];
      final childChildren = _childrenOf(child);
      if (childChildren.isNotEmpty) {
        final built = _buildScopeNodeCounted(
          child,
          query: '$query/$index',
          metas: metas,
        );
        children.add(built.node);
        // 子樹已經去重過，這裡只需再和同層其他子樹聯集。
        workIds.addAll(built.workIds);
        continue;
      }
      final key = _keyOf(child);
      if (key == null) continue;
      final meta = metas[key] ?? _parseWorkMeta(key, _titleOf(child));
      works.add(
        CatalogWork(
          work: key,
          label: _workLabel(meta, _titleOf(child)),
          title: meta.title,
          creators: meta.creators,
          juans: _juanList(meta.juan),
          juanStart: 1,
        ),
      );
      workIds.add(key);
    }

    return (
      node: CatalogNode(
        label: _titleOf(raw),
        query: query,
        children: children,
        works: works,
        totalWorks: workIds.length,
      ),
      workIds: workIds,
    );
  }

  static List<DynastyEntry> _buildDynasties(
    List<Map<String, dynamic>> roots,
    Map<String, _WorkMeta> metas,
  ) {
    if (roots.isEmpty) return const [];
    final root = roots.first;
    final entries = <DynastyEntry>[];
    for (final raw in _childrenOf(root)) {
      final name = _keyOf(raw) ?? _titleOf(raw);
      if (name.isEmpty) continue;
      final rawTitle = _titleOf(raw);
      final rest = rawTitle.startsWith(name)
          ? rawTitle.substring(name.length).trim()
          : rawTitle;
      final range = RegExp(
        r'^(-?\d+)\s+(BCE|CE)\s*~\s*(-?\d+)\s+(BCE|CE)$',
      ).firstMatch(rest);
      final period = rest.isEmpty
          ? null
          : rest.replaceAll(RegExp(r'\s*~\s*'), '–');
      final works = <DynastyWork>[];
      for (final child in _childrenOf(raw)) {
        final work = _keyOf(child);
        if (work == null) continue;
        final meta = metas[work] ?? _parseWorkMeta(work, _titleOf(child));
        works.add(
          DynastyWork(
            work: work,
            label: _workLabel(meta, _titleOf(child)),
            title: meta.title,
            byline: meta.creators,
            juan: meta.juan,
          ),
        );
      }
      entries.add(
        DynastyEntry(
          name: name,
          start: range?.group(1) ?? '',
          end: range?.group(3) ?? '',
          period: period,
          works: works,
        ),
      );
    }
    return entries;
  }

  static Map<String, CreatorEntry> _buildCreators(
    List<Map<String, dynamic>> roots,
    Map<String, _WorkMeta> metas,
  ) {
    if (roots.isEmpty) return const {};
    final root = roots.first;
    final result = <String, CreatorEntry>{};
    for (final stroke in _childrenOf(root)) {
      final strokeTitle = _titleOf(stroke);
      final group =
          RegExp(
            r'^(\d+)劃',
          ).firstMatch(strokeTitle)?.group(0)?.replaceFirst('劃', ' 劃') ??
          (strokeTitle.contains('缺作譯者') ? '其他' : strokeTitle);
      final characters = _childrenOf(stroke);
      for (final character in characters) {
        for (final raw in _childrenOf(character)) {
          final name = _titleOf(raw);
          if (name.isEmpty) continue;
          final baseId = _keyOf(raw) ?? name;
          var id = baseId;
          var suffix = 2;
          while (result.containsKey(id)) {
            id = '$baseId#${suffix++}';
          }
          final works = <CreatorWork>[];
          for (final child in _childrenOf(raw)) {
            final work = _keyOf(child);
            if (work == null) continue;
            final meta = metas[work] ?? _parseWorkMeta(work, _titleOf(child));
            works.add(
              CreatorWork(
                work: work,
                label: _workLabel(meta, _titleOf(child)),
                title: meta.title,
                creators: meta.creators,
                juanStart: 1,
                juan: meta.juan,
              ),
            );
          }
          result[id] = CreatorEntry(
            id: id,
            name: name,
            strokeGroup: group,
            works: works,
          );
        }
      }
    }
    return result;
  }

  @visibleForTesting
  void debugLoad({
    CatalogNode? cbetaTree,
    CatalogNode? origTree,
    Map<String, AllWorksEntry>? allWorks,
    Map<String, CreatorEntry>? creators,
    List<DynastyEntry>? dynasties,
    Map<String, String>? workDepartments,
    Map<String, String>? workFiles,
    Map<String, int>? workOrder,
  }) {
    if (cbetaTree != null) _cbetaTree = cbetaTree;
    if (origTree != null) _origTree = origTree;
    if (allWorks != null) _allWorks = allWorks;
    if (creators != null) _creators = creators;
    if (dynasties != null) _dynasties = dynasties;
    if (workDepartments != null) _workDepartments = workDepartments;
    if (workFiles != null) _workFiles = workFiles;
    if (workOrder != null) _workOrder = workOrder;
    _loaded = true;
  }

  @visibleForTesting
  void debugReset() {
    _resetState();
  }

  void _resetState() {
    _cbetaTree = null;
    _origTree = null;
    _allWorks = null;
    _workFiles = {};
    _creators = null;
    _dynasties = null;
    _workDepartments = {};
    _workOrder = {};
    _loaded = false;
    _loading = null;
  }
}
