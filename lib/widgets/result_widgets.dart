import 'package:flutter/material.dart' hide Text;
import 'package:flutter/rendering.dart'
    show RenderAbstractViewport, RenderSliver;
import '../scripture/models.dart';
import '../search/candidates.dart';
import '../search/history.dart';
import '../search/search_input.dart';
import '../settings/display_settings.dart';
import '../reader/reader_layout.dart';
import '../search/passage_resolver.dart';
import '../search/search_api.dart';
import 'display_text.dart';

class HomeBrand extends StatelessWidget {
  const HomeBrand({super.key, required this.onTap, this.color});

  final VoidCallback onTap;
  final Color? color;

  @override
  Widget build(BuildContext context) => GestureDetector(
    onTap: onTap,
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Image.asset(
            'assets/app_icon.png',
            width: 28,
            height: 28,
            semanticLabel: 'Fodian',
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              'Fodian 閱讀',
              style: Theme.of(context).textTheme.titleMedium?.copyWith(
                color: color,
                fontWeight: FontWeight.w800,
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    ),
  );
}

class SearchField extends StatelessWidget {
  const SearchField({
    super.key,
    required this.controller,
    required this.recentSearches,
    required this.onSearch,
    required this.onClear,
    this.onSelectionChanged,
    this.keyMatchCounter,
    this.keySuggestionFinder,
    this.countScope,
    this.anchorKey,
    this.onFilterTap,
    this.filterCount = 0,
  });

  final List<String> recentSearches;
  final TextEditingController controller;
  final ValueChanged<SearchSelection> onSearch;
  final VoidCallback onClear;
  final ValueChanged<SearchSelection?>? onSelectionChanged;
  final KeyMatchCounter? keyMatchCounter;
  final DictionaryKeySuggestionFinder? keySuggestionFinder;
  final String? countScope;
  final GlobalKey? anchorKey;

  /// 搜尋鍵左邊的「篩」按鈕：打開篩選抽屉。null 時不顯示。
  final VoidCallback? onFilterTap;

  /// 暫存中的篩選條件數，顯示為按鈕右上角徽標；0 不顯示。
  final int filterCount;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: anchorKey,
      decoration: BoxDecoration(
        color: Theme.of(context).appBarTheme.backgroundColor,
        border: Border.all(color: const Color(0xFFD8CDB8)),
        borderRadius: BorderRadius.circular(8),
        boxShadow: const [
          BoxShadow(
            color: Color(0x0A2C1810),
            blurRadius: 16,
            offset: Offset(0, 4),
          ),
        ],
      ),
      child: Row(
        children: [
          const SizedBox(width: 16),
          const Icon(Icons.search_rounded, color: Color(0xFF176B67)),
          const SizedBox(width: 12),
          Expanded(
            child: AnimatedBuilder(
              animation: scriptureDisplaySettings,
              builder: (context, _) => SearchInput(
                controller: controller,
                recentSearches: recentSearches,
                showCandidates: true,
                onSearch: onSearch,
                onSelectionChanged: onSelectionChanged,
                keyMatchCounter: keyMatchCounter,
                keySuggestionFinder: keySuggestionFinder,
                countScope: countScope,
                textBuilder: (text) => displayText(text, context),
                displayListenable: scriptureDisplaySettings,
                widthAnchorKey: anchorKey,
                decoration: InputDecoration(
                  hintText: displayText('請輸入關鍵字搜尋經典、經題或作譯者…', context),
                  border: InputBorder.none,
                  contentPadding: const EdgeInsets.symmetric(vertical: 18),
                ),
              ),
            ),
          ),
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: controller,
            builder: (context, value, child) => value.text.isEmpty
                ? const SizedBox.shrink()
                : IconButton(
                    tooltip: displayText('清除搜尋', context),
                    onPressed: onClear,
                    icon: const Icon(Icons.close_rounded),
                  ),
          ),
          if (onFilterTap != null)
            Padding(
              padding: const EdgeInsets.only(right: 2),
              child: Tooltip(
                message: displayText('結果篩選', context),
                child: InkWell(
                  onTap: onFilterTap,
                  borderRadius: BorderRadius.circular(8),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Container(
                          decoration: BoxDecoration(
                            border: Border.all(color: const Color(0xFFB9AE99)),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 3,
                          ),
                          child: Text(
                            '篩',
                            style: const TextStyle(
                              color: Color(0xFF176B67),
                              fontWeight: FontWeight.w700,
                              fontSize: 15,
                            ),
                          ),
                        ),
                        if (filterCount > 0)
                          Positioned(
                            right: -6,
                            top: -6,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 5,
                                vertical: 1,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(0xFF176B67),
                                borderRadius: BorderRadius.circular(9),
                              ),
                              child: Text(
                                '$filterCount',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.all(5),
            child: IconButton.filled(
              tooltip: displayText('搜尋經文', context),
              onPressed: () {
                final raw = controller.text.trim();
                onSearch(SearchSelection(rawInput: raw, query: ''));
              },
              icon: const Icon(Icons.search_rounded),
            ),
          ),
        ],
      ),
    );
  }
}

class SearchPrompt extends StatelessWidget {
  const SearchPrompt({super.key});

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.manage_search_rounded,
            size: 42,
            color: Theme.of(context).colorScheme.primary,
          ),
          const SizedBox(height: 12),
          Text(
            '搜尋經典與經文',
            style: Theme.of(
              context,
            ).textTheme.titleMedium?.copyWith(color: const Color(0xFF52615C)),
          ),
        ],
      ),
    ),
  );
}

