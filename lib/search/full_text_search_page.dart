import 'dart:async';
import 'package:flutter/material.dart' hide Text;
import 'package:flutter/foundation.dart';
import '../scripture/models.dart';
import '../scripture/offline_scan.dart';
import '../download/catalog_cache.dart';
import '../search/candidates.dart';
import '../search/conversion.dart';
import '../search/history.dart';
import '../search/offline_preference.dart';
import '../search/search_input.dart';
import '../settings/display_settings.dart';
import '../reader/reader_page.dart';
import 'search_api.dart';
import 'search_facets.dart';
import '../settings/display_settings_ui.dart';
import '../widgets/display_text.dart';
import '../widgets/result_widgets.dart';

class FullTextSearchPage extends StatefulWidget {
  const FullTextSearchPage({super.key, required this.initialQuery});

  final String initialQuery;

  @override
  State<FullTextSearchPage> createState() => _FullTextSearchPageState();
}

class FullTextSearchSnapshot {
  const FullTextSearchSnapshot({
    required this.results,
    required this.nextStart,
    required this.totalFound,
    required this.totalTermHits,
    this.hasMore = false,
    this.facet,
  });

  final List<ScriptureSearchResult> results;
  final int nextStart;
  final int totalFound;
  final int totalTermHits;
  final bool hasMore;

  /// 該次請求（新搜尋／套用篩選的首页）回傳的全域分面計數；分頁請求沒有。
  /// 命中快取時直接頂回，面板才不會在第二次查同一字時退回近似值。
  final FacetData? facet;
}

class FullTextSearchCache {
  /// 快照会钉住整批结果（含离线待展开命中），十连搜不能让十份都常驻。
  static const int maxSnapshots = 3;

  static final Map<String, FullTextSearchSnapshot> _snapshots = {};

  /// `filterKey`＝篩選簽名（未篩選為空字串）：帶篩選的快照與無篩選的必須
  /// 分開存，否則套用篩選回來的 20 筆會被下一次同字查詢當成完整結果頂屏。
  static String _key(String query, bool offline, String filterKey) =>
      '${offline ? 'offline' : 'online'}:$query|$filterKey';

  static FullTextSearchSnapshot? get(
    String query, {
    required bool offline,
    String filterKey = '',
  }) {
    final key = _key(query, offline, filterKey);
    final snapshot = _snapshots.remove(key);
    if (snapshot == null) return null;
    _snapshots[key] = snapshot;
    return snapshot;
  }

  static void remember(
    String query, {
    required bool offline,
    required List<ScriptureSearchResult> results,
    required int nextStart,
    required int totalFound,
    required int totalTermHits,
    bool hasMore = false,
    String filterKey = '',
    FacetData? facet,
  }) {
    final key = _key(query, offline, filterKey);
    _snapshots.remove(key);
    _snapshots[key] = FullTextSearchSnapshot(
      results: List.unmodifiable(results),
      nextStart: nextStart,
      totalFound: totalFound,
      totalTermHits: totalTermHits,
      hasMore: hasMore,
      facet: facet,
    );
    while (_snapshots.length > maxSnapshots) {
      _snapshots.remove(_snapshots.keys.first);
    }
  }

  static void forget(
    String query, {
    required bool offline,
    String filterKey = '',
  }) => _snapshots.remove(_key(query, offline, filterKey));

  static void debugReset() => _snapshots.clear();
}

/// 清空全文搜尋結果快取（僅供測試使用）。
@visibleForTesting
void resetFullTextSearchCache() => FullTextSearchCache.debugReset();

class _FullTextSearchPageState extends State<FullTextSearchPage> {
  late final TextEditingController controller;
  final ScrollController scrollController = ScrollController();
  List<ScriptureSearchResult> results = const [];
  String submittedQuery = '';
  String? error;
  bool loading = false;
  bool loadingMore = false;
  bool offlineMode = false;
  bool hasMore = false;
  int nextStart = 0;
  int totalFound = 0;
  int totalTermHits = 0;
  int scannedVolumes = 0;
  int totalVolumes = 0;
  OfflineScanSession? offlineSession;

  @override
  void initState() {
    super.initState();
    controller = TextEditingController(text: widget.initialQuery);
    scrollController.addListener(_onScroll);
    if (widget.initialQuery.trim().isNotEmpty) {
      final query = SimplifiedTraditionalConverter.convert(
        widget.initialQuery.trim(),
      );
      final cached = FullTextSearchCache.get(query, offline: offlineMode);
      if (cached != null) {
        submittedQuery = query;
        results = cached.results;
        nextStart = cached.nextStart;
        totalFound = cached.totalFound;
        totalTermHits = cached.totalTermHits;
        hasMore = cached.hasMore;
      } else {
        WidgetsBinding.instance.addPostFrameCallback((_) => search());
      }
    }
  }

  void _onScroll() {
    if (scrollController.hasClients &&
        scrollController.position.extentAfter < 400 &&
        hasMore &&
        !loading &&
        !loadingMore) {
      setState(() => loadingMore = true);
      _loadPage(submittedQuery, nextStart);
    }
  }

  Future<void> search() async {
    final raw = controller.text.trim();
    if (raw.isEmpty) return;
    final query = await preferredQueryForInput(raw);
    await _runSearch(raw, query);
  }

  Future<void> _onSearchSelection(SearchSelection selection) async {
    final raw = selection.rawInput.trim();
    if (raw.isEmpty) return;
    await _runSearch(raw, selection.query);
  }

