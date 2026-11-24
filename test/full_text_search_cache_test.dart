import 'package:flutter_test/flutter_test.dart';
import 'package:xuefo/scripture/models.dart';
import 'package:xuefo/search/full_text_search_page.dart';

ScriptureSearchResult _result(String title) =>
    ScriptureSearchResult(title: title, description: '', passages: const []);

void _remember(String query, {bool offline = true}) {
  FullTextSearchCache.remember(
    query,
    offline: offline,
    results: [_result(query)],
    nextStart: 1,
    totalFound: 1,
    totalTermHits: 1,
  );
}

void main() {
  setUp(FullTextSearchCache.debugReset);
  tearDown(FullTextSearchCache.debugReset);

  test('只保留最近几个查询的快照', () {
    // 十连搜时每份快照都会钉住整批命中；超出上限就淘汰最旧的。
    for (final query in ['一', '二', '三', '四']) {
      _remember(query);
    }

    expect(FullTextSearchCache.get('一', offline: true), isNull);
    expect(FullTextSearchCache.get('二', offline: true), isNotNull);
    expect(FullTextSearchCache.get('三', offline: true), isNotNull);
    expect(FullTextSearchCache.get('四', offline: true), isNotNull);
  });

  test('读取会把快照移到最新，下一次淘汰的是别人', () {
    _remember('一');
    _remember('二');
    _remember('三');
    expect(FullTextSearchCache.get('一', offline: true), isNotNull);

    _remember('四');

    expect(FullTextSearchCache.get('一', offline: true), isNotNull);
    expect(FullTextSearchCache.get('二', offline: true), isNull);
    expect(FullTextSearchCache.get('三', offline: true), isNotNull);
    expect(FullTextSearchCache.get('四', offline: true), isNotNull);
  });

  test('在线与离线快照分开计，forget 只清指定的一份', () {
    _remember('一', offline: false);
    _remember('一');
    _remember('二');

    FullTextSearchCache.forget('一', offline: true);

    expect(FullTextSearchCache.get('一', offline: true), isNull);
    expect(FullTextSearchCache.get('一', offline: false), isNotNull);
    expect(FullTextSearchCache.get('二', offline: true), isNotNull);
  });
}
