import 'package:flutter/material.dart' hide Text;
import 'conversion.dart';
import '../widgets/display_text.dart';
import 'search_facets.dart';

/// 結果篩選面板（仿 CBETA 網頁版「篩選」）。
///
/// 效能前提：**預設收起，收起時只畫一列標題**，完全不 build chips 樹，
/// 因此不展開就不吃渲染與記憶體。展開時每組預設只列前 [groupPreviewCount]
/// 個值，「更多」每次再放 [groupExpandStep] 個（CBETA 網頁的作譯者可達
/// 兩千多項，一次鋪滿 Wrap 會把單幀 build 推到秒級，分批點、隨時收合）。
class SearchFacetPanel extends StatelessWidget {
  const SearchFacetPanel({
    super.key,
    required this.expanded,
    required this.data,
    required this.selection,
    required this.groupShownCounts,
    this.creatorSearchController,
    this.creatorSearchQuery = '',
    this.onCreatorSearchChanged,
    required this.matchedCount,
    this.busy = false,
    this.deferApply = false,
    this.appliedCount = 0,
    this.canApply = false,
    this.canClear = false,
    this.titleOnly = false,
    this.titleOnlyCount = 0,
    this.bodyOnlyCount = 0,
    this.onSelectTitleOnly,
    this.onSelectBodyOnly,
    this.sort = ResultSort.none,
    this.eraSortEnabled = true,
    this.hitsSortEnabled = true,
    this.onSelectSort,
    this.showHeader = true,
    required this.onToggleExpanded,
    required this.onToggleValue,
    required this.onApply,
    required this.onExpandGroup,
    required this.onCollapseGroup,
    required this.onClear,
  });

  final bool expanded;
  final FacetData data;
  final FacetSelection selection;

  final TextEditingController? creatorSearchController;
  final String creatorSearchQuery;
  final ValueChanged<String>? onCreatorSearchChanged;

  /// 每組目前顯示幾個值（缺省＝[groupPreviewCount]）。
  final Map<FacetGroup, int> groupShownCounts;

  /// 套用篩選後剩下的作品組數，用在標題旁的「符合 N 部」。
  final int matchedCount;

  /// 聯網篩選請求進行中為真：「套用篩選」按鈕顯示「套用中…」並暫時停用。
  /// chips 仍可點（繼續暫存選取不該被鎖住），併發請求由呼叫端的
  /// `_facetToken`（舊請求回來發現 token 過期即丟棄）擋住，不靠不可點防呆。
  final bool busy;

  /// true＝联网模式的两层流程（仿 CBETA 网页）：点 chip 只**暂存**选取
  /// （chips 显示暂存态），要按「套用篩選」才发带参数请求；false＝离线，
  /// 点 chip 立即本地过滤、没有套用按钮。
  final bool deferApply;

  /// 已套用（正在生效）的筛选数量：联网时 header badge 用它而非暂存数，
  /// 才不會出現「還沒套用就顯示已篩選」的誤導。
  final int appliedCount;

  /// 「套用篩選」按鈕是否可用（暫存選取 ≠ 已套用）。
  final bool canApply;

  /// 「清除篩選」按鈕是否可用（有暫存或已套用的選取）。
  final bool canClear;

  /// 兩種互斥搜尋模式及各自命中數；模式 chip 不進 `FacetSelection`。
  final bool titleOnly;
  final int titleOnlyCount;
  final int bodyOnlyCount;
  final VoidCallback? onSelectTitleOnly;
  final VoidCallback? onSelectBodyOnly;

  /// 當前排序（單選）與四枚排序 chip 的回調。`onSelectSort` 為 null 時不顯示
  /// 排序子區域。兩個維度各自有開關：
  /// - `eraSortEnabled` false → 年代↑/↓ 置灰；
  /// - `hitsSortEnabled` false → 命中↑/↓ 置灰。
  /// 聯網正文兩者都 false（伺服器分頁，未載入作品命中數未知、年代只是局部序，
  /// 不接受「僅對已載入頁排序」）；僅匹配經目標題／瀏覽／預覽只有本地經目卡片、
  /// 沒有正文命中數，故只放開年代、命中置灰。
  final ResultSort sort;
  final bool eraSortEnabled;
  final bool hitsSortEnabled;
  final void Function(ResultSort sort)? onSelectSort;

  /// 抽屉用法設 false：跳過「篩選／已套用 N／符合 M 部」折疊標題列，直接
  /// 展開 chips 樹（抽屉本身就是展開態，再放一個收合開關沒有意義）。
  final bool showHeader;

