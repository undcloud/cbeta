import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xuefo/dictionary/dictionary_sticky_headers.dart';
import 'package:xuefo/dictionary/fodict_service.dart';
import 'package:xuefo/scripture/models.dart';
import 'package:xuefo/widgets/result_widgets.dart';

/// pinned header 的子元件若沒有填滿 maxExtent，debug 下會觸發
/// 「layoutExtent exceeds paintExtent」斷言，整個結果區會變空白。
void main() {
  testWidgets('work sticky header keeps sliver geometry valid', (tester) async {
    final scrollController = ScrollController();
    addTearDown(scrollController.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CustomScrollView(
            controller: scrollController,
            slivers: [
              WorkStickyHeader(
                result: const ScriptureSearchResult(
                  title: 'T0001 測試經',
                  description: '測試譯者',
                  passages: [],
                ),
                query: '菩薩',
                workKey: 'T0001',
                isExpanded: false,
                expandedJuan: null,
                onJuanTap: (_) {},
                onExpansionChanged: (_) {},
                onPassageTap: (_, _) {},
                scrollController: scrollController,
              ),
              SliverToBoxAdapter(child: Container(height: 2000)),
            ],
          ),
        ),
      ),
    );

    expect(tester.takeException(), isNull);
  });

  testWidgets('expanded work pins one juan header above collapsed rows', (
    tester,
  ) async {
    final scrollController = ScrollController();
    addTearDown(scrollController.dispose);
    const passages = [
      ScripturePassage(
        title: 'T0001 測試經',
        reference: 'T01 · 0001a01',
        text: '觀自在菩薩',
        juan: '1',
        work: 'T0001',
      ),
    ];
    const pending = [
      OfflineHit(juan: '2', linehead: '', count: 3),
      OfflineHit(juan: '3', linehead: '', count: 1),
    ];

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CustomScrollView(
            controller: scrollController,
            slivers: [
              WorkStickyHeader(
                result: const ScriptureSearchResult(
                  title: 'T0001 測試經',
                  description: '',
                  passages: passages,
                  workId: 'T0001',
                  pendingHits: pending,
                  hitCount: 5,
                ),
                query: '菩薩',
                workKey: 'T0001',
                isExpanded: true,
                expandedJuan: '1',
                onJuanTap: (_) {},
                onExpansionChanged: (_) {},
                onPassageTap: (_, _) {},
                scrollController: scrollController,
              ),
              SliverToBoxAdapter(child: Container(height: 2000)),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 展開卷釘選、其餘卷列普通 sliver：只有一個卷級標頭釘在頂部。
    expect(find.text('卷1'), findsOneWidget);
    expect(find.text('卷2'), findsOneWidget);
    expect(find.text('卷3'), findsOneWidget);
    expect(find.text('3 處'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('卷1')).dy,
      lessThanOrEqualTo(tester.getTopLeft(find.text('卷2')).dy),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('switching juan reveals the work card top', (tester) async {
    final scrollController = ScrollController();
    addTearDown(scrollController.dispose);
    // 卷1 有 30 筆摘要（展開後遠超視窗）、卷2 只有 5 筆；上面 1000px 的
    // 前置內容讓群組能被釘到頂，下面 3000px 保證捲動空間。
    List<ScripturePassage> passages(String juan, int count) => [
      for (var i = 0; i < count; i++)
        ScripturePassage(
          title: 'T0001 測試經',
          reference: 'T01 · 000${i + 1}',
          text: '卷$juan命中第${i + 1}句觀自在菩薩',
          juan: juan,
          work: 'T0001',
        ),
    ];
    const result = ScriptureSearchResult(
      title: 'T0001 測試經',
      description: '',
      workId: 'T0001',
      passages: [],
    );
    final fullResult = ScriptureSearchResult(
      title: result.title,
      description: result.description,
      workId: result.workId,
      passages: [...passages('1', 30), ...passages('2', 5)],
      hitCount: 35,
    );
    String? expandedJuan = '1';
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setInnerState) {
              return CustomScrollView(
                controller: scrollController,
                slivers: [
                  SliverToBoxAdapter(
                    child: Container(height: 1000, color: Colors.grey),
                  ),
                  WorkStickyHeader(
                    result: fullResult,
                    query: '菩薩',
                    workKey: 'T0001',
                    isExpanded: true,
                    expandedJuan: expandedJuan,
                    onJuanTap: (juanKey) {
                      setInnerState(() {
                        expandedJuan = expandedJuan == juanKey ? null : juanKey;
                      });
                    },
                    onExpansionChanged: (_) {},
                    onPassageTap: (_, _) {},
                    scrollController: scrollController,
                  ),
                  SliverToBoxAdapter(
                    child: Container(height: 3000, color: Colors.purple),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 捲進卷1 摘要深處（卷2 標題列在更下方）。
    scrollController.jumpTo(2200);
    await tester.pumpAndSettle();
    for (
      var attempt = 0;
      attempt < 10 && find.text('卷2').evaluate().isEmpty;
      attempt++
    ) {
      scrollController.jumpTo(scrollController.offset + 200);
      await tester.pumpAndSettle();
    }
    expect(find.text('卷2'), findsOneWidget);

    // 點卷2：卷序維持數字序，靠**往下滑**把卷2 之前的摺疊卷列（卷1）推到
    // 不透明的經級標頭（pinned，蓋住 0..60）後面藏起來。目標＝群組頂＋
    // 卷1 一條卷列高＝1000+44=1044（**不加經級標頭高**，否則命中內容會多捲
    // 一個標頭高、藏到釘選標頭後面，用戶得再往下滑一兩行才看到第一筆）。
    await tester.tap(find.text('卷2'));
    // 同步跳：tap 的回調裡就 jumpTo 到目標，**第一幀**已是新位置＋新內容，
    // 不會先畫一幀「舊位置＋群組驟短」露出下面的其他經名（闪烁）。
    await tester.pump();
    expect(
      scrollController.offset,
      closeTo(1044, 20),
      reason: '第一幀就該到位（1000+44），不能先停在舊位置再折回（闪烁來源）',
    );
    expect(
      tester.getTopLeft(find.text('T0001 測試經')).dy,
      lessThanOrEqualTo(80),
      reason: '第一幀經級標頭就該在頂部',
    );
    await tester.pumpAndSettle();
    expect(
      scrollController.offset,
      closeTo(1044, 20),
      reason:
          '換卷後要跳到群組頂＋卷1 摺疊列（1000+44），不多不少'
          '（多推一個經級標頭高會把命中首列藏到釘選標頭後面）',
    );
    expect(
      tester.getTopLeft(find.text('T0001 測試經')).dy,
      lessThanOrEqualTo(80),
      reason: '經級標頭要在頂部可見',
    );
    // 卷2 標頭要緊貼經級標頭下方（中間沒有卷1 摺疊列露出）。
    expect(
      tester.getTopLeft(find.text('卷2')).dy,
      lessThanOrEqualTo(100),
      reason: '選中卷標頭要釘在經級標頭正下方',
    );
    // 關鍵：第一筆命中內容要緊接在卷2 標頭**下緣**之後、完整露出（用戶回報
    // 「上滑過頭、得再往下滑一兩行」＝目標多推了一個經級標頭高，命中首列
    // 藏進不透明的釘選卷級標頭（y 60..104）後面）。卷列高 44。
    final juan2Top = tester.getTopLeft(find.text('卷2')).dy;
    final firstHit = find.textContaining('卷2命中第1句', findRichText: true);
    expect(firstHit, findsOneWidget);
    expect(
      tester.getTopLeft(firstHit).dy,
      greaterThanOrEqualTo(juan2Top + 40),
      reason: '第一筆命中要在卷2 標頭（高 44）之下，不能藏進標頭後面',
    );
    expect(
      tester.getTopLeft(firstHit).dy,
      lessThanOrEqualTo(juan2Top + 44 + 80),
      reason: '第一筆命中要緊貼標頭下方，不能留大片空白（捲動不足）',
    );
    // 卷1 摺疊列已被經級標頭蓋住（頂部 y ≤ 經級標頭底部），不會排在卷2 之上。
    if (find.text('卷1').evaluate().isNotEmpty) {
      expect(
        tester.getTopLeft(find.text('卷1')).dy,
        lessThanOrEqualTo(80),
        reason: '換卷後選中卷之前不該再露出其他卷標題',
      );
    }
    expect(find.textContaining('卷1命中第1句', findRichText: true), findsNothing);

    // 收起當前卷（再點卷2 標頭）：同樣釘回頂部，不能留在下方經文。
    scrollController.jumpTo(1300);
    await tester.pumpAndSettle();
    await tester.tap(find.text('卷2'));
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(find.text('T0001 測試經')).dy,
      lessThanOrEqualTo(80),
      reason: '收起卷後經級標頭也要回到頂部',
    );
    expect(find.textContaining('卷2命中第1句', findRichText: true), findsNothing);
    expect(tester.takeException(), isNull);
  });

  /// 用戶回報的 bug 回歸：卷序維持數字序，選中靠後的卷（卷9）時**往下滑**把
  /// 卷1~8 推出畫面。難點在時序——卷9 的摘要是**非同步**解析的（真實 App 由
  /// `_expandOfflineJuan` 補回），點擊當下卷9 下方只有幾十 px 的「載入中」佔位，
  /// 捲動目標（1000+8×44＝1352）超過 `maxScrollExtent` 而被 clamp 回來，
  /// 卷1~8 仍露在卷9 上方。摘要落地（result 換成新物件）觸發 rebuild 後，
  /// `_finishPendingReveal` 必須再滑一次到 1352，讓 1~8 卷徹底離開畫面。
  testWidgets('late juan re-reveals after its passages load asynchronously', (
    tester,
  ) async {
    final scrollController = ScrollController();
    addTearDown(scrollController.dispose);
    List<ScripturePassage> passages(String juan, int count) => [
      for (var i = 0; i < count; i++)
        ScripturePassage(
          title: 'T0001 測試經',
          reference: 'T01 · 000${i + 1}',
          text: '卷$juan命中第${i + 1}句觀自在菩薩',
          juan: juan,
          work: 'T0001',
        ),
    ];
    // 卷9 的摘要「還沒解析完」：只有卷號（pendingHits），沒有任何命中列。
    ScriptureSearchResult beforeLoad() => ScriptureSearchResult(
      title: 'T0001 測試經',
      description: '',
      workId: 'T0001',
      passages: passages('1', 30),
      pendingHits: [
        for (var j = 2; j <= 9; j++)
          OfflineHit(juan: '$j', linehead: '', count: 1),
      ],
      hitCount: 38,
    );
    // 摘要落地：卷9 有 12 筆命中列（下方內容變高，目標變得可達）。
    ScriptureSearchResult afterLoad() => ScriptureSearchResult(
      title: 'T0001 測試經',
      description: '',
      workId: 'T0001',
      passages: [...passages('1', 30), ...passages('9', 12)],
      pendingHits: [
        for (var j = 2; j <= 8; j++)
          OfflineHit(juan: '$j', linehead: '', count: 1),
      ],
      hitCount: 42,
    );
    var result = beforeLoad();
    String? expandedJuan = '1';
    void Function(void Function()) rebuild = (_) {};
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setInnerState) {
              rebuild = setInnerState;
              return CustomScrollView(
                controller: scrollController,
                slivers: [
                  SliverToBoxAdapter(
                    child: Container(height: 1000, color: Colors.grey),
                  ),
                  WorkStickyHeader(
                    result: result,
                    query: '菩薩',
                    workKey: 'T0001',
                    isExpanded: true,
                    expandedJuan: expandedJuan,
                    onJuanTap: (juanKey) {
                      setInnerState(() {
                        expandedJuan = expandedJuan == juanKey ? null : juanKey;
                      });
                    },
                    onExpansionChanged: (_) {},
                    onPassageTap: (_, _) {},
                    scrollController: scrollController,
                  ),
                  // 群組下方刻意不放內容：卷9 之後沒有可捲動的空間。
                ],
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    for (
      var attempt = 0;
      attempt < 40 && find.text('卷9').evaluate().isEmpty;
      attempt++
    ) {
      scrollController.jumpTo(scrollController.offset + 200);
      await tester.pumpAndSettle();
    }
    expect(find.text('卷9'), findsOneWidget);

    // 點擊卷9：此刻卷9 下方只有「載入中」佔位，群組驟短 → 同步跳的 1352 會被
    // clamp 回 maxScrollExtent（卷1~8 短暫露在卷9 上方），摘要落地後才補滑到位。
    await tester.tap(find.text('卷9'));
    await tester.pump();
    await tester.pump();
    expect(
      scrollController.offset,
      lessThan(1352),
      reason: '摘要還沒落地，捲動目標應被 maxScrollExtent clamp 住',
    );

    // 摘要非同步落地（真實 App 的 applyJuanPassages → publish → 新 result）。
    rebuild(() => result = afterLoad());
    await tester.pumpAndSettle();

    // 關鍵：`_finishPendingReveal` 必須補滑到位，讓卷9 釘在經級標頭正下方、
    // 卷1~8 完全滑出畫面（被經級標頭蓋住）。
    expect(
      scrollController.offset,
      closeTo(1352, 20),
      reason: '摘要落地後要補滑到群組頂＋8 條卷列（1000+352）',
    );
    expect(
      tester.getTopLeft(find.text('T0001 測試經')).dy,
      lessThanOrEqualTo(80),
      reason: '經級標頭要在頂部',
    );
    expect(
      tester.getTopLeft(find.text('卷9')).dy,
      lessThanOrEqualTo(100),
      reason: '卷9 標頭要緊貼經級標頭下方',
    );
    // 卷9 第一筆命中要緊貼標頭下緣可見（不能多捲一個標頭高藏到後面）。
    final juan9Top = tester.getTopLeft(find.text('卷9')).dy;
    final firstHit9 = find.textContaining('卷9命中第1句', findRichText: true);
    expect(firstHit9, findsOneWidget);
    expect(
      tester.getTopLeft(firstHit9).dy,
      greaterThanOrEqualTo(juan9Top + 40),
      reason: '卷9 第一筆命中要在卷級標頭之下，不能上滑過頭藏進標頭後面',
    );
    for (final label in ['卷1', '卷5', '卷8']) {
      if (find.text(label).evaluate().isNotEmpty) {
        expect(
          tester.getTopLeft(find.text(label)).dy,
          lessThanOrEqualTo(80),
          reason: '$label 該被經級標頭蓋住，不能露在選中卷9 上方',
        );
      }
    }
    expect(find.textContaining('卷9命中第1句', findRichText: true), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('homepage dictionary header keeps sliver geometry valid', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => CustomScrollView(
              slivers: [
                HomepageDictionaryStickyHeader(
                  dictId: 'test',
                  entries: [
                    FodictEntry(
                      keyword: '菩薩',
                      definition: '菩提薩埵',
                      dictionaryName: '測試辭典',
                      dictionaryId: 'test',
                    ),
                  ],
                  dictName: '測試辭典',
                  isExpanded: false,
                  onExpansionChanged: (_) {},
                  onEntryTap: (_) {},
                  expandedEntryKeys: const {},
                  context: context,
                ),
                SliverToBoxAdapter(child: Container(height: 2000)),
              ],
            ),
          ),
        ),
      ),
    );

    expect(tester.takeException(), isNull);
  });
}