  Future<void> _runSearch(String raw, String query) async {
    if (raw.isEmpty || query.isEmpty) return;
    try {
      await recordSearchSelection(raw, query);
    } catch (_) {
      // 記錄失敗不影響搜尋。
    }
    if (!mounted) return;
    FocusScope.of(context).unfocus();
    if (kIsWeb) {
      setState(() {
        submittedQuery = query;
        results = const [];
        totalFound = 0;
        loading = false;
        error = 'CBETA 搜尋服務未開放網頁跨域存取；請使用桌面或行動版 App 搜尋。';
      });
      return;
    }
    setState(() {
      loading = true;
      loadingMore = false;
      error = null;
      // 離線模式：不請求線上全文，直接掃本地經卷。
      offlineMode = offlineModeListenable.value;
      hasMore = false;
      scannedVolumes = 0;
      totalVolumes = 0;
      offlineSession = null;
      submittedQuery = query;
      results = const [];
      nextStart = 0;
      totalTermHits = 0;
    });
    await _loadPage(query, 0);
  }

  Future<void> _loadPage(String query, int start) async {
    try {
      if (offlineMode) {
        final session = offlineSession ??= OfflineScanSession(
          query,
          // 與首頁一致：用內建經目的 CBETA 順序排作品，對齊線上結果。
          workOrder: CatalogCache.instance.workOrder,
        );
        await session.prepare();
        await session.scanChunk();
        if (!mounted) return;
        _applyOfflineScanPage(query, session.current);
        return;
      }
      final batch = await fetchSearchBatch(query, start: start);
      if (!mounted) return;
      setState(() {
        results = [...results, ...batch.results];
        nextStart = batch.nextStart;
        totalFound = batch.totalFound;
        totalTermHits = batch.totalTermHits;
        hasMore = batch.hasMore;
        loading = false;
        loadingMore = false;
        FullTextSearchCache.remember(
          query,
          offline: false,
          results: results,
          nextStart: nextStart,
          totalFound: totalFound,
          totalTermHits: totalTermHits,
          hasMore: hasMore,
        );
      });
    } catch (exception) {
      if (!mounted) return;
      setState(() {
        error = isNetworkFailure(exception)
            ? '無法連接 CBETA 伺服器；請改用離線模式後再搜尋。'
            : '全文搜尋失敗：$exception';
        loading = false;
        loadingMore = false;
      });
    }
  }

  void _applyOfflineScanPage(String query, OfflineScanProgress progress) {
    setState(() {
      results = progress.results;
      nextStart = progress.results.length;
      totalFound = progress.results.length;
      totalTermHits = progress.termHits;
      hasMore = !progress.finished;
      scannedVolumes = progress.scannedVolumes;
      totalVolumes = progress.totalVolumes;
      loading = false;
      loadingMore = false;
      FullTextSearchCache.remember(
        query,
        offline: true,
        results: results,
        nextStart: nextStart,
        totalFound: totalFound,
        totalTermHits: totalTermHits,
        hasMore: hasMore,
      );
    });
  }

  void _openPassage(ScripturePassage passage, List<ScripturePassage> hits) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ScriptureReaderPage(
          passage: passage,
          query: submittedQuery,
          searchHits: hits,
          initialHitIndex: hits.indexOf(passage),
        ),
      ),
    );
  }

  @override
  void dispose() {
    offlineSession?.dispose();
    scrollController
      ..removeListener(_onScroll)
      ..dispose();
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: scriptureDisplaySettings.backgroundColor,
    appBar: AppBar(
      title: const Text('全文搜尋'),
      backgroundColor: scriptureDisplaySettings.surfaceColor,
      actions: const [ScriptDisplayButton(), SettingsButton()],
    ),
    body: Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              Expanded(
                child: SearchInput(
                  controller: controller,
                  onSearch: _onSearchSelection,
                  textBuilder: (text) => displayText(text, context),
                  displayListenable: scriptureDisplaySettings,
                  decoration: InputDecoration(
                    hintText: displayText('輸入關鍵字搜尋經文…', context),
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              IconButton.filled(
                tooltip: displayText('搜尋', context),
                onPressed: search,
                icon: const Icon(Icons.search_rounded),
              ),
            ],
          ),
        ),
        if (submittedQuery.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                offlineMode
                    ? '「$submittedQuery」離線模式，已找到 $totalFound 筆'
                          '${hasMore ? '（已掃描 $scannedVolumes/$totalVolumes 卷）' : ''}'
                    : '「$submittedQuery」找到 $totalFound 筆',
              ),
            ),
          ),
        Expanded(
          child: loading && results.isEmpty
              ? const Center(child: CircularProgressIndicator())
              : error != null
              ? NoResults(message: error!)
              : results.isEmpty && !hasMore
              ? const SearchPrompt()
              : ListView(
                  controller: scrollController,
                  children: [
                    if (results.isEmpty)
                      Padding(
                        padding: const EdgeInsets.all(24),
                        child: NoResults(
                          message:
                              '正在掃描本地經卷…\n'
                              '已掃描 $scannedVolumes/$totalVolumes 卷，'
                              '目前找到 $totalFound 筆',
                        ),
                      ),
                    for (final result in results)
                      SearchResultCard(
                        result: result,
                        query: submittedQuery,
                        onPassageTap: _openPassage,
                      ),
                    if (hasMore)
                      Center(
                        child: TextButton(
                          onPressed: loadingMore
                              ? null
                              : () {
                                  setState(() => loadingMore = true);
                                  _loadPage(submittedQuery, nextStart);
                                },
                          child: Text(loadingMore ? '載入中…' : '載入更多結果'),
                        ),
                      ),
                  ],
                ),
        ),
      ],
    ),
  );
}