  final VoidCallback onToggleExpanded;
  final void Function(FacetGroup group, String value) onToggleValue;
  final VoidCallback onApply;
  final void Function(FacetGroup group) onExpandGroup;
  final void Function(FacetGroup group) onCollapseGroup;
  final VoidCallback onClear;

  static const int groupPreviewCount = 8;
  static const int groupExpandStep = 60;

  static const _groupLabels = <FacetGroup, String>{
    FacetGroup.canon: '藏經',
    FacetGroup.category: '部類',
    FacetGroup.dynasty: '朝代',
    FacetGroup.creator: '作譯者',
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final stagedCount = selection.length;
    // 收起時只回傳這一列標題：chips 樹不進 build，零額外成本。
    if (!expanded) {
      return _HeaderTile(
        expanded: false,
        selectedCount: appliedCount,
        matchedCount: appliedCount == 0 ? null : matchedCount,
        busy: busy,
        onTap: onToggleExpanded,
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showHeader)
          _HeaderTile(
            expanded: true,
            selectedCount: appliedCount,
            matchedCount: appliedCount == 0 ? null : matchedCount,
            busy: busy,
            onTap: onToggleExpanded,
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (onSelectTitleOnly != null && onSelectBodyOnly != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      _FacetChip(
                        label: '僅匹配經目標題',
                        count: titleOnlyCount,
                        selected: titleOnly,
                        onTap: onSelectTitleOnly!,
                      ),
                      _FacetChip(
                        label: '僅匹配正文',
                        count: bodyOnlyCount,
                        selected: !titleOnly,
                        showCount: !titleOnly,
                        onTap: onSelectBodyOnly!,
                      ),
                    ],
                  ),
                ),
              if (onSelectSort != null) ...[
                Padding(
                  padding: const EdgeInsets.only(top: 4, bottom: 4),
                  child: Text(
                    '排序',
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: const Color(0xFF687671),
                    ),
                  ),
                ),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final option in const [
                      (ResultSort.eraAsc, '年代↑'),
                      (ResultSort.eraDesc, '年代↓'),
                      (ResultSort.hitsAsc, '命中↑'),
                      (ResultSort.hitsDesc, '命中↓'),
                    ])
                      _FacetChip(
                        label: option.$2,
                        count: 0,
                        showCount: false,
                        selected: sort == option.$1,
                        // 年代維度看 eraSortEnabled、命中維度看 hitsSortEnabled；
                        // 置灰的點了沒反應（聯網正文 / 無命中資料的經目態）。
                        disabled: !_sortEnabledFor(option.$1),
                        onTap: () => onSelectSort!(
                          sort == option.$1 ? ResultSort.none : option.$1,
                        ),
                      ),
                  ],
                ),
              ],
              if (data.isEmpty)
                Text('目前結果尚無可篩選的中間資料', style: theme.textTheme.bodySmall)
              else
                // 套用中**不鎖 chips**：單字查詢要等好幾秒，期間使用者理應能
                // 繼續改選暫存條件。併發請求由呼叫端的 `_facetToken`（舊請求
                // 回來發現 token 過期即丟棄）擋住，不需要靠不可點來防呆。
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final group in FacetGroup.values) ...[
                      ..._buildGroup(context, group),
                    ],
                  ],
                ),
              // 動作列：聯網（deferApply）一律要按「套用篩選」才發請求——
              // 多個條件逐個點就會各打一次全域查詢（單字一次要幾秒），太慢；
              // 離線是本地過濾、即時生效，只留「清除篩選」。
              if (deferApply) ...[
                const SizedBox(height: 10),
                Row(
                  children: [
                    FilledButton(
                      onPressed: canApply ? onApply : null,
                      child: Text(
                        busy
                            ? '套用中…'
                            : stagedCount > 0
                            ? '套用篩選 ($stagedCount)'
                            : '套用篩選',
                      ),
                    ),
                    if (canClear) ...[
                      const SizedBox(width: 4),
                      TextButton.icon(
                        onPressed: busy ? null : onClear,
                        icon: const Icon(Icons.close_rounded, size: 18),
                        style: TextButton.styleFrom(
                          foregroundColor: const Color(0xFF687671),
                        ),
                        label: const Text('清除篩選'),
                      ),
                    ],
                  ],
                ),
              ] else if (stagedCount > 0) ...[
                const SizedBox(height: 4),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: onClear,
                    icon: const Icon(Icons.close_rounded, size: 18),
                    label: Text('清除篩選（$stagedCount）'),
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  /// 該排序選項是否可用：年代維度看 [eraSortEnabled]、命中維度看
  /// [hitsSortEnabled]。置灰的 chip 點了沒反應（聯網正文兩者皆 false；
  /// 僅匹配經目標題／瀏覽／預覽沒有正文命中數，只命中維度 false）。
  bool _sortEnabledFor(ResultSort sort) => switch (sort) {
    ResultSort.eraAsc || ResultSort.eraDesc => eraSortEnabled,
    ResultSort.hitsAsc || ResultSort.hitsDesc => hitsSortEnabled,
    ResultSort.none => false,
  };

  List<Widget> _buildGroup(BuildContext context, FacetGroup group) {
    final allOptions = data.optionsOf(group);
    final isCreator = group == FacetGroup.creator;
    final query = isCreator ? creatorSearchQuery.trim() : '';
    final options = query.isEmpty
        ? allOptions
        : allOptions
              .where((option) => _creatorNameMatches(option.label, query))
              .toList();
    if (allOptions.isEmpty && (!isCreator || creatorSearchController == null)) {
      return const [];
    }
    final theme = Theme.of(context);
    final selected = selection.valuesOf(group);
    final shownCount = groupShownCounts[group] ?? groupPreviewCount;
    final header = Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 4),
      child: isCreator && creatorSearchController != null
          ? Row(
              children: [
                Text(
                  _groupLabels[group]!,
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: const Color(0xFF687671),
                  ),
                ),
                const Spacer(),
                SizedBox(
                  width: 168,
                  height: 36,
                  child: TextField(
                    controller: creatorSearchController,
                    onChanged: onCreatorSearchChanged,
                    style: theme.textTheme.bodySmall,
                    decoration: InputDecoration(
                      hintText: '搜索名字',
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 8,
                      ),
                      prefixIcon: const Icon(Icons.search_rounded, size: 17),
                      prefixIconConstraints: const BoxConstraints(
                        minWidth: 30,
                        minHeight: 30,
                      ),
                      suffixIcon: query.isEmpty
                          ? null
                          : IconButton(
                              tooltip: '清除',
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints.tightFor(
                                width: 28,
                                height: 28,
                              ),
                              icon: const Icon(Icons.close_rounded, size: 16),
                              onPressed: () {
                                creatorSearchController!.clear();
                                onCreatorSearchChanged?.call('');
                              },
                            ),
                      suffixIconConstraints: const BoxConstraints(
                        minWidth: 28,
                        minHeight: 28,
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(18),
                      ),
                    ),
                  ),
                ),
              ],
            )
          : Text(
              _groupLabels[group]!,
              style: theme.textTheme.labelLarge?.copyWith(
                color: const Color(0xFF687671),
              ),
            ),
    );
    if (options.isEmpty) {
      return [
        header,
        if (query.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text(
              '沒有符合的作譯者',
              style: theme.textTheme.bodySmall?.copyWith(
                color: const Color(0xFF687671),
              ),
            ),
          ),
      ];
    }
    // 已選值一定進可見清單（聯動剪枝後它們計數 0、排在末尾，若被「更多」
    // 藏起來，使用者會看不到自己剛選了什麼、也無法再點一下取消）。
    final preview = options.take(shownCount).toList();
    if (selected.isNotEmpty) {
      final visible = {for (final o in preview) o.value};
      preview.addAll(
        options.where(
          (o) => selected.contains(o.value) && !visible.contains(o.value),
        ),
      );
    }
    final shown = preview;
    final hidden = options.length - shown.length;
    final collapsed = shownCount > groupPreviewCount;
    return [
      header,
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final option in shown)
            _FacetChip(
              label: option.label,
              count: option.count,
              selected: selected.contains(option.value),
              // 聯動剪枝下「已選但當前上下文 0 命中」的值：灰顯 (0)，再點取消。
              dimmed: selected.contains(option.value) && option.count == 0,
              onTap: () => onToggleValue(group, option.value),
            ),
          if (hidden > 0)
            _FacetMoreChip(
              label: '更多 ($hidden)',
              onTap: () => onExpandGroup(group),
            ),
          if (collapsed)
            _FacetMoreChip(label: '收合', onTap: () => onCollapseGroup(group)),
        ],
      ),
    ];
  }
}

