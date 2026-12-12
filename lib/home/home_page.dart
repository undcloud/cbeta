import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart' hide Text;
import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../dictionary/fodict_service.dart';
import '../scripture/cache.dart';
import '../scripture/index_update_service.dart';
import '../scripture/index_update_status.dart';
import '../scripture/models.dart';
import '../scripture/offline_scan.dart';
import '../search/candidates.dart';
import '../search/conversion.dart';
import '../search/goto.dart';
import '../search/history.dart';
import '../search/offline_preference.dart';
import '../search/passage_resolver.dart';
import '../common/app_lifecycle.dart';
import '../common/app_log.dart';
import '../common/cbeta_http_client.dart';
import '../common/perf_diagnostics.dart';
import '../common/perf_log.dart';
import '../download/catalog_cache.dart';
import '../settings/display_settings.dart';
import '../feedback/feedback_dialog.dart';
import '../app_update/app_update.dart';
import '../dictionary/dictionary_sticky_headers.dart';
import '../reader/reader_page.dart';
import '../reader/reader_store.dart';
import '../search/facet_panel.dart';
import '../search/full_text_search_page.dart';
import '../search/search_api.dart';
import '../search/search_facets.dart';
import '../search/title_only_preference.dart';
import '../settings/display_settings_ui.dart';
import '../widgets/display_text.dart';
import '../widgets/result_widgets.dart';
import '../work_picker/work_picker_page.dart';

class ScriptureSearchPage extends StatefulWidget {
  const ScriptureSearchPage({super.key, this.indexUpdateService});

  /// 測試可注入假的索引更新服務；正式路徑使用全域單例。
  final IndexUpdateService? indexUpdateService;

  @override
  State<ScriptureSearchPage> createState() => ScriptureSearchPageState();
}