class NoResults extends StatelessWidget {
  const NoResults({super.key, required this.message, this.actions = const []});

  final String message;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(
            Icons.search_off_rounded,
            size: 40,
            color: Color(0xFF82908C),
          ),
          const SizedBox(height: 12),
          Text(message, textAlign: TextAlign.center),
          if (actions.isNotEmpty) ...[
            const SizedBox(height: 16),
            Wrap(spacing: 8, runSpacing: 8, children: actions),
          ],
        ],
      ),
    ),
  );
}

class CatalogSearchMatch extends StatelessWidget {
  const CatalogSearchMatch({
    super.key,
    required this.result,
    required this.onTap,
  });

  final Map<String, dynamic> result;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final work = catalogResultWorkId(result);
    final title =
        '${result['title'] ?? result['label'] ?? result['name'] ?? work}';
    final label = title.startsWith('$work ') ? title : '$work $title';
    final byline = '${result['byline'] ?? result['author'] ?? ''}';
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        leading: const Icon(Icons.menu_book_outlined, color: Color(0xFF176B67)),
        title: Text(
          label.trim(),
          style: const TextStyle(
            color: Color(0xFF176B67),
            fontWeight: FontWeight.w600,
            fontSize: 15,
          ),
        ),
        subtitle: Text(
          byline.isEmpty ? '經目匹配 · 點擊開啟' : '經目匹配 · $byline',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(color: Color(0xFF687671), fontSize: 12),
        ),
        trailing: const Icon(
          Icons.chevron_right_rounded,
          color: Color(0xFF687671),
        ),
        onTap: onTap,
      ),
    );
  }
}

String resultWorkKey(ScriptureSearchResult result) {
  // 離線第一階段還沒有 passages，靠 workId 認得是哪一部經。
  if (result.workId.isNotEmpty) return result.workId;
  final work = result.passages.isEmpty
      ? ''
      : (result.passages.first.work ?? '');
  return work.isNotEmpty ? work : result.title;
}

/// 把同一部作品（work）跨卷的搜尋結果合併成一筆，讓結果只以作品為一級分組。
List<ScriptureSearchResult> groupResultsByWork(
  List<ScriptureSearchResult> results,
) {
  // 離線結果本來就一部經一筆；不必為了「分組」把整份命中清單與結果物件
  // 再複製一次（掃描 UI 每 500ms 發布一次，快路徑省下的是主 isolate 的持續配置）。
  final seen = <String>{};
  for (final result in results) {
    if (!seen.add(resultWorkKey(result))) return _mergeResultsByWork(results);
  }
  return results;
}

List<ScriptureSearchResult> _mergeResultsByWork(
  List<ScriptureSearchResult> results,
) {
  final order = <String>[];
  final titles = <String, String>{};
  final descriptions = <String, String>{};
  final workIds = <String, String>{};
  final passages = <String, List<ScripturePassage>>{};
  final pending = <String, List<OfflineHit>>{};
  final hitCounts = <String, int>{};
  // 篩選用的 metadata：同一部作品的藏別／部類／朝代／作譯者必然相同，取
  // 首次出現那筆即可（漏帶會讓跨卷合併後的線上結果篩不到任何維度）。
  final facets = <String, ScriptureSearchResult>{};
  for (final result in results) {
    final key = resultWorkKey(result);
    final bucket = passages[key];
    workIds.putIfAbsent(key, () => result.workId);
    facets.putIfAbsent(key, () => result);
    pending.putIfAbsent(key, () => <OfflineHit>[]).addAll(result.pendingHits);
    hitCounts[key] = (hitCounts[key] ?? 0) + result.hitCount;
    if (bucket == null) {
      order.add(key);
      passages[key] = List.of(result.passages);
      titles[key] = result.title;
      descriptions[key] = result.description;
      continue;
    }
    // 直接追加,不要再重建整個 passages 列表（原本是 O(n²) 複製）。
    bucket.addAll(result.passages);
  }
  return [
    for (final key in order)
      ScriptureSearchResult(
        title: titles[key]!,
        description: descriptions[key]!,
        passages: passages[key]!,
        workId: workIds[key]!,
        pendingHits: pending[key]!,
        hitCount: hitCounts[key] ?? 0,
        canon: facets[key]!.canon,
        category: facets[key]!.category,
        dynasty: facets[key]!.dynasty,
        creators: facets[key]!.creators,
        creatorsWithId: facets[key]!.creatorsWithId,
      ),
  ];
}

class WorkStickyHeader extends StatefulWidget {
  const WorkStickyHeader({
    super.key,
    required this.result,
    required this.query,
    required this.onPassageTap,
    required this.workKey,
    required this.isExpanded,
    required this.expandedJuan,
    required this.onJuanTap,
    required this.onExpansionChanged,
    required this.scrollController,
    this.titleOnly = false,
    this.onOpenWork,
  });

  final ScriptureSearchResult result;
  final String query;
  final void Function(ScripturePassage passage, List<ScripturePassage> passages)
  onPassageTap;
  final String workKey;
  final bool isExpanded;

  /// 目前展開的卷（由父層統一管理，保證同一時刻全畫面最多只有一部經的一卷）。
  final String? expandedJuan;

  /// 點擊其他卷的標題列：父層切到這一卷（展開那一卷、收起先前的）。
  final ValueChanged<String> onJuanTap;
  final ValueChanged<bool> onExpansionChanged;
  final ScrollController scrollController;