/// 面板標題列（展開／收起都畫這個）。
class _HeaderTile extends StatelessWidget {
  const _HeaderTile({
    required this.expanded,
    required this.selectedCount,
    required this.matchedCount,
    this.busy = false,
    required this.onTap,
  });

  final bool expanded;
  final int selectedCount;
  final int? matchedCount;
  final bool busy;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.surfaceContainerLow,
      borderRadius: const BorderRadius.all(Radius.circular(12)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            children: [
              Icon(
                selectedCount > 0
                    ? Icons.filter_alt_rounded
                    : Icons.filter_alt_outlined,
                size: 20,
                color: selectedCount > 0 ? theme.colorScheme.primary : null,
              ),
              const SizedBox(width: 8),
              Text(
                '篩選',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              if (selectedCount > 0) ...[
                const SizedBox(width: 8),
                _Badge(label: '已套用 $selectedCount'),
              ],
              const Spacer(),
              if (matchedCount != null) ...[
                Text(
                  '符合 $matchedCount 部',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: const Color(0xFF687671),
                  ),
                ),
                const SizedBox(width: 6),
              ],
              Icon(
                expanded
                    ? Icons.expand_less_rounded
                    : Icons.expand_more_rounded,
                size: 20,
                color: const Color(0xFF687671),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

bool _creatorNameMatches(String label, String query) {
  final name = label.split('[').first.trim().toLowerCase();
  final rawQuery = query.trim().toLowerCase();
  if (name.contains(rawQuery)) return true;
  final simplifiedName = SimplifiedTraditionalConverter.toSimplified(
    name,
  ).toLowerCase();
  final simplifiedQuery = SimplifiedTraditionalConverter.toSimplified(
    rawQuery,
  ).toLowerCase();
  final traditionalQuery = SimplifiedTraditionalConverter.toTraditionalDisplay(
    rawQuery,
  ).toLowerCase();
  return simplifiedName.contains(simplifiedQuery) ||
      name.contains(traditionalQuery);
}

class _Badge extends StatelessWidget {
  const _Badge({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
      decoration: BoxDecoration(
        color: theme.colorScheme.primary,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        label,
        style: theme.textTheme.labelSmall?.copyWith(
          color: theme.colorScheme.onPrimary,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

class _FacetChip extends StatelessWidget {
  const _FacetChip({
    required this.label,
    required this.count,
    required this.selected,
    this.dimmed = false,
    this.disabled = false,
    this.showCount = true,
    required this.onTap,
  });

  final String label;
  final int count;
  final bool selected;

  /// 已選但當前上下文 0 命中（聯動剪枝）：淡化顯示、計數留 (0)。
  final bool dimmed;

  /// 整枚不可用（聯網正文的排序 chip）：淡化、無選中/移除圖標、點了沒反應。
  final bool disabled;

  /// 排序 chip 這類沒有計數的，設 false 隱藏右側 `(N)`。
  final bool showCount;

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Material(
      color: disabled
          ? scheme.surfaceContainerHighest
          : dimmed
          ? scheme.surfaceContainerHighest
          : selected
          ? scheme.primaryContainer
          : scheme.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(20),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: disabled ? null : onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (selected && !dimmed && !disabled) ...[
                Icon(
                  Icons.check_rounded,
                  size: 15,
                  color: scheme.onPrimaryContainer,
                ),
                const SizedBox(width: 4),
              ],
              if (dimmed && !disabled) ...[
                Icon(
                  Icons.remove_circle_outline_rounded,
                  size: 14,
                  color: scheme.onSurfaceVariant.withValues(alpha: 0.6),
                ),
                const SizedBox(width: 4),
              ],
              Text(
                label,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: disabled
                      ? scheme.onSurfaceVariant.withValues(alpha: 0.4)
                      : dimmed
                      ? scheme.onSurfaceVariant.withValues(alpha: 0.6)
                      : selected
                      ? scheme.onPrimaryContainer
                      : scheme.onSurfaceVariant,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                ),
              ),
              if (showCount) ...[
                const SizedBox(width: 6),
                Text(
                  '($count)',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: selected
                        ? scheme.onPrimaryContainer
                        : const Color(0xFF8A948F),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _FacetMoreChip extends StatelessWidget {
  const _FacetMoreChip({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(20),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          child: Text(
            label,
            style: theme.textTheme.labelMedium?.copyWith(
              color: theme.colorScheme.primary,
            ),
          ),
        ),
      ),
    );
  }
}