class ScriptureSearchPageState extends State<ScriptureSearchPage>
    with WidgetsBindingObserver {
  final searchController = TextEditingController();
  final searchFieldAnchorKey = GlobalKey();
  final resultsScrollController = ScrollController();
  String submittedQuery = '';
  List<ScriptureSearchResult> results = const [];
  bool isLoading = false;
  bool isKeywordSearchPending = false;
  bool isCatalogSearchPending = false;
  bool isLoadingMore = false;
  bool hasMore = false;
  String? errorMessage;
  String? loadMoreError;
  String? keywordSearchError;
  String? catalogSearchError;
  bool keywordSearchSucceeded = false;
  bool catalogSearchSucceeded = false;
  List<Map<String, dynamic>> catalogSearchResults = const [];
  bool showAllCatalogResults = false;

  /// 「僅匹配經目標題」開關（篩選面板頂部勾選）。開啟時正文分區改由本地經目
  /// 命中驅動（`_titleOnlyResults`），不發全文請求、不跑離線掃描；關閉時回到
  /// 正文搜尋。見 `lib/search/feature_logic.md`。
  bool titleOnlySearch = false;

  /// 開啟開關時正文分區展示的經目命中（由 `catalogSearchResults` 轉換而來，
  /// 依 rank 0/1/3 → rank 4 排序）。與 `results`（正文）**各自保留**，切換開關
  /// 時不重發請求，即「切換前後結果緩存」。
  List<ScriptureSearchResult> _titleOnlyResults = const [];

  /// 切到經目模式時暫存的正文結果，切回時原樣還回（不重發請求、不重建掃描會話）。
  List<ScriptureSearchResult>? _keywordResultsBackup;
  int _keywordBackupNextStart = 0;
  int _keywordBackupTotalFound = 0;
  int _keywordBackupTotalTermHits = 0;
  int _keywordBackupTotalHitVolumes = 0;
  bool _keywordBackupHasMore = false;
  bool _keywordBackupOfflineActive = false;
  int _keywordBackupScannedVolumes = 0;
  int _keywordBackupTotalVolumes = 0;

  /// 經目模式下篩選是**本地即時過濾**（線上線下都即點即生效，沒有「套用」），
  /// 與離線掃描走同一條路徑。
  bool get _facetLocalFilter => offlineSearchActive || titleOnlySearch;

  List<FodictEntry> dictionarySearchResults = const [];
  bool isDictionarySearchPending = false;
  String? dictionarySearchError;
  bool showAllDictionaryResults = false;
  bool catalogSectionExpanded = true;
  bool dictionarySectionExpanded = true;
  bool keywordSectionExpanded = true;
  int nextStart = 0;
  int totalFound = 0;
  int totalTermHits = 0;
  int totalHitVolumes = 0;
  int requestToken = 0;

  void _searchLog(String message) {
    if (kDebugMode) debugPrint('SEARCH_DIAG $message');
  }

  /// build 路上同步重活的計時門檻：低於一幀預算（16.6ms）的數字沒有調查
  /// 價值，寫了反而把 perf.log 的 2MB 額度淹掉。
  static const int _slowBuildMs = 16;

  /// 超過門檻才寫一列 `phase`。`PerfDiagnostics.enabled` 是編譯期常數，
  /// 正式包（未帶旗標）整段連同 label 字串一起被 tree-shaking 移除。
  void _logSlow(String label, int elapsedMs, String detail) {
    if (!PerfDiagnostics.enabled || elapsedMs < _slowBuildMs) return;
    PerfLog.mark(label, detail: '$detail took=${elapsedMs}ms');
  }

  /// 分組結果的快取。分組本身是 O(命中數) 的列表重建,不該在每次
  /// 全頁重建時重跑;列表被換掉時再看簽名，避免每次重建都掃全部結果。
  List<ScriptureSearchResult>? _groupedResultsCache;
  List<ScriptureSearchResult> _groupedResultsSource = const [];
  String? _groupedResultsSignature;

  /// 結果篩選（facets）狀態。預設收起，收起時面板只畫一列標題、chips 樹不進
  /// build；統計與過濾都只在「面板展開」且「分組結果或選取變動」時才算，
  /// 用下面幾個欄位快取，避免掃描每 500ms 發布時反覆掃全表。
  bool _facetsExpanded = false;
  FacetSelection _facetSelection = FacetSelection.empty;
  final Map<FacetGroup, int> _facetGroupShownCounts = {};
  FacetData _facetData = FacetData.empty;
  List<ScriptureSearchResult> _facetDataSource = const [];

  /// 離線聯動剪枝的倒排索引與上下文快取：索引按 results 身分建一次
  /// （掃描發布換列表才重建），候選/計數按 `結果數|選取簽名` 快取，
  /// 點選只重算一次 posting 交集（亞毫秒）。
  FacetIndex? _facetIndex;
  List<ScriptureSearchResult>? _facetIndexSource;
  String? _facetContextKey;

  /// 聯網 chips 的顯示來源＝伺服端 `facet` 區塊解出的**全域精確**計數
  /// （CBETA 網頁端同一來源）。新搜尋與套用篩選的首頁請求都帶 `facet=1`，
  /// 「載入更多」不帶；命中快取時從快照頂回。
  ///
  /// 為 null 時（facet 還沒回來、請求失敗、或離線）面板退回
  /// `_facetData` 的本地統計近似值。
  FacetData? _serverFacet;

  /// 編號置頂卡片併入 facet 統計的快取（按「伺服器計數身分 × 卡片列表身分」）。
  FacetData? _facetMergeBase;
  List<ScriptureSearchResult>? _facetMergePinnedSource;
  FacetData? _facetMergeData;

  /// `[...pinned, ...grouped]` 的稳定身份缓存：facet 索引/统计都以列表
  /// 身份做快取键，每帧新建合并列表会让恒等判断永远失败、白白重扫。
  List<ScriptureSearchResult>? _combinedList;
  List<ScriptureSearchResult>? _combinedBodySource;
  List<ScriptureSearchResult>? _combinedPinnedSource;

  List<ScriptureSearchResult> _combinedWithPinned(
    List<ScriptureSearchResult> grouped,
    List<ScriptureSearchResult> pinned,
  ) {
    if (pinned.isEmpty) return grouped;
    if (identical(grouped, _combinedBodySource) &&
        identical(pinned, _combinedPinnedSource)) {
      return _combinedList!;
    }
    final combined = <ScriptureSearchResult>[...pinned, ...grouped];
    _combinedBodySource = grouped;
    _combinedPinnedSource = pinned;
    _combinedList = combined;
    return combined;
  }

  /// 套用篩選後的「分組結果」視圖，與 `_groupedResultsCache` 同樣按來源快取。
  List<ScriptureSearchResult>? _filteredResultsCache;
  List<ScriptureSearchResult> _filteredResultsSource = const [];
  FacetSelection _filteredResultsSelection = FacetSelection.empty;

  /// 在線篩選＝服務端全域過濾（實測 `all_in_one` 的直接欄位參數生效，
  /// 組內逗號 OR、組間 AND）：點選會重發請求，`_appliedFacetSelection` 記
  /// 目前 `results`/分頁游標實際對應的選取。
  FacetSelection _appliedFacetSelection = FacetSelection.empty;

  /// 套用篩選的獨立 token：不借用 `requestToken`（那會連帶作廢經目／字典的
  /// pending），但每次新搜尋/換模式都會 `_resetFacetState` 讓舊套用失效。
  int _facetToken = 0;

  /// 有帶篩選的請求在飛。聯網改成「暫存＋套用篩選按鈕」後，`_facetSelection`
  /// 與 `_appliedFacetSelection` 不同**不再等價於「請求在飛」**（使用者可能
  /// 只是又點了一個 chip 還沒套用），所以改用顯式旗標。
  bool _facetApplying = false;

  /// 目前 results 對應的線上快取鍵＝已套用選取的簽名（恆等式，不另存欄位）。
  String get _resultsFilterKey => _appliedFacetSelection.signature;

  FacetServerFilters get _appliedServerFilters =>
      _appliedFacetSelection.serverFilters(_creatorIdRegistry);

  /// 作譯者名 → A 編號集合的累積表。
  ///
  /// `serverFilters` 需要把選中的人名換成編號。編號主要來自伺服端 facet
  /// 區塊（一名可對應多編號，同名不同人），結果行的 `creators_with_id` 是
  /// 補充來源。篩選後新一輪 facet 可能不再包含某個已選作者，若只用本輪映射
  /// 那個維度就會靜默失效——所以發現過就合併記住，一次搜尋的生命週期內累積
  /// （`_resetFacetState` 清空）。
  final Map<String, Set<String>> _creatorIdRegistry = {};

  void _registerCreatorIds(FacetData data) {
    if (data.creatorIdsByName.isEmpty) return;
    data.creatorIdsByName.forEach(
      (name, ids) =>
          _creatorIdRegistry.putIfAbsent(name, () => <String>{}).addAll(ids),
    );
  }

  /// 面板主體（統計列後與「篩成 0 筆」兩個位置共用）。
  ///
  /// `groupedShown`＝目前實際要渲染的分組清單（離線＝本地過濾後、聯網＝
  /// results 本身），用在「符合 N 部」與範圍說明。
  ///
  /// 聯網走 CBETA 網頁的兩層流程：chips 只**暫存**選取，按「套用篩選」才
  /// 發帶參數請求（多個條件逐個點就會各打一次全域查詢，單字一次要幾秒）；
  /// 離線是本地過濾、即點即生效，不顯示套用按鈕。
  Widget _buildFacetPanel(List<ScriptureSearchResult> groupedShown) {
    final offline = offlineSearchActive;
    // 經目模式：本地全量集合，篩選即點即生效（線上線下都不要「套用」按鈕）。
    final localFilter = offline || titleOnlySearch;
    // 「符合 N 部」：離線＝本地過濾後的組數；聯網已套用篩選時 results 就是
    // 服務端全域過濾的結果，但只載入了幾頁，用伺服端回的 totalFound 才是
    // 全局數（未套用時不顯示這個數字）。
    final onlineApplied = !localFilter && _appliedFacetSelection.isNotEmpty;
    final matched = onlineApplied ? totalFound : groupedShown.length;
    return SearchFacetPanel(
      expanded: _facetsExpanded,
      data: _facetData,
      selection: _facetSelection,
      groupShownCounts: _facetGroupShownCounts,
      matchedCount: matched,
      busy: _facetApplying,
      deferApply: !localFilter,
      titleOnly: titleOnlySearch,
      titleOnlyCount: catalogSearchResults.length,
      onToggleTitleOnly: _onTitleOnlyToggled,
      appliedCount: localFilter
          ? _facetSelection.length
          : _appliedFacetSelection.length,
      canApply:
          !localFilter &&
          _facetSelection.signature != _appliedFacetSelection.signature,
      canClear: localFilter
          ? _facetSelection.isNotEmpty
          : _facetSelection.isNotEmpty || _appliedFacetSelection.isNotEmpty,
      onToggleExpanded: () {
        AppLog.op(
          _facetsExpanded ? 'facet.close' : 'facet.open',
          note: 'q=$submittedQuery',
        );
        setState(() {
          _facetsExpanded = !_facetsExpanded;
        });
      },
      onToggleValue: _onFacetValueToggled,
      onApply: _onFacetApplyPressed,
      onExpandGroup: (group) => setState(() {
        final current =
            _facetGroupShownCounts[group] ?? SearchFacetPanel.groupPreviewCount;
        _facetGroupShownCounts[group] =
            current + SearchFacetPanel.groupExpandStep;
      }),
      onCollapseGroup: (group) => setState(() {
        _facetGroupShownCounts.remove(group);
      }),
      onClear: () {
        if (localFilter) {
          setState(() {
            _facetSelection = FacetSelection.empty;
            _facetGroupShownCounts.clear();
            _filteredResultsCache = null;
          });
          return;
        }
        if (_facetSelection.isEmpty && _appliedFacetSelection.isEmpty) return;
        AppLog.op('facet.clear');
        setState(() {
          _facetSelection = FacetSelection.empty;
          _facetGroupShownCounts.clear();
          _facetApplying = true;
        });
        unawaited(_applyFacetSelection(FacetSelection.empty));
      },
    );
  }

  /// 點選篩選值。
  ///
  /// - **離線**：本地過濾即點即生效（速度很快，不需要確認按鈕）。
  /// - **聯網**：只**暫存**選取（`_facetSelection`），不動 `results`、不發請求；
  ///   要按「套用篩選」（`_onFacetApplyPressed`）才重發帶參數請求做全域過濾。
  ///   多個條件逐個點就會各打一次幾秒的全域查詢，所以改成一次套用。
  void _onFacetValueToggled(FacetGroup group, String value) {
    // note 帶 (+/-) 標記本次是選中還是取消（真機日誌裡每個值常成對出現，
    // 沒有方向就分不清是反覆切換還是重複點），並帶上實際會送出的 A 編號
    //（作者維度一名可對應多編號），日誌才能對上「點的到底是誰、伺服器收到什麼」。
    final adding = !_facetSelection.valuesOf(group).contains(value);
    final ids = group == FacetGroup.creator ? _creatorIdRegistry[value] : null;
    final suffix = ids != null && ids.isNotEmpty ? '(${ids.join("|")})' : '';
    AppLog.op(
      'facet.pick',
      note: '${group.name}=$value${adding ? "+" : "-"}$suffix',
    );
    final next = _facetSelection.toggled(group, value);
    if (_facetLocalFilter) {
      setState(() {
        _facetSelection = next;
        _filteredResultsCache = null;
      });
      return;
    }
    setState(() {
      _facetSelection = next;
    });
  }

  /// 「套用篩選」按鈕：把暫存的 `_facetSelection` 送去做服務端全域過濾。
  /// 選取與已套用相同時不重發（按鈕此時是 disabled，這裡再擋一次）。
  void _onFacetApplyPressed() {
    if (_facetApplying) return;
    if (_facetSelection.signature == _appliedFacetSelection.signature) return;
    AppLog.op('facet.apply', note: 'n=${_facetSelection.length}');
    setState(() {
      _facetApplying = true;
      keywordSearchError = null;
    });
    unawaited(_applyFacetSelection(_facetSelection));
  }

  Future<void> _applyFacetSelection(FacetSelection selection) async {
    final token = ++_facetToken;
    final query = submittedQuery;
    if (query.isEmpty) return;
    final filters = selection.serverFilters(_creatorIdRegistry);
    _searchLog(
      'facet apply q="$query" sel=${selection.signature} '
      'params=${filters.toQueryParameters()}',
    );
    PerfLog.mark(
      'search.facetApply',
      detail: 'q=$query sel=${selection.length}',
    );
    // 有快取就先頂住畫面（同字同篩選以前查過），沒有就保留舊結果轉圈。
    final cached = FullTextSearchCache.get(
      query,
      offline: false,
      filterKey: selection.signature,
    );
    if (cached != null && mounted && token == _facetToken) {
      setState(() {
        results = cached.results;
        nextStart = cached.nextStart;
        totalFound = cached.totalFound;
        totalTermHits = cached.totalTermHits;
        hasMore = cached.hasMore;
        _appliedFacetSelection = selection;
        _facetApplying = false;
        if (cached.facet != null) {
          _serverFacet = cached.facet;
          _registerCreatorIds(cached.facet!);
        }
        _filteredResultsCache = null;
        _groupedResultsCache = null;
        _groupedResultsSource = const [];
        _groupedResultsSignature = null;
        _facetDataSource = const [];
        _expandedWorkKey = null;
        _expandedJuanKey = null;
        keywordVisibleGroups = initialKeywordVisibleGroups;
        _keywordTotalGroups = 0;
        _keywordBuiltGroups = 0;
      });
      if (resultsScrollController.hasClients) {
        resultsScrollController.jumpTo(0);
      }
      return;
    }
    try {
      // 套用篩選的請求也帶 facet=1（CBETA 網頁 doFilteredSearch 同行為）：
      // 計數跟著篩選上下文更新，且候選集不會塌縮成只剩被選值。
      final batch = await _searchAllInOne(
        query,
        start: 0,
        filters: filters,
        withFacet: true,
      );
      if (!mounted || token != _facetToken) return;
      final serverFacet = buildFacetDataFromServer(batch.facetRaw);
      setState(() {
        results = batch.results;
        nextStart = batch.nextStart;
        totalFound = batch.totalFound;
        totalTermHits = batch.totalTermHits;
        hasMore = batch.hasMore;
        // 套用完成：applied＝這次送的選取（暫存可能已被使用者又改過，
        // 兩者不同是正常狀態——按鈕會重新可點，badge 只記 applied）。
        _appliedFacetSelection = selection;
        _facetApplying = false;
        // 與 CBETA 網頁同：套用後自動收合面板，直接看過濾後的結果。
        _facetsExpanded = false;
        keywordSearchError = null;
        if (serverFacet != null) {
          _serverFacet = serverFacet;
          _registerCreatorIds(serverFacet);
        }
        // 換了一批結果：分組／統計／過濾快取全部作廢，卡片按 workKey 復用。
        _filteredResultsCache = null;
        _groupedResultsCache = null;
        _groupedResultsSource = const [];
        _groupedResultsSignature = null;
        _facetDataSource = const [];
        _expandedWorkKey = null;
        _expandedJuanKey = null;
        keywordVisibleGroups = initialKeywordVisibleGroups;
        _keywordTotalGroups = 0;
        _keywordBuiltGroups = 0;
        FullTextSearchCache.remember(
          query,
          offline: false,
          results: results,
          nextStart: nextStart,
          totalFound: totalFound,
          totalTermHits: totalTermHits,
          hasMore: hasMore,
          filterKey: selection.signature,
          facet: _serverFacet,
        );
      });
      if (resultsScrollController.hasClients) {
        resultsScrollController.jumpTo(0);
      }
      PerfLog.mark(
        'search.facetApplied',
        detail: 'results=${results.length} total=$totalFound',
      );
    } catch (error) {
      _searchLog('facet apply failed: $error');
      if (!mounted || token != _facetToken) return;
      // 失敗：保留使用者的暫存選取（不抹掉），只清掉「套用中」，讓「套用篩選」
      // 按鈕重新可點、可以直接重試。已套用的舊結果與舊選取（applied）不動。
      setState(() {
        _facetApplying = false;
        keywordSearchError = isRequestTimeout(error)
            ? '篩選查詢逾時（等待超過 ${keywordSearchTimeout.inSeconds} 秒），請再按一次套用。'
            : '篩選查詢失敗：$error';
      });
    }
  }

  void _resetFacetState() {
    _facetsExpanded = false;
    _facetSelection = FacetSelection.empty;
    _facetGroupShownCounts.clear();
    _facetData = FacetData.empty;
    _facetDataSource = const [];
    _facetIndex = null;
    _facetIndexSource = null;
    _facetContextKey = null;
    _serverFacet = null;
    _facetMergeBase = null;
    _facetMergePinnedSource = null;
    _facetMergeData = null;
    _combinedList = null;
    _combinedBodySource = null;
    _combinedPinnedSource = null;
    _creatorIdRegistry.clear();
    _filteredResultsCache = null;
    _filteredResultsSource = const [];
    _filteredResultsSelection = FacetSelection.empty;
    _appliedFacetSelection = FacetSelection.empty;
    _facetApplying = false;
    _facetToken++;
  }

  /// 正文分組卡片的 widget 快取：掃描 publish 只重建「結果物件變了」的組，
  /// 其餘復用同一 widget 實例（`updateChild` 對相同實例短路，state.build
  /// 整個跳過）。key 涵蓋所有會改變卡片外觀的狀態（見
  /// `_buildKeywordContentSlivers`）。
  ///
  /// **以作品鍵索引，不是以位置索引**：掃描把每塊按段分給多個 worker，回
  /// 來的順序不是 canonical 序，`_insertOrderedWork` 因此會往有序表**中間**插
  /// 新作品，把後面每一組的位置往後挪一位。若按位置比對，插入點之後的
  /// 卡片全部判為「變了」而重建——放行 170 組時實測單幀 build 1637ms
  /// （2026-12-04 perf.log `at=search.scroll`）。按 workKey 比對則只重建
  /// 新增與內容變化的那幾組。值直接存 `WorkStickyHeader`（它的 result /
  /// isExpanded / expandedJuan 都是公開欄位，足以判斷要不要重建）。
  Map<String, WorkStickyHeader> _keywordGroupCacheByWork = {};
  String? _keywordGroupCacheKey;

  /// 離線結果快照降頻寫入：只在掃完或距上次 ≥2 秒時 remember。
  DateTime? _lastOfflineSnapshotAt;

  /// 顯示設定連續變更停止後跑一次 g1，分離排版快取與 Dart 堆。
  Timer? _settingsHeapProbeTimer;
  int _settingsHeapProbeBudget = 3;

  /// 掃完後延遲一點收尾：還 worker 池、請 scudo 收回空白頁。
  /// 日誌顯示留著池不會讓下一輪變快（瓶頸在兩萬多卷的倒排走訪），卻要多
  /// 背四個 isolate 的堆；掃完就還回去，連續搜尋的 RSS 才不會一輪輪疊高。
  static const Duration _postScanCleanupDelay = Duration(seconds: 2);

  Timer? _poolCleanupTimer;

  /// 同一輪掃描的 finished 會發布多次，收尾（purge/計時）只算第一次。
  bool _scanFinishHandled = false;

  /// 收尾偶爾會排到兩次（換字時的 late publish）；完整 GC 不便宜，
  /// 五秒內只做一次，第二次只留 purge。
  DateTime? _lastScanSweepAt;

  /// 自動載入更多但沒有任何進展時停住,避免捲動事件每幀重複觸發掃描。
  bool _scrollLoadMoreHalted = false;
  int catalogVisibleCount = 1;
  int dictionaryVisibleCount = 1;

  /// 離線連續掃描動輒累積數百卷,正文分區首屏只渲染這麼多部作品
  /// （低端機實測 20 組首建一幀 394–540ms，10 組約減半；剩餘靠捲動放行），
  /// 全部建立成 Card 會讓路由轉場的每一幀都重畫整串卡片;
  /// 捲動到底會自動再放行一頁,「載入更多結果」只在線上分批時出現。
  int keywordVisibleGroups = initialKeywordVisibleGroups;

  /// 首屏放行的正文分組數；後續每頁仍按 `resultSectionPageSize`（20）放行。
  static const int initialKeywordVisibleGroups = 10;
  int _keywordTotalGroups = 0;

  /// 正文搜尋結果中當前展開的 work key，用於實現互斥展開。
  String? _expandedWorkKey;

  /// 展開的 work 中當前打開的卷；同一時刻全畫面最多只有一部經的一卷是展開的。
  String? _expandedJuanKey;

  /// 正在做第二階段展開的作品，避免連續點擊同一部經重複解析。
  final Set<String> _expandingOfflineWorks = {};

  /// `search.scroll` 節點節流：捲動事件每幀都來，只每 2 秒標一次。
  DateTime? _lastScrollPerfAt;

  /// 主頁字典搜尋結果中當前展開的詞典 ID，用於實現互斥展開。
  final Set<String> _expandedDictionaryIds = {};

  /// 主頁字典搜尋結果中已展開的詞條（`dictionaryId:keyword`）。
  final Set<String> _expandedHomepageDictionaryEntries = {};

  List<ReaderBookmark> recentReadings = [];
  List<ReaderBookmark> homeBookmarks = [];
  List<String> recentSearches = [];
  int recentReadingsVisibleCount = initialRecentReadingsCount;
  bool showAllHomeBookmarks = false;
  bool offlineSearchActive = false;
  OfflineScanSession? offlineSearchSession;
  int offlineScannedVolumes = 0;
  int offlineTotalVolumes = 0;

  /// 索引版本落後時，離線全文搜尋不掃舊索引，改顯示更新進度並等待完成。
  bool waitingForIndexUpdate = false;

  /// 連續掃描每一塊都會更新進度;先把這些更新合併,最多每 500 毫秒才寫回
  /// state,否則掃描期間會不斷重建整個結果頁。低端機實測（2026-11-29 兩輪
  /// 複測）：300ms + 摺疊卡免算 + 卡片實例快取後，掃描中單次發布約 40ms，
  /// 疊在滑動幀上也可接受；用基礎降頻取代「滑動中暂缓發布」。
  static const Duration _offlinePublishInterval = Duration(milliseconds: 500);
  Timer? _offlinePublishTimer;
  OfflineScanProgress? _pendingOfflineProgress;
  DateTime? _lastOfflinePublishAt;

  /// 掃描中途的進度只通知正文結果分區重建。
  ///
  /// 掃描期間的全頁 setState 會連帶重建經目與字典兩個靜止分區
  /// （約 130 張卡、每張都要重排一次 Text），還要把整份 results 走一遍
  /// 簽名；把會變的那一段單獨掛在這個 notifier 上，外觀不變，
  /// 但少做那份白工（實驗 7：掃描期間 heap 穩定 190–250MB）。
  ///
  /// 卡片本身另按 workKey 復用實例（`_keywordGroupCacheByWork`），所以
  /// 每 500ms 發布一次也只重建新增／變化的幾組，不必再拆進度流。
  final ValueNotifier<int> _offlineResultsTick = ValueNotifier<int>(0);

  /// 卡片分帧泵：`keywordVisibleGroups` 是用户/捲动要求的**目标**组数，
  /// `_keywordBuiltGroups` 是当前实际 build 出去的组数；差距由 post-frame
  /// 回调每帧补 `_keywordPumpStep` 组。低端机实测一次建 10–20 张新卡单帧就
  /// 要 165–332ms（2026-12-04 日志：首屏 `at=search.firstResult` 与连续
  /// 捲动的 `search.more`），拆成每帧 2 张后单帧 ~50ms；已建卡片由 workKey
  /// 缓存复用，泵帧不重画旧卡，进度数字照旧每 500ms 刷新。
  ///
  /// 步长固定 2（用户定案）：快速甩动追不上时会有粘滞感，但换来滑动帧
  /// 不被大建卡顶爆；高端机可考虑加大步长（见 feature_logic 的讨论）。
  int _keywordBuiltGroups = 0;
  bool _keywordPumpScheduled = false;
  static const int _keywordPumpStep = 2;

  /// 排一次下一帧的补建；重复调用不会叠多个回调。
  void _scheduleKeywordPump() {
    if (_keywordPumpScheduled) return;
    _keywordPumpScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _keywordPumpScheduled = false;
      if (!mounted) return;
      _keywordBuiltGroups += _keywordPumpStep;
      _offlineResultsTick.value++;
    });
  }

  /// 聯網模式連不上伺服器時的提示；[connectionFailureHasLocal] 決定是否
  /// 提供「改用離線搜尋」。離線模式下一卷都沒有時用 [offlineVolumesMissing]。
  bool connectionFailurePrompt = false;
  bool connectionFailureHasLocal = false;
  bool offlineVolumesMissing = false;

  /// 連線已建立但伺服器算得比 5 秒久時，提供手動切離線的入口，不中止請求。
  bool serverSlowHint = false;
  Timer? _serverSlowTimer;

  bool _lastOfflineMode = false;
  bool _modeChangePending = false;
  ModalRoute<Object?>? _ownRoute;
  bool _offlineScanPausedByUser = false;
  bool _offlineScanPausedByLifecycle = false;

  /// 結果頁被上一頁（閱讀器等）完全蓋住時自動停下掃描，回到結果頁才接上。
  bool _offlineScanHaltedByOverlay = false;
  AppUpdateInfo? _availableUpdate;
  String _currentVersion = '';
  bool _autoUpdatePromptScheduled = false;
  Future<AppUpdateCheckResult>? _appUpdateCheckInFlight;
  bool _isUpdating = false;
  bool _awaitingInstallPermission = false;
  bool _installLaunched = false;
  String? _pendingInstallApkPath;
  String? _fodictBaseDir;
  Future<void>? _fodictBaseDirTask;
  SearchSelection? _pendingSearchSelection;

  /// 最近一次真正送出全文搜尋的原始輸入（用來辨認「輸入沒變的重複點擊」）。
  String _lastSubmittedRawInput = '';
  final FodictService _fodictService = FodictService();

  IndexUpdateService get _indexUpdate =>
      widget.indexUpdateService ?? indexUpdateService;

  /// 背景索引更新也使用同一個常駐池；它還在跑時拆掉 worker，下一批索引
  /// 會退回主 isolate 解析 HTML。
  void _releaseOfflineScanPool() {
    if (_indexUpdate.isActive) return;
    releaseSharedOfflineScanPool();
  }

  /// 掃描（與後續展開）都結束後延遲收一次：釋放整池，再量 RSS。
  ///
  /// 13:03 的 20 連搜（每輪展開一卷、池全程存活）收尾水位 679→1793MB
  /// （≈+58MB/輪），與拆池版本一樣；同一份內存在閱讀器蓋住結果頁、池被
  /// 釋放後 10 秒內從 2.0GB 掉到 0.86GB。增量綁在活著的 worker 上，
  /// 留池換不到斜率，所以收尾直接釋放；下一輪搜尋或展開由
  /// `sharedOfflineScanPool()` 按需重建（冷啟四個 worker 實測 ~10ms）。
  /// 索引更新正在共用這個池時不能拆，只關段正文句柄與掃描緩衝。
  void _schedulePostScanCleanup() {
    if (_poolCleanupTimer?.isActive ?? false) return;
    _poolCleanupTimer = Timer(_postScanCleanupDelay, () async {
      _poolCleanupTimer = null;
      if (!mounted) return;
      if (_expandingOfflineWorks.isNotEmpty) {
        // 展開還在跑：等它的 finally 再排一次，別把快取從正在用的 worker 抽走。
        return;
      }
      if (_indexUpdate.isActive) {
        await sharedOfflineScanPool().trimCaches();
      } else {
        _releaseOfflineScanPool();
      }
      if (!mounted) return;
      AppLog.opWithRss('scan.done');
      await _sweepScanHeap();
    });
  }

  /// 掃描結果是被換掉之後才變垃圾，而 Dart 的標記清除只在整頁都空時才
  /// 把頁還給系統：連續換字時 RSS 每輪 +50MB，直到後面大量配置觸發 GC
  /// 才一次掉回去。掃完兩秒使用者通常不在操作，這裡請 VM 收一次完整
  /// GC，再請 allocator 交還空白頁；下一輪就從同一個水位開始。
  /// release 沒有 VM service，`forceFullGc` 會直接跳過，只剩 purge。
  ///
  /// `op=iso` 必須排在 GC **之後**：GC 前量到的 used 含尚未回收的垃圾
  /// （2026-11-24 的日誌就是這種數字，worker 顯示 640–830MB，但同一輪
  /// `op=gc` 只掉 10–20MB，兩者對不上）。只有 post-GC 的 used 才是常駐集。
  Future<void> _sweepScanHeap() async {
    final now = DateTime.now();
    final last = _lastScanSweepAt;
    final repeated =
        last != null && now.difference(last) < const Duration(seconds: 5);
    if (!repeated) {
      _lastScanSweepAt = now;
      await AppLog.forceFullGc('scan.done');
    }
    if (!mounted) return;
    await AppLog.sampleIsolateHeaps(repeated ? 'scan.done.nogc' : 'scan.done');
    if (!mounted) return;
    AppLog.trimNativeMemory();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    scriptureDisplaySettings.addListener(_onDisplaySettingsChanged);
    resultsScrollController.addListener(_onResultsScroll);
    _loadHomeSections();
    _fodictBaseDirTask = _loadFodictBaseDir();
    unawaited(_checkForAppUpdate(promptIfAvailable: true));
    // 經目查詢改走本地全量目錄。這裡刻意等首帧畫完才開始：解析 4.4 MB JSON
    // 即使是 compute，也要先把 asset 讀進記憶體並搬過 isolate 邊界，搶在
    // 首帧前面只會把白屏拖長（perf.log 實測首帧因此被推到 8.6 秒之後）。
    WidgetsBinding.instance.endOfFrame.then((_) {
      if (!mounted) return;
      unawaited(CatalogCache.instance.load().catchError((_) {}));
    });
    // 離線模式要在第一次搜尋前就知道狀態；main() 已先載入，這裡再保險一次。
    _lastOfflineMode = offlineMode;
    offlineModeListenable.addListener(_onOfflineModeChanged);
    _indexUpdate.addListener(_onIndexUpdateChanged);
    unawaited(loadOfflineMode());
    // 「僅匹配經目標題」上次勾過就記住：下次搜尋直接走經目，不打全文／不掃本地。
    // 載入是非同步的，但一定在使用者輸入並送出搜尋之前完成（首幀之後）。
    unawaited(
      loadSearchTitleOnly().then((value) {
        if (!mounted || !value || titleOnlySearch) return;
        if (submittedQuery.isEmpty) {
          setState(() => titleOnlySearch = true);
        } else {
          // 極小機率：載入回來前已完成一次全文搜尋。走切換邏輯把畫面
          // 換成經目列表，別只翻旗標讓標題與結果對不上。
          _onTitleOnlyToggled();
        }
      }),
    );
  }

  void _onIndexUpdateChanged() {
    if (!mounted || !waitingForIndexUpdate) return;
    setState(() {});
  }

  void _onOfflineModeChanged() {
    if (!mounted) return;
    final changed = _lastOfflineMode != offlineMode;
    _lastOfflineMode = offlineMode;
    setState(() {});
    if (!changed || submittedQuery.isEmpty) return;
    _modeChangePending = true;
    // 閱讀器可能蓋在首頁上；等轉場結束後再重跑，避免在背景掃描整藏。
    if (!(_ownRoute?.isCurrent ?? true)) return;
    _restartKeywordSearchForMode();
  }

  void _restartKeywordSearchForMode() {
    if (submittedQuery.isEmpty) return;
    _modeChangePending = false;
    final token = ++requestToken;
    _stopOfflineScan();
    _serverSlowTimer?.cancel();
    _serverSlowTimer = null;
    // 連網／離線的 metadata 來源不同（線上自帶、離線查經目），舊選取可能
    // 一筆都對不上，換模式時一併清掉。
    _resetFacetState();
    setState(() {
      results = const [];
      keywordSearchError = null;
      loadMoreError = null;
      keywordSearchSucceeded = false;
      offlineSearchActive = false;
      offlineVolumesMissing = false;
      connectionFailurePrompt = false;
      serverSlowHint = false;
      offlineScannedVolumes = 0;
      offlineTotalVolumes = 0;
      waitingForIndexUpdate = false;
      isLoading = true;
      isKeywordSearchPending = true;
      isLoadingMore = false;
      hasMore = false;
      nextStart = 0;
      totalFound = 0;
      totalTermHits = 0;
      keywordVisibleGroups = initialKeywordVisibleGroups;
      // 上一轮的分组总数会留在这里；不重置的话 `_revealMoreKeywordGroups`
      // 的 `>= _keywordTotalGroups` 闸门对新搜索结果失效，捲到底能一路
      // 放行到超过实际组数（2026-12-04 日志 `groups=230/153`）。
      _keywordTotalGroups = 0;
      _keywordBuiltGroups = 0;
      _scrollLoadMoreHalted = false;
    });
    unawaited(_loadKeywordResults(submittedQuery, token));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (!identical(route, _ownRoute)) {
      _ownRoute?.secondaryAnimation?.removeListener(_onRouteTransitionChanged);
      _ownRoute = route;
      route?.secondaryAnimation?.addListener(_onRouteTransitionChanged);
    }
  }

  /// 上方頁面完全蓋住或移開時,轉場已經結束,這時才補上留住的掃描進度。
  void _onRouteTransitionChanged() {
    final animation = _ownRoute?.secondaryAnimation;
    if (animation == null) return;
    if (animation.status == AnimationStatus.completed) {
      // 結果頁已經看不見了：不再排下一塊，也把 worker 還給系統。
      // 留著掃描等於使用者在讀經文時主執行緒還被一批批經卷排著。
      final session = offlineSearchSession;
      if (session != null && session.scanning) {
        _offlineScanHaltedByOverlay = true;
        session.pause();
      }
      _releaseOfflineScanPool();
      return;
    }
    if (animation.status != AnimationStatus.dismissed) return;
    if (_offlineScanHaltedByOverlay) {
      _offlineScanHaltedByOverlay = false;
      final session = offlineSearchSession;
      if (session != null && !session.finished && !_offlineScanPausedByUser) {
        session.resume();
      }
    }
    if (_modeChangePending) {
      _restartKeywordSearchForMode();
      return;
    }
    if (_pendingOfflineProgress != null &&
        !(_offlinePublishTimer?.isActive ?? false)) {
      _flushOfflineScan();
    }
  }

  Future<void> _loadFodictBaseDir() async {
    try {
      final baseDir = await FodictService.defaultBaseDir();
      if (!mounted) return;
      setState(() => _fodictBaseDir = baseDir);
    } catch (_) {
      // 沒有字典目錄時仍可搜尋，只是不統計 key 命中次數。
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      // 離開前台時先暫停離線掃描,回到前台再自動接上。
      if (offlineSearchSession != null &&
          !_offlineScanPausedByUser &&
          !_offlineScanPausedByLifecycle) {
        offlineSearchSession?.pause();
        _offlineScanPausedByLifecycle = true;
      }
      return;
    }
    if (_offlineScanPausedByLifecycle) {
      _offlineScanPausedByLifecycle = false;
      final session = offlineSearchSession;
      // 回到前台但結果頁還被上一頁蓋著：維持停住，等轉場結束再說。
      final isCovered =
          _offlineScanHaltedByOverlay || !(_ownRoute?.isCurrent ?? true);
      if (session != null &&
          !session.finished &&
          !_offlineScanPausedByUser &&
          !isCovered) {
        session.resume();
        setState(() {});
      }
    }
    final apkPath = _pendingInstallApkPath;
    if (_awaitingInstallPermission) {
      _awaitingInstallPermission = false;
      if (apkPath == null) return;
      // 給予系統一點時間處理設定頁返回，再自動繼續安裝。
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 400), () async {
          if (!mounted) return;
          if (!await File(apkPath).exists()) {
            await _showUpdateError('安裝失敗', '更新檔案已不存在，請重新下載');
            return;
          }
          if (await canInstallApk()) {
            await _launchInstallerSafely(apkPath);
          } else {
            // 設定尚未生效時再次顯示權限指引。
            await _installDownloadedApk(apkPath);
          }
        }),
      );
      return;
    }
    if (_installLaunched) {
      _installLaunched = false;
      if (apkPath == null) return;
      unawaited(_promptRetryInstall(apkPath));
    }
  }

  Future<void> _promptRetryInstall(String apkPath) async {
    if (!mounted || !await File(apkPath).exists()) return;
    if (!mounted) return;
    final retry = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('安裝尚未完成'),
        content: const Text('是否再次開啟系統安裝程式？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('稍後'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('再次安裝'),
          ),
        ],
      ),
    );
    if (retry == true) {
      await _launchInstallerSafely(apkPath);
    }
  }

  Future<AppUpdateCheckResult> _checkForAppUpdate({
    bool promptIfAvailable = false,
  }) {
    final existing = _appUpdateCheckInFlight;
    if (existing != null) return existing;
    final future = _runAppUpdateCheck(promptIfAvailable: promptIfAvailable);
    _appUpdateCheckInFlight = future;
    unawaited(
      future.whenComplete(() {
        if (identical(_appUpdateCheckInFlight, future)) {
          _appUpdateCheckInFlight = null;
        }
      }),
    );
    return future;
  }

  Future<AppUpdateCheckResult> _runAppUpdateCheck({
    required bool promptIfAvailable,
  }) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return const AppUpdateCheckResult.upToDate();
    }
    try {
      final packageInfo = await PackageInfo.fromPlatform();
      final info = await fetchLatestGiteeRelease(
        preferredAbis: await deviceAbis(),
      );
      final hasUpdate =
          info != null && isNewerVersion(info.version, packageInfo.version);
      final pendingPath = hasUpdate
          ? await _restorePendingUpdateApk(info.version)
          : null;
      if (!hasUpdate) {
        await _clearPendingUpdate();
      }
      if (mounted) {
        setState(() {
          _currentVersion = packageInfo.version;
          _availableUpdate = hasUpdate ? info : null;
          _pendingInstallApkPath = pendingPath;
        });
      }
      if (hasUpdate) {
        if (promptIfAvailable) _scheduleAutoUpdatePrompt();
        return AppUpdateCheckResult.updateAvailable(info);
      }
      return const AppUpdateCheckResult.upToDate();
    } catch (_) {
      // 檢查更新失敗時保持安靜，避免影響正常使用；手動檢查會回報失敗。
      return const AppUpdateCheckResult.failed();
    }
  }

  void _scheduleAutoUpdatePrompt() {
    if (_autoUpdatePromptScheduled) return;
    _autoUpdatePromptScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      if (!await loadAutoUpdatePromptEnabled() || !mounted) return;
      final route = _ownRoute;
      if (route != null && !route.isCurrent) return;
      unawaited(_promptForAppUpdate(fromAutoPrompt: true));
    });
  }

  Future<String?> _restorePendingUpdateApk(String version) async {
    try {
      final preferences = await SharedPreferences.getInstance();
      if (preferences.getString(pendingUpdateVersionKey) != version) {
        return null;
      }
      final path = preferences.getString(pendingUpdatePathKey);
      if (path == null) return null;
      return await File(path).exists() ? path : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> _rememberPendingUpdate(String apkPath, String version) async {
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString(pendingUpdatePathKey, apkPath);
      await preferences.setString(pendingUpdateVersionKey, version);
    } catch (_) {
      // 無法記住下載位置時，本次仍可直接安裝。
    }
  }

  Future<void> _clearPendingUpdate() async {
    _pendingInstallApkPath = null;
    try {
      final preferences = await SharedPreferences.getInstance();
      final path = preferences.getString(pendingUpdatePathKey);
      await preferences.remove(pendingUpdatePathKey);
      await preferences.remove(pendingUpdateVersionKey);
      if (path != null) {
        final file = File(path);
        if (await file.exists()) await file.delete();
      }
    } catch (_) {
      // 忽略清理暫存檔失敗。
    }
  }

  Future<void> _promptForAppUpdate({bool fromAutoPrompt = false}) async {
    if (!fromAutoPrompt) AppLog.op('update.prompt');
    final info = _availableUpdate;
    if (info == null || _isUpdating || !mounted) return;
    final notes = releaseNotesForDisplay(info.releaseNotes);
    final releaseName = info.releaseName.trim();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('發現新版本 ${info.version}'),
        content: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: 480,
            maxHeight: MediaQuery.sizeOf(dialogContext).height * 0.55,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '目前版本：${_currentVersion.isEmpty ? '未知' : _currentVersion}',
                ),
                if (releaseName.isNotEmpty && releaseName != info.version) ...[
                  const SizedBox(height: 6),
                  Text(
                    releaseName,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                ],
                if (notes.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  const Text(
                    '更新內容',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 6),
                  Text(notes),
                ],
                const SizedBox(height: 14),
                const Text(
                  '將從 Gitee 下載最新 APK 並覆蓋安裝，'
                  '已下載的經文與偏好設定都會保留。',
                ),
                if (fromAutoPrompt) ...[
                  const SizedBox(height: 8),
                  const Text(
                    '取消後將不再自動提示更新，'
                    '你仍可在「介面設定」中手動檢查；'
                    '手動完成一次更新後會恢復自動提示。',
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('立即更新'),
          ),
        ],
      ),
    );
    if (confirmed != true) {
      if (fromAutoPrompt) await saveAutoUpdatePromptEnabled(false);
      return;
    }
    if (!mounted) return;
    await _performAppUpdate(info);
  }

  Future<void> _performAppUpdate(AppUpdateInfo info) async {
    if (_isUpdating || !mounted) return;
    AppLog.op('update.download');

    // 若先前已下載同一版本，直接沿用，避免重複下載。
    // 使用者主動下載更新後，恢復啟動時自動提示新版本。
    final cachedApk =
        _pendingInstallApkPath ?? await _restorePendingUpdateApk(info.version);
    if (cachedApk != null && await File(cachedApk).exists()) {
      _pendingInstallApkPath = cachedApk;
      await saveAutoUpdatePromptEnabled(true);
      await _installDownloadedApk(cachedApk);
      return;
    }

    if (!mounted) return;
    setState(() => _isUpdating = true);
    final progress = ValueNotifier<double?>(null);
    final navigator = Navigator.of(context, rootNavigator: true);
    var dialogOpen = true;
    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) =>
            UpdateProgressDialog(progress: progress, version: info.version),
      ),
    );

    final String apkPath;
    try {
      apkPath = await downloadUpdateApk(info, progress);
    } catch (error) {
      if (dialogOpen && navigator.canPop()) {
        navigator.pop();
        dialogOpen = false;
      }
      if (mounted) {
        setState(() => _isUpdating = false);
        await _showUpdateError('下載失敗', error);
      }
      return;
    }

    if (dialogOpen && navigator.canPop()) {
      navigator.pop();
      dialogOpen = false;
    }
    _pendingInstallApkPath = apkPath;
    await saveAutoUpdatePromptEnabled(true);
    await _rememberPendingUpdate(apkPath, info.version);
    if (!mounted) return;
    setState(() => _isUpdating = false);
    await _installDownloadedApk(apkPath);
  }

  Future<void> _installDownloadedApk(String apkPath) async {
    _pendingInstallApkPath = apkPath;
    if (await canInstallApk()) {
      await _launchInstallerSafely(apkPath);
      return;
    }
    if (!mounted) return;
    final action = await showDialog<InstallPermissionAction>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('需要安裝權限'),
        content: const Text(
          '系統目前未允許「Fodian」安裝應用程式。\n\n'
          '請點「前往設定」，確認設定頁上方顯示的是「Fodian」，'
          '並開啟「允許安裝未知應用程式」。\n\n'
          '如果該頁顯示 Fodian 已經允許，可選「仍然嘗試安裝」。',
        ),
        actions: [
          TextButton(
            onPressed: () =>
                Navigator.pop(dialogContext, InstallPermissionAction.cancel),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () =>
                Navigator.pop(dialogContext, InstallPermissionAction.proceed),
            child: const Text('仍然嘗試'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.pop(dialogContext, InstallPermissionAction.settings),
            child: const Text('前往設定'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    switch (action) {
      case InstallPermissionAction.settings:
        _awaitingInstallPermission = true;
        await openInstallPermissionSettings();
      case InstallPermissionAction.proceed:
        await _launchInstallerSafely(apkPath);
      case InstallPermissionAction.cancel:
      case null:
        break;
    }
  }

  Future<void> _launchInstallerSafely(String apkPath) async {
    try {
      await launchApkInstaller(apkPath);
      _installLaunched = true;
    } on InstallPermissionRequiredException catch (error) {
      if (!mounted) return;
      final openSettings = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('需要安裝權限'),
          content: Text(
            '${error.message}\n\n請在系統設定中允許「Fodian」安裝未知來源的應用程式，'
            '返回 App 後會自動繼續安裝。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('前往設定'),
            ),
          ],
        ),
      );
      if (openSettings == true) {
        _awaitingInstallPermission = true;
        await openInstallPermissionSettings();
      }
    } catch (error) {
      if (!mounted) return;
      final openSettings = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('無法啟動安裝'),
          content: Text('$error\n\n若系統不允許安裝，請開啟「安裝未知應用程式」權限後再試一次。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('前往設定'),
            ),
          ],
        ),
      );
      if (openSettings == true) {
        _awaitingInstallPermission = true;
        await openInstallPermissionSettings();
      }
    }
  }

  Future<void> _showUpdateError(String title, Object error) async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(title),
        content: Text('$error'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  void _onDisplaySettingsChanged() {
    if (mounted) setState(() {});
    if (!kDebugMode || _settingsHeapProbeBudget <= 0) return;
    _settingsHeapProbeTimer?.cancel();
    _settingsHeapProbeTimer = Timer(const Duration(seconds: 3), () {
      _settingsHeapProbeBudget--;
      unawaited(AppLog.debugHeapProfile('post-settings', purge: false));
    });
  }

  Future<void> _loadHomeSections() async {
    try {
      final history = await loadBookmarkRecords(readingHistoryKey);
      final bookmarks = await loadBookmarks();
      final searches = await loadSearchHistory();
      if (!mounted) return;
      setState(() {
        recentReadings = history;
        homeBookmarks = bookmarks;
        recentSearches = searches;
      });
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('載入閱讀記錄失敗：$error')));
    }
  }

  void _onResultsScroll() {
    if (!resultsScrollController.hasClients) return;
    // 捲動開始時標一次節點（2 秒內只標一次）：之後的 `frame` 視窗會帶
    // `at=search.scroll`，關鍵字搜尋結果「上下滑不動」時就能直接看出是
    // 這一列的 buildMax 爆掉，還是其實沒有掉幀。
    final now = DateTime.now();
    final last = _lastScrollPerfAt;
    if (last == null || now.difference(last) >= const Duration(seconds: 2)) {
      _lastScrollPerfAt = now;
      PerfLog.mark(
        'search.scroll',
        detail:
            'groups=$keywordVisibleGroups/$_keywordTotalGroups '
            'results=${results.length}',
      );
    }
    if (resultsScrollController.position.extentAfter >= 400) return;
    // 離線掃描／經目模式的結果是自己累積上來的本地完整集合，捲到底就再放行
    // 一頁作品卡片（經目模式 hasMore 恆為 false，不會誤走 loadMore）。
    if (offlineSearchActive || titleOnlySearch) {
      _revealMoreKeywordGroups();
      return;
    }
    if (_scrollLoadMoreHalted) return;
    loadMore(fromScroll: true);
  }

  void _revealMoreKeywordGroups() {
    AppLog.op('search.more');
    if (keywordVisibleGroups >= _keywordTotalGroups) return;
    // 只重建正文分區（同掃描發布那條路徑）：全頁 setState 會連帶重畫
    // 經目／字典兩個靜止分區（上百張卡），疊在慣性滑動幀上在低端機直接
    // 掉幀（perf.log `search.more` 後接 buildMax 200ms+ 的 frame 視窗）。
    keywordVisibleGroups += resultSectionPageSize;
    _offlineResultsTick.value++;
  }

  Future<void> search([String? value]) async {
    final raw = (value ?? searchController.text).trim();
    if (value != null) searchController.text = raw;
    final pending = _pendingSearchSelection;
    _pendingSearchSelection = null;
    if (pending != null && (raw == pending.rawInput || raw == pending.query)) {
      await _executeSearch(pending.rawInput, pending.query);
      return;
    }
    await _executeSearch(raw, null);
  }

  Future<void> _onSearchSelection(SearchSelection selection) async {
    final raw = selection.rawInput.trim();
    final pending = _pendingSearchSelection;
    _pendingSearchSelection = null;
    if (pending != null && (raw == pending.rawInput || raw == pending.query)) {
      await _executeSearch(pending.rawInput, pending.query);
      return;
    }
    await _executeSearch(raw, selection.query);
  }

  Future<void> _executeSearch(String rawInput, String? selectedQuery) =>
      AppLog.traced(
        'home.search',
        () => _executeSearchImpl(rawInput, selectedQuery),
      );

  Future<void> _executeSearchImpl(
    String rawInput,
    String? selectedQuery,
  ) async {
    // 輸入沒變就再點一次搜尋：全文、經目、字典三條管線會全部重跑，畫面上的結果
    // 先被清空、字典還要重解析整本，看起來就是卡好幾秒。這種點擊當沒發生過。
    if (rawInput.isNotEmpty && rawInput == _lastSubmittedRawInput) return;
    AppLog.op('search', note: offlineMode ? 'off' : 'net');
    PerfLog.mark(
      'search.submit',
      detail: 'mode=${offlineMode ? 'offline' : 'online'} q=$rawInput',
    );
    final token = ++requestToken;
    _searchLog('submit raw="$rawInput" offline=$offlineMode token=$token');
    final messenger = ScaffoldMessenger.of(context);
    FocusScope.of(context).unfocus();
    if (rawInput.isEmpty) {
      _lastSubmittedRawInput = '';
      setState(() {
        submittedQuery = '';
        results = const [];
        catalogSearchResults = const [];
        dictionarySearchResults = const [];
        isDictionarySearchPending = false;
        dictionarySearchError = null;
        showAllCatalogResults = false;
        showAllDictionaryResults = false;
        catalogSectionExpanded = true;
        dictionarySectionExpanded = true;
        keywordSectionExpanded = true;
        errorMessage = null;
        isLoading = false;
        isKeywordSearchPending = false;
        isCatalogSearchPending = false;
        hasMore = false;
        nextStart = 0;
        totalFound = 0;
        totalTermHits = 0;
        offlineVolumesMissing = false;
        connectionFailurePrompt = false;
        serverSlowHint = false;
      });
      return;
    }

    // Goto 只作用于首页关键字搜索，且必须早于简繁转换。
    if (isCbetaGotoExpression(rawInput)) {
      try {
        await _recordSearchEntry(rawInput, rawInput);
      } catch (error) {
        if (mounted) {
          messenger.showSnackBar(SnackBar(content: Text('儲存搜尋記錄失敗：$error')));
        }
      }
      if (!mounted || token != requestToken) return;
      await _openGotoSearch(rawInput, token);
      return;
    }

    var query = selectedQuery?.trim() ?? '';
    if (query.isEmpty) {
      Map<String, String> selections = const {};
      try {
        selections = await loadSearchSelections();
      } catch (_) {
        // 歷史記錄損壞時不影響搜尋。
      }
      query = await resolveSearchQuery(rawInput, selections: selections);
    }
    _searchLog(
      'resolved query="$query" source=${selectedQuery == null ? 'auto' : 'selected'}',
    );
    if (query.isEmpty) return;
    if (!mounted || token != requestToken) return;

    try {
      await _recordSearchEntry(rawInput, query);
    } catch (error) {
      if (mounted) {
        messenger.showSnackBar(SnackBar(content: Text('儲存搜尋記錄失敗：$error')));
      }
    }
    if (!mounted || token != requestToken) return;
    // 未選候選時實際查詢詞是簡繁轉換的結果，輸入框若仍留原字，看起來就像搜的是
    // 那幾個簡體字。同步成實際查詢詞，與點選候選後的行為一致。
    if (query != searchController.text) {
      searchController.value = TextEditingValue(
        text: query,
        selection: TextSelection.collapsed(offset: query.length),
      );
    }
    // 攔截重複點擊的鍵必須是框裡最終的文字，否則轉換後再點一次會重跑三條管線。
    _lastSubmittedRawInput = query;
    await _runKeywordSearch(query, token);
  }

  Future<void> _recordSearchEntry(String rawInput, String selectedQuery) async {
    await recordSearchQuery(rawInput);
    await recordSearchSelection(rawInput, selectedQuery);
    if (!mounted) return;
    setState(() {
      recentSearches = [
        rawInput,
        ...recentSearches.where(
          (savedQuery) =>
              savedQuery.trim().toLowerCase() != rawInput.toLowerCase(),
        ),
      ].take(maximumSearchHistory).toList();
    });
  }

  /// 經目編號形狀（字母+數字+尾字母，trim 後全匹配）。全部 5713 個經目編號
  /// 實測都滿足此形狀、且與 Goto 表達式零交集；這裡只判形狀不判存在性，
  /// 打錯的編號自然退化為「經目 0 命中 + 照常全文搜尋」。
  static final _workIdShapePattern = RegExp(r'^[A-Za-z]+\d+[A-Za-z]*$');

  bool _isWorkIdShaped(String query) =>
      _workIdShapePattern.hasMatch(query.trim());

  /// 佛典模式下編號查詢要置頂的經目卡片（經目模式返回空——列表本身就是經目）。
  ///
  /// 全文管線照常跑（實測正文含任一編號的卷只有 0.08%，攔截沒有意義，
  /// 半截／錯號也仍值得讓全文試一次）；這裡只做渲染層合併的資料準備：
  /// 剔除正文結果已包含的 work（正文命中幾乎必然同 work）。
  /// 返回的是**未過篩**的卡片：篩選統計要把它們併入候選集（`_facetDataFor`），
  /// 渲染時再按生效選取過濾（`_visiblePinnedCards`），與正文分組同一口徑。
  List<ScriptureSearchResult> _pinnedCatalogCards(
    List<ScriptureSearchResult> bodyGroups,
  ) {
    if (titleOnlySearch) return const [];
    if (!_isWorkIdShaped(submittedQuery)) return const [];
    if (_titleOnlyResults.isEmpty) return const [];
    final bodyWorks = {for (final r in bodyGroups) resultWorkKey(r)};
    return _titleOnlyResults
        .where((r) => r.workId.isNotEmpty && !bodyWorks.contains(r.workId))
        .toList();
  }

  /// 渲染用的置頂卡片：按當前生效的篩選選取過濾（聯網看 applied、離線/經目
  /// 看 staged），被篩掉的卡片不置頂。
  List<ScriptureSearchResult> _visiblePinnedCards(
    List<ScriptureSearchResult> pinned,
  ) {
    if (pinned.isEmpty) return pinned;
    final selection = _facetLocalFilter
        ? _facetSelection
        : _appliedFacetSelection;
    if (selection.isEmpty) return pinned;
    return applyFacetSelection(pinned, selection);
  }

  /// 經目命中列（`searchWorks` 的 map）→ 正文分區用的結果物件。
  ///
  /// 只帶標題／編號／署名，`passages` 留空＝「僅經目匹配」卡片（點擊直接開卷，
  /// 見 `_openTitleOnlyResult`）。篩選用的藏別／部類／朝代／作譯者**不在這裡填**：
  /// `facetMetaOf` 會按 `workId` 回查內建經目補齊，因此線上線下行為一致。
  List<ScriptureSearchResult> _catalogRowsToResults(
    List<Map<String, dynamic>> rows,
  ) {
    return [
      for (final row in rows)
        ScriptureSearchResult(
          title: '${row['label'] ?? row['title'] ?? ''}'.trim(),
          description: [
            if ('${row['byline'] ?? ''}'.isNotEmpty) '${row['byline']}',
            if (row['juan'] is int) '卷 ${row['juan']}',
          ].join(' · '),
          passages: const [],
          workId: catalogResultWorkId(row),
        ),
    ];
  }

  /// 切換「僅匹配經目標題」。
  ///
  /// 兩個方向都**不重發請求**：經目命中是本地即時的，正文結果切過去時先備份、
  /// 切回時原樣還回（離線掃描會話也不拆，切回繼續顯示已掃到的部分）。
  void _onTitleOnlyToggled() {
    AppLog.op('facet.titleOnly', note: titleOnlySearch ? '-' : '+');
    // 記住選擇：下次啟動／下次搜尋沿用這個模式（clearSearch／新查詢都不重置它）。
    unawaited(saveSearchTitleOnly(!titleOnlySearch));
    if (!titleOnlySearch) {
      // 正文 → 經目：暫存正文狀態，列表換成經目命中。
      _keywordResultsBackup = results;
      _keywordBackupNextStart = nextStart;
      _keywordBackupTotalFound = totalFound;
      _keywordBackupTotalTermHits = totalTermHits;
      _keywordBackupTotalHitVolumes = totalHitVolumes;
      _keywordBackupHasMore = hasMore;
      _keywordBackupOfflineActive = offlineSearchActive;
      _keywordBackupScannedVolumes = offlineScannedVolumes;
      _keywordBackupTotalVolumes = offlineTotalVolumes;
      setState(() {
        titleOnlySearch = true;
        results = _titleOnlyResults;
        totalFound = results.length;
        totalTermHits = 0;
        totalHitVolumes = 0;
        hasMore = false;
        isLoading = false;
        isKeywordSearchPending = false;
        keywordSearchError = null;
        connectionFailurePrompt = false;
        serverSlowHint = false;
        offlineVolumesMissing = false;
        // 經目列表是完整集合，不需要掃描進度條。
        offlineSearchActive = false;
        _expandedWorkKey = null;
        _expandedJuanKey = null;
        keywordVisibleGroups = initialKeywordVisibleGroups;
        _keywordBuiltGroups = 0;
        _facetSelection = FacetSelection.empty;
        _facetGroupShownCounts.clear();
        _filteredResultsCache = null;
        _facetData = FacetData.empty;
        _facetDataSource = const [];
        _facetIndex = null;
        _facetIndexSource = null;
        _facetContextKey = null;
        _groupedResultsCache = null;
        _groupedResultsSource = const [];
        _groupedResultsSignature = null;
      });
      if (resultsScrollController.hasClients) {
        resultsScrollController.jumpTo(0);
      }
      return;
    }
    // 經目 → 正文：還回切走前的結果與計數。
    final backup = _keywordResultsBackup;
    if (backup == null) {
      // 切過去之後才換了查詢詞：這一輪沒發過全文請求（經目模式跳過），
      // 此時沒有可還回的結果，改由這裡補發一次正文搜尋。
      setState(() {
        titleOnlySearch = false;
        results = const [];
        totalFound = 0;
        totalTermHits = 0;
        hasMore = false;
        isLoading = true;
        isKeywordSearchPending = true;
        offlineSearchActive = false;
        _expandedWorkKey = null;
        _expandedJuanKey = null;
        keywordVisibleGroups = initialKeywordVisibleGroups;
        _keywordBuiltGroups = 0;
        _facetSelection = FacetSelection.empty;
        _facetGroupShownCounts.clear();
        _filteredResultsCache = null;
        _facetData = FacetData.empty;
        _facetDataSource = const [];
        _facetIndex = null;
        _facetIndexSource = null;
        _facetContextKey = null;
        _groupedResultsCache = null;
        _groupedResultsSource = const [];
        _groupedResultsSignature = null;
      });
      if (resultsScrollController.hasClients) {
        resultsScrollController.jumpTo(0);
      }
      unawaited(_loadKeywordResults(submittedQuery, requestToken));
      return;
    }
    setState(() {
      titleOnlySearch = false;
      results = backup;
      nextStart = _keywordBackupNextStart;
      totalFound = _keywordBackupTotalFound;
      totalTermHits = _keywordBackupTotalTermHits;
      totalHitVolumes = _keywordBackupTotalHitVolumes;
      hasMore = _keywordBackupHasMore;
      offlineSearchActive = _keywordBackupOfflineActive;
      offlineScannedVolumes = _keywordBackupScannedVolumes;
      offlineTotalVolumes = _keywordBackupTotalVolumes;
      isLoading = false;
      _expandedWorkKey = null;
      _expandedJuanKey = null;
      keywordVisibleGroups = initialKeywordVisibleGroups;
      _keywordBuiltGroups = 0;
      _facetSelection = FacetSelection.empty;
      _facetGroupShownCounts.clear();
      _filteredResultsCache = null;
      _facetData = FacetData.empty;
      _facetDataSource = const [];
      _facetIndex = null;
      _facetIndexSource = null;
      _facetContextKey = null;
      _groupedResultsCache = null;
      _groupedResultsSource = const [];
      _groupedResultsSignature = null;
    });
    if (resultsScrollController.hasClients) {
      resultsScrollController.jumpTo(0);
    }
  }

  /// 經目模式點卡片：直接開這部經（本地已有的走本地，否則取線上首卷）。
  Future<void> _openTitleOnlyResult(ScriptureSearchResult result) async {
    AppLog.op('catalog.open');
    final work = result.workId;
    if (work.isEmpty) return;
    try {
      final passage = await resolveCatalogWorkPassage({'work': work});
      if (!mounted) return;
      await _openPassage(passage);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('無法開啟經目結果：$error')));
    }
  }

  Future<void> _runKeywordSearch(String query, int token) async {
    // 同一個字再搜一次時沿用還在跑（或已掃完）的本地掃描會話：
    // 重建會話要把兩萬多卷從頭再掃一遍，那就是重送搜尋卡住的來源。
    // 聯網模式不跑本地掃描，也就沒有會話可重用。
    final reuseOfflineScan =
        offlineMode && offlineSearchSession?.query == query;
    _searchLog(
      'keyword start query="$query" offline=$offlineMode '
      'reuse=$reuseOfflineScan token=$token',
    );
    if (!reuseOfflineScan) _stopOfflineScan();
    _serverSlowTimer?.cancel();
    _serverSlowTimer = null;
    _resetFacetState();
    setState(() {
      submittedQuery = query;
      results = const [];
      errorMessage = null;
      loadMoreError = null;
      keywordSearchError = null;
      catalogSearchError = null;
      keywordSearchSucceeded = false;
      catalogSearchSucceeded = false;
      catalogSearchResults = const [];
      showAllCatalogResults = false;
      dictionarySearchResults = const [];
      dictionarySearchError = null;
      isDictionarySearchPending = true;
      showAllDictionaryResults = false;
      _expandedHomepageDictionaryEntries.clear();
      catalogSectionExpanded = true;
      dictionarySectionExpanded = true;
      keywordSectionExpanded = true;
      offlineSearchActive = false;
      offlineVolumesMissing = false;
      connectionFailurePrompt = false;
      connectionFailureHasLocal = false;
      serverSlowHint = false;
      offlineScannedVolumes = 0;
      offlineTotalVolumes = 0;
      waitingForIndexUpdate = false;
      isLoading = true;
      isKeywordSearchPending = true;
      isCatalogSearchPending = true;
      isLoadingMore = false;
      hasMore = false;
      nextStart = 0;
      totalFound = 0;
      totalTermHits = 0;
      catalogVisibleCount = 1;
      dictionaryVisibleCount = 1;
      keywordVisibleGroups = initialKeywordVisibleGroups;
      _keywordTotalGroups = 0;
      _keywordBuiltGroups = 0;
      _scrollLoadMoreHalted = false;
      // 換了查詢詞：上一詞的經目列表與正文備份都作廢。
      _titleOnlyResults = const [];
      _keywordResultsBackup = null;
    });
    if (resultsScrollController.hasClients) {
      resultsScrollController.jumpTo(0);
    }
    if (reuseOfflineScan) {
      // 同一個字重送：既有會話的結果直接畫回去。
      _publishOfflineScan(offlineSearchSession!.current);
    }
    PerfLog.mark('search.dispatch', detail: 'reuse=$reuseOfflineScan q=$query');
    if (titleOnlySearch) {
      // 「僅匹配經目標題」開啟時不發全文請求、不跑掃描會話；
      // 正文分區由 `_loadCatalogSearchResults` 餵經目命中。
      setState(() => isKeywordSearchPending = false);
    } else {
      unawaited(_loadKeywordResults(query, token));
    }
    unawaited(_loadCatalogSearchResults(query, token));
    unawaited(_loadDictionarySearchResults(query, token));
  }

  Future<bool> _hasLocalVolumes() async {
    try {
      final refs = await scriptureVolumeStore.listRefs();
      _searchLog('local refs=${refs.length}');
      return refs.isNotEmpty;
    } catch (_) {
      // 本地清單讀不到只影響能不能提示離線替代方案，不能拖累線上搜尋。
      return false;
    }
  }

  void _scheduleServerSlowHint(int token) {
    _serverSlowTimer?.cancel();
    _serverSlowTimer = Timer(cbetaConnectTimeout, () async {
      if (!mounted || token != requestToken || offlineMode) return;
      final hasLocal = await _hasLocalVolumes();
      if (!mounted || token != requestToken || !hasLocal) return;
      setState(() => serverSlowHint = true);
    });
  }

  Future<void> _loadKeywordResults(String query, int token) async {
    _searchLog('keyword load query="$query" offline=$offlineMode');
    _serverSlowTimer?.cancel();
    _serverSlowTimer = null;
    try {
      if (kIsWeb) {
        throw Exception('CBETA 搜尋服務未開放網頁跨域存取；請使用桌面或行動版 App。');
      }
      if (offlineMode) {
        // 離線模式不發任何正文請求；一卷都沒有時直接引導下載或切回聯網。
        final hasLocal = await _hasLocalVolumes();
        _searchLog('offline hasLocalVolumes=$hasLocal');
        if (!mounted || token != requestToken) return;
        if (!hasLocal) {
          setState(() {
            offlineSearchActive = true;
            offlineVolumesMissing = true;
            connectionFailurePrompt = false;
            keywordSearchSucceeded = true;
            keywordSearchError = null;
            isLoading = false;
            results = const [];
            hasMore = false;
            nextStart = 0;
            totalFound = 0;
            totalTermHits = 0;
          });
          return;
        }
        setState(() {
          offlineVolumesMissing = false;
          connectionFailurePrompt = false;
        });
        // 索引版本落後時，舊索引的正規化規則可能與目前程式不同；先等背景
        // 重建完成再掃，期間只顯示進度，不拿過期索引回答。
        final indexUpdate = _indexUpdate;
        _searchLog(
          'offline index needsUpdate=${indexUpdate.needsUpdate} '
          'active=${indexUpdate.isActive}',
        );
        if (indexUpdate.needsUpdate) {
          await indexUpdate.startIfNeeded();
          if (!mounted || token != requestToken) return;
        }
        if (indexUpdate.isActive) {
          _stopOfflineScan();
          setState(() {
            waitingForIndexUpdate = true;
            offlineSearchActive = true;
            offlineVolumesMissing = false;
            connectionFailurePrompt = false;
            serverSlowHint = false;
            keywordSearchSucceeded = true;
            keywordSearchError = null;
            isLoading = false;
            isKeywordSearchPending = false;
            results = const [];
            hasMore = false;
            nextStart = 0;
            totalFound = 0;
            totalTermHits = 0;
            offlineScannedVolumes = 0;
            offlineTotalVolumes = 0;
          });
          await indexUpdate.waitForCompletion();
          if (!mounted || token != requestToken) return;
          setState(() => waitingForIndexUpdate = false);
          if (!offlineMode) return;
        }
        await _applyOfflineKeywordResults(query, token);
        return;
      }

      final cached = FullTextSearchCache.get(
        query,
        offline: false,
        filterKey: _resultsFilterKey,
      );
      _searchLog('online cache=${cached == null ? 0 : cached.results.length}');
      if (cached != null && mounted && token == requestToken) {
        // 同一個字再查一次時先用上次的線上結果頂住畫面,回覆後再整批取代;
        // 高频單字的 API 要等數秒,不該讓使用者對著轉圈發呆。
        setState(() {
          offlineSearchActive = false;
          offlineVolumesMissing = false;
          connectionFailurePrompt = false;
          keywordSearchSucceeded = true;
          isLoading = false;
          results = cached.results;
          nextStart = cached.nextStart;
          totalFound = cached.totalFound;
          totalTermHits = cached.totalTermHits;
          hasMore = cached.hasMore;
          // 快取快照帶著上次的伺服端精確計數，面板直接頂回，不必等 API。
          if (cached.facet != null) {
            _serverFacet = cached.facet;
            _registerCreatorIds(cached.facet!);
          }
        });
      }
      _scheduleServerSlowHint(token);
      final batch = await _searchAllInOne(
        query,
        start: 0,
        filters: _appliedServerFilters,
        withFacet: true,
      );
      _searchLog(
        'online response results=${batch.results.length} '
        'totalFound=${batch.totalFound} termHits=${batch.totalTermHits} '
        'hasMore=${batch.hasMore} facet=${batch.facetRaw != null}',
      );
      _serverSlowTimer?.cancel();
      _serverSlowTimer = null;
      if (!mounted || token != requestToken) return;
      _stopOfflineScan();
      setState(() {
        offlineSearchActive = false;
        offlineVolumesMissing = false;
        connectionFailurePrompt = false;
        serverSlowHint = false;
        keywordSearchSucceeded = true;
        results = batch.results;
        nextStart = batch.nextStart;
        totalFound = batch.totalFound;
        totalTermHits = batch.totalTermHits;
        hasMore = batch.hasMore;
        offlineScannedVolumes = 0;
        offlineTotalVolumes = 0;
        // 伺服端的全域精確計數（首搜帶 facet=1 才會回）。拿不到時保留舊值，
        // 讓面板退回本地統計而不是清空。
        final serverFacet = buildFacetDataFromServer(batch.facetRaw);
        if (serverFacet != null) {
          _serverFacet = serverFacet;
          _registerCreatorIds(serverFacet);
        }
        _facetDataSource = const [];
        FullTextSearchCache.remember(
          query,
          offline: false,
          results: results,
          nextStart: nextStart,
          totalFound: totalFound,
          totalTermHits: totalTermHits,
          hasMore: hasMore,
          filterKey: _resultsFilterKey,
          facet: _serverFacet,
        );
      });
      PerfLog.mark(
        'search.online',
        detail:
            'results=${results.length} total=$totalFound '
            'hits=$totalTermHits hasMore=$hasMore',
      );
      // 搜索結果默認全部折叠（只列經名清單），不自動展開第一部經。
    } catch (error) {
      _serverSlowTimer?.cancel();
      _serverSlowTimer = null;
      if (!mounted || token != requestToken) return;
      if (isRequestTimeout(error)) {
        _searchLog('keyword timeout after ${keywordSearchTimeout.inSeconds}s');
        // 伺服器只是慢,不代表沒有網路。聯網模式不自動切本地，只提示可手動切換。
        final hasLocal = await _hasLocalVolumes();
        if (!mounted || token != requestToken) return;
        setState(() {
          serverSlowHint = hasLocal;
          keywordSearchError =
              '全文搜尋逾時（等待超過 ${keywordSearchTimeout.inSeconds} 秒）：'
              '常用單字伺服端要跑十幾秒以上，請稍後重試或改用較長的關鍵字。';
        });
        return;
      }
      if (isNetworkFailure(error)) {
        _searchLog('keyword network failure: $error');
        // 連線失敗不自動掃本地：聯網模式的結果必須來自伺服器，由使用者決定
        // 是否切換離線模式。
        final hasLocal = await _hasLocalVolumes();
        if (!mounted || token != requestToken) return;
        setState(() {
          connectionFailurePrompt = true;
          connectionFailureHasLocal = hasLocal;
          serverSlowHint = false;
          offlineSearchActive = false;
          offlineVolumesMissing = false;
          keywordSearchSucceeded = false;
          keywordSearchError = null;
          isLoading = false;
          results = const [];
          hasMore = false;
          nextStart = 0;
          totalFound = 0;
          totalTermHits = 0;
        });
        return;
      }
      _searchLog('keyword error: $error');
      PerfLog.mark('search.error', detail: 'q=$query');
      setState(() => keywordSearchError = '全文搜尋失敗：$error');
    } finally {
      _searchLog(
        'keyword finally results=${results.length} '
        'catalog=${catalogSearchResults.length} pending=$isKeywordSearchPending '
        'loading=$isLoading error=${keywordSearchError ?? ''}',
      );
      AppLog.tickLater('search.keyword', note: 'q=$query');
      if (mounted && token == requestToken) {
        setState(() {
          isKeywordSearchPending = false;
          isLoading =
              results.isEmpty &&
              catalogSearchResults.isEmpty &&
              isCatalogSearchPending &&
              !connectionFailurePrompt &&
              !offlineVolumesMissing;
          _updateCombinedSearchError();
        });
      }
    }
  }

  Future<void> _loadCatalogSearchResults(String query, int token) async {
    final watch = Stopwatch()..start();
    _searchLog('catalog start query="$query"');
    try {
      // 經目分區完全離線回答：先用內建全量目錄的書名／編號查，查不到再看本地
      // 已儲存經卷的經名。伺服器的 toc 端點不吃 rows/start，常見字彙要回傳
      // 上千筆、七十秒左右，而且它是按朝代／譯者等元数据匹配，跟書名查詢
      // 不是同一件事（作譯者与年代在「選擇佛經」側欄有各自分頁）。
      var matches = await searchLocalCatalog(query);
      _searchLog(
        'catalog local matches=${matches.length} '
        'elapsed=${watch.elapsedMilliseconds}ms',
      );
      if (matches.isEmpty) {
        _searchLog('catalog offline fallback start');
        matches = await searchOfflineCatalog(
          query,
          // 這一圈要在主 isolate 上逐卷解析 HTML：使用者已經換了搜尋或離開頁面，
          // 就別再往下讀了，否則畫面換走了主執行緒還被排著。
          shouldAbort: () => !mounted || token != requestToken,
        );
        _searchLog(
          'catalog offline fallback matches=${matches.length} '
          'elapsed=${watch.elapsedMilliseconds}ms',
        );
      }
      if (!mounted || token != requestToken) return;
      _titleOnlyResults = _catalogRowsToResults(matches);
      setState(() {
        catalogSearchSucceeded = true;
        catalogSearchError = null;
        catalogSearchResults = matches;
        if (titleOnlySearch) {
          // 經目模式：正文分區直接展示經目命中（含點擊開卷），不混入正文結果。
          results = _titleOnlyResults;
          totalFound = results.length;
          totalTermHits = 0;
          hasMore = false;
          _groupedResultsCache = null;
          _groupedResultsSource = const [];
          _filteredResultsCache = null;
        }
        isLoading =
            results.isEmpty && matches.isEmpty && isKeywordSearchPending;
        _updateCombinedSearchError();
      });
    } finally {
      _searchLog(
        'catalog finally results=${catalogSearchResults.length} '
        'loading=$isLoading elapsed=${watch.elapsedMilliseconds}ms',
      );
      AppLog.tickLater('search.catalog', note: 'q=$query');
      // 本地查不到也要清掉 pending：部分失敗的警告與 isLoading 都要等兩個
      // pending 都結束後才會更新，卡在 true 會讓全文逾時完全不被顯示。
      if (mounted && token == requestToken) {
        setState(() {
          isCatalogSearchPending = false;
          isLoading =
              results.isEmpty &&
              catalogSearchResults.isEmpty &&
              isKeywordSearchPending;
          _updateCombinedSearchError();
        });
      }
    }
  }

  Future<void> _loadDictionarySearchResults(String query, int token) async {
    final watch = Stopwatch()..start();
    _searchLog('dictionary start query="$query"');
    try {
      await _fodictBaseDirTask;
      _searchLog(
        'dictionary baseDir ready=${_fodictBaseDir != null} '
        'elapsed=${watch.elapsedMilliseconds}ms',
      );
      if (!mounted || token != requestToken) return;
      final baseDir = _fodictBaseDir ?? '';
      final variants = <String>[];
      void add(String value) {
        final text = value.trim();
        if (text.isEmpty || variants.contains(text)) return;
        variants.add(text);
      }

      add(query);
      add(SimplifiedTraditionalConverter.toSimplified(query));
      add(SimplifiedTraditionalConverter.toTraditionalDisplay(query));

      var matches = const <FodictEntry>[];
      for (final variant in variants) {
        final found = await _fodictService.searchByKey(
          baseDir,
          variant,
          maxResults: 100,
        );
        if (found.isEmpty) continue;
        matches = found;
        break;
      }
      if (!mounted || token != requestToken) return;
      setState(() {
        dictionarySearchError = null;
        isDictionarySearchPending = false;
        dictionarySearchResults = matches;
      });
    } catch (error) {
      if (!mounted || token != requestToken) return;
      setState(() {
        dictionarySearchError = '字典搜尋失敗：$error';
        isDictionarySearchPending = false;
      });
    } finally {
      _searchLog(
        'dictionary finally results=${dictionarySearchResults.length} '
        'pending=$isDictionarySearchPending '
        'error=${dictionarySearchError ?? ''} '
        'elapsed=${watch.elapsedMilliseconds}ms',
      );
      AppLog.tickLater('search.dict', note: 'q=$query');
    }
  }

  Future<void> _applyOfflineKeywordResults(String query, int token) async {
    final existing = offlineSearchSession;
    if (existing != null && existing.query == query) {
      // 這一輪的本地掃描還在跑或已掃完：把進度画回去就好，不要再建第二個會話
      // 從第一卷重掃。
      _publishOfflineScan(existing.current);
      return;
    }
    _stopOfflineScan();
    final session = OfflineScanSession(
      query,
      // 用內建經目的 CBETA 藏→部→經 順序排作品，離線結果才和線上一致
      // （預設字串序會把 A/C/D/GA 等藏外經排在 T 前面）。
      workOrder: CatalogCache.instance.workOrder,
    );
    offlineSearchSession = session;
    session.progress.addListener(_onOfflineScanProgress);
    await session.prepare();
    _searchLog(
      'offline session prepared volumes=${session.totalVolumes} '
      'scanned=${session.scannedVolumes}',
    );
    // 等待期間線上可能已经回来并停掉了这一轮扫描，别再发布旧会话的进度。
    if (!mounted ||
        token != requestToken ||
        !identical(offlineSearchSession, session)) {
      return;
    }
    // 先掃一塊讓首屏就有結果,其餘由會話自行連續推進,不再依賴捲動觸發。
    await session.scanChunk();
    _searchLog(
      'offline first chunk results=${session.current.results.length} '
      'hits=${session.current.termHits} '
      'scanned=${session.scannedVolumes}/${session.totalVolumes}',
    );
    if (!mounted ||
        token != requestToken ||
        !identical(offlineSearchSession, session)) {
      return;
    }
    _publishOfflineScan(session.current);
    if (!identical(offlineSearchSession, session)) return;
    if (!_offlineScanPausedByUser && !_offlineScanPausedByLifecycle) {
      session.start();
    }
  }

  void _stopOfflineScan() {
    // 上一輪已掃完、收尾計時還在等：連續換字（間隔 < 掃描+2s）時这里若只是
    // cancel，池會跨輪常駐——15:52 日誌第一段（一～九連搜）7 輪等不到一次
    // `scan.done`，收尾水位 650→933MB。改成立刻釋放，下一輪由
    // `sharedOfflineScanPool()` 按需重拉（低水位冷啟 0–36ms，實驗 8）。
    // 展開還在跑的輪次不能拆：留給 2 秒計時器，它的 finally 會再排一次。
    if (_poolCleanupTimer?.isActive ?? false) {
      _poolCleanupTimer?.cancel();
      _poolCleanupTimer = null;
      if (mounted && _expandingOfflineWorks.isEmpty) {
        _releaseOfflineScanPool();
        AppLog.opWithRss('scan.done');
        unawaited(_sweepScanHeap());
      }
    }
    _poolCleanupTimer?.cancel();
    _poolCleanupTimer = null;
    _scanFinishHandled = false;
    _offlinePublishTimer?.cancel();
    _offlinePublishTimer = null;
    _pendingOfflineProgress = null;
    _lastOfflinePublishAt = null;
    _lastOfflineSnapshotAt = null;
    _keywordBuiltGroups = 0;
    // 分組卡片快取會釘住上一輪的結果物件（含待展開命中）；換字／清空／
    // 離開時主動放手，讓掃描會話 dispose 後整串物件圖真的可回收。
    _keywordGroupCacheByWork.clear();
    _keywordGroupCacheKey = null;
    _expandingOfflineWorks.clear();
    _offlineScanPausedByUser = false;
    _offlineScanPausedByLifecycle = false;
    _offlineScanHaltedByOverlay = false;
    final session = offlineSearchSession;
    offlineSearchSession = null;
    if (session != null) {
      session.progress.removeListener(_onOfflineScanProgress);
      session.dispose();
    }
    // 換字時這一輪可能還有掃描塊在 worker 上跑，先不拆；收尾的
    // `_schedulePostScanCleanup` 會在整輪結束後把池釋放。
  }

  void _toggleOfflineScan() {
    final session = offlineSearchSession;
    if (session == null || session.finished) return;
    setState(() {
      if (session.scanning) {
        _offlineScanPausedByUser = true;
        session.pause();
      } else {
        _offlineScanPausedByUser = false;
        session.resume();
      }
    });
  }

  /// 全域離線模式開關：正文閱讀與正文搜尋一起切換。
  ///
  /// 真正的重跑交給 `_onOfflineModeChanged`，切回聯網時才會重新請求伺服器。
  void _toggleOfflineMode() {
    AppLog.op('offline.toggle', note: offlineMode ? 'to.net' : 'to.off');
    unawaited(setOfflineMode(!offlineMode));
  }

  void _switchToOfflineMode() => unawaited(setOfflineMode(true));

  void _retryKeywordSearch() {
    AppLog.op('search.retry');
    if (submittedQuery.isEmpty) return;
    final token = ++requestToken;
    _serverSlowTimer?.cancel();
    _serverSlowTimer = null;
    setState(() {
      connectionFailurePrompt = false;
      serverSlowHint = false;
      keywordSearchError = null;
      isLoading = true;
      isKeywordSearchPending = true;
    });
    unawaited(_loadKeywordResults(submittedQuery, token));
  }

  /// 第一階段只掃出（作品, 卷, 行號）；展開某一卷時用 HTML 只比對那一卷，
  /// 摘要與 `sourceOffset` 都取自帶標點的原文。
  ///
  /// UI 保證同一時刻最多只有一部經的一卷是展開的，所以每輪搜尋最多為
  /// 「自動展開的第一卷」付一次解析（實驗 15：解析一卷的原生高水位
  /// ≈+50MB，展開整部經會把這個成本乘以卷數）。
  void _expandOfflineJuan(ScriptureSearchResult result, String? juanKey) {
    final session = offlineSearchSession;
    final work = result.workId;
    if (session == null || work.isEmpty || juanKey == null) return;
    final hits = session.pendingHitsForJuan(work, juanKey);
    if (hits.isEmpty) return;
    final expandKey = '$work:$juanKey';
    if (!_expandingOfflineWorks.add(expandKey)) return;
    AppLog.op('offline.expand');
    // 展開要在主 isolate 解析整卷 HTML，是「點一下結果就卡住」的主要來源；
    // `at=search.expand` 讓接下來那幾個 frame 視窗能對到真實原因。
    PerfLog.mark(
      'search.expand',
      detail: 'work=$work juan=$juanKey hits=${hits.length}',
    );
    unawaited(() async {
      try {
        final passages = await expandOfflineWork(
          work: work,
          hits: hits,
          query: session.query,
          availableJuans: session.juansFor(work),
          // 離開頁面、換搜尋字（會話被換掉）就停手：展開要解析整卷 HTML，
          // 不叫停的話使用者已經走了還在排隊。
          shouldAbort: () =>
              !mounted || !identical(offlineSearchSession, session),
        );
        if (passages.isNotEmpty) {
          AppLog.op('offline.expand.done', note: 'passages=${passages.length}');
        }
        PerfLog.mark(
          'search.expand.done',
          detail: 'work=$work juan=$juanKey passages=${passages.length}',
        );
        if (!mounted) return;
        if (identical(offlineSearchSession, session)) {
          session.applyJuanPassages(work, juanKey, passages);
        }
      } catch (_) {
        // 展開失敗就維持在「只有卷號」的狀態，使用者可以再點一次。
      } finally {
        _expandingOfflineWorks.remove(expandKey);
        final current = offlineSearchSession;
        if (mounted &&
            _expandingOfflineWorks.isEmpty &&
            current != null &&
            current.finished) {
          _schedulePostScanCleanup();
        }
      }
    }());
  }

  /// 這一筆結果裡數字最小的卷（待展開 ∪ 已有摘要）；展開一部經時默認打開它。
  String? _firstJuanKeyOf(ScriptureSearchResult result) {
    final keys = <String>{
      for (final hit in result.pendingHits) hit.juan,
      for (final passage in result.passages) passage.juan ?? '',
    };
    if (keys.isEmpty) return null;
    final sorted = keys.toList()
      ..sort((left, right) {
        final a = int.tryParse(left);
        final b = int.tryParse(right);
        if (a != null && b != null) return a.compareTo(b);
        if (a != null) return -1;
        if (b != null) return 1;
        return left.compareTo(right);
      });
    return sorted.first;
  }

  /// 新搜尋結果**默認全部折叠**（只展示經名清單）：不再自動展開第一部經
  /// 第一卷（原 `_maybeAutoExpandFirstWork`／`_autoExpandForQuery`）。用戶
  /// 點開某部經時，`onExpansionChanged` 會默認打開它命中清單的第一卷。

  void _onOfflineScanProgress() {
    final session = offlineSearchSession;
    if (session == null) return;
    final progress = session.current;
    _pendingOfflineProgress = progress;
    if (_offlinePublishTimer?.isActive ?? false) return;
    final last = _lastOfflinePublishAt;
    final elapsed = last == null
        ? _offlinePublishInterval
        : DateTime.now().difference(last);
    if (progress.finished || elapsed >= _offlinePublishInterval) {
      _flushOfflineScan();
      _offlinePublishTimer = Timer(_offlinePublishInterval, _flushOfflineScan);
    } else {
      // 定時器剛發完、緊接的下一筆進度事件原本會立刻再發一次，實際變成
      // 間隔不穩；補足剩餘間隔再發，才真的是「最多每 500ms 一次」。
      _offlinePublishTimer = Timer(
        _offlinePublishInterval - elapsed,
        _flushOfflineScan,
      );
    }
  }

  void _flushOfflineScan() {
    _offlinePublishTimer?.cancel();
    _offlinePublishTimer = null;
    final progress = _pendingOfflineProgress;
    _pendingOfflineProgress = null;
    if (progress == null) return;
    _lastOfflinePublishAt = DateTime.now();
    _publishOfflineScan(progress);
  }

  void _publishOfflineScan(OfflineScanProgress progress) {
    if (!mounted || offlineSearchSession == null) return;
    if (titleOnlySearch) {
      // 經目模式下掃描可能還在背景跑（切過去時沒拆會話）：不得覆寫畫面，
      // 把最新進度留在備份裡，切回正文時一次補上。
      _keywordResultsBackup = progress.results;
      _keywordBackupTotalFound = progress.results.length;
      _keywordBackupTotalTermHits = progress.termHits;
      _keywordBackupTotalHitVolumes = progress.hitVolumes;
      _keywordBackupHasMore = !progress.finished;
      _keywordBackupOfflineActive = true;
      _keywordBackupScannedVolumes = progress.scannedVolumes;
      _keywordBackupTotalVolumes = progress.totalVolumes;
      return;
    }
    _searchLog(
      'offline publish results=${progress.results.length} '
      'hits=${progress.termHits} scanned=${progress.scannedVolumes}/'
      '${progress.totalVolumes} finished=${progress.finished}',
    );
    // 被上一頁（例如閱讀器）蓋住時先留住進度,轉場結束再一次更新;
    // 否則掃描會在路由動畫期間不斷重建底下的整串結果卡,點擊最後一卷就會卡死。
    if (!(_ownRoute?.isCurrent ?? true)) {
      _pendingOfflineProgress = progress;
      return;
    }
    final finishNow = progress.finished && !_scanFinishHandled;
    if (finishNow) {
      _scanFinishHandled = true;
      _schedulePostScanCleanup();
    }
    final firstPublish = !offlineSearchActive || isLoading;
    void applyProgress() {
      offlineSearchActive = true;
      offlineVolumesMissing = false;
      connectionFailurePrompt = false;
      serverSlowHint = false;
      keywordSearchSucceeded = true;
      keywordSearchError = null;
      isLoading = false;
      results = progress.results;
      nextStart = progress.results.length;
      totalFound = progress.results.length;
      totalTermHits = progress.termHits;
      totalHitVolumes = progress.hitVolumes;
      hasMore = !progress.finished;
      offlineScannedVolumes = progress.scannedVolumes;
      offlineTotalVolumes = progress.totalVolumes;
    }

    if (firstPublish || progress.finished) {
      // 第一次從「載入中」切到結果頁、以及掃完收尾，才需要動整頁結構。
      // 卡片由分帧泵逐批建出（`_keywordBuiltGroups`），切換那一幀只有
      // 標題與統計，不會再出現「結構切換 + 首建 10 組卡」疊同一幀的
      // 300ms+ 尖峰。
      setState(applyProgress);
    } else {
      // 掃描中途：只重畫正文分區（經目／字典不在這條通知上）。卡片按
      // workKey 復用（`_keywordGroupCacheByWork`），一次發布只重建新增或
      // 內容變化的那幾組，所以不需要再對卡片区做時間節流。
      applyProgress();
      _offlineResultsTick.value++;
    }
    // 首屏出結果與整輪掃完是「卡不卡」的兩個關鍵節點：perf.log 的 frame
    // 視窗以 `at=` 標在這兩段上時，卡頓就對應得到是哪一段在掉幀。
    if (firstPublish) {
      PerfLog.mark(
        'search.firstResult',
        detail:
            'offline results=${progress.results.length} '
            'scanned=${progress.scannedVolumes}/${progress.totalVolumes}',
      );
    }
    if (finishNow) {
      PerfLog.mark(
        'search.done',
        detail:
            'offline results=${progress.results.length} '
            'hits=${progress.termHits} '
            'scanned=${progress.scannedVolumes}/${progress.totalVolumes}',
      );
    }
    // 搜索結果默認全部折叠：掃描發布不自動撐開任何一卷，用戶點經名才展開。

    // 每 500ms 發布一次，快照只留最近幾份；中途的 publish 不必每次都
    // 生成一份 4000+ 結果的不可變副本。
    final snapshotNow = DateTime.now();
    final lastSnapshot = _lastOfflineSnapshotAt;
    if (progress.finished ||
        lastSnapshot == null ||
        snapshotNow.difference(lastSnapshot) >= const Duration(seconds: 2)) {
      _lastOfflineSnapshotAt = snapshotNow;
      FullTextSearchCache.remember(
        submittedQuery,
        offline: true,
        results: results,
        nextStart: nextStart,
        totalFound: totalFound,
        totalTermHits: totalTermHits,
        hasMore: hasMore,
      );
    }
  }

  void _updateCombinedSearchError() {
    if (isKeywordSearchPending || isCatalogSearchPending) return;
    if (!keywordSearchSucceeded && !catalogSearchSucceeded) {
      errorMessage = [
        if (keywordSearchError != null) keywordSearchError,
        if (catalogSearchError != null) catalogSearchError,
      ].join('\n');
    } else {
      errorMessage = null;
    }
  }

  String? _partialSearchWarning() {
    if (isKeywordSearchPending || isCatalogSearchPending) return null;
    final failures = [
      if (keywordSearchError != null && catalogSearchSucceeded)
        keywordSearchError!,
      if (catalogSearchError != null && keywordSearchSucceeded)
        catalogSearchError!,
    ];
    return failures.isEmpty ? null : '部分搜尋來源無法使用：${failures.join('；')}';
  }

  Future<void> _openGotoSearch(String input, int token) async {
    AppLog.op('goto');
    setState(() {
      submittedQuery = input;
      results = const [];
      catalogSearchResults = const [];
      showAllCatalogResults = false;
      // Goto 直接开行号，不经过结果列表；titleOnlySearch 是持久化偏好，
      // 跳阅读器／返回后仍维持使用者选的模式，不在这里重置。
      _keywordResultsBackup = null;
      isLoading = true;
      isKeywordSearchPending = false;
      isCatalogSearchPending = false;
      errorMessage = null;
    });
    try {
      final passage = await resolveGotoPassage(input);
      if (!mounted || token != requestToken) return;
      clearSearch();
      await _openPassage(passage);
    } catch (error) {
      if (!mounted || token != requestToken) return;
      setState(() {
        errorMessage = 'Goto 查詢失敗：$error';
        isLoading = false;
      });
    }
  }

  Future<void> loadMore({bool fromScroll = false}) async {
    if (isLoadingMore || !hasMore) return;
    if (fromScroll && _scrollLoadMoreHalted) return;
    // 離線掃描自己會一塊一塊推進,不需要捲動或按鈕再觸發。
    if (offlineSearchActive) return;
    // 套用篩選的請求在飛時先不要續頁：結果整批即將被替換，現在追加會把
    // 兩批不同條件的結果混在同一個 list 裡。
    if (_facetApplying) return;
    // 手動按下「載入更多」永遠保留重試能力。
    if (!fromScroll) _scrollLoadMoreHalted = false;
    final token = requestToken;
    setState(() {
      isLoadingMore = true;
      loadMoreError = null;
    });
    try {
      final batch = await _searchAllInOne(
        submittedQuery,
        start: nextStart,
        filters: _appliedServerFilters,
      );
      if (!mounted || token != requestToken) return;
      _scrollLoadMoreHalted = fromScroll && batch.results.isEmpty;
      setState(() {
        results = [...results, ...batch.results];
        nextStart = batch.nextStart;
        totalFound = batch.totalFound;
        totalTermHits = batch.totalTermHits;
        hasMore = batch.hasMore;
        isLoadingMore = false;
        FullTextSearchCache.remember(
          submittedQuery,
          offline: false,
          results: results,
          nextStart: nextStart,
          totalFound: totalFound,
          totalTermHits: totalTermHits,
          hasMore: hasMore,
          filterKey: _resultsFilterKey,
          // 分頁請求不帶 facet，但快照要留住既有計數，否則同字重查時
          // 面板會平白退回本地近似值。
          facet: _serverFacet,
        );
      });
    } catch (error) {
      if (!mounted || token != requestToken) return;
      if (isRequestTimeout(error)) {
        // 已經有結果了,下一批慢就只是慢,不切換到離線模式。
        setState(() {
          isLoadingMore = false;
          loadMoreError =
              '載入更多結果逾時（等待超過 ${keywordSearchTimeout.inSeconds} 秒），請再按一次。';
        });
        return;
      }
      if (isNetworkFailure(error)) {
        // 聯網模式的「載入更多」也必須來自伺服器；連不上就提示切離線，
        // 不把後半段結果換成本地掃描。
        final hasLocal = await _hasLocalVolumes();
        if (!mounted || token != requestToken) return;
        setState(() {
          isLoadingMore = false;
          connectionFailurePrompt = true;
          connectionFailureHasLocal = hasLocal;
        });
        return;
      }
      setState(() {
        loadMoreError = '載入更多結果失敗：$error';
        isLoadingMore = false;
      });
    }
  }

  void clearSearch() {
    FocusScope.of(context).unfocus();
    searchController.clear();
    _lastSubmittedRawInput = '';
    _stopOfflineScan();
    _serverSlowTimer?.cancel();
    _serverSlowTimer = null;
    _modeChangePending = false;
    _resetFacetState();
    // 清空結果不拆池：實測殺掉四個 worker 不會把 anon 還回去，下一輪重生與
    // 重讀索引反而讓收尾水位一輪輪墊高；池留給下一次搜尋，離開頁面或被
    // 閱讀器完全蓋住時才在 `dispose()`／轉場回呼裡釋放。
    setState(() {
      submittedQuery = '';
      _expandedWorkKey = null;
      _expandedJuanKey = null;
      results = const [];
      catalogSearchResults = const [];
      showAllCatalogResults = false;
      // titleOnlySearch 是持久化的模式偏好，清空搜尋不重置它。
      _titleOnlyResults = const [];
      _keywordResultsBackup = null;
      dictionarySearchResults = const [];
      isDictionarySearchPending = false;
      dictionarySearchError = null;
      showAllDictionaryResults = false;
      catalogSectionExpanded = true;
      dictionarySectionExpanded = true;
      keywordSectionExpanded = true;
      errorMessage = null;
      keywordSearchError = null;
      catalogSearchError = null;
      keywordSearchSucceeded = false;
      catalogSearchSucceeded = false;
      offlineSearchActive = false;
      offlineVolumesMissing = false;
      connectionFailurePrompt = false;
      connectionFailureHasLocal = false;
      serverSlowHint = false;
      offlineScannedVolumes = 0;
      offlineTotalVolumes = 0;
      waitingForIndexUpdate = false;
      isLoading = false;
      isKeywordSearchPending = false;
      isCatalogSearchPending = false;
      isLoadingMore = false;
      loadMoreError = null;
      hasMore = false;
      nextStart = 0;
      totalFound = 0;
      totalTermHits = 0;
      catalogVisibleCount = 1;
      dictionaryVisibleCount = 1;
      keywordVisibleGroups = initialKeywordVisibleGroups;
      _keywordTotalGroups = 0;
      _keywordBuiltGroups = 0;
      _scrollLoadMoreHalted = false;
      requestToken++;
    });
  }

  Future<SearchBatch> _searchAllInOne(
    String query, {
    required int start,
    FacetServerFilters filters = FacetServerFilters.empty,
    bool withFacet = false,
  }) => fetchSearchBatch(
    query,
    start: start,
    filters: filters,
    withFacet: withFacet,
  );

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    scriptureDisplaySettings.removeListener(_onDisplaySettingsChanged);
    offlineModeListenable.removeListener(_onOfflineModeChanged);
    _indexUpdate.removeListener(_onIndexUpdateChanged);
    _serverSlowTimer?.cancel();
    _settingsHeapProbeTimer?.cancel();
    _facetToken++;
    _ownRoute?.secondaryAnimation?.removeListener(_onRouteTransitionChanged);
    _stopOfflineScan();
    _releaseOfflineScanPool();
    searchController.dispose();
    _offlineResultsTick.dispose();
    resultsScrollController
      ..removeListener(_onResultsScroll)
      ..dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final settings = scriptureDisplaySettings;
    // Android 根頁面的返回鍵只把 App 退到背景，避免中斷下載、更新與索引重建。
    final backgroundOnBack =
        !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
    return PopScope<Object?>(
      canPop: !backgroundOnBack && submittedQuery.isEmpty,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (submittedQuery.isNotEmpty) {
          clearSearch();
        } else if (backgroundOnBack) {
          unawaited(moveTaskToBack());
        }
      },
      child: Scaffold(
        backgroundColor: settings.backgroundColor,
        appBar: AppBar(
          titleSpacing: 0,
          leading: IconButton(
            tooltip: displayText('選擇佛經', context),
            onPressed: _openWorkPicker,
            icon: const Icon(Icons.menu_rounded),
          ),
          actions: [
            IconButton(
              tooltip: displayText(
                offlineMode
                    ? '離線模式：開啟（正文閱讀與搜尋都只用本地經卷）'
                    : '離線模式：關閉（正文閱讀與搜尋都請求 CBETA）',
                context,
              ),
              icon: Icon(
                offlineMode ? Icons.cloud_off_rounded : Icons.cloud_outlined,
              ),
              color: offlineMode ? const Color(0xFF176B67) : null,
              onPressed: kIsWeb ? null : _toggleOfflineMode,
            ),
            ScriptDisplayButton(),
            SettingsButton(
              availableUpdate: _availableUpdate,
              onUpdate: _promptForAppUpdate,
              onCheckUpdate: () => _checkForAppUpdate(),
            ),
            SizedBox(width: 8),
          ],
          title: HomeBrand(onTap: submittedQuery.isEmpty ? () {} : clearSearch),
        ),
        body: SafeArea(
          child: CustomScrollView(
            controller: resultsScrollController,
            slivers: [
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
                  child: SearchField(
                    controller: searchController,
                    recentSearches: recentSearches,
                    onSearch: _onSearchSelection,
                    onClear: clearSearch,
                    onSelectionChanged: (selection) =>
                        _pendingSearchSelection = selection,
                    keyMatchCounter: _fodictBaseDir == null
                        ? null
                        : (candidates) => _fodictService.countKeyMatches(
                            _fodictBaseDir!,
                            candidates,
                          ),
                    countScope: _fodictBaseDir,
                    anchorKey: searchFieldAnchorKey,
                  ),
                ),
              ),
              if (submittedQuery.isEmpty)
                SliverToBoxAdapter(child: _buildWelcome(context)),
              if (submittedQuery.isEmpty)
                SliverToBoxAdapter(child: _buildHomeSections(context)),
              if (submittedQuery.isEmpty)
                SliverToBoxAdapter(child: _buildFeedbackButton(context)),
              ..._buildResultSlivers(context),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _openWorkPicker() async {
    AppLog.op('workpick');
    final passage = await showWorkPicker(context);
    if (passage == null || !mounted) return;
    await _openPassage(passage);
  }

  Future<void> _openPassage(ScripturePassage passage) async {
    AppLog.op('read.open');
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => ScriptureReaderPage(
          passage: passage,
          query: '',
          searchHits: const [],
          initialHitIndex: 0,
        ),
      ),
    );
    if (mounted) await _loadHomeSections();
    // 閱讀器整頁卸載後再取樣：翻完一卷退出時，整卷解析結果是否真的還回來。
    AppLog.tickLater('read.close', delayMs: 1200);
  }

  Future<void> _openHistoryItem(ReaderBookmark bookmark) =>
      _openPassage(bookmark.toPassage());

  Future<void> _clearHomeList(String key) async {
    AppLog.op('clear.list');
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.remove(key);
      await _loadHomeSections();
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('清空記錄失敗：$error')));
    }
  }

  Future<void> _clearRecentReadings() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(displayText('清除最近閱讀記錄？', dialogContext)),
        content: Text(
          displayText(
            '此操作只會清除首頁的最近閱讀記錄，已下載的離線經文不會被刪除。'
            '書籤和介面設定不會受影響。',
            dialogContext,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(displayText('取消', dialogContext)),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(displayText('清除', dialogContext)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    AppLog.op('clear.recent');
    try {
      final preferences = await SharedPreferences.getInstance();
      final removed = await preferences.remove(readingHistoryKey);
      if (!removed && preferences.containsKey(readingHistoryKey)) {
        throw StateError('無法清除最近閱讀記錄');
      }
      await _loadHomeSections();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(displayText('已清除最近閱讀記錄', context))),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(displayText('清除最近閱讀記錄失敗：$error', context))),
      );
    }
  }

  Widget _buildHomeSections(BuildContext context) {
    if (recentReadings.isEmpty && homeBookmarks.isEmpty) {
      return const SizedBox.shrink();
    }
    final mostRecent = recentReadings.isEmpty ? null : recentReadings.first;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 28, 24, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (mostRecent != null)
            _HomeHistorySection(
              title: '上次閱讀位置',
              icon: Icons.play_arrow_rounded,
              items: [mostRecent],
              onTap: _openHistoryItem,
            ),
          if (recentReadings.isNotEmpty)
            _HomeHistorySection(
              title: '最近閱讀',
              icon: Icons.history_rounded,
              items: recentReadings.take(recentReadingsVisibleCount).toList(),
              onTap: _openHistoryItem,
              onClear: _clearRecentReadings,
              onMore: recentReadings.length > recentReadingsVisibleCount
                  ? () => setState(
                      () =>
                          recentReadingsVisibleCount += recentReadingsPageSize,
                    )
                  : null,
              moreLabel: '顯示全部 (${recentReadings.length})',
            ),
          if (homeBookmarks.isNotEmpty)
            _HomeHistorySection(
              title: '我的書籤',
              icon: Icons.bookmark_border_rounded,
              items: homeBookmarks
                  .take(showAllHomeBookmarks ? homeBookmarks.length : 5)
                  .toList(),
              onTap: _openHistoryItem,
              onClear: () => _clearHomeList(readerBookmarksKey),
              onMore: homeBookmarks.length > 5
                  ? () => setState(
                      () => showAllHomeBookmarks = !showAllHomeBookmarks,
                    )
                  : null,
              moreLabel: showAllHomeBookmarks
                  ? '收起'
                  : '顯示全部 (${homeBookmarks.length})',
            ),
        ],
      ),
    );
  }

  Widget _buildFeedbackButton(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 32),
      child: Center(
        child: TextButton.icon(
          onPressed: () {
            AppLog.op('feedback');
            showFeedbackDialog(context);
          },
          icon: Icon(
            Icons.feedback_outlined,
            color: theme.colorScheme.primary,
            size: 20,
          ),
          label: Text(
            '告訴我們你的想法',
            style: TextStyle(
              color: theme.colorScheme.primary,
              fontSize: 15,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildWelcome(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(24, 30, 24, 0),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Container(
          width: 72,
          height: 72,
          decoration: BoxDecoration(
            color: const Color(0xFF176B67).withValues(alpha: 0.1),
            borderRadius: BorderRadius.circular(22),
          ),
          child: const Icon(
            Icons.menu_book_rounded,
            size: 42,
            color: Color(0xFF176B67),
          ),
        ),
        const SizedBox(height: 16),
        Text(
          '歡迎使用 Fodian 經典閱讀',
          style: Theme.of(
            context,
          ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 4),
        Text(
          '左上角選單可下載經文與詞典\n'
          '雲朵圖示切換在線／本地搜尋 · 右上角切換簡繁體\n'
          '支援部類、冊別、作譯者、年代等多種瀏覽方式',
          textAlign: TextAlign.center,
          style: Theme.of(
            context,
          ).textTheme.bodySmall?.copyWith(color: const Color(0xFF687671)),
        ),
      ],
    ),
  );

  List<Widget> _buildResultSlivers(BuildContext context) {
    if (submittedQuery.isEmpty) {
      return const [];
    }

    if (isLoading &&
        !connectionFailurePrompt &&
        !offlineVolumesMissing &&
        dictionarySearchResults.isEmpty &&
        catalogSearchResults.isEmpty &&
        !waitingForIndexUpdate) {
      // 整頁 spinner 只在「三條管線都還什麼都沒有」時擋畫面；經目/字典
      // 通常 1–2 秒先到，這時就該先畫它們，正文區顯示自己的「搜尋中…」
      // 佔位（見 `_buildKeywordContentSlivers`），不等全文首屏。
      _searchLog(
        'render spinner pendingKeyword=$isKeywordSearchPending '
        'pendingCatalog=$isCatalogSearchPending',
      );
      return const [
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(child: CircularProgressIndicator()),
        ),
      ];
    }

    if (errorMessage != null && !connectionFailurePrompt) {
      _searchLog('render error "$errorMessage"');
      return [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: NoResults(message: errorMessage!),
          ),
        ),
      ];
    }

    _searchLog(
      'render sections catalog=${catalogSearchResults.length} '
      'dictionary=${dictionarySearchResults.length} '
      'keyword=${results.length} '
      'pendingCatalog=$isCatalogSearchPending '
      'pendingDictionary=$isDictionarySearchPending '
      'pendingKeyword=$isKeywordSearchPending',
    );

    final partialWarning = _partialSearchWarning();
    // 「經目搜尋結果」不再佔一個獨立分區：經目命中在「僅匹配經目標題」開啟時
    // 直接作為正文分區的列表（`_buildKeywordContentSlivers`），關閉時不顯示。
    final slivers = <Widget>[
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(24, 4, 24, 0),
        sliver: SliverList(
          delegate: SliverChildListDelegate([
            if (connectionFailurePrompt) _buildConnectionFailureCard(context),
            if (offlineVolumesMissing) _buildOfflineVolumesMissingCard(context),
            if (serverSlowHint) _buildServerSlowHint(context),
            if (offlineSearchActive)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Text(
                  '目前為離線模式，顯示本地經目與經文',
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: const Color(0xFF687671),
                  ),
                ),
              ),
            if (partialWarning != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Text(
                  partialWarning,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.error,
                  ),
                ),
              ),
          ]),
        ),
      ),
    ];

    // 字典分区：使用 sticky header
    _searchLog('building dictionary section');
    slivers.addAll(_buildDictionarySectionSlivers(context));

    // 關鍵詞分區：掛在 `_offlineResultsTick` 上，掃描每次發布只重建這一段，
    // 上面兩個靜止分區（經目／字典）不跟著重排。卡片再按 workKey 復用實例
    // （`_keywordGroupCacheByWork`），所以發布時真正重建的只有新增／變化的
    // 那幾組。
    _searchLog('building keyword section');
    slivers.add(
      ValueListenableBuilder<int>(
        valueListenable: _offlineResultsTick,
        builder: (context, _, _) =>
            SliverMainAxisGroup(slivers: _buildKeywordSectionSlivers(context)),
      ),
    );

    _searchLog('sections built count=${slivers.length}');
    return slivers;
  }

  Widget _buildConnectionFailureCard(BuildContext context) {
    final hasLocal = connectionFailureHasLocal;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                hasLocal
                    ? '無法連接 CBETA 伺服器。已下載的經卷可以離線搜尋。'
                    : '無法連接 CBETA 伺服器，本地也沒有已下載的經卷。',
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (hasLocal)
                    FilledButton.tonal(
                      onPressed: _switchToOfflineMode,
                      child: const Text('改用離線搜尋'),
                    )
                  else
                    FilledButton.tonal(
                      onPressed: _openDownloads,
                      child: const Text('前往下載'),
                    ),
                  TextButton(
                    onPressed: _retryKeywordSearch,
                    child: const Text('重試'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildOfflineVolumesMissingCard(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '離線模式下沒有可搜尋的本地經卷。請先下載經卷，或切換到聯網模式。',
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.tonal(
                    onPressed: _openDownloads,
                    child: const Text('前往下載'),
                  ),
                  TextButton(
                    onPressed: () => unawaited(setOfflineMode(false)),
                    child: const Text('切換到聯網模式'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildServerSlowHint(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        children: [
          Expanded(
            child: Text(
              '伺服器較慢；已下載的經卷可改用離線搜尋。',
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: const Color(0xFF687671)),
            ),
          ),
          TextButton(
            onPressed: _switchToOfflineMode,
            child: const Text('改用離線搜尋'),
          ),
        ],
      ),
    );
  }

  /// 「前往下載」開啟選擇佛經頁並直接進入下載流程（選方式 → CBETA 按部勾選），
  /// 而不是下載進度面板 —— 這裡的場景是本地根本沒有經卷，先要能選要下載什麼。
  void _openDownloads() {
    unawaited(showWorkPicker(context, autoStartDownloadFlow: true));
  }

  Widget _buildSectionMessage(String message) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
      child: Text(
        message,
        style: Theme.of(
          context,
        ).textTheme.bodyMedium?.copyWith(color: const Color(0xFF687671)),
      ),
    );
  }

  List<Widget> _buildDictionarySectionSlivers(BuildContext context) {
    final slivers = <Widget>[];
    final theme = Theme.of(context);

    // 字典分区的标题
    slivers.add(
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 12, 24, 0),
          child: Card(
            margin: EdgeInsets.zero,
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () => setState(() {
                if (!dictionarySectionExpanded) {
                  catalogSectionExpanded = false;
                  keywordSectionExpanded = false;
                }
                dictionarySectionExpanded = !dictionarySectionExpanded;
              }),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                child: Row(
                  children: [
                    Icon(
                      dictionarySectionExpanded
                          ? Icons.expand_less_rounded
                          : Icons.expand_more_rounded,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        displayText('字典搜尋結果', context),
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    Text(
                      isDictionarySearchPending
                          ? '搜尋中…'
                          : '${dictionarySearchResults.length} 筆',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: const Color(0xFF687671),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );

    // 字典分区的内容
    if (dictionarySectionExpanded) {
      slivers.addAll(_buildDictionaryContentSlivers(context));
    }

    return slivers;
  }

  List<Widget> _buildDictionaryContentSlivers(BuildContext context) {
    final slivers = <Widget>[];

    if (isDictionarySearchPending && dictionarySearchResults.isEmpty) {
      slivers.add(
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(40, 24, 24, 24),
            child: _buildSectionMessage(displayText('字典搜尋中…', context)),
          ),
        ),
      );
      return slivers;
    }

    if (dictionarySearchResults.isEmpty) {
      slivers.add(
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(40, 12, 40, 0),
            child: Card(
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  dictionarySearchError ?? displayText('沒有字典結果', context),
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: const Color(0xFF687671),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      return slivers;
    }

    // 按词典分组
    final groups = <String, List<FodictEntry>>{};
    for (final entry in dictionarySearchResults) {
      groups.putIfAbsent(entry.dictionaryId, () => []).add(entry);
    }
    final dictIds = groups.keys.toList()..sort((a, b) => a.compareTo(b));

    final visibleCount = showAllDictionaryResults ? dictionaryVisibleCount : 1;
    final visibleDictIds = dictIds.take(visibleCount).toList();

    // 为每个词典创建 sticky header
    for (final dictId in visibleDictIds) {
      final entries = groups[dictId]!;
      slivers.add(
        HomepageDictionaryStickyHeader(
          dictId: dictId,
          entries: entries,
          dictName: entries.first.dictionaryName,
          isExpanded: _expandedDictionaryIds.contains(dictId),
          onExpansionChanged: (expanded) {
            setState(() {
              if (expanded) {
                _expandedDictionaryIds.add(dictId);
              } else {
                _expandedDictionaryIds.remove(dictId);
              }
            });
          },
          onEntryTap: (entry) {
            final entryKey = '${entry.dictionaryId}:${entry.keyword}';
            setState(() {
              if (!_expandedHomepageDictionaryEntries.add(entryKey)) {
                _expandedHomepageDictionaryEntries.remove(entryKey);
              }
            });
          },
          expandedEntryKeys: _expandedHomepageDictionaryEntries,
          context: context,
        ),
      );
    }

    // 显示更多按钮
    if (dictIds.length > 1) {
      final remaining = dictIds.length - visibleDictIds.length;
      slivers.add(
        SliverToBoxAdapter(
          child: Center(
            child: TextButton(
              onPressed: () => setState(() {
                if (!showAllDictionaryResults) {
                  showAllDictionaryResults = true;
                  dictionaryVisibleCount = resultSectionPageSize;
                } else if (remaining > 0) {
                  dictionaryVisibleCount += resultSectionPageSize;
                } else {
                  showAllDictionaryResults = false;
                  dictionaryVisibleCount = 1;
                }
              }),
              child: Text(
                displayText(
                  !showAllDictionaryResults
                      ? '顯示更多字典結果'
                      : remaining > 0
                      ? '再顯示更多字典結果（剩餘 $remaining 筆）'
                      : '收起字典結果',
                  context,
                ),
              ),
            ),
          ),
        ),
      );
    }

    return slivers;
  }

  List<ScriptureSearchResult> _groupedSearchResults() {
    final cached = _groupedResultsCache;
    if (cached != null && identical(results, _groupedResultsSource)) {
      return cached;
    }
    // 離線結果由掃描會話直接按作品產生，一部經一筆；不必為它們掃全表
    // 拼一份位置簽名（4800 部經每次發布約 80KB 字串垃圾）。
    if (offlineSearchActive) {
      _groupedResultsCache = results;
      _groupedResultsSource = results;
      // 簽名留 null 而不是空字串：線上清空搜尋的簽名也是 ''，
      // 兩者相等會把上一輪離線結果當成同一份而畫回去。
      _groupedResultsSignature = null;
      return results;
    }
    final groupWatch = Stopwatch()..start();
    final signature = StringBuffer();
    for (final result in results) {
      signature
        ..write(resultWorkKey(result))
        ..write('#')
        ..write(result.passages.length)
        ..write('/')
        ..write(result.pendingHits.length)
        ..write('#')
        ..write(result.hitCount)
        ..write('|');
    }
    final text = signature.toString();
    if (cached != null && text == _groupedResultsSignature) {
      _groupedResultsSource = results;
      return cached;
    }
    final grouped = groupResultsByWork(results);
    _logSlow(
      'search.group',
      groupWatch.elapsedMilliseconds,
      'n=${results.length} q=$submittedQuery',
    );
    _groupedResultsCache = grouped;
    _groupedResultsSource = results;
    _groupedResultsSignature = text;
    return grouped;
  }

  /// 面板顯示用的分組結果 + 目前篩選 = 實際要渲染的清單。
  ///
  /// 篩選是純視圖層：不重發請求、不改 `results`，只在分組結果之上做一次
  /// `where`。快取條件與 `_groupedResultsCache` 同款（來源身分 + 選取身分），
  /// 掃描每 500ms 發布時只有「結果列表真的換了」才重算。
  List<ScriptureSearchResult> _filteredSearchResults(
    List<ScriptureSearchResult> grouped,
  ) {
    if (_facetSelection.isEmpty) return grouped;
    final cached = _filteredResultsCache;
    if (cached != null &&
        identical(grouped, _filteredResultsSource) &&
        identical(_facetSelection, _filteredResultsSelection)) {
      return cached;
    }
    final watch = Stopwatch()..start();
    final filtered = applyFacetSelection(grouped, _facetSelection);
    _logSlow(
      'search.facetFilter',
      watch.elapsedMilliseconds,
      'n=${grouped.length} sel=${_facetSelection.length} '
          'kept=${filtered.length}',
    );
    _filteredResultsCache = filtered;
    _filteredResultsSource = grouped;
    _filteredResultsSelection = _facetSelection;
    return filtered;
  }

  /// 面板 chips 的資料來源。
  ///
  /// - **聯網**：一律偏好 `_serverFacet`（首搜／套用篩選的 `facet=1` 回傳，
  ///   全域精確，且篩選後候選集仍完整——CBETA 網頁同模型）。只有 facet 還沒
  ///   回來或請求失敗時，才退回本地統計（已載入頁的近似值）。編號查詢置頂的
  ///   經目卡片不在伺服器口徑裡，用 `mergeFacetCounts` 把卡片的本地統計併入
  ///   （同值相加、新值追加、作者 A 編號取並集），chips 才與實際列表一致。
  /// - **離線**：走**聯動剪枝**——`_facetIndex`（倒排索引，按 results 身分
  ///   快取一次）＋ `computeFacetDataContext`（自排除式上下文計數，走 posting
  ///   清單、亞毫秒）。點選一個條件後，其他組立刻只剩仍有命中的值、括號
  ///   計數跟著上下文走；本組保留全部已選與可加選的值。只在面板展開時算，
  ///   收起時完全不碰結果列表（零成本）。
  ///
  /// [pinned]＝編號查詢置頂的經目卡片（未過篩）：離線併入索引統計，聯網
  /// 併入伺服器計數。兩個分支都以「列表身分」做快取鍵，掃描發布不受影響。
  FacetData _facetDataFor(
    List<ScriptureSearchResult> grouped, {
    List<ScriptureSearchResult> pinned = const [],
  }) {
    if (titleOnlySearch) {
      // 經目模式的候選集就是本地全量命中，`_serverFacet`（正文的）完全不適用；
      // 走與離線同一套聯動剪枝。
      if (!_facetsExpanded) return _facetData;
      if (!identical(grouped, _facetIndexSource)) {
        _facetIndex = buildFacetIndex(grouped);
        _facetIndexSource = grouped;
        _facetContextKey = null;
      }
      final contextKey = 't:${grouped.length}|${_facetSelection.signature}';
      if (_facetContextKey != contextKey) {
        _facetData = computeFacetDataContext(
          _facetIndex!,
          _facetSelection,
        ).data;
        _facetContextKey = contextKey;
      }
      _facetDataSource = grouped;
      return _facetData;
    }
    if (!offlineSearchActive && _serverFacet != null) {
      final server = _serverFacet!;
      if (pinned.isEmpty) {
        if (!identical(server, _facetData)) {
          _facetData = server;
          _facetDataSource = grouped;
        }
        return _facetData;
      }
      // 編號查詢：伺服器計數 + 置頂卡片的本地計數。兩邊任一換了身分才重算，
      // 分頁/載入更多發布不重複 buildFacetData（卡片只有一兩張，恒等判斷讓
      // 每幀成本為零）。
      final canReuse =
          identical(server, _facetMergeBase) &&
          identical(pinned, _facetMergePinnedSource) &&
          _facetMergeData != null;
      if (!canReuse) {
        final extra = buildFacetData(pinned);
        _registerCreatorIds(extra);
        _facetMergeData = mergeFacetCounts(server, extra);
        _facetMergeBase = server;
        _facetMergePinnedSource = pinned;
      }
      _facetData = _facetMergeData!;
      _facetDataSource = grouped;
      return _facetData;
    }
    if (!_facetsExpanded) return _facetData;
    final combined = _combinedWithPinned(grouped, pinned);
    if (offlineSearchActive) {
      if (!identical(combined, _facetIndexSource)) {
        _facetIndex = buildFacetIndex(combined);
        _facetIndexSource = combined;
        // 索引換了，上下文結果一併作廢（哪怕選取簽名沒變）。
        _facetContextKey = null;
      }
      final contextKey = '${combined.length}|${_facetSelection.signature}';
      if (_facetContextKey != contextKey) {
        _facetData = computeFacetDataContext(
          _facetIndex!,
          _facetSelection,
        ).data;
        _facetContextKey = contextKey;
      }
      _facetDataSource = combined;
      return _facetData;
    }
    if (identical(combined, _facetDataSource) && !_facetData.fromServer) {
      return _facetData;
    }
    final watch = Stopwatch()..start();
    _facetData = buildFacetData(combined);
    _registerCreatorIds(_facetData);
    _logSlow(
      'search.facets',
      watch.elapsedMilliseconds,
      'n=${combined.length} q=$submittedQuery',
    );
    _facetDataSource = combined;
    return _facetData;
  }

  List<Widget> _buildKeywordSectionSlivers(BuildContext context) {
    final slivers = <Widget>[];
    final theme = Theme.of(context);

    // 关键词分区的标题
    slivers.add(
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 12, 24, 0),
          child: Card(
            margin: EdgeInsets.zero,
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () => setState(() {
                if (!keywordSectionExpanded) {
                  catalogSectionExpanded = false;
                  dictionarySectionExpanded = false;
                }
                keywordSectionExpanded = !keywordSectionExpanded;
              }),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                child: Row(
                  children: [
                    Icon(
                      keywordSectionExpanded
                          ? Icons.expand_less_rounded
                          : Icons.expand_more_rounded,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        displayText(
                          titleOnlySearch ? '經目搜尋結果' : '佛典搜尋結果',
                          context,
                        ),
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    Text(
                      titleOnlySearch
                          ? '經目'
                          : offlineMode
                          ? '本地'
                          : '線上',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: const Color(0xFF687671),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      waitingForIndexUpdate
                          ? '索引更新中'
                          : titleOnlySearch
                          ? isCatalogSearchPending &&
                                    catalogSearchResults.isEmpty
                                ? '搜尋中…'
                                : '$totalFound 部'
                          : isKeywordSearchPending
                          ? '搜尋中…'
                          : offlineSearchActive
                          ? '$totalFound 部'
                          : '$totalFound 筆',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: const Color(0xFF687671),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );

    // 关键词分区的内容
    if (keywordSectionExpanded) {
      slivers.addAll(_buildKeywordContentSlivers(context));
    }

    return slivers;
  }

  List<Widget> _buildKeywordContentSlivers(BuildContext context) {
    final slivers = <Widget>[];

    if (waitingForIndexUpdate) {
      slivers.add(
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(40, 12, 40, 12),
            child: Card(
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: IndexUpdateStatusView(progress: _indexUpdate.progress),
              ),
            ),
          ),
        ),
      );
      return slivers;
    }

    final sectionPending = titleOnlySearch
        ? isCatalogSearchPending
        : isKeywordSearchPending;
    // 編號查詢置頂的經目卡片（非經目模式、編號形狀、有經目命中才有）。
    // 先算分組再算置頂：置頂要按正文 work 去重；渲染列表再按生效篩選過濾。
    final groupedAll = _groupedSearchResults();
    final pinnedCards = _pinnedCatalogCards(groupedAll);
    final visiblePinned = _visiblePinnedCards(pinnedCards);
    if (sectionPending && results.isEmpty && visiblePinned.isEmpty) {
      slivers.add(
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(40, 24, 24, 24),
            child: _buildSectionMessage(
              displayText(titleOnlySearch ? '經目搜尋中…' : '關鍵字搜尋中…', context),
            ),
          ),
        ),
      );
      return slivers;
    }

    if (results.isEmpty && visiblePinned.isEmpty) {
      // 「篩成 0 筆」時仍要顯示面板（有清除／重新套用的入口）。联网看的是
      // **已套用**的選取（是它讓結果變空），離線看暫存＝生效的本地選取。
      final filterActive = _facetLocalFilter
          ? _facetSelection.isNotEmpty
          : _appliedFacetSelection.isNotEmpty;
      if (!offlineVolumesMissing &&
          !connectionFailurePrompt &&
          keywordSearchError == null &&
          !(offlineSearchActive && hasMore)) {
        slivers.add(
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(40, 12, 40, 0),
              child: Card(
                margin: EdgeInsets.zero,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    titleOnlySearch
                        ? '本地經目沒有書名含「$submittedQuery」的作品'
                        : offlineSearchActive
                        ? '離線模式下，本地已儲存的經目與經文中找不到「$submittedQuery」'
                        : filterActive
                        ? '在此篩選條件下找不到「$submittedQuery」相關經文，'
                              '請調整或清除篩選。'
                        : '找不到「$submittedQuery」相關經文',
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: const Color(0xFF687671),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      }
      // 面板要一直出現（不只是已有篩選時）：正文 0 命中正是需要勾「僅匹配
      // 經目標題」的時候，藏起來就永遠點不到。連線失敗／本地無經卷時不顯示。
      if (!connectionFailurePrompt && !offlineVolumesMissing) {
        slivers.add(
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
              child: _buildFacetPanel(const []),
            ),
          ),
        );
      }
      if (offlineSearchActive && !titleOnlySearch) {
        slivers.add(
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(40, 12, 24, 0),
              child: _buildOfflineScanControls(),
            ),
          ),
        );
      }
      return slivers;
    }

    // 搜索结果统计
    slivers.add(
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(40, 12, 24, 0),
          child: Text(
            titleOnlySearch
                ? '「$submittedQuery」經目搜尋：找到 $totalFound 部'
                : results.isEmpty
                ? '「$submittedQuery」經目編號命中 ${visiblePinned.length} 部'
                      '（${isKeywordSearchPending ? '全文搜尋中' : '全文無命中'}）'
                : offlineSearchActive
                ? '「$submittedQuery」離線搜尋：已找到 $totalFound 部、'
                      '$totalHitVolumes 卷，共 $totalTermHits 處出現'
                      '${hasMore ? '（已掃描 $offlineScannedVolumes/$offlineTotalVolumes 卷）' : ''}'
                      '${visiblePinned.isEmpty ? '' : '，另置頂 ${visiblePinned.length} 部經目命中'}'
                : '「$submittedQuery」搜尋結果：找到 $totalFound 筆結果，共 $totalTermHits 處出現'
                      '${visiblePinned.isEmpty ? '' : '，另置頂 ${visiblePinned.length} 部經目命中'}',
            style: Theme.of(
              context,
            ).textTheme.bodyMedium?.copyWith(color: const Color(0xFF687671)),
          ),
        ),
      ),
    );

    // Work 列表，每个 work 使用 sticky header
    // 篩選面板放在統計列之後、清單之前。面板預設收起，收起時只畫一列標題
    // （`_facetDataFor` 直接回舊值、不掃表）；只有展開後才算統計。
    //
    // 出現條件：
    // - **聯網**：首搜的 `facet=1` 一回來就顯示——哪怕目前只載入了 1 部作品。
    //   （真機案例：搜「一」首頁 20 行全是 T0001 的 20 卷，分組後只剩 1 組，
    //   舊的 `length>1` 門檻讓按鈕不出現、要滑著「載入更多」凑够两部才有；
    //   但聯網套用是服務端全域重查，候選與計數都是全域的，1 組也有意義。）
    //   facet 尚未回來／失敗時退回舊門檻（本地近似值只有 1 組時篩選無意義）。
    // - **離線**：候選與過濾都是本地資料，只有 1 部時篩選沒有意義，維持
    //   `length>1`；多一列標題也會把唯一卡片推出捲動快取區（測試 600px 實測）。
    // - 兩者共通：已有套用的篩選時總是要顯示（篩成 0～1 部仍要有清除入口）。
    // groupedAll 已在函式開頭算過（置頂去重要用）。
    // 已套用（聯網）／已生效（離線／經目模式）的篩選可能把結果壓到 0～1 部，
    // 這時仍要顯示面板，才有「清除／重新套用」的入口。
    final hasAppliedFilter = _facetLocalFilter
        ? _facetSelection.isNotEmpty
        : _appliedFacetSelection.isNotEmpty;
    // 聯網首搜的 facet=1 已回來（全域候選與計數就緒），一部作品也值得顯示。
    final hasGlobalFacet = !_facetLocalFilter && _serverFacet != null;
    final showFacetPanel =
        titleOnlySearch ||
        pinnedCards.isNotEmpty ||
        hasAppliedFilter ||
        hasGlobalFacet ||
        groupedAll.length > 1;
    // 這個呼叫有副作用：展開時重算並快取 `_facetData`（收起時直接回舊值）。
    // 置頂卡片一併進入統計口徑（離線併入索引、聯網與伺服器計數相加）。
    _facetDataFor(groupedAll, pinned: pinnedCards);
    if (showFacetPanel) {
      final groupedShown = _facetLocalFilter
          ? _filteredSearchResults(groupedAll)
          : groupedAll;
      slivers.add(
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
            child: _buildFacetPanel(
              visiblePinned.isEmpty
                  ? groupedShown
                  : [...visiblePinned, ...groupedShown],
            ),
          ),
        ),
      );
    }

    final groupedResults = _facetLocalFilter
        ? _filteredSearchResults(groupedAll)
        : groupedAll;
    // 編號查詢：經目卡片置頂（已按正文 work 去重、按生效篩選過濾），
    // 全文結果照常排在後面。經目模式不走這裡（列表本身就是經目命中）。
    final displayResults = visiblePinned.isEmpty
        ? groupedResults
        : [...visiblePinned, ...groupedResults];
    _keywordTotalGroups = displayResults.length;
    // 分帧泵：目标组数（keywordVisibleGroups）与实际渲染组数
    // （_keywordBuiltGroups）分离。一次建 10–20 张新卡在低端机单帧就要
    // 165–332ms（2026-12-04 日志：首屏 `at=search.firstResult`、扫完后连续
    // 捲动的 `search.more` 全程掉帧），这里每帧只放 `_keywordPumpStep` 张，
    // 落后目标就排下一帧继续补。已建卡片走 workKey 缓存，泵帧不重画旧卡。
    // 线上结果是用户一頁頁主动要来的，全部渲染、不分泵。
    // 目标不超过实际组数：捲动放行可能把目标推得比当前结果还多（日志
    // `groups=150/139`），那样泵永远追不平、白刷好几帧。
    // 經目模式與離線同：本地完整集合（最多 200 部），走分帧泵逐批放行，
    // 一次建 200 張 sticky 卡會讓單幀 build 頂到百毫秒級。
    final chunked = offlineSearchActive || titleOnlySearch;
    final wanted = chunked ? keywordVisibleGroups : displayResults.length;
    final targetGroups = wanted > displayResults.length
        ? displayResults.length
        : wanted;
    if (_keywordBuiltGroups > targetGroups) {
      // 收合／换字把目标调小后，已建数跟着降，下次再放大才会重新泵。
      _keywordBuiltGroups = targetGroups;
    }
    if (chunked && _keywordBuiltGroups < targetGroups) {
      // 離線靠掃描發布補帧；經目模式沒有發布節流，必須自己排泵，
      // 否則 built 永遠是 0，畫面上一張卡也沒有。
      _scheduleKeywordPump();
    }
    final visibleGroups = displayResults
        .take(chunked ? _keywordBuiltGroups : targetGroups)
        .toList();
    // 「剩餘」按**目标**算（不是按泵到的 built），否则泵的过程中按钮数字会
    // 一路跳动；built 只决定这一帧实际画几张卡。
    final hiddenGroups = displayResults.length - targetGroups;

    // 掃描發布快取：按 workKey 復用卡片（見 `_keywordGroupCacheByWork` 註解）。
    // 查詢詞／模式／字級變動時整串作廢；**展開狀態不進 key**——它只影響
    // 「剛被點的那一部」與「先前展開的那一部」，逐條比對即可，否則點開
    // 一部經會把畫面内全部卡片打重建（放行 170 組時那就是幾百毫秒）。
    final groupsKey =
        '$submittedQuery|'
        '${titleOnlySearch
            ? 'title'
            : offlineSearchActive
            ? 'off'
            : 'on'}|'
        '${MediaQuery.textScalerOf(context).scale(1.0)}';
    if (_keywordGroupCacheKey != groupsKey) {
      _keywordGroupCacheByWork.clear();
      _keywordGroupCacheKey = groupsKey;
    }
    final fresh = <String, WorkStickyHeader>{};
    final groups = <Widget>[];
    // 佛典模式下置頂的經目卡片同樣按「點擊開卷」渲染（無片段可展開）。
    final pinnedKeys = {for (final r in pinnedCards) resultWorkKey(r)};
    for (final result in visibleGroups) {
      final workKey = resultWorkKey(result);
      final asCatalogCard = titleOnlySearch || pinnedKeys.contains(workKey);
      final isExpanded = _expandedWorkKey == workKey;
      final expandedJuan = isExpanded ? _expandedJuanKey : null;
      final cached = _keywordGroupCacheByWork[workKey];
      if (cached != null &&
          identical(cached.result, result) &&
          cached.titleOnly == asCatalogCard &&
          cached.isExpanded == isExpanded &&
          cached.expandedJuan == expandedJuan) {
        fresh[workKey] = cached;
        groups.add(cached);
        continue;
      }
      final card = WorkStickyHeader(
        key: ValueKey('work:$workKey'),
        result: result,
        query: submittedQuery,
        workKey: workKey,
        isExpanded: asCatalogCard ? false : isExpanded,
        expandedJuan: expandedJuan,
        scrollController: resultsScrollController,
        titleOnly: asCatalogCard,
        onOpenWork: () => _openTitleOnlyResult(result),
        onJuanTap: (juanKey) {
          // 同一部經內點另一卷：收起先前那卷、展開這一卷；再點當前卷＝收起。
          final activating = _expandedJuanKey != juanKey;
          setState(() {
            _expandedJuanKey = activating ? juanKey : null;
          });
          if (activating) _expandOfflineJuan(result, juanKey);
        },
        onExpansionChanged: (expanded) {
          setState(() {
            _expandedWorkKey = expanded ? workKey : null;
            // 展開一部經＝默認打開它卷號最小的一卷（只解析這一卷）。
            _expandedJuanKey = expanded ? _firstJuanKeyOf(result) : null;
          });
          if (expanded) _expandOfflineJuan(result, _expandedJuanKey);
        },
        onPassageTap: (passage, passages) {
          Navigator.of(context)
              .push<void>(
                MaterialPageRoute(
                  builder: (_) => ScriptureReaderPage(
                    passage: passage,
                    query: submittedQuery,
                    searchHits: passages,
                    initialHitIndex: passages.indexOf(passage),
                  ),
                ),
              )
              .then((_) => _loadHomeSections());
        },
      );
      groups.add(card);
      fresh[workKey] = card;
    }
    _keywordGroupCacheByWork = fresh;
    slivers.addAll(groups);

    // 离线／经目模式的"显示更多"按钮（本地完整集合，分帧泵放行）。
    if (chunked &&
        (hiddenGroups > 0 || keywordVisibleGroups > resultSectionPageSize)) {
      slivers.add(
        SliverToBoxAdapter(
          child: Center(
            child: TextButton(
              onPressed: () => setState(() {
                if (hiddenGroups > 0) {
                  keywordVisibleGroups += resultSectionPageSize;
                } else {
                  keywordVisibleGroups = initialKeywordVisibleGroups;
                }
              }),
              child: Text(
                hiddenGroups > 0 ? '顯示更多作品（剩餘 $hiddenGroups 部）' : '收合多顯示的作品',
              ),
            ),
          ),
        ),
      );
    }

    // loadMore 错误提示
    if (loadMoreError != null) {
      slivers.add(
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 12, 24, 0),
            child: Text(loadMoreError!, textAlign: TextAlign.center),
          ),
        ),
      );
    }

    // "载入更多结果"按钮
    if (hasMore && !offlineSearchActive) {
      slivers.add(
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 16, 24, 0),
            child: Center(
              child: FilledButton.tonalIcon(
                onPressed: isLoadingMore ? null : loadMore,
                icon: isLoadingMore
                    ? const SizedBox.square(
                        dimension: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.expand_more_rounded),
                label: Text(isLoadingMore ? '載入中…' : '載入更多結果'),
              ),
            ),
          ),
        ),
      );
    } else if (!hasMore && !offlineSearchActive) {
      slivers.add(
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 20, 24, 0),
            child: Text('已載入全部 $totalFound 筆結果', textAlign: TextAlign.center),
          ),
        ),
      );
    }

    // 离线扫描控制
    if (offlineSearchActive) {
      slivers.add(
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 12, 24, 0),
            child: _buildOfflineScanControls(),
          ),
        ),
      );
    }

    // 底部间距
    slivers.add(SliverToBoxAdapter(child: const SizedBox(height: 32)));

    return slivers;
  }

  Widget _buildOfflineScanControls() {
    final session = offlineSearchSession;
    final scanning = session?.scanning ?? false;
    final finished = session?.finished ?? true;
    if (finished) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            scanning
                ? '離線掃描中…已掃描 $offlineScannedVolumes/$offlineTotalVolumes 卷，目前找到 $totalFound 部'
                : '已暫停掃描（已掃描 $offlineScannedVolumes/$offlineTotalVolumes 卷）',
            textAlign: TextAlign.center,
            style: Theme.of(
              context,
            ).textTheme.bodySmall?.copyWith(color: const Color(0xFF687671)),
          ),
          const SizedBox(height: 8),
          Center(
            child: OutlinedButton.icon(
              onPressed: _toggleOfflineScan,
              icon: Icon(
                scanning ? Icons.pause_rounded : Icons.play_arrow_rounded,
                size: 18,
              ),
              label: Text(scanning ? '暫停掃描' : '繼續掃描'),
            ),
          ),
        ],
      ),
    );
  }
}