  /// 「僅匹配經目標題」模式：卡片沒有命中片段，點擊標題列直接開卷
  /// （[onOpenWork]）而不是展開卷清單；圖示也換成書本+箭頭。
  final bool titleOnly;
  final VoidCallback? onOpenWork;

  @override
  State<WorkStickyHeader> createState() => _WorkStickyHeaderState();
}

class _WorkStickyHeaderState extends State<WorkStickyHeader>
    with AutomaticKeepAliveClientMixin {
  bool _childrenBuilt = false;
  final _headerKey = GlobalKey();

  /// 掛在 `SliverMainAxisGroup` 上：換卷／收起時用它的 render sliver 算捲動目標。
  /// 經級標頭釘選時子節點可能不在繪製範圍（`_headerKey.currentContext` 為 null），
  /// 但群組本身在互動當下一定有 geometry，靠它才能穩定捲回頂部。
  final _groupKey = GlobalKey();

  /// 展開卷的命中列分頁；同一時刻只有一卷展開，換卷時重置。
  int _visiblePassages = resultSectionPageSize;

  /// 用戶剛點過、期待釘在經級標頭下方的卷（null＝剛收起卷，釘回群組頂）。
  /// 選中卷的摘要是非同步解析的（`_expandOfflineJuan`），點擊當下它下方
  /// 可能只有幾十 px 的占位，捲動目標超過 `maxScrollExtent` 被 clamp 回來，
  /// 選中卷前面的摺疊卷列會露在上方。摘要（或更後的卷列）陸續落地時，
  /// `didUpdateWidget` 的 post-frame 重算目標再滑一次，直到真正到位。
  String? _pendingRevealJuan;
  bool _pendingReveal = false;

  /// 登記 pending 時停在的捲動位置（被 clamp 後的實際值）。摘要落地後若
  /// 用戶已自己滑走（位置 ≠ 這個值），就放棄補滑，不把視窗強拉回去。
  double _pendingRevealAt = double.nan;

  /// 本次收起是不是用戶點**自己的**經級標頭觸發（`onToggle` 收起分支登記）。
  /// 父層因展開另一部經而收起本部時不算：那種被動收起若照常釘回本部群組頂，
  /// 會把剛點的下部經的畫面拽回上一部經的置頂位置（用戶回報）。
  bool _collapseByToggle = false;

  @override
  bool get wantKeepAlive => widget.isExpanded;

  @override
  void initState() {
    super.initState();
    // 父層可能在第一次 build 就把這一經設成展開（用戶點開的經正好是新放行
    // 的最后一項），這時不會再走 onToggle／didUpdateWidget，必須直接視為已建立。
    _childrenBuilt = widget.isExpanded;
  }

  @override
  void didUpdateWidget(WorkStickyHeader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isExpanded && !_childrenBuilt) {
      setState(() => _childrenBuilt = true);
    }
    // 經級收起時把卡片釘回視窗頂部（換卷的捲動由 `onTap` 同步處理，見
    // `handleJuanTap`）。默認展開（oldWidget.isExpanded=false）不搶捲動。
    // 只認「用戶點自己的標頭收起」：展開另一部經時父層會把本部一起收起
    // （同一時刻只有一部展開），被動收起照常釘回本部群組頂的話，會把畫面
    // 從剛點的那部經拽回上一部經的置頂位置。
    final workCollapsed = oldWidget.isExpanded && !widget.isExpanded;
    if (workCollapsed) {
      final selfCollapse = _collapseByToggle;
      _collapseByToggle = false;
      if (selfCollapse) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _revealActiveJuan();
        });
      } else {
        // 被動收起（另一部經展開／模式切換）：舊 pending 直接作廢，
        // 不讓後續重建的 `_finishPendingReveal` 補滑回本部。
        _pendingReveal = false;
      }
    }
    // 展開時卷清單是本次才建立（`_childrenBuilt`）：`onToggle` 同步跳時目標
    // 幾何可能還不含新卷列，或摘要尚未落地被 clamp。重建後 post-frame 再算
    // 一次，沒到位就補滑（同樣處理「點經名沒置頂」）。
    final workExpanded = !oldWidget.isExpanded && widget.isExpanded;
    if (workExpanded && _pendingReveal) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _finishPendingReveal();
      });
    }
    // 切到另一卷：命中列分頁從第一頁重新開始。
    if (oldWidget.expandedJuan != widget.expandedJuan) {
      _visiblePassages = resultSectionPageSize;
    }
    // 換卷／收起後群組高度會變（舊卷摘要移除、新卷摘要非同步補回）；
    // 點擊當下的同步跳若被 maxScrollExtent clamp 過，結果仍停在「選中卷
    // 上方露著前幾卷」的位置。每次重建後 post-frame 再算一次目標，
    // 內容變高就補滑到位（用戶回報：選卷9 時 1~8 卷標題還在上面）。
    if (_pendingReveal) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _finishPendingReveal();
      });
    }
  }

  /// 經級標頭高度（`_WorkStickyHeaderDelegate.maxExtent`）。
  ///
  /// 隨系統字級放大：裝置字級 >1 時固定 60/80 會裝不下縮放後的標題+
  /// 描述（實測日誌 `A RenderFlex overflowed by 9.0 pixels`，result_widgets
  /// 的標頭 Column），釘選後溢出的不透明表頭蓋住選中卷/命中首列，看起來
  /// 就是「跳转位置不正確」。字級 1.0 時與舊固定值完全相同。
  double get _textScale =>
      MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 3.0);

  double get _workHeaderExtent =>
      (widget.result.description.isEmpty ? 60 : _workHeaderDescExtent) *
          _textScale +
      _titleExtraExtent;

  static const double _workHeaderDescExtent = 80;

  /// 經級標頭**釘選時**實際佔據的高度（`_WorkStickyHeaderDelegate.minExtent`，
  /// 含字級縮放）。不透明、蓋滿螢幕 0..pin，選中卷之前的摺疊卷列捲進來後
  /// 正好被它遮住。
  double get _workHeaderPinExtent => 60 * _textScale + _titleExtraExtent;

  /// 經名換行時經級標頭要額外預留的高度（`(行數−1)×單行高`）。
  /// build 時依 `_measureTitle()` 更新；捲動目標計算與 delegate 共用同一
  /// 個數字，釘頂位置才不會偏。
  double _titleExtraExtent = 0;

  /// 經名過長換行顯示：量出經級標頭裡標題實際排幾行、單行多高。
  /// 結果按（標題、可用寬、字級、titleOnly）快取：捲動每幀都會重建標頭，
  /// 不該每幀重跑 TextPainter layout。
  ///
  /// pinned header 的高度是佈局前先定的固定值（`minExtent`／`maxExtent`），
  /// 標題換行必須先把多出的行高預留進標頭高度，否則第二行會被釘選標頭
  /// 裁掉（舊版直接 `maxLines: 1` + ellipsis，長經名顯示成「…」）。
  /// 寬度＝螢幕寬減掉標頭列的固定內縮（外層 40×2、內層 12×2、圖示 24＋
  /// 間隔 12、經目模式右箭頭 24）。簡繁顯示轉換是字對字映射，行數不變，
  /// 量原文即可；字級用 `_textScale`（與標頭高度同一個縮放係數）。
  Object? _titleFitKey;
  ({int lines, double extra})? _titleFitValue;

  ({int lines, double extra}) _measureTitle() {
    // 量「顯示轉換後」的文字：渲染端（自定義 `Text`）會再做一次簡繁轉換，
    // 繁簡字寬不完全相同，量原文可能少算一行。`displayText` 內的
    // `ScriptDisplayScope.dependOn` 會讓簡繁切換時重建，轉換後的文字也進
    // 快取 key，設定改變就能重算。
    final display = displayText(widget.result.title, context);
    final cacheKey = (
      display,
      MediaQuery.sizeOf(context).width,
      _textScale,
      widget.titleOnly,
    );
    if (_titleFitKey == cacheKey && _titleFitValue != null) {
      return _titleFitValue!;
    }
    final value = _measureTitleUncached(display);
    _titleFitKey = cacheKey;
    _titleFitValue = value;
    return value;
  }

  ({int lines, double extra}) _measureTitleUncached(String display) {
    const style = TextStyle(
      color: Color(0xFF176B67),
      fontWeight: FontWeight.w700,
      fontSize: 16,
    );
    final scaler = TextScaler.linear(_textScale);
    final text = TextSpan(text: display, style: style);
    // 標題 Expanded 可用的寬度：螢幕寬減標頭列的固定內縮（外層 40×2、
    // 內層 12×2、圖示 24＋間隔 12、經目模式右箭頭 24）。
    final width =
        MediaQuery.sizeOf(context).width -
        80 /* 外層水平內距 */ -
        24 /* 內層水平內距 */ -
        36 /* 圖示＋間隔 */ -
        (widget.titleOnly ? 24 : 0);
    final single = TextPainter(
      text: text,
      textDirection: Directionality.of(context),
      textScaler: scaler,
      maxLines: 1,
    )..layout();
    final singleHeight = single.height;
    single.dispose();
    final wrapped = TextPainter(
      text: text,
      textDirection: Directionality.of(context),
      textScaler: scaler,
    );
    wrapped.layout(maxWidth: width > 0 ? width : 1);
    final lines = wrapped.computeLineMetrics().length;
    final wrappedHeight = wrapped.height;
    wrapped.dispose();
    // 換行預留的高度＝換行後總高減單行高（用實際排版高度，含行距，
    // 比 `行數×單行高` 準確）。單行時為 0。
    final extra = lines > 1 ? wrappedHeight - singleHeight : 0.0;
    return (lines: lines < 1 ? 1 : lines, extra: extra < 0 ? 0 : extra);
  }

  /// 卷級標頭列高度（`_JuanHeaderDelegate`／`_JuanHeaderRow` 共用，含字級
  /// 縮放：行高 40*s + 下邊距 4）。跳轉目標用它乘選中卷前的卷列數，必須
  /// 和實際渲染高度一致，否則大字級下釘頂位置差幾十 px（用戶回報「跳转
  /// 位置不正確」）。
  double get _juanRowExtent => 40 * _textScale + 4;

  /// 指定卷在卷清單裡的序號（前面有幾個摺疊卷列）；null／找不到＝0。
  int _indexOfJuan(String? key) {
    if (key == null) return 0;
    final juans = _juanSections();
    for (var index = 0; index < juans.length; index++) {
      if (juans[index].key == key) return index;
    }
    return 0;
  }

  /// 讓選中卷釘在經級標頭正下方所需的捲動位置（**未 clamp**，用目前幾何算）。
  ///
  /// 經級標頭 pinned 後只佔 `minExtent`（60px＋經名換行預留 `_titleExtraExtent`）
  /// 且不透明（`Material(cardColor)`
  /// 蓋滿 0..pin），選中卷之前那幾條 44px 卷列捲進來後落在 0..pin 被它蓋住，
  /// **不需要**再往上多推一個標頭高。選中卷標頭的自然群組內頂部＝
  /// `maxExtent + activeIndex*44`，要讓它釘到經級標頭下緣（螢幕 y=60），
  /// 捲動量只需 `groupTop + (maxExtent - minExtent) + activeIndex*44`。
  ///
  /// 若像舊版那樣加上整個 `_workHeaderExtent`（60/80），選中卷標頭仍會被釘到
  /// y=60（看起來對），但**它下方的命中內容會多捲一個標頭高（~60px≈一兩行）**、
  /// 藏到釘選標頭後面，使用者得再往下滑一兩行才看到第一筆命中（用戶回報
  /// 「上滑過頭」，不限最後一卷、中間卷也必現）。
  ///
  /// 群組上方的內容（經目／字典分區、前面的作品）不隨換卷改變，群組頂在
  /// 換卷前後相同；`(maxExtent-minExtent)` 與 `activeIndex*44` 都與哪一卷展開
  /// 無關，所以可以在點擊當下、重建之前就同步 `jumpTo`——post-frame 會先畫一幀
  /// 「舊位置＋新高度」的內容再折回（闪烁），同步跳則那一幀不出現。選中卷本身／
  /// 之後的內容會隨摘要非同步落地變高變矮，只影響 `maxScrollExtent`（目標可能
  /// 被 clamp），由 `_finishPendingReveal` 在內容補齊後再滑到位。
  double? _revealRawTarget(String? activeKey) {
    final groupContext = _groupKey.currentContext;
    if (groupContext == null) return null;
    final groupObject = groupContext.findRenderObject();
    if (groupObject is! RenderSliver || !groupObject.attached) return null;
    final viewport = RenderAbstractViewport.maybeOf(groupObject);
    if (viewport == null || !widget.scrollController.hasClients) return null;
    final groupTop = viewport.getOffsetToReveal(groupObject, 0).offset;
    // 沒有展開卷（整部經收起）：釘回群組頂即可，不加任何標頭內縮。
    if (activeKey == null) return groupTop;
    final activeIndex = _indexOfJuan(activeKey);
    final headerInset = _workHeaderExtent - _workHeaderPinExtent;
    return groupTop + headerInset + activeIndex * _juanRowExtent;
  }

  /// `_revealRawTarget` 再 clamp 到目前可捲範圍。
  double? _revealTargetFor(String? activeKey) {
    final raw = _revealRawTarget(activeKey);
    if (raw == null) return null;
    final position = widget.scrollController.position;
    return raw.clamp(position.minScrollExtent, position.maxScrollExtent);
  }

  /// 卷列點擊：先同步跳到選中卷（消闪烁、把前面的摺疊卷列藏到經級標頭後），
  /// 再通知父層切換狀態，並登記 pending——摘要非同步落地後由
  /// `_finishPendingReveal` 補滑到位。newActive 與父層 `onJuanTap` 的 toggle 一致。
  void _handleJuanTap(String key) {
    final newActive = widget.expandedJuan == key ? null : key;
    final target = _revealTargetFor(newActive);
    if (target != null) widget.scrollController.jumpTo(target);
    _pendingRevealJuan = newActive;
    _pendingReveal = target != null;
    _pendingRevealAt = target ?? double.nan;
    widget.onJuanTap(key);
  }

  /// 重建後補滑：內容（選中卷摘要／更後的卷列）變高讓目標變得可達時，
  /// 把被 clamp 的捲動位置推到真正到位；仍不夠高就留著 pending 等下一批
  /// 內容落地。
  ///
  /// 「用戶已自己滑走」的判定：位置既不在上次停靠的點（`_pendingRevealAt`）、
  /// 也不貼著當前 `maxScrollExtent`（群組驟短時 Flutter 自己會把位置 clamp
  /// 到 max，那不是用戶動過）→ 放棄補滑，不把視窗強拉回去。
  void _finishPendingReveal() {
    if (!mounted || !_pendingReveal) return;
    // 整部經收起：舊 pending 作廢（收起由 workCollapsed 分支兜底）。
    if (!widget.isExpanded) {
      _pendingReveal = false;
      return;
    }
    final raw = _revealRawTarget(_pendingRevealJuan);
    if (raw == null || !widget.scrollController.hasClients) {
      _pendingReveal = false;
      return;
    }
    final position = widget.scrollController.position;
    final untouched =
        (position.pixels - _pendingRevealAt).abs() <= 1 ||
        (position.pixels - position.maxScrollExtent).abs() <= 1;
    if (!untouched) {
      _pendingReveal = false;
      return;
    }
    final target = raw.clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if ((target - position.pixels).abs() > 1) {
      widget.scrollController.jumpTo(target);
    }
    _pendingRevealAt = target;
    // 目標已可達（沒被 clamp）→ 收工；否則留 pending 等下批內容。
    if ((target - raw).abs() < 1) _pendingReveal = false;
  }

  /// 把「選中的那一卷」直接釘在經級標頭下方，並讓它上方的摺疊卷列捲到
  /// 經級標頭之後（被不透明的經級標頭蓋住），只留經級標頭＋選中卷標頭。
  ///
  /// 兩個問題一起解：
  /// 1. **闪烁**——用 `jumpTo`（瞬間到位）取代 `animateTo`，不會先掃過中間
  ///    的其他經文再折回。
  /// 2. **選中卷上方還有摺疊卷列**——目標不是群組頂（那會讓選中卷排在
  ///    前面幾條摺疊卷列之後、甚至疊在經級標頭上），而是「經級標頭高度 ＋
  ///    選中卷之前的摺疊卷列總高」，把那些卷列推到經級標頭之上藏起來。
  ///
  /// 經級收起後的兜底：釘回群組頂（換卷已由 `_handleJuanTap` 同步處理）。
  void _revealActiveJuan() {
    if (!mounted) return;
    _pendingReveal = false;
    final target = _revealTargetFor(null);
    if (target == null) {
      _scrollToHeader();
      return;
    }
    final position = widget.scrollController.position;
    if ((target - position.pixels).abs() < 1) return;
    widget.scrollController.jumpTo(target);
  }

  void _scrollToHeader() {
    final context = _headerKey.currentContext;
    if (context != null) {
      // 瞬時到位：動畫掃過中間內容會造成闪烁。
      Scrollable.ensureVisible(context, alignment: 0.0);
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);

    // 同一時刻最多只展開一部經的一卷：展開哪一卷完全由父層的
    // `expandedJuan` 決定（null＝本部的卷全部收起）。
    final activeJuan = widget.isExpanded ? widget.expandedJuan : null;
    // 摺疊狀態下卷清單根本不會渲染：`_juanSections()` 要遍歷這部經的全部
    // 待展開命中並建 Map／排序，離線掃描每 500ms 發布一次、每次重建首屏全部組，
    // 命中多的作品光這一段就能把單幀 build 頂到百毫秒級（perf.log
    // `at=search.scroll` 的 buildMax 爆掉、低端機滑不動）。只有真的展開且
    // 已建立子節點時才算，摺疊時回傳常數空清單。
    final juans = (widget.isExpanded && _childrenBuilt)
        ? _juanSections()
        : const <_JuanSection>[];

    // 經名換行：先量行數，把多出的行高預留進標頭高度（delegate 與捲動
    // 目標計算共用）。
    final titleFit = _measureTitle();
    _titleExtraExtent = titleFit.extra;

    return SliverMainAxisGroup(
      key: _groupKey,
      slivers: [
        SliverPersistentHeader(
          pinned: true,
          delegate: _WorkStickyHeaderDelegate(
            headerKey: _headerKey,
            title: widget.result.title,
            description: widget.result.description,
            isExpanded: widget.isExpanded,
            scale: _textScale,
            titleLines: titleFit.lines,
            titleExtra: _titleExtraExtent,
            titleOnly: widget.titleOnly,
            onToggle: () {
              // 經目模式：沒有片段可展開，點標題列＝直接開這部經。
              if (widget.titleOnly) {
                widget.onOpenWork?.call();
                return;
              }
              final newExpanded = !widget.isExpanded;
              // 收起要區分「用戶點自己的標頭」與「父層因展開別部經而收起本部」：
              // 只有前者該把卡片釘回群組頂（見 didUpdateWidget 的 workCollapsed）。
              if (!newExpanded) _collapseByToggle = true;
              // 點經名：展開要把這部經釘到視窗頂端（同卷列的 `_handleJuanTap`：
              // 先同步跳、再改狀態，避免 post-frame 先畫一幀跳下去的其他內容）。
              // 舊版「展開不搶捲動」→ 點畫面上的經名時若它不在頂部，展開後
              // 仍停在中間，看起來就是「点 header 没有置顶 / 定位不准」。
              // 收起釘回群組頂；展開釘到新卷清單（含第一條卷標頭），目標取
              // 目前的群組幾何——群組上方內容不隨展開改變，所以和換卷一樣可
              // 以同步跳，不會闪。
              final activeJuan = newExpanded ? widget.expandedJuan : null;
              final target = _revealTargetFor(activeJuan);
              if (target != null) widget.scrollController.jumpTo(target);
              _pendingRevealJuan = activeJuan;
              _pendingReveal = newExpanded && target != null;
              _pendingRevealAt = target ?? double.nan;
              widget.onExpansionChanged(newExpanded);
              if (newExpanded && !_childrenBuilt) {
                setState(() => _childrenBuilt = true);
              }
            },
          ),
        ),
        if (widget.isExpanded && _childrenBuilt)
          for (final juan in juans) ...[
            // 卷序維持數字序（1、2、…）：只有展開中的那一卷釘選在經級標頭
            // 下方，其餘卷列是普通 sliver（多個 pinned header 會全部疊在視窗
            // 頂端）。選中卷上方的摺疊卷列靠「捲動到它」推到不透明的經級標頭
            // 後面藏起來——目標見 `_revealTargetFor`，並由 `_scheduleReveal`
            // 在該卷摘要非同步落地後再滑一次（解「選靠後的卷時，前面的卷還
            // 露在選中卷上方」：點擊當下卷9 下方只有一條載入中佔位，捲動目標
            // 超過 maxScrollExtent 會被 clamp 回來）。
            if (juan.key == activeJuan)
              SliverPersistentHeader(
                pinned: true,
                delegate: _JuanHeaderDelegate(
                  label: juan.label,
                  hitCount: juan.hitCount,
                  isActive: true,
                  scale: _textScale,
                  onTap: () => _handleJuanTap(juan.key),
                ),
              )
            else
              SliverToBoxAdapter(
                child: _JuanHeaderRow(
                  label: juan.label,
                  hitCount: juan.hitCount,
                  isActive: false,
                  scale: _textScale,
                  onTap: () => _handleJuanTap(juan.key),
                ),
              ),
            if (juan.key == activeJuan) ..._buildJuanContent(juan),
          ],
      ],
    );
  }

  /// 卷清單：已展開卷（有摘要）與待展開卷（只有卷號）合併，按卷號排序。
  List<_JuanSection> _juanSections() {
    final byJuan = <String, List<ScripturePassage>>{};
    for (final passage in widget.result.passages) {
      byJuan.putIfAbsent(passage.juan ?? '', () => []).add(passage);
    }
    final pendingByJuan = <String, int>{};
    for (final hit in widget.result.pendingHits) {
      pendingByJuan[hit.juan] = (pendingByJuan[hit.juan] ?? 0) + hit.count;
    }
    final keys = {...byJuan.keys, ...pendingByJuan.keys}.toList()
      ..sort(_compareJuanKeys);
    return [
      for (final key in keys)
        _JuanSection(
          key: key,
          label: _juanLabel(key),
          passages: byJuan[key] ?? const [],
          pendingCount: pendingByJuan[key] ?? 0,
        ),
    ];
  }

  static int _compareJuanKeys(String left, String right) {
    final a = int.tryParse(left);
    final b = int.tryParse(right);
    if (a != null && b != null) return a.compareTo(b);
    if (a != null) return -1;
    if (b != null) return 1;
    return left.compareTo(right);
  }

  static String _juanLabel(String key) {
    if (key.isEmpty) return '本卷';
    return int.tryParse(key) != null ? '卷$key' : key;
  }

  /// 展開中那一卷的內容：摘要命中列＋「顯示更多命中」分頁。
  ///
  /// 縮進階梯：經級標頭 40 → 卷級標頭 48 → 卷內容卡 56，讓卷層比經層
  /// 再往內一層（右側維持 40，不壓縮文字寬度）。
  List<Widget> _buildJuanContent(_JuanSection juan) {
    if (juan.passages.isEmpty) {
      // 離線第一階段只有卷號，這一卷的摘要還在做 HTML 比對。
      return [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(56, 6, 40, 10),
            child: Text(
              '找到 ${juan.pendingCount} 處命中，正在載入經文摘要…',
              style: Theme.of(
                context,
              ).textTheme.bodyMedium?.copyWith(color: const Color(0xFF687671)),
            ),
          ),
        ),
      ];
    }
    final shown = juan.passages.take(_visiblePassages).toList();
    final remaining = juan.passages.length - shown.length;
    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(56, 0, 40, 8),
          child: Card(
            margin: EdgeInsets.zero,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < shown.length; i++) ...[
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: PassageResultTile(
                      passage: shown[i],
                      query: widget.query,
                      onTap: () =>
                          widget.onPassageTap(shown[i], widget.result.passages),
                    ),
                  ),
                  if (i != shown.length - 1 || remaining > 0)
                    const Divider(height: 1, indent: 16, endIndent: 16),
                ],
                if (remaining > 0)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 4,
                    ),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton(
                        onPressed: () => setState(
                          () => _visiblePassages += resultSectionPageSize,
                        ),
                        child: Text('顯示更多命中（剩餘 $remaining 筆）'),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    ];
  }
}

