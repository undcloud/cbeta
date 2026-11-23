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