class _HomeHistorySection extends StatelessWidget {
  const _HomeHistorySection({
    required this.title,
    required this.icon,
    required this.items,
    required this.onTap,
    this.onClear,
    this.onMore,
    this.moreLabel,
  });

  final String title;
  final IconData icon;
  final List<ReaderBookmark> items;
  final ValueChanged<ReaderBookmark> onTap;
  final VoidCallback? onClear;
  final VoidCallback? onMore;
  final String? moreLabel;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 18),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(icon, size: 18),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                displayText(title, context),
                style: Theme.of(
                  context,
                ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            if (onClear != null)
              TextButton(
                onPressed: onClear,
                child: Text(displayText('清空', context)),
              ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.only(left: 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final item in items)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(displayText(item.title, context)),
                  subtitle: Text(
                    displayText(
                      '${item.work}　卷 ${item.juan}'
                      '${item.linehead == null ? '' : ' · ${item.linehead!.split('_p').last}'}',
                      context,
                    ),
                  ),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => onTap(item),
                ),
              if (onMore != null)
                Align(
                  alignment: Alignment.center,
                  child: TextButton(
                    onPressed: onMore,
                    child: Text(displayText(moreLabel ?? '顯示全部', context)),
                  ),
                ),
            ],
          ),
        ),
      ],
    ),
  );
}