/// 一部經在卷級 UI 裡的一節：卷號、摘要與尚未展開的命中數。
class _JuanSection {
  const _JuanSection({
    required this.key,
    required this.label,
    required this.passages,
    required this.pendingCount,
  });

  final String key;
  final String label;
  final List<ScripturePassage> passages;
  final int pendingCount;

  int get hitCount => passages.length + pendingCount;
}

class _WorkStickyHeaderDelegate extends SliverPersistentHeaderDelegate {
  _WorkStickyHeaderDelegate({
    required this.headerKey,
    required this.title,
    required this.description,
    required this.isExpanded,
    required this.scale,
    required this.titleLines,
    required this.titleExtra,
    required this.onToggle,
    this.titleOnly = false,
  });

  final GlobalKey headerKey;
  final String title;
  final String description;
  final bool isExpanded;

  /// 經目模式：顯示書本圖示與右箭頭，點擊直接開卷而非展開。
  final bool titleOnly;

  /// 系統字級（≥1）：標頭高度必須跟著放大，否則大字級下 Column 溢出、
  /// 釘選表頭蓋住下方內容（見 `_WorkStickyHeaderState._textScale`）。
  final double scale;

  /// 經名換行後的行數（≥1）：標題 `maxLines` 用它，長經名完整換行顯示。
  final int titleLines;

