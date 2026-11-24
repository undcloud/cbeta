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

  testWidgets('pinned work header fits with an enlarged text scale', (
    tester,
  ) async {
    // 真機 11:45 那批 `RenderFlex overflowed by 9.0 pixels on the bottom`
    // 就是展開後 header 釘住收起到 60px，放大的標題＋說明兩行塞不下。
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final scrollController = ScrollController();
    addTearDown(scrollController.dispose);
    var expanded = false;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => CustomScrollView(
              controller: scrollController,
              slivers: [
                WorkStickyHeader(
                  result: ScriptureSearchResult(
                    title: 'T0001 測試經',
                    description: '唐三藏法師玄奘奉詔譯',
                    passages: [
                      for (var i = 0; i < 40; i++)
                        ScripturePassage(
                          title: 'T0001 測試經',
                          reference: 'T0001 卷1 第$i句',
                          text: '菩薩摩訶薩應如是修行第$i句',
                          juan: '1',
                        ),
                    ],
                  ),
                  query: '菩薩',
                  workKey: 'T0001',
                  isExpanded: expanded,
                  onExpansionChanged: (value) =>
                      setState(() => expanded = value),
                  onPassageTap: (_, _) {},
                  scrollController: scrollController,
                ),
                SliverToBoxAdapter(child: Container(height: 2000)),
              ],
            ),
          ),
        ),
      ),
    );
    final scaler = MediaQuery.textScalerOf(
      tester.element(find.byType(WorkStickyHeader)),
    );
    expect(scaler.scale(16), greaterThan(20), reason: '放大字級必須真的生效');

    // 展開後 group 才有足夠內容讓 header 釘在頂端並收起到 minExtent。
    await tester.tap(find.text('T0001 測試經').first);
    await tester.pump();
    expect(expanded, isTrue);

    scrollController.jumpTo(300);
    await tester.pump();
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