  /// 經名換行預留的額外高度（`(titleLines−1)×單行高`），加進 min/maxExtent，
  /// 否則第二行會被釘選標頭裁掉（見 `_WorkStickyHeaderState._measureTitle`）。
  final double titleExtra;

  final VoidCallback onToggle;

  @override
  double get minExtent => 60 * scale + titleExtra;

  @override
  double get maxExtent => (description.isEmpty ? 60 : 80) * scale + titleExtra;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    final theme = Theme.of(context);
    final elevation = isExpanded && shrinkOffset > 0 ? 4.0 : 0.0;

    // pinned header 的子元件必須填滿 maxExtent，否則 childExtent 小於
    // layoutExtent，debug 下會觸發 SliverGeometry 斷言並讓整個結果區空白。
    return SizedBox.expand(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 40),
        child: Material(
          key: headerKey,
          color: theme.cardColor,
          elevation: elevation,
          borderRadius: BorderRadius.circular(12),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onToggle,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
              child: Row(
                children: [
                  Icon(
                    titleOnly
                        ? Icons.menu_book_outlined
                        : isExpanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    color: const Color(0xFF176B67),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text(
                          title,
                          style: const TextStyle(
                            color: Color(0xFF176B67),
                            fontWeight: FontWeight.w700,
                            fontSize: 16,
                          ),
                          // 經名過長換行完整顯示（高度已由 titleExtra 預留）；
                          // maxLines 設成量出的行數，簡繁轉換等邊界情況下萬一
                          // 比預估多一行，才退回 ellipsis 而不是溢出裁切。
                          maxLines: titleLines,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (description.isNotEmpty)
                          Text(
                            description,
                            style: const TextStyle(
                              color: Color(0xFF687671),
                              fontSize: 12,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                      ],
                    ),
                  ),
                  if (titleOnly)
                    const Icon(
                      Icons.chevron_right_rounded,
                      color: Color(0xFF687671),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  bool shouldRebuild(covariant _WorkStickyHeaderDelegate oldDelegate) {
    return title != oldDelegate.title ||
        description != oldDelegate.description ||
        isExpanded != oldDelegate.isExpanded ||
        titleOnly != oldDelegate.titleOnly ||
        scale != oldDelegate.scale ||
        titleLines != oldDelegate.titleLines ||
        titleExtra != oldDelegate.titleExtra;
  }
}

/// 卷級標頭：釘在經級標頭下方（實測 `SliverMainAxisGroup` 會把兩層
/// pinned header 疊著釘，不會互相遮）。同一時刻只有一卷是展開的，
/// 點其他卷的標頭＝收起現在這卷、展開那一卷。
class _JuanHeaderDelegate extends SliverPersistentHeaderDelegate {
  _JuanHeaderDelegate({
    required this.label,
    required this.hitCount,
    required this.isActive,
    required this.scale,
    required this.onTap,
  });

  final String label;
  final int hitCount;
  final bool isActive;

  /// 系統字級（≥1）：行高隨字級放大，與 `_WorkStickyHeaderState._juanRowExtent`
  /// 保持同一個數字，釘頂/跳轉目標才不會偏。
  final double scale;

  final VoidCallback onTap;

  @override
  double get minExtent => 40 * scale + 4;

  @override
  double get maxExtent => 40 * scale + 4;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    // pinned header 的子元件必須填滿 maxExtent，否則 debug 下會觸發
    // SliverGeometry 斷言。
    return SizedBox.expand(
      child: _JuanHeaderRow(
        label: label,
        hitCount: hitCount,
        isActive: isActive,
        scale: scale,
        onTap: onTap,
      ),
    );
  }

  @override
  bool shouldRebuild(covariant _JuanHeaderDelegate oldDelegate) {
    return label != oldDelegate.label ||
        hitCount != oldDelegate.hitCount ||
        isActive != oldDelegate.isActive ||
        scale != oldDelegate.scale;
  }
}

/// 卷級標頭的一列：展開中卷釘選時用 `SliverPersistentHeader` 包它，
/// 未展開的卷列放普通 `SliverToBoxAdapter`，兩者外觀相同。
class _JuanHeaderRow extends StatelessWidget {
  const _JuanHeaderRow({
    required this.label,
    required this.hitCount,
    required this.isActive,
    required this.scale,
    required this.onTap,
  });

  final String label;
  final int hitCount;
  final bool isActive;
  final double scale;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(48, 0, 40, 4),
      child: Material(
        color: Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(10),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: SizedBox(
            height: 40 * scale,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  Icon(
                    isActive
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 20,
                    color: const Color(0xFF3A4B46),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      label,
                      style: const TextStyle(
                        color: Color(0xFF3A4B46),
                        fontWeight: FontWeight.w600,
                        fontSize: 14,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Text(
                    '$hitCount 處',
                    style: const TextStyle(
                      color: Color(0xFF687671),
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class PassageResultTile extends StatelessWidget {
  const PassageResultTile({
    super.key,
    required this.passage,
    required this.query,
    required this.onTap,
  });

  final ScripturePassage passage;
  final String query;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => InkWell(
    onTap: onTap,
    borderRadius: BorderRadius.circular(8),
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (passage.reference.isNotEmpty)
            Text(
              passage.reference,
              style: const TextStyle(color: Color(0xFF687671), fontSize: 12),
            ),
          const SizedBox(height: 4),
          Text.rich(
            highlightedPassageText(passage.text, query),
            style: Theme.of(context).textTheme.bodyLarge?.copyWith(height: 1.8),
          ),
        ],
      ),
    ),
  );
}

class SearchResultCard extends StatelessWidget {
  const SearchResultCard({
    super.key,
    required this.result,
    required this.query,
    required this.onPassageTap,
  });

  final ScriptureSearchResult result;
  final String query;
  final void Function(ScripturePassage passage, List<ScripturePassage> passages)
  onPassageTap;

  @override
  Widget build(BuildContext context) => Material(
    color: Colors.transparent,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            result.title,
            style: Theme.of(context).textTheme.titleMedium?.copyWith(
              fontFamilyFallback: [
                'CBETA Supplement',
                ...?Theme.of(context).textTheme.titleMedium?.fontFamilyFallback,
              ],
              color: const Color(0xFF176B67),
              fontWeight: FontWeight.w700,
            ),
          ),
          if (result.description.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              result.description,
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: const Color(0xFF78847F)),
            ),
          ],
          for (final passage in result.passages) ...[
            const SizedBox(height: 10),
            PassageResultTile(
              passage: passage,
              query: query,
              onTap: () => onPassageTap(passage, result.passages),
            ),
          ],
        ],
      ),
    ),
  );
}
