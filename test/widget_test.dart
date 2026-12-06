// This is a basic Flutter widget test.
//
// To perform an interaction with a widget in your test, use the WidgetTester
// utility in the flutter_test package. For example, you can send tap and scroll
// gestures. You can also use WidgetTester to find child widgets in the widget
// tree, read text, and verify that the values of widget properties are correct.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/material.dart' as material;
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart' show MethodChannel, SystemChannels;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:xuefo/main.dart';
import 'package:xuefo/download/api_rate_limiter.dart';
import 'package:xuefo/download/catalog_cache.dart';
import 'package:xuefo/search/candidates.dart';
import 'package:xuefo/search/history.dart';
import 'package:xuefo/search/search_input.dart';
import 'package:xuefo/scripture/source_text.dart';

class _MemoryScriptureVolumeStore extends ScriptureVolumeStore {
  final Map<String, CachedScriptureVolume> volumes = {};

  @override
  Future<CachedScriptureVolume?> read(String work, String juan) async =>
      volumes['$work:$juan'];

  @override
  Future<String> write(CachedScriptureVolume volume) async {
    volumes[volume.key] = volume;
    return volume.key;
  }

  @override
  Future<List<CachedScriptureVolume>> list() async => volumes.values.toList();

  @override
  Future<List<ScriptureVolumeRef>> listRefs() async => [
    for (final volume in volumes.values)
      ScriptureVolumeRef(work: volume.work, juan: volume.juan),
  ];

  // 記憶體經卷沒有檔案可指；回空字串讓呼叫端改走 store 讀取，也避免在
  // fake async 下碰 path_provider 的平台通道（永遠等不到回覆）。
  @override
  Future<String> pathFor(String work, String juan) async => '';

  @override
  Future<CachedScriptureVolume?> readRef(ScriptureVolumeRef ref) async =>
      volumes[ref.key];

  @override
  Future<void> clearAll() async => volumes.clear();
}

/// 固定回報「正在更新索引」，由測試決定何時完成。
class _FakeIndexUpdateService extends IndexUpdateService {
  final Completer<void> _completion = Completer<void>();
  IndexUpdateProgress _progress = const IndexUpdateProgress(
    phase: IndexUpdatePhase.running,
    done: 0,
    total: 1,
    message: '正在更新搜尋索引：0/1 卷',
  );

  @override
  bool get needsUpdate => false;

  @override
  IndexUpdateProgress get progress => _progress;

  @override
  Future<bool> startIfNeeded() async => false;

  @override
  Future<void> waitForCompletion() => _completion.future;

  void complete() {
    if (_completion.isCompleted) return;
    _progress = const IndexUpdateProgress(
      phase: IndexUpdatePhase.completed,
      done: 1,
      total: 1,
      message: '搜尋索引已更新（共 1 卷）',
    );
    notifyListeners();
    _completion.complete();
  }
}

Color? _dialogBackgroundColor(WidgetTester tester) {
  final material = find
      .descendant(of: find.byType(Dialog), matching: find.byType(Material))
      .first;
  return tester.widget<Material>(material).color;
}

/// 閱讀頁正文已切成多個可惰性構建的區塊，每個區塊是一個帶 `GlobalKey` 的
/// `Text`（外層 `SelectionArea` 負責跨區塊選取）。
Iterable<material.Text> readerBlockTexts(WidgetTester tester) => tester
    .widgetList<material.Text>(
      find.descendant(
        of: find.byType(ListView).first,
        matching: find.byType(material.Text),
      ),
    )
    .where((text) => text.textSpan != null && text.key is GlobalKey);

/// 卷題與作譯者都在正文區塊原位排版，區塊根節點就是正文。
InlineSpan? readerBlockBodySpan(material.Text text) => text.textSpan;

/// 取得包含 `needle` 的最內層文字樣式（已合併父層樣式）。
TextStyle? readerStyleForText(InlineSpan root, String needle) {
  TextStyle? found;
  void walk(InlineSpan span, TextStyle? inherited) {
    if (span is! TextSpan) return;
    final merged = span.style == null
        ? inherited
        : (inherited ?? const TextStyle()).merge(span.style);
    if ((span.text ?? '').contains(needle)) found = merged;
    for (final child in span.children ?? const <InlineSpan>[]) {
      walk(child, merged);
    }
  }

  walk(root, null);
  return found;
}

material.Text readerFirstBlockText(WidgetTester tester) =>
    readerBlockTexts(tester).first;

InlineSpan? readerFirstBlockSpan(WidgetTester tester) =>
    readerFirstBlockText(tester).textSpan;

TextStyle? readerBlockTextStyle(WidgetTester tester) =>
    readerFirstBlockText(tester).style;

String readerBodyText(WidgetTester tester) {
  final buffer = StringBuffer();
  for (final text in readerBlockTexts(tester)) {
    buffer.write(readerBlockBodySpan(text)?.toPlainText() ?? '');
  }
  return buffer.toString();
}

/// `RenderEditable.getLocalRectForCaret` 的 `RenderParagraph` 版本。
Rect readerCaretRect(RenderParagraph paragraph, int offset) {
  final position = TextPosition(offset: offset);
  final caret = paragraph.getOffsetForCaret(position, Rect.zero);
  return Rect.fromLTWH(
    caret.dx,
    caret.dy,
    0,
    paragraph.getFullHeightForCaret(position),
  );
}

/// 找出渲染了 `needle` 的正文區塊，並回傳它的 `RenderParagraph`。
RenderParagraph readerParagraphWith(WidgetTester tester, String needle) {
  for (final text in readerBlockTexts(tester)) {
    if (!(text.textSpan?.toPlainText().contains(needle) ?? false)) continue;
    // `Text` 元素的 renderObject 是它外層的 `RenderMouseRegion`，
    // 真正排版的 `RenderParagraph` 挂在内層 `RichText` 上。
    final renderObject = tester.renderObject(
      find
          .descendant(of: find.byWidget(text), matching: find.byType(RichText))
          .first,
    );
    if (renderObject is RenderParagraph) return renderObject;
  }
  throw StateError('找不到包含「$needle」的正文區塊');
}

/// 最近閱讀／書籤的錨點行應該貼近視窗頂端，而不是被置中。
void expectLineNearViewportTop(WidgetTester tester, String lineText) {
  final paragraph = readerParagraphWith(tester, lineText);
  final blockText = paragraph.text.toPlainText();
  final caret = paragraph.getOffsetForCaret(
    TextPosition(offset: blockText.indexOf(lineText)),
    Rect.zero,
  );
  final viewport = tester.renderObject<RenderBox>(find.byType(ListView).first);
  final topY = viewport.localToGlobal(Offset.zero).dy;
  expect((paragraph.localToGlobal(caret).dy - topY).abs(), lessThan(60));
}

/// 只收集正文（跳過卷題／作譯者前置文字）中帶有指定底色的文字。
List<String> readerBodyHighlights(WidgetTester tester, Color background) {
  final highlights = <String>[];
  void collect(InlineSpan? span) {
    if (span == null || span is! TextSpan) return;
    if (span.style?.backgroundColor == background) {
      highlights.add(span.text ?? '');
    }
    for (final child in span.children ?? const <InlineSpan>[]) {
      collect(child);
    }
  }

  for (final text in readerBlockTexts(tester)) {
    collect(readerBlockBodySpan(text));
  }
  return highlights;
}

/// 找出包含 `needle` 的正文區塊，回傳正文純文字與高亮的起始位移。
({String plain, List<int> highlights}) readerBlockWithHighlights(
  WidgetTester tester,
  String needle,
  Color background,
) {
  for (final text in readerBlockTexts(tester)) {
    final body = readerBlockBodySpan(text);
    final plain = body?.toPlainText() ?? '';
    if (!plain.contains(needle)) continue;
    final highlights = <int>[];
    var offset = 0;
    void walk(InlineSpan? span) {
      if (span == null) return;
      if (span is! TextSpan) {
        offset += span.toPlainText().length;
        return;
      }
      if (span.style?.backgroundColor == background) highlights.add(offset);
      offset += span.text?.length ?? 0;
      for (final child in span.children ?? const <InlineSpan>[]) {
        walk(child);
      }
    }

    walk(body);
    return (plain: plain, highlights: highlights);
  }
  throw StateError('找不到包含「$needle」的正文區塊');
}

void main() {
  setUp(() {
    scriptureVolumeStore = _MemoryScriptureVolumeStore();
    resetWorkPickerResponseCache();
    resetFullTextSearchCache();
    resetOfflineModeForTest();
    CatalogCache.instance.debugReset();
    apiRateLimiter.debugReset();
  });

  tearDown(() {
    scriptureVolumeStore = ScriptureVolumeStore();
  });

  test('compares release version numbers', () {
    expect(isNewerVersion('1.0.1', '1.0.0'), isTrue);
    expect(isNewerVersion('1.1.0', '1.0.9'), isTrue);
    expect(isNewerVersion('1.0.0', '1.0.0'), isFalse);
    expect(isNewerVersion('v1.0.0', '1.0'), isFalse);
    expect(isNewerVersion('1.0.0', '1.0.1'), isFalse);
    expect(isNewerVersion('2.0', '1.9.9'), isTrue);
  });

  test('release notes markdown is converted to plain text', () {
    expect(
      releaseNotesForDisplay(
        '## 更新\r\n'
        '- **新增** [說明](https://example.com)\r\n'
        '![截圖](shot.png)\r\n'
        '`v1.2.3`',
      ),
      '更新\n- 新增 說明\n\nv1.2.3',
    );
    expect(releaseNotesForDisplay('   '), '');
  });

  test('auto update prompt preference defaults on and persists', () async {
    SharedPreferences.setMockInitialValues({});
    expect(await loadAutoUpdatePromptEnabled(), isTrue);
    await saveAutoUpdatePromptEnabled(false);
    expect(await loadAutoUpdatePromptEnabled(), isFalse);
    await saveAutoUpdatePromptEnabled(true);
    expect(await loadAutoUpdatePromptEnabled(), isTrue);
  });

  test('scripture HTML preserves CBETA lines and decodes visible text', () {
    final lines = parseScriptureHtml(
      '<div id="body">'
      '<span class="lb" id="T01n0001_p0001a01">T01n0001_p0001a01</span>'
      '<span class="t">如<b>是</b><span class="pc">，</span></span>'
      '<span class="lb" id="T01n0001_p0001a02">T01n0001_p0001a02</span>'
      '<span class="t">佛</span>'
      '</div>',
    );

    expect(lines.map((line) => (line.linehead, line.text)).toList(), [
      ('T01n0001_p0001a01', '如是，'),
      ('T01n0001_p0001a02', '佛'),
    ]);
    expect(lines.map((line) => line.text).join(), '如是，佛');

    final paragraphs = parseScriptureHtml(
      '<div id="body"><span class="lb" id="T01n0001_p0001a01"></span>'
      '<p>甲</p><p>乙</p></div>',
    );
    expect(paragraphs.map((line) => line.text).join(), '甲\n乙\n');
    expect(paragraphs.map((line) => line.paragraphEnd), [true, false]);
  });

  test('scripture HTML retains CBETA heading levels for display styling', () {
    final lines = parseScriptureHtml(
      '<div id="body">'
      '<span class="lb" id="B22n0117_p0005a01"></span>'
      '<p class="head" data-head-level="1">重刻三藏法數序</p>'
      '<span class="lb" id="B22n0117_p0005a02"></span>'
      '<p class="head" data-head-level="2">三藏法數通檢序</p>'
      '<span class="lb" id="B22n0117_p0005a03"></span>'
      '<p>本文內容</p></div>',
    );

    expect(lines.map((line) => (line.text, line.headingLevel)).toList(), [
      ('重刻三藏法數序\n', 1),
      ('三藏法數通檢序\n', 2),
      ('本文內容\n', 0),
    ]);
  });

  test('scripture HTML identifies volume titles and translator bylines', () {
    final lines = parseScriptureHtml(
      '<div id="body">'
      '<p class="juan">中阿含經卷第五</p>'
      '<p class="byline">東晉罽賓三藏瞿曇僧伽提婆譯</p>'
      '<p>正文<small class="inline-note">夾注</small></p>'
      '</div>',
    );

    expect(lines.map((line) => (line.text, line.role)).toList(), [
      ('中阿含經卷第五\n', ScriptureLineRole.volumeTitle),
      ('東晉罽賓三藏瞿曇僧伽提婆譯\n', ScriptureLineRole.byline),
      ('正文（夾注）\n', ScriptureLineRole.regular),
    ]);
    expect(lines.first.headingLevel, 2);
    expect(lines.last.inlineNotes.single.length, '（夾注）'.length);
  });

  test('scripture HTML keeps duplicate volume titles searchable', () {
    final lines = parseScriptureHtml(
      '<div id="body">'
      '<span class="lb" id="T01n0003_p0154b05"></span>'
      '<p class="juan">毘婆尸佛經卷上</p>'
      '<span class="lb" id="T01n0003_p0156c08"></span>'
      '<p class="juan"><a class="noteAnchor star" href="#n0156001"></a>'
      '毘婆尸佛經卷上</p>'
      '</div>',
    );

    expect(lines, hasLength(2));
    expect(lines.first.role, ScriptureLineRole.volumeTitle);
    expect(lines.first.text, '毘婆尸佛經卷上\n');
    expect(lines.first.headingLevel, 2);
    expect(lines.last.role, ScriptureLineRole.volumeTailTitle);
    expect(lines.last.headingLevel, 2);
    expect(lines.last.linehead, 'T01n0003_p0156c08');
    expect(lines.last.text, '毘婆尸佛經卷上\n');
    expect(
      visibleScriptureLine(
        lines.last,
        showLineBeginnings: true,
        showCollation: true,
      ),
      '[＊]毘婆尸佛經卷上\n',
    );
  });

  test(
    'scripture HTML keeps linked collation notes and paired verse cells',
    () {
      final lines = parseScriptureHtml(
        '<html><body><div id="body">'
        '<span class="lb" id="T01n0001_p0001a01"></span>'
        '<p>甲<a class="noteAnchor" href="#n0001002"></a>乙</p>'
        '<span class="lb" id="T01n0001_p0001a02"></span>'
        '<div class="lg-row"><div class="lg-cell">'
        '<a class="noteAnchor add" href="#cb_note_1"></a>毘婆尸太子，'
        '<a class="noteAnchor star" href="#n0001003"></a></div>'
        '<div class="lg-cell">遊觀於園林，</div></div>'
        '</div><div id="back" style="display:none">'
        '<div class="footnote" id="n0001002">宋【明】</div>'
        '<div class="footnote" id="n0001003">星號校勘</div>'
        '<span class="footnote add" id="cb_note_1">忽【CB】，怱【大】</span>'
        '</div></body></html>',
      );

      expect(lines.first.footnotes.single.label, '2');
      expect(lines.first.footnotes.single.content, '宋【明】');
      expect(lines[1].verseCells, ['毘婆尸太子，', '遊觀於園林，']);
      expect(lines[1].footnotes.first.label, 'A1');
      expect(lines[1].footnotes.first.content, '忽【CB】，怱【大】');
      expect(lines[1].footnotes.last.label, '＊');
      expect(lines[1].footnotes.last.content, '星號校勘');
      expect(
        visibleScriptureLine(
          lines[1],
          showLineBeginnings: true,
          showCollation: true,
        ),
        '[0001a02] [A1]毘婆尸太子，[＊]遊觀於園林，\n',
      );
      expect(lines.any((line) => line.text.contains('宋【明】')), isFalse);
    },
  );

  test('scripture HTML retains figures and CBETA bip-table cells', () {
    final lines = parseScriptureHtml(
      '<div id="body">'
      '<span class="lb" id="B36n0198_pg010a02"></span>'
      '<div class="bip-table">'
      '<div class="bip-table-row">'
      '<div class="bip-table-cell"><span class="t">章節</span></div>'
      '<div class="bip-table-cell"><span class="t">頁碼</span></div>'
      '</div>'
      '<span class="lb" id="B36n0198_pg010a03"></span>'
      '<div class="bip-table-row">'
      '<div class="bip-table-cell"><span class="t">博伽梵歌</span></div>'
      '<div class="bip-table-cell"><span class="t">1</span></div>'
      '</div></div>'
      '<span class="lb" id="B36n0198_pg010a04"></span>'
      '<div class="div-figure"><img '
      'src="https://example.org/figure.gif" alt="插圖" /></div>'
      '</div>',
    );

    expect(lines, hasLength(3));
    expect(lines[0].linehead, 'B36n0198_pg010a02');
    expect(lines[0].tableRows.single.map((cell) => cell.text), ['章節', '頁碼']);
    expect(lines[0].text, '章節\t頁碼');
    expect(lines[1].linehead, 'B36n0198_pg010a03');
    expect(lines[1].tableRows.single.map((cell) => cell.text), ['博伽梵歌', '1']);
    expect(lines[2].linehead, 'B36n0198_pg010a04');
    expect(lines[2].images.single.source, 'https://example.org/figure.gif');
    expect(lines[2].images.single.alt, '插圖');

    final standardTable = parseScriptureHtml(
      '<div id="body"><span class="lb" id="T01n0001_pg001a01"></span>'
      '<table><tbody><tr><td>甲</td><td>乙</td></tr></tbody></table></div>',
    );
    expect(standardTable.single.tableRows.single.map((cell) => cell.text), [
      '甲',
      '乙',
    ]);
  });

  test('scripture volume files persist across store instances', () async {
    final directory = await Directory.systemTemp.createTemp(
      'cbeta-scripture-store-test-',
    );
    try {
      final store = ScriptureVolumeStore(
        directoryProvider: () async => directory,
      );
      const volume = CachedScriptureVolume(
        work: 'T0001',
        juan: '1',
        html: '<div id="body">離線資料</div>',
        contentVersion: 'version-1',
      );

      await store.write(volume);
      final restored = await store.read('T0001', '1');

      expect(restored?.html, volume.html);
      expect(restored?.contentVersion, volume.contentVersion);
      final listed = await store.list();
      expect(listed, hasLength(1));
      expect(listed.single.work, volume.work);
      expect(listed.single.juan, volume.juan);
    } finally {
      await directory.delete(recursive: true);
    }
  });

  testWidgets('reader displays CBETA table cells and figures', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    const scriptureHtml =
        '<html><body><div id="body">'
        '<span class="lb" id="B36n0198_pg010a02"></span>'
        '<div class="bip-table">'
        '<div class="bip-table-row">'
        '<div class="bip-table-cell"><span class="t">章節</span></div>'
        '<div class="bip-table-cell"><span class="t">頁碼</span></div>'
        '</div></div>'
        '<span class="lb" id="B36n0198_pg010a03"></span>'
        '<div class="div-figure"><img src="https://example.org/figure.gif" '
        'alt="插圖" /></div>'
        '</div></body></html>';
    final client = MockClient((request) async {
      if (request.url.path == '/stable/juans') {
        return http.Response(
          jsonEncode({
            'results': [scriptureHtml],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(
        const MaterialApp(
          home: ScriptureReaderPage(
            passage: ScripturePassage(
              title: '博伽梵歌',
              reference: '卷 1',
              text: '',
              linehead: 'B36n0198_pg010a02',
              juan: '1',
              work: 'B0198',
            ),
            query: '',
            searchHits: [],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('章節', findRichText: true), findsOneWidget);
      expect(find.text('頁碼', findRichText: true), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (widget) => widget is Image && widget.semanticLabel == '插圖',
        ),
        findsOneWidget,
      );
      final cached = await scriptureVolumeStore.read('B0198', '1');
      expect(cached?.html, scriptureHtml);
    }, () => client);
  });

  testWidgets('reader builds a table-heavy volume in lazy blocks', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await scriptureDisplaySettings.update(
      showCollation: false,
      showLineBeginnings: false,
      backgroundTheme: 'default',
    );
    final scriptureHtml = List.generate(60, (index) {
      final row = index + 1;
      return '<span class="lb" id="T01n0003_p0001a'
          '${row.toString().padLeft(2, '0')}"></span>'
          '<div class="bip-table"><div class="bip-table-row">'
          '<div class="bip-table-cell"><span class="t">表列$row</span></div>'
          '<div class="bip-table-cell"><span class="t">頁$row</span></div>'
          '</div></div>';
    }).join();
    final client = MockClient((request) async {
      if (request.url.path == '/stable/juans') {
        return http.Response(
          jsonEncode({
            'results': ['<div id="body">$scriptureHtml</div>'],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(
        const MaterialApp(
          home: ScriptureReaderPage(
            passage: ScripturePassage(
              title: '三藏法數',
              reference: '卷 1',
              text: '',
              linehead: 'T01n0003_p0001a01',
              juan: '1',
              work: 'T0003',
            ),
            query: '',
            searchHits: [],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 60 行表格切成 5 塊，首幀只構建畫面看得到的區塊。
      expect(find.text('表列1', findRichText: true), findsOneWidget);
      expect(find.text('表列60', findRichText: true), findsNothing);
      expect(readerBlockTexts(tester).length, lessThan(5));

      await tester.scrollUntilVisible(
        find.text('表列60', findRichText: true),
        200,
        scrollable: find
            .descendant(
              of: find.byType(ListView).first,
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.pumpAndSettle();

      expect(find.text('表列60', findRichText: true), findsOneWidget);
      // 捲動離開的區塊會被回收，不會一直留在樹裡。
      expect(find.text('表列1', findRichText: true), findsNothing);
    }, () => client);
  });

  testWidgets('lazy blocks concatenated reproduce the whole volume text', (
    WidgetTester tester,
  ) async {
    // 把畫面拉高到足以一次構建全部區塊，才能逐字比對整卷文字。
    tester.view.physicalSize = const Size(800, 12000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await scriptureDisplaySettings.update(
      showCollation: false,
      showLineBeginnings: false,
      backgroundTheme: 'default',
    );

    final expectedCells = <String>[];
    final scriptureHtml = StringBuffer();
    for (var index = 0; index < 60; index++) {
      final row = index + 1;
      scriptureHtml.write(
        '<span class="lb" id="T01n0003_p0001a'
        '${row.toString().padLeft(2, '0')}"></span>',
      );
      switch (row % 5) {
        case 4:
          scriptureHtml.write(
            '<div class="lg-row"><div class="lg-cell">偈$row，</div>'
            '<div class="lg-cell">頌$row。</div></div>',
          );
          expectedCells.add('偈$row，');
          expectedCells.add('頌$row。');
        case 0:
          scriptureHtml.write(
            '<div class="bip-table"><div class="bip-table-row">'
            '<div class="bip-table-cell"><span class="t">表$row</span></div>'
            '</div></div>',
          );
          expectedCells.add('表$row');
        default:
          scriptureHtml.write('<p>文字$row聞已不樂而歸。</p>');
          expectedCells.add('文字$row聞已不樂而歸。');
      }
    }
    final client = MockClient((request) async {
      if (request.url.path == '/stable/juans') {
        return http.Response(
          jsonEncode({
            'results': ['<div id="body">${scriptureHtml.toString()}</div>'],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(
        const MaterialApp(
          home: ScriptureReaderPage(
            passage: ScripturePassage(
              title: '三藏法數',
              reference: '卷 1',
              text: '',
              linehead: 'T01n0003_p0001a01',
              juan: '1',
              work: 'T0003',
            ),
            query: '',
            searchHits: [],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 空白與 WidgetSpan placeholder 不參與比對。
      final rendered = readerBodyText(
        tester,
      ).replaceAll(RegExp(r'[\s\uFFFC]'), '');
      final expected = expectedCells.join();
      expect(rendered.length, expected.length);
      expect(rendered, expected);
    }, () => client);
  });

  testWidgets('reader selection spans lazy blocks for copy and citation', (
    WidgetTester tester,
  ) async {
    // 拉高畫面讓全部區塊都構建，選取才能橫跨區塊。
    tester.view.physicalSize = const Size(800, 20000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await scriptureDisplaySettings.update(
      showCollation: false,
      showLineBeginnings: false,
      backgroundTheme: 'default',
    );
    final filler = '聞已不樂即歸四處經行其數有三四大五蘊遷變寂靜安樂' * 4;
    final scriptureHtml = List.generate(60, (index) {
      final row = index + 1;
      return '<span class="lb" id="T01n0003_p0001a'
          '${row.toString().padLeft(2, '0')}"></span>'
          '<p>文字$row$filler。</p>';
    }).join();
    final client = MockClient((request) async {
      if (request.url.path == '/stable/juans') {
        return http.Response(
          jsonEncode({
            'results': ['<div id="body">$scriptureHtml</div>'],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(
        const MaterialApp(
          home: ScriptureReaderPage(
            passage: ScripturePassage(
              title: '三藏法數',
              reference: '卷 1',
              text: '',
              linehead: 'T01n0003_p0001a01',
              juan: '1',
              work: 'T0003',
            ),
            query: '',
            searchHits: [],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final copied = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied.add(
              ((call.arguments as Map<Object?, Object?>)['text'] ?? '')
                  as String,
            );
          }
          return null;
        },
      );

      // 60 行 × 約 100 字 > 4000 字上限，必然切成兩塊以上。
      expect(readerBlockTexts(tester).length, greaterThan(1));
      final paragraph = readerParagraphWith(tester, '文字1');
      final plain = paragraph.text.toPlainText();
      await tester.longPressAt(
        paragraph.localToGlobal(
          readerCaretRect(paragraph, plain.indexOf('文字1') + 1).center,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('全選'));
      await tester.pumpAndSettle();
      expect(find.text('複製'), findsOneWidget);
      await tester.tap(find.text('複製'));
      await tester.pumpAndSettle();

      // 選取跨過了惰性區塊：一次複製要拿到首塊與末塊兩邊的文字。
      expect(copied, hasLength(1));
      expect(copied.single, contains('文字1'));
      expect(copied.single, contains('文字60'));
      expect(copied.single, contains(filler));

      await tester.longPressAt(
        paragraph.localToGlobal(
          readerCaretRect(paragraph, plain.indexOf('文字20') + 1).center,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('全選'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('複製引文'));
      await tester.pumpAndSettle();

      // 引文的起止行號也必須各自落在首塊與末塊。
      expect(copied, hasLength(2));
      expect(
        copied.last,
        contains('(CBETA 2026.R1, T01, no. 0003, p. 1a1-60)'),
      );
    }, () => client);
  });

  testWidgets('reader uses an offline scripture volume without requesting it', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await setOfflineMode(true);
    await scriptureVolumeStore.write(
      const CachedScriptureVolume(
        work: 'T0001',
        juan: '1',
        contentVersion: 'stored-version',
        html:
            '<div id="body"><span class="lb" '
            'id="T01n0001_p0001a01"></span><p>離線經文內容</p></div>',
      ),
    );
    var networkRequests = 0;
    final client = MockClient((request) async {
      networkRequests++;
      return http.Response('{}', 404);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(
        const MaterialApp(
          home: ScriptureReaderPage(
            passage: ScripturePassage(
              title: '測試經',
              reference: '卷 1',
              text: '',
              linehead: 'T01n0001_p0001a01',
              juan: '1',
              work: 'T0001',
            ),
            query: '',
            searchHits: [],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final renderedText = readerFirstBlockSpan(tester)!.toPlainText();
      expect(renderedText, contains('離線經文內容'));
      expect(networkRequests, 0);
    }, () => client);
  });

  testWidgets('reader keeps a repeated-title Goto linehead navigable', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    const scriptureHtml =
        '<html><body><div id="body">'
        '<span class="lb" id="T02n0102_p0499c05"></span>'
        '<p class="juan">佛說五蘊皆空經</p>'
        '<span class="lb" id="T02n0102_p0499c08"></span>'
        '<p>如是我聞。</p>'
        '<span class="lb" id="T02n0102_p0499c28"></span>'
        '<p class="juan"><a class="noteAnchor star" '
        'href="#n0499010"></a>佛說五蘊皆空經</p>'
        '</div><div id="back"><div class="footnote" '
        'id="n0499010">佛說異文</div></div></body></html>';
    final client = MockClient((request) async {
      if (request.url.path == '/stable/juans') {
        return http.Response(
          jsonEncode({
            'results': [scriptureHtml],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(
        const MaterialApp(
          home: ScriptureReaderPage(
            passage: ScripturePassage(
              title: '佛說五蘊皆空經',
              reference: '卷 1',
              text: '',
              linehead: 'T02n0102_p0499c28',
              juan: '1',
              work: 'T0102',
            ),
            query: '',
            searchHits: [],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.text('完整經卷中找不到搜尋命中行：T02n0102_p0499c28', findRichText: true),
        findsNothing,
      );
      final renderedText = readerFirstBlockSpan(tester)!.toPlainText();
      expect(renderedText, contains('如是我聞。'));
      final parsed = await scriptureVolumeStore.read('T0102', '1');
      expect(parsed?.html, scriptureHtml);
    }, () => client);
  });

  testWidgets('reader scrolls to opening and closing title hits in the body', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await scriptureDisplaySettings.update(
      showCollation: true,
      showLineBeginnings: false,
      backgroundTheme: 'default',
    );
    final buffer = StringBuffer(
      '<html><body><div id="body">'
      '<span class="lb" id="T02n0102_p0499c05"></span>'
      '<p class="juan">佛說五蘊皆空經</p>'
      '<span class="lb" id="T02n0102_p0499c08"></span>'
      '<p>如是我聞。</p>',
    );
    for (var i = 10; i < 50; i++) {
      buffer.write(
        '<span class="lb" id="T02n0102_p0499c${i.toString().padLeft(2, '0')}">'
        '</span><p>第 $i 行內容，觀此五取蘊等法。</p>',
      );
    }
    buffer.write(
      '<span class="lb" id="T02n0102_p0499c28"></span>'
      '<p class="juan">佛說五蘊皆空經</p>'
      '</div></body></html>',
    );
    final scriptureHtml = buffer.toString();
    final client = MockClient((request) async {
      if (request.url.path == '/stable/juans') {
        return http.Response(
          jsonEncode({
            'results': [scriptureHtml],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    const closingTitleHit = ScripturePassage(
      title: '佛說五蘊皆空經',
      reference: '卷1 · 0499c28',
      text: '佛說五蘊皆空經',
      linehead: 'T02n0102_p0499c28',
      juan: '1',
      work: 'T0102',
    );
    const openingTitleHit = ScripturePassage(
      title: '佛說五蘊皆空經',
      reference: '卷1 · 0499c05',
      text: '佛說五蘊皆空經',
      linehead: 'T02n0102_p0499c05',
      juan: '1',
      work: 'T0102',
    );

    Future<({double pixels, List<String> bodyHighlights})> openHit(
      ScripturePassage passage,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ScriptureReaderPage(
            key: ValueKey<String>(passage.linehead!),
            passage: passage,
            query: '五蘊',
            searchHits: const [openingTitleHit, closingTitleHit],
            initialHitIndex: passage.linehead == openingTitleHit.linehead
                ? 0
                : 1,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final scrollable = tester.state<ScrollableState>(
        find
            .descendant(
              of: find.byType(ListView).first,
              matching: find.byType(Scrollable),
            )
            .first,
      );
      // 只取正文高亮，跳過卷題／作譯者前置文字。
      final highlights = readerBodyHighlights(tester, const Color(0xFFDDEDE8));
      return (pixels: scrollable.position.pixels, bodyHighlights: highlights);
    }

    await http.runWithClient(() async {
      // 卷首經題現在是正文標題，命中時停在卷首並在正文高亮。
      final opening = await openHit(openingTitleHit);
      expect(opening.pixels, 0);
      expect(opening.bodyHighlights, contains('五蘊'));

      // 卷末重複經題：滑到它在正文中的實際位置並在正文高亮。
      final closing = await openHit(closingTitleHit);
      expect(closing.bodyHighlights, contains('五蘊'));
      expect(closing.pixels, greaterThan(0));
    }, () => client);
    await scriptureDisplaySettings.update(
      showCollation: false,
      showLineBeginnings: false,
      backgroundTheme: 'default',
    );
  });

  testWidgets('reader distinguishes repeated hits sharing a linehead', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    const scriptureHtml =
        '<html><body><div id="body">'
        '<span class="lb" id="T01n0001_p0001a01"></span>'
        '<p>五蘊五蘊</p>'
        '</div></body></html>';
    final client = MockClient((request) async {
      if (request.url.path == '/stable/juans') {
        return http.Response(
          jsonEncode({
            'results': [scriptureHtml],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    const hit = ScripturePassage(
      title: '測試經',
      reference: '卷1 · 0001a01',
      text: '五蘊五蘊',
      linehead: 'T01n0001_p0001a01',
      juan: '1',
      work: 'T0001',
    );

    Future<int> openAndCountHighlights(int hitIndex) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ScriptureReaderPage(
            key: ValueKey<int>(hitIndex),
            passage: hit,
            query: '五蘊',
            searchHits: const [hit, hit],
            initialHitIndex: hitIndex,
          ),
        ),
      );
      await tester.pumpAndSettle();
      var count = 0;
      void collect(InlineSpan span) {
        if (span is! TextSpan) return;
        if (span.style?.backgroundColor == const Color(0xFFDDEDE8)) count += 1;
        for (final child in span.children ?? const <InlineSpan>[]) {
          collect(child);
        }
      }

      collect(readerFirstBlockSpan(tester)!);
      return count;
    }

    await http.runWithClient(() async {
      expect(await openAndCountHighlights(0), 2);
      expect(await openAndCountHighlights(1), 1);
    }, () => client);
  });

  testWidgets('reader keeps the title visible when the hit is the title', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await scriptureDisplaySettings.update(
      showCollation: true,
      showLineBeginnings: false,
      backgroundTheme: 'default',
    );
    final buffer = StringBuffer('<div id="body">');
    buffer.write(
      '<span class="lb" id="T02n0102_p0499c05"></span>'
      '<p class="juan">佛說五蘊皆空經</p>',
    );
    buffer.write(
      '<span class="lb" id="T02n0102_p0499c07"></span>'
      '<p class="byline">大唐三藏法師義淨奉制譯</p>',
    );
    for (var i = 8; i < 60; i++) {
      final linehead = 'T02n0102_p0499c${i.toString().padLeft(2, '0')}';
      buffer.write(
        '<span class="lb" id="$linehead"></span>'
        '<p>第 $i 行內容，五取蘊等法。</p>',
      );
    }
    buffer.write(
      '<span class="lb" id="T02n0102_p0499c28"></span>'
      '<p class="juan">佛說五蘊皆空經</p>',
    );
    buffer.write('</div>');
    final html = buffer.toString();

    final client = MockClient((request) async {
      if (request.url.path == '/stable/juans') {
        return http.Response(
          jsonEncode({
            'results': [html],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    const titleHit = ScripturePassage(
      title: '佛說五蘊皆空經',
      reference: '卷1 · 0499c05',
      text: '佛說五蘊皆空經',
      linehead: 'T02n0102_p0499c05',
      juan: '1',
      work: 'T0102',
    );

    await http.runWithClient(() async {
      await tester.pumpWidget(
        const MaterialApp(
          home: ScriptureReaderPage(
            passage: titleHit,
            query: '五蘊',
            searchHits: [titleHit],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final scrollable = tester.state<ScrollableState>(
        find.byType(Scrollable).last,
      );
      expect(scrollable.position.pixels, 0);
    }, () => client);
    await scriptureDisplaySettings.update(
      showCollation: false,
      showLineBeginnings: false,
      backgroundTheme: 'default',
    );
  });

  testWidgets(
    'reader shows the volume title as a body heading and byline in place',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await scriptureDisplaySettings.load();
      const scriptureHtml =
          '<html><body><div id="body">'
          '<p class="juan">中阿含經卷第五</p>'
          '<p class="byline">東晉罽賓三藏瞿曇僧伽提婆譯</p>'
          '<span class="lb" id="T01n0026_p0448c11"></span>'
          '<p>正文<small class="inline-note">夾注</small></p>'
          '</div></body></html>';
      final client = MockClient((request) async {
        if (request.url.path == '/stable/juans') {
          return http.Response(
            jsonEncode({
              'results': [scriptureHtml],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('{}', 404);
      });

      await http.runWithClient(() async {
        await tester.pumpWidget(
          const MaterialApp(
            home: ScriptureReaderPage(
              passage: ScripturePassage(
                title: '中阿含經',
                reference: '卷 5',
                text: '',
                linehead: 'T01n0026_p0448c11',
                juan: '5',
                work: 'T0026',
              ),
              query: '',
              searchHits: [],
              initialHitIndex: 0,
            ),
          ),
        );
        await tester.pumpAndSettle();

        bool containsStyledSpan(
          InlineSpan span, {
          required String text,
          required Color color,
        }) {
          if (span is! TextSpan) return false;
          if (span.style?.color == color && span.toPlainText().contains(text)) {
            return true;
          }
          return span.children?.any(
                (child) => containsStyledSpan(child, text: text, color: color),
              ) ??
              false;
        }

        bool hasHeadingStyle(InlineSpan span, String text) {
          if (span is! TextSpan) return false;
          if (span.style?.fontWeight == FontWeight.w700 &&
              span.toPlainText().contains(text)) {
            return true;
          }
          return span.children?.any((child) => hasHeadingStyle(child, text)) ??
              false;
        }

        final firstBlock = readerFirstBlockSpan(tester)!;
        final bodySpan = readerBlockBodySpan(readerFirstBlockText(tester))!;
        expect(bodySpan.toPlainText(), contains('中阿含經卷第五'));
        expect(hasHeadingStyle(bodySpan, '中阿含經卷第五'), isTrue);
        expect(
          containsStyledSpan(
            firstBlock,
            text: '中阿含經卷第五',
            color: const Color(0xFF007564),
          ),
          isTrue,
        );
        // 段前空行 + 標題行首的置中留白；作譯者緊接在卷題下一行。
        expect(
          bodySpan.toPlainText(),
          startsWith('\n\uFFFC中阿含經卷第五\n\uFFFC東晉罽賓三藏瞿曇僧伽提婆譯\n'),
        );
        final bodyChildren = (bodySpan as TextSpan).children!;
        expect(bodyChildren[1], isA<WidgetSpan>());
        expect(
          ((bodyChildren[1] as WidgetSpan).child as SizedBox).width,
          greaterThan(0),
        );
        // 實際排版位置也要居中，不能只靠 span 結構。
        final paragraph = readerParagraphWith(tester, '中阿含經卷第五');
        final plain = paragraph.text.toPlainText();
        final titleAt = plain.indexOf('中阿含經卷第五');
        final titleLeft = readerCaretRect(paragraph, titleAt).left;
        final titleRight = readerCaretRect(
          paragraph,
          titleAt + '中阿含經卷第五'.length,
        ).left;
        expect(
          ((titleLeft + titleRight) / 2 - paragraph.size.width / 2).abs(),
          lessThan(1.5),
        );
        expect(
          containsStyledSpan(
            firstBlock,
            text: '東晉罽賓三藏瞿曇僧伽提婆譯',
            color: const Color(0xFF8C7B66),
          ),
          isTrue,
        );
        // 作譯者在正文原位靠右、字小：行尾貼著區塊右緣，且排在卷題之後。
        const bylineText = '東晉罽賓三藏瞿曇僧伽提婆譯';
        final bylineAt = plain.indexOf(bylineText);
        expect(bylineAt, greaterThan(titleAt));
        expect(
          readerCaretRect(paragraph, bylineAt + bylineText.length).left,
          closeTo(paragraph.size.width, 1.5),
        );
        expect(
          readerStyleForText(firstBlock, bylineText)?.fontSize,
          closeTo(scriptureDisplaySettings.fontSize * 0.8, 0.01),
        );

        bool containsMutedInlineNote(InlineSpan span) {
          if (span is! TextSpan) return false;
          return span.style?.color == const Color(0xFF9C8B78) ||
              (span.children?.any(containsMutedInlineNote) ?? false);
        }

        expect(containsMutedInlineNote(readerFirstBlockSpan(tester)!), isTrue);
      }, () => client);
    },
  );

  testWidgets('reader centers the title repeated at the end of a juan', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    // 卷首與卷末都用 <p class="juan">，卷末那道是重複題。
    const scriptureHtml =
        '<html><body><div id="body">'
        '<p class="juan">六度集經卷第一</p>'
        '<p class="byline">吳康居國沙門康僧會譯</p>'
        '<span class="lb" id="T03n0152_p0001a06"></span>'
        '<p>菩薩慈惠度無極。</p>'
        '<span class="lb" id="T03n0152_p0006a20"></span>'
        '<p class="juan">六度集經卷第一</p>'
        '</div></body></html>';
    final client = MockClient((request) async {
      if (request.url.path == '/stable/juans') {
        return http.Response(
          jsonEncode({
            'results': [scriptureHtml],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(
        const MaterialApp(
          home: ScriptureReaderPage(
            passage: ScripturePassage(
              title: '六度集經',
              reference: '卷 1',
              text: '',
              linehead: 'T03n0152_p0001a06',
              juan: '1',
              work: 'T0152',
            ),
            query: '',
            searchHits: [],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();

      const titleText = '六度集經卷第一';
      final paragraph = readerParagraphWith(tester, titleText);
      final plain = paragraph.text.toPlainText();
      expect(plain.contains(titleText), isTrue);
      final tailAt = plain.lastIndexOf(titleText);
      expect(tailAt, greaterThan(plain.indexOf(titleText)));

      double centerOf(int start) =>
          (readerCaretRect(paragraph, start).left +
              readerCaretRect(paragraph, start + titleText.length).left) /
          2;

      // 卷末尾題與卷首題一樣置中，不再是靠左的普通正文行。
      expect(
        (centerOf(tailAt) - paragraph.size.width / 2).abs(),
        lessThan(1.5),
      );
      expect(
        (centerOf(plain.indexOf(titleText)) - paragraph.size.width / 2).abs(),
        lessThan(1.5),
      );
      expect(
        readerStyleForText(readerFirstBlockSpan(tester)!, titleText)?.color,
        const Color(0xFF007564),
      );
    }, () => client);
  });

  testWidgets('reader keeps collation markers on byline lines', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await scriptureDisplaySettings.update(
      showCollation: true,
      showLineBeginnings: false,
      backgroundTheme: 'default',
    );
    const scriptureHtml =
        '<html><body><div id="body">'
        '<p class="juan">毘婆尸佛經卷上</p>'
        '<p class="byline">西天譯經三藏'
        '<a class="noteAnchor" href="#n0002001"></a>臣法天奉詔譯</p>'
        '<span class="lb" id="T01n0003_p0154b09"></span>'
        '<p>爾時，佛告諸苾芻。</p>'
        '</div><div id="back" style="display:none">'
        '<div class="footnote" id="n0002001">宋【明】</div>'
        '</div></body></html>';
    final client = MockClient((request) async {
      if (request.url.path == '/stable/juans') {
        return http.Response(
          jsonEncode({
            'results': [scriptureHtml],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(
        const MaterialApp(
          home: ScriptureReaderPage(
            passage: ScripturePassage(
              title: '毘婆尸佛經',
              reference: '卷 1',
              text: '',
              linehead: 'T01n0003_p0154b09',
              juan: '1',
              work: 'T0003',
            ),
            query: '',
            searchHits: [],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        readerFirstBlockSpan(tester)!.toPlainText(),
        contains('西天譯經三藏[1]'),
      );
      expect(readerFirstBlockSpan(tester)!.toPlainText(), contains('臣法天奉詔譯'));
    }, () => client);
    await scriptureDisplaySettings.update(
      showCollation: false,
      showLineBeginnings: false,
      backgroundTheme: 'default',
    );
  });

  testWidgets('reader blocks do not accumulate note recognizers on rebuild', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await setOfflineMode(true);
    await scriptureDisplaySettings.update(
      showCollation: true,
      showLineBeginnings: false,
      backgroundTheme: 'default',
    );
    await scriptureVolumeStore.write(
      const CachedScriptureVolume(
        work: 'T0152',
        juan: '1',
        html:
            '<div id="body"><p class="juan">六度集經卷第一</p>'
            '<p>如是我聞<a class="noteAnchor" href="#n0001001"></a>。</p></div>'
            '<div id="back"><div class="footnote" id="n0001001">校勘</div></div>',
        contentVersion: 'test',
      ),
    );
    final client = MockClient((request) async => http.Response('{}', 404));

    await http.runWithClient(() async {
      await tester.pumpWidget(
        const MaterialApp(
          home: ScriptureReaderPage(
            passage: ScripturePassage(
              title: '六度集經',
              reference: '卷 1',
              text: '',
              juan: '1',
              work: 'T0152',
            ),
            query: '',
            searchHits: [],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final block = find.byWidgetPredicate(
        (widget) => widget.runtimeType.toString() == '_ReaderPassageBlock',
      );
      expect(block, findsOneWidget);
      final state = tester.state<ReaderPassageBlockState>(block);
      expect(state.noteRecognizers, hasLength(1));

      for (var index = 0; index < 3; index++) {
        tester.element(block).markNeedsBuild();
        await tester.pump();
      }
      expect(state.noteRecognizers, hasLength(1));
    }, () => client);
    // 先拆掉閱讀頁再切回聯網模式，否則監聽器會立刻重新抓線上經卷。
    await tester.pumpWidget(const SizedBox.shrink());
    await setOfflineMode(false);
  });

  testWidgets('styles the byline of a downloaded volume', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await setOfflineMode(true);
    await scriptureDisplaySettings.update(
      showCollation: false,
      showLineBeginnings: false,
      backgroundTheme: 'default',
    );
    // 下載器把離線壓縮檔的 <span class='lineInfo' line='0001a05'></span> 改寫成
    // 段落內的 <span class="lb">…</span>，而這個錨點排在 byline 文字之前；
    // 它不能把段落的 role 吞掉，否則離線經卷的作譯者會變回普通正文行。
    const archiveHtml =
        '<div id="body"><p class="juan">六度集經卷第一</p>'
        '<p class="byline"><span class="lb" id="T03n0152_p0001a05">'
        'T03n0152_p0001a05</span>吳<a class="noteAnchor" href="#n0001001"></a>'
        '康居國沙門康僧會譯</p>'
        '<span class="lb" id="T03n0152_p0001a07"></span><p>聞如是：</p>'
        '<span class="lb" id="T03n0152_p0006a20"></span>'
        '<p class="juan">六度集經卷第一</p></div>'
        '<div id="back"><div class="footnote" id="n0001001">吳【康】</div></div>';
    await scriptureVolumeStore.write(
      const CachedScriptureVolume(
        work: 'T0152',
        juan: '1',
        html: archiveHtml,
        contentVersion: 'test',
      ),
    );
    final client = MockClient((request) async => http.Response('{}', 404));

    await http.runWithClient(() async {
      await tester.pumpWidget(
        const MaterialApp(
          home: ScriptureReaderPage(
            passage: ScripturePassage(
              title: '六度集經',
              reference: '卷 1',
              text: '',
              linehead: 'T03n0152_p0001a07',
              juan: '1',
              work: 'T0152',
            ),
            query: '',
            searchHits: [],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();

      const bylineText = '吳康居國沙門康僧會譯';
      final paragraph = readerParagraphWith(tester, bylineText);
      final plain = paragraph.text.toPlainText();
      expect(plain.contains(bylineText), isTrue);
      // 靠右：行尾落在段落右緣；字小、淡色。
      expect(
        readerCaretRect(
          paragraph,
          plain.indexOf(bylineText) + bylineText.length,
        ).left,
        closeTo(paragraph.size.width, 1.5),
      );
      final style = readerStyleForText(paragraph.text, '康居國沙門康僧會譯');
      expect(style?.color, const Color(0xFF8C7B66));
      // 校勘標記把 `吳` 與後文切成兩個 span，兩段都要是小字淡色。
      expect(
        readerStyleForText(paragraph.text, '吳')?.color,
        const Color(0xFF8C7B66),
      );
      expect(
        style?.fontSize,
        closeTo(scriptureDisplaySettings.fontSize * 0.8, 0.01),
      );

      // 卷末尾題同樣在正文裡置中（與卷首題同一套樣式）。
      const titleText = '六度集經卷第一';
      final tailBlock = readerBlockTexts(
        tester,
      ).lastWhere((text) => text.textSpan!.toPlainText().contains(titleText));
      final tailParagraph = tester.renderObject<RenderParagraph>(
        find
            .descendant(
              of: find.byWidget(tailBlock),
              matching: find.byType(RichText),
            )
            .first,
      );
      final tailAt = tailParagraph.text.toPlainText().lastIndexOf(titleText);
      final tailCenter =
          (readerCaretRect(tailParagraph, tailAt).left +
              readerCaretRect(tailParagraph, tailAt + titleText.length).left) /
          2;
      expect((tailCenter - tailParagraph.size.width / 2).abs(), lessThan(1.5));
      expect(
        readerStyleForText(tailParagraph.text, titleText)?.color,
        const Color(0xFF007564),
      );

      // 窄畫面＋最大字級：作譯者行只差十幾個像素就塞滿行寬，補齊留白只要往
      // 上取整一個設備像素，最後幾個字就被換到下一行（使用者回報的
      // 「明明沒螢幕寬卻換行」）。留白必須向下取整並確認不溢位。
      await scriptureVolumeStore.write(
        const CachedScriptureVolume(
          work: 'T0153',
          juan: '1',
          html: archiveHtml,
          contentVersion: 'test',
        ),
      );
      const narrowByline = '康居國沙門康僧會譯';
      await scriptureDisplaySettings.update(fontSize: 32);
      tester.view.devicePixelRatio = 1.0;
      await tester.binding.setSurfaceSize(const Size(320, 1200));
      await tester.pumpWidget(
        const MaterialApp(
          home: ScriptureReaderPage(
            passage: ScripturePassage(
              title: '六度集經',
              reference: '卷 1',
              text: '',
              linehead: 'T03n0152_p0001a07',
              juan: '1',
              work: 'T0153',
            ),
            query: '',
            searchHits: [],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final narrowParagraph = readerParagraphWith(tester, narrowByline);
      final narrowAt = narrowParagraph.text.toPlainText().indexOf(narrowByline);
      final narrowEnd = readerCaretRect(
        narrowParagraph,
        narrowAt + narrowByline.length,
      );
      expect(
        narrowEnd.top,
        readerCaretRect(narrowParagraph, narrowAt).top,
        reason: '作譯者結尾被擠到下一行',
      );
      // 不溢位的同時仍要貼住右緣：可行寬 = min(320, 680) − 32 = 288。
      expect(narrowEnd.left, closeTo(288.0, 3.0));
      tester.view.reset();
      await tester.binding.setSurfaceSize(null);
      await scriptureDisplaySettings.update(fontSize: 19);
    }, () => client);
  });

  testWidgets('verse blocks keep one break before and a blank line after', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await scriptureDisplaySettings.update(
      showCollation: false,
      showLineBeginnings: false,
      backgroundTheme: 'default',
    );
    const scriptureHtml =
        '<div id="body">'
        '<span class="lb" id="T01n0003_p0154b22"></span>'
        '<p>爾時，世尊而說頌曰：</p>'
        '<span class="lb" id="T01n0003_p0154b23"></span>'
        '<div class="lg-row"><div class="lg-cell">自他俱入甘露城，</div>'
        '<div class="lg-cell">同證一如真法界。</div></div>'
        '<span class="lb" id="T01n0003_p0154b26"></span>'
        '<p>爾時，世尊說此偈已。</p>'
        '</div>';
    final client = MockClient((request) async {
      if (request.url.path == '/stable/juans') {
        return http.Response(
          jsonEncode({
            'results': [scriptureHtml],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(
        const MaterialApp(
          home: ScriptureReaderPage(
            passage: ScripturePassage(
              title: '毘婆尸佛經',
              reference: '卷 1',
              text: '',
              linehead: 'T01n0003_p0154b22',
              juan: '1',
              work: 'T0003',
            ),
            query: '',
            searchHits: [],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final plain = readerBodyText(tester);
      // 前一段已自帶換行，不再補第二個換行。
      expect(plain, contains('頌曰：\n'));
      expect(plain, isNot(contains('頌曰：\n\n')));
      // 偈頌段後保留一個空行，與後段分開。
      expect(plain, contains('真法界。\n\n'));
    }, () => client);
  });

  test(
    'scripture display settings persist and render collation and line heads',
    () async {
      SharedPreferences.setMockInitialValues({});
      await scriptureDisplaySettings.load();
      expect(scriptureDisplaySettings.fontSize, 19);
      expect(scriptureDisplaySettings.lineHeight, 1.9);
      expect(scriptureDisplaySettings.backgroundColor, const Color(0xFFF5EFE0));

      final lines = parseScriptureHtml(
        '<div id="body">'
        '<span class="lb" id="T01n0001_p0001a01">'
        'T01n0001_p0001a01</span><span class="t">甲'
        '<a class="noteAnchor" href="#n0001002"></a>乙</span>'
        '<span class="lb" id="T01n0001_p0001a02">'
        'T01n0001_p0001a02</span><span class="t">丙</span>'
        '</div>',
      );

      expect(
        visibleScriptureLine(
          lines.first,
          showLineBeginnings: false,
          showCollation: true,
        ),
        '甲[2]乙',
      );
      expect(
        visibleScriptureLine(
          lines.first,
          showLineBeginnings: true,
          showCollation: false,
        ),
        '[0001a01] 甲乙',
      );

      await scriptureDisplaySettings.update(
        fontSize: 24,
        lineHeight: 2.2,
        fontFamily: 'kai',
        backgroundTheme: 'night',
        showCollation: false,
        showLineBeginnings: true,
      );
      await scriptureDisplaySettings.load();

      expect(scriptureDisplaySettings.fontSize, 24);
      expect(scriptureDisplaySettings.lineHeight, 2.2);
      expect(scriptureDisplaySettings.fontFamily, 'kai');
      expect(scriptureDisplaySettings.backgroundTheme, 'night');
      expect(scriptureDisplaySettings.showCollation, isFalse);
      expect(scriptureDisplaySettings.showLineBeginnings, isTrue);
      await scriptureDisplaySettings.update(
        fontSize: 19,
        lineHeight: 1.9,
        fontFamily: 'serif',
        backgroundTheme: 'default',
        showCollation: true,
        showLineBeginnings: false,
      );
    },
  );

  test('recordRecentReading dedupes by work and caps history', () async {
    SharedPreferences.setMockInitialValues({});
    ScripturePassage passage(String work) => ScripturePassage(
      title: work,
      reference: '',
      text: '',
      work: work,
      juan: '1',
    );

    await recordRecentReading(passage('T0001'));
    final history =
        jsonDecode(
              (await SharedPreferences.getInstance()).getString(
                'reading_history',
              )!,
            )
            as List<dynamic>;
    expect(history.single['work'], 'T0001');

    // 同一部經重複寫入只留最新一筆，換一部經才變成新的一列。
    await recordRecentReading(passage('T0001'));
    await recordRecentReading(passage('T0002'));

    for (var i = 0; i < 60; i++) {
      await recordRecentReading(passage('W$i'));
    }

    final preferences = await SharedPreferences.getInstance();
    final capped =
        jsonDecode(preferences.getString('reading_history')!) as List<dynamic>;
    expect(capped, hasLength(maximumReadingHistory));
    final works = capped.map((item) => (item as Map<String, dynamic>)['work']);
    expect(works.toSet().length, capped.length, reason: '不應重複記錄同一部經');
  });

  test('selected passage formats chapter title and CBETA line range', () {
    const passage = ScripturePassage(
      title: '大智度論',
      reference: '',
      text: '「如實觀法身故。',
      linehead: 'T25n1509_p0416c18',
      juan: '50',
    );

    expect(
      formatSelectedPassageForCopy(
        passage,
        '「如實觀法身故。\n「是為菩薩住八地中具足四法。」\n'
        '「云何菩薩知上下諸根？」',
        startLinehead: 'T25n1509_p0416c18',
        endLinehead: 'T25n1509_p0416c20',
        sectionTitle: '20 發趣品',
      ),
      '《大智度論》卷50〈20 發趣品〉：「\n'
      '「如實觀法身故。\n「是為菩薩住八地中具足四法。」\n'
      '「云何菩薩知上下諸根？」」'
      '(CBETA 2026.R1, T25, no. 1509, p. 416c18-20)',
    );
  });

  test('citation falls back to the first body linehead', () {
    const passage = ScripturePassage(
      title: '毘婆尸佛經',
      reference: '',
      text: '爾時，佛告諸苾芻。',
      juan: '1',
      lines: [ScriptureLine(text: '爾時，佛告諸苾芻。', linehead: 'T01n0003_p0154b09')],
    );

    expect(
      formatSelectedPassageForCopy(passage, '宋 法天譯'),
      '《毘婆尸佛經》卷1：「\n宋 法天譯」'
      '(CBETA 2026.R1, T01, no. 0003, p. 154b9)',
    );
  });

  test('citation keeps numbering for two-letter canon works', () {
    const passage = ScripturePassage(
      title: '平山堂圖志',
      reference: '',
      text: '北',
      linehead: 'GA040n0040_p0002a01',
      juan: '1',
    );

    expect(
      formatSelectedPassageForCopy(passage, '北'),
      '《平山堂圖志》卷1：「\n北」'
      '(CBETA 2026.R1, GA040, no. 0040, p. 2a1)',
    );
  });

  test(
    'citation keeps numbering for letter pages and unpunctuated lineheads',
    () {
      const hPage = ScripturePassage(
        title: '博伽梵歌',
        reference: '',
        text: '原人歌',
        linehead: 'B36n0198_ph017a02',
        juan: '1',
      );

      expect(
        formatSelectedPassageForCopy(hPage, '原人歌'),
        '《博伽梵歌》卷1：「\n原人歌」'
        '(CBETA 2026.R1, B36, no. 0198, p. h17a2)',
      );

      // 梵語千字文這類行號在經號與 p 之間沒有底線（parser 之外來的資料也可能如此）。
      const joined = ScripturePassage(
        title: '梵語千字文',
        reference: '',
        text: '阿',
        linehead: 'T54n2133Ap1190a13',
        juan: '1',
      );

      expect(
        formatSelectedPassageForCopy(joined, '阿'),
        '《梵語千字文》卷1：「\n阿」'
        '(CBETA 2026.R1, T54, no. 2133A, p. 1190a13)',
      );

      // 引文貼回首页 Goto 必须还原成同一个行号（补零与去零要往返一致）。
      expect(
        normalizeCbetaGotoLinehead(
          extractCbetaGotoQuery(formatSelectedPassageForCopy(hPage, '原人歌')),
        ),
        'B36n0198_ph017a02',
      );
      expect(
        normalizeCbetaGotoLinehead(
          extractCbetaGotoQuery(formatSelectedPassageForCopy(joined, '阿')),
        ),
        'T54n2133A_p1190a13',
      );
      expect(isCbetaGotoExpression('T54n2133A_p1190a13'), isTrue);
    },
  );

  test('Goto extracts CBETA citations from surrounding copied text', () {
    expect(
      extractCbetaGotoQuery(
        '《三藏法數》卷1〈序〉：「三藏法數通檢序」'
        '(CBETA 2026.R2, B22, no. 117, p. 5a1)',
      ),
      'CBETA 2026.R2, B22, no. 117, p. 5a1',
    );
    expect(
      normalizeCbetaGotoLinehead(
        extractCbetaGotoQuery(
          '《三藏法數》卷1〈序〉：「三藏法數通檢序」'
          '(CBETA 2026.R2, B22, no. 117, p. 5a1)',
        ),
      ),
      'B22n0117_p0005a01',
    );
    expect(
      normalizeCbetaGotoLinehead('CBETA 2026.R2, T01, no. 3, pp. 154c20'),
      'T01n0003_p0154c20',
    );
    expect(
      normalizeCbetaGotoLinehead('CBETA 2026.R2, B36, no. 198, p. h17a2'),
      'B36n0198_ph017a02',
    );
    expect(isCbetaGotoExpression('T02n0102_p0499c28'), isTrue);
    expect(
      isCbetaGotoExpression('CBETA 2026.R2, B36, no. 198, p. h17a2'),
      isTrue,
    );
    expect(isCbetaGotoExpression('博伽梵歌'), isFalse);
    // GA 之类双字母藏别（《平山堂圖志》GA040n0040）也要能解析、能跳。
    expect(
      normalizeCbetaGotoLinehead('CBETA 2026.R1, GA040, no. 0040, p. 1a1'),
      'GA040n0040_p0001a01',
    );
    expect(
      isCbetaGotoExpression('CBETA 2026.R1, GA040, no. 0040, p. 1a1'),
      isTrue,
    );
    // 別本字母經號：補零只補數字段（3A → 0003A）。
    expect(
      normalizeCbetaGotoLinehead('CBETA 2026.R1, T25, no. 3A, p. 416c18'),
      'T25n0003A_p0416c18',
    );
    expect(
      extractCbetaGotoQuery('（CBETA 2026.R2, B22, no. 117, p. 5a1）'),
      'CBETA 2026.R2, B22, no. 117, p. 5a1',
    );
    expect(extractCbetaGotoQuery('T01n0003_p0155a10'), 'T01n0003_p0155a10');
  });

  testWidgets(
    'Goto opens target juan omitted from TOC navigation',
    skip: true, // TODO: 改為本地資料後，reader 導航流程需要重新測試
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      await scriptureDisplaySettings.load();
      CatalogCache.instance.debugLoad(
        cbetaTree: CatalogNode(
          label: '部類目錄',
          query: 'CBETA',
          works: const [
            CatalogWork(work: 'B36n0198', label: '博伽梵歌', file: 'B36n0198'),
          ],
        ),
        origTree: const CatalogNode(label: '原書目錄', query: 'orig'),
        allWorks: {
          'B36n0198': const AllWorksEntry(
            work: 'B36n0198',
            title: '博伽梵歌',
            juans: ['1', '2', '3'],
          ),
        },
      );
      final requestedGotoLineheads = <String>[];
      final client = MockClient((request) async {
        final path = request.url.path;
        final parameters = request.url.queryParameters;
        if (path == '/stable/juans/goto') {
          requestedGotoLineheads.add(parameters['linehead']!);
          return http.Response(
            jsonEncode({
              'num_found': 1,
              'results': [
                {
                  'vol': 'B36',
                  'lb': 'h017a02',
                  'work': 'B0198',
                  'file': 'B36n0198',
                  'juan': 1,
                  'linehead': 'B36n0198_ph017a02',
                  'title': '博伽梵歌',
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (path == '/stable/works/toc') {
          return http.Response(
            jsonEncode({
              'results': [
                {
                  'mulu': [],
                  'juan': [
                    {
                      'file': 'B36n0198',
                      'juan': 2,
                      'lb': 'i034a01',
                      'title': '第二',
                    },
                    {
                      'file': 'B36n0198',
                      'juan': 3,
                      'lb': 'i107a01',
                      'title': '第三',
                    },
                  ],
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (path == '/stable/juans') {
          return http.Response(
            jsonEncode({
              'results': [
                '<div id="body"><span class="lb" '
                    'id="B36n0198_ph017a02"></span>'
                    '<span class="t">博伽梵歌目標段落</span></div>',
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('{}', 404);
      });

      await http.runWithClient(() async {
        await tester.pumpWidget(const CbetaSearchApp());
        await tester.tap(find.byTooltip('選擇佛經'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('Goto 查詢'));
        await tester.tap(find.text('Goto 查詢'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byType(TextField).last,
          'CBETA 2026.R2, B36, no. 198, p. h17a2',
        );
        await tester.tap(find.text('到該行'));
        await tester.pumpAndSettle();

        expect(requestedGotoLineheads, ['B36n0198_ph017a02']);
        final readerText = readerFirstBlockSpan(tester)!.toPlainText();
        expect(readerText, contains('博伽梵歌目標段落'));
        expect(find.text('第 1 / 3 卷'), findsOneWidget);
      }, () => client);
    },
  );

  testWidgets('homepage toggles persisted simplified text display', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'reader_bookmarks': jsonEncode([
        {
          'work': 'T0001',
          'title': '三藏法數',
          'juan': '1',
          'linehead': 'T01n0001_p0001a01',
          'availableJuans': [1],
        },
      ]),
    });
    await scriptureDisplaySettings.load();
    await SimplifiedTraditionalConverter.load();
    expect(SimplifiedTraditionalConverter.convert('五蕴'), '五蘊');
    expect(SimplifiedTraditionalConverter.convert('简体搜索发'), '簡體搜索發');
    expect(SimplifiedTraditionalConverter.convert('国'), '國');
    expect(SimplifiedTraditionalConverter.convert('钻'), '鑽');
    expect(SimplifiedTraditionalConverter.convert('ABC 123!'), 'ABC 123!');
    final ambiguous = SimplifiedTraditionalConverter.convertCandidates('厂丑');
    expect(ambiguous.scriptKind, ScriptKind.simplified);
    expect(ambiguous.candidates, ['廠丑', '厂丑', '廠醜', '厂醜']);
    expect(ambiguous.requiresChoice, isTrue);
    expect(SimplifiedTraditionalConverter.toSimplified('五蘊經典'), '五蕴经典');
    expect(SimplifiedTraditionalConverter.toSimplified('雲何'), '云何');
    expect(SimplifiedTraditionalConverter.toSimplified('𠀀'), '𠀀');
    // 繁體經文中的共用字不應被過度轉換。
    expect(SimplifiedTraditionalConverter.toTraditionalDisplay('云何'), '云何');
    expect(SimplifiedTraditionalConverter.toTraditionalDisplay('山谷'), '山谷');
    expect(SimplifiedTraditionalConverter.toTraditionalDisplay('皇后'), '皇后');
    expect(SimplifiedTraditionalConverter.toTraditionalDisplay('公里'), '公里');
    expect(SimplifiedTraditionalConverter.toTraditionalDisplay('干戈'), '干戈');
    expect(SimplifiedTraditionalConverter.toTraditionalDisplay('占卜'), '占卜');
    expect(SimplifiedTraditionalConverter.toTraditionalDisplay('于闐'), '于闐');
    expect(SimplifiedTraditionalConverter.toTraditionalDisplay('尸羅'), '尸羅');
    expect(SimplifiedTraditionalConverter.toTraditionalDisplay('咸皆'), '咸皆');
    expect(SimplifiedTraditionalConverter.toTraditionalDisplay('天台宗'), '天台宗');
    expect(
      SimplifiedTraditionalConverter.toTraditionalDisplay('我们部类册别作译者经目查询'),
      '我們部類冊別作譯者經目查詢',
    );
    expect(SimplifiedTraditionalConverter.toSimplified('我的書籤'), '我的书签');

    await tester.pumpWidget(const CbetaSearchApp());
    await tester.pumpAndSettle();

    expect(scriptureDisplaySettings.showSimplifiedText, isFalse);
    expect(find.text('繁'), findsOneWidget);
    expect(find.text('Fodian 閱讀'), findsOneWidget);
    expect(find.text('我的書籤'), findsOneWidget);

    await tester.tap(find.text('繁'));
    await tester.pumpAndSettle();

    expect(scriptureDisplaySettings.showSimplifiedText, isTrue);
    expect(find.text('简'), findsOneWidget);
    expect(find.text('Fodian 阅读'), findsOneWidget);
    expect(find.text('我的书签'), findsOneWidget);
    final preferences = await SharedPreferences.getInstance();
    final savedSettings =
        jsonDecode(preferences.getString('scripture_display_settings')!)
            as Map<String, dynamic>;
    expect(savedSettings['showSimplifiedText'], isTrue);

    await scriptureDisplaySettings.update(showSimplifiedText: false);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('live search input shows history and candidate choices', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await SimplifiedTraditionalConverter.load();
    final controller = TextEditingController();
    final displayMode = ValueNotifier<bool>(false);
    var simplifiedText = false;
    SearchSelection? selection;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SearchInput(
            controller: controller,
            recentSearches: const ['五蘊'],
            displayListenable: displayMode,
            textBuilder: (text) => simplifiedText
                ? SimplifiedTraditionalConverter.toSimplified(text)
                : text,
            onSearch: (value) => selection = value,
          ),
        ),
      ),
    );

    await tester.tap(find.byType(TextField));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ListTile, '五蘊'), findsOneWidget);

    await tester.enterText(find.byType(TextField), '厂丑');
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ListTile, '廠丑'), findsOneWidget);
    expect(find.widgetWithText(ListTile, '厂丑'), findsOneWidget);
    expect(find.text('原始輸入'), findsOneWidget);

    simplifiedText = true;
    displayMode.value = true;
    await tester.pump();
    expect(find.text('原始输入'), findsOneWidget);
    simplifiedText = false;
    displayMode.value = false;
    await tester.pump();
    expect(find.text('原始輸入'), findsOneWidget);

    await tester.tap(find.widgetWithText(ListTile, '廠醜'));
    await tester.pumpAndSettle();
    expect(selection?.rawInput, '厂丑');
    expect(selection?.query, '廠醜');
    expect(controller.text, '廠醜');

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    displayMode.dispose();
  });

  testWidgets(
    'submitting without choosing uses and shows the first candidate',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await SimplifiedTraditionalConverter.load();
      final controller = TextEditingController();
      SearchSelection? selection;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SearchInput(
              controller: controller,
              recentSearches: const [],
              onSearch: (value) => selection = value,
            ),
          ),
        ),
      );

      await tester.enterText(find.byType(TextField), '厂丑');
      await tester.pumpAndSettle();
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();

      expect(selection?.rawInput, '厂丑');
      expect(selection?.query, '廠丑');
      expect(controller.text, '廠丑');

      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
    },
  );

  group('matchHistoricalSelection 只接受精確匹配', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await SimplifiedTraditionalConverter.load();
    });

    test('輸入與歷史 key 完全相同時才回傳對應查詢詞', () {
      final selections = {'发': '髮', '厂丑': '廠醜'};
      expect(matchHistoricalSelection('发', selections), '髮');
      expect(matchHistoricalSelection(' 厂丑 ', selections), '廠醜');
    });

    test('包含關係不再被視為匹配', () {
      final selections = {'般若波羅蜜': '般若波羅蜜'};
      expect(matchHistoricalSelection('般若', selections), isNull);
      expect(matchHistoricalSelection('般若波羅蜜多心經', selections), isNull);
    });

    test('編輯距離相近的輸入不再被視為匹配', () {
      final selections = {'五蘊': '五蘊'};
      expect(matchHistoricalSelection('五蕴', selections), isNull);
      expect(matchHistoricalSelection('五蕴經', selections), isNull);
    });

    test('空白輸入或空查询詞回傳 null', () {
      final selections = {'': 'x', 'a': ''};
      expect(matchHistoricalSelection('', selections), isNull);
      expect(matchHistoricalSelection('a', selections), isNull);
    });

    test('resolveSearchQuery 依明確選取 > 精確歷史 > 簡繁轉換的順序', () async {
      final selections = {'发': '髮'};
      expect(
        await resolveSearchQuery(
          '发',
          selectedQuery: '頭髮',
          selections: selections,
        ),
        '頭髮',
      );
      expect(await resolveSearchQuery('发', selections: selections), '髮');
      expect(
        await resolveSearchQuery('佛', selections: selections),
        (await resolveSearchQuery('佛', selections: const {})),
      );
    });

    test('未選擇候選時取候選框第一項', () async {
      expect(await resolveSearchQuery('佛', selections: const {}), '佛');
      expect(await resolveSearchQuery('后', selections: const {}), '后');
      expect(await resolveSearchQuery('发', selections: const {}), '發');
    });

    test('preferredQueryFor 沒有精確歷史命中時改用簡繁轉換', () {
      final selections = {'五蘊': '五蘊'};
      expect(preferredQueryFor('五蘊', selections), '五蘊');
      expect(
        preferredQueryFor('五蕴', selections),
        preferredQueryFor('五蕴', const {}),
      );
    });
  });

  testWidgets('CBETA search page is shown', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await tester.pumpWidget(const CbetaSearchApp());

    expect(find.text('Fodian 閱讀'), findsOneWidget);
    expect(find.text('歡迎使用 Fodian 經典閱讀'), findsOneWidget);
    expect(find.byType(TextField), findsOneWidget);
    expect(
      tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor,
      const Color(0xFFF5EFE0),
    );
    expect(
      Theme.of(tester.element(find.byType(AppBar))).appBarTheme.backgroundColor,
      const Color(0xFFFAF6EC),
    );
  });

  testWidgets('settings update button is green when a release exists', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showDisplaySettings(
                context,
                availableUpdate: const AppUpdateInfo(
                  version: '9.9.9',
                  downloadUrl: 'https://example.com/app.apk',
                  releaseName: '9.9.9',
                  releaseNotes: '修正問題',
                ),
                onUpdate: () {},
                onCheckUpdate: () async =>
                    const AppUpdateCheckResult.upToDate(),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    final label = find.text('更新 9.9.9');
    await tester.scrollUntilVisible(
      label,
      200,
      scrollable: find.byType(Scrollable).last,
    );
    expect(label, findsOneWidget);
    final button = tester.widget<TextButton>(
      find.ancestor(of: label, matching: find.byType(TextButton)),
    );
    expect(
      button.style?.backgroundColor?.resolve(<WidgetState>{}),
      const Color(0xFF176B67),
    );
  });

  testWidgets('settings update button reports when already up to date', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var checks = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showDisplaySettings(
                context,
                onCheckUpdate: () async {
                  checks++;
                  return const AppUpdateCheckResult.upToDate();
                },
                onUpdate: () {},
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    final label = find.text('檢查更新');
    await tester.scrollUntilVisible(
      label,
      200,
      scrollable: find.byType(Scrollable).last,
    );
    final button = tester.widget<TextButton>(
      find.ancestor(of: label, matching: find.byType(TextButton)),
    );
    expect(
      button.style?.backgroundColor?.resolve(<WidgetState>{}),
      isNot(const Color(0xFF176B67)),
    );
    await tester.tap(label);
    await tester.pumpAndSettle();
    expect(checks, 1);
    expect(find.text('目前已是最新版本'), findsOneWidget);
  });

  testWidgets('about dialog shows project, data source, and contact details', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    addTearDown(
      () => scriptureDisplaySettings.update(backgroundTheme: 'default'),
    );
    await tester.pumpWidget(const CbetaSearchApp());
    // 先打开设置面板，再点击"關於我們"
    await tester.tap(find.byTooltip('介面設定'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('關於我們'),
      200,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(find.text('關於我們'));
    await tester.pumpAndSettle();

    final homeBackground = tester
        .widget<Scaffold>(find.byType(Scaffold))
        .backgroundColor;
    expect(_dialogBackgroundColor(tester), homeBackground);

    await scriptureDisplaySettings.update(backgroundTheme: 'night');
    await tester.pumpAndSettle();
    expect(_dialogBackgroundColor(tester), const Color(0xFF1A1714));
    expect(
      tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor,
      const Color(0xFF1A1714),
    );

    expect(find.text('專案介紹'), findsOneWidget);
    expect(find.text('功能特色'), findsOneWidget);
    expect(find.text('隱私與授權'), findsOneWidget);
    expect(find.text('下載與聯絡'), findsOneWidget);
    expect(find.textContaining('非 CBETA Online 官方開發或維護之應用程式'), findsOneWidget);
    expect(find.textContaining('https://cbdata.dila.edu.tw/'), findsOneWidget);
    expect(
      find.textContaining('https://gitee.com/undclouds/cbeta'),
      findsWidgets,
    );
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byTooltip('切換簡體／繁體'),
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byTooltip('切换简体／繁体'),
      ),
      findsNothing,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('searches are saved and can be selected again', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    var searchRequests = 0;
    final client = MockClient((request) async {
      if (request.url.path == '/stable/search/all_in_one') {
        searchRequests++;
        return http.Response(
          jsonEncode({
            'num_found': 0,
            'total_term_hits': 0,
            'results': <Object>[],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, '般若波羅蜜');
      await tester.tap(find.byTooltip('搜尋經文'));
      await tester.pumpAndSettle();

      final preferences = await SharedPreferences.getInstance();
      expect(
        jsonDecode(preferences.getString('search_history')!) as List<dynamic>,
        ['般若波羅蜜'],
      );
      expect(searchRequests, 1);

      await tester.tap(find.byTooltip('清除搜尋'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(TextField).first);
      await tester.pumpAndSettle();
      expect(find.text('最近搜尋'), findsNothing);
      final suggestion = find.widgetWithText(ListTile, '般若波羅蜜');
      expect(suggestion, findsOneWidget);
      expect(tester.widget<ListTile>(suggestion).leading, isNull);

      await tester.tap(find.text('歡迎使用 Fodian 經典閱讀'));
      await tester.pumpAndSettle();
      expect(suggestion, findsNothing);

      await tester.tap(find.byType(TextField).first);
      await tester.pumpAndSettle();
      expect(suggestion, findsOneWidget);
      await tester.tap(find.widgetWithText(ListTile, '般若波羅蜜'));
      await tester.pumpAndSettle();

      expect(searchRequests, 2);
      expect(find.text('般若波羅蜜'), findsOneWidget);
    }, () => client);
  });

  testWidgets('offline mode searches locally saved scriptures', (tester) async {
    SharedPreferences.setMockInitialValues({'search_offline_only': true});
    await scriptureDisplaySettings.load();
    await scriptureVolumeStore.write(
      const CachedScriptureVolume(
        work: 'T0001',
        juan: '1',
        html:
            '<div id="body">'
            '<p class="juan">長阿含經卷第一</p>'
            '<span class="lb" id="T01n0001_p0001a01"></span>'
            '<span class="t">般若波羅蜜多心經</span>'
            '</div>',
      ),
    );
    final client = MockClient((request) async {
      throw const SocketException('offline');
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, '般若波羅蜜');
      await tester.tap(find.byTooltip('搜尋經文'));
      await tester.pumpAndSettle();

      expect(find.textContaining('離線模式'), findsWidgets);
      // 本地經目現在會多出幾張卡片,正文結果可能被擠到畫面外。
      // 搜索結果默認全部折叠（只列經名）；點經名才展開並自動打開最小卷。
      await tester.ensureVisible(find.textContaining('T0001').first);
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('T0001').first);
      await tester.pumpAndSettle();
      expect(find.text('般若波羅蜜多心經', findRichText: true), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, () => client);
  });

  testWidgets('offline keyword results expand one juan at a time', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({'search_offline_only': true});
    await scriptureDisplaySettings.load();
    // 同一部經兩卷都有命中：默認全部折叠；點經名展開並自動打開最小卷，
    // 點另一卷才換過去。
    for (final juan in ['1', '2']) {
      await scriptureVolumeStore.write(
        CachedScriptureVolume(
          work: 'T0001',
          juan: juan,
          contentVersion: 'v$juan',
          html:
              '<div id="body">'
              '<p class="juan">測試經卷第$juan</p>'
              '<span class="lb" id="t0001n000${juan}_p0001a01"></span>'
              '<span class="t">卷$juan的般若波羅蜜多</span>'
              '</div>',
        ),
      );
    }
    final client = MockClient((request) async {
      throw const SocketException('offline');
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, '般若波羅蜜');
      await tester.tap(find.byTooltip('搜尋經文'));
      await tester.pumpAndSettle();

      // 搜索結果默認全部折叠：只有經名，卷列與摘要都要點經名才出現。
      // 經目分區會把正文結果擠到視窗外，先捲到作品標題。
      await tester.ensureVisible(find.textContaining('T0001').last);
      await tester.pumpAndSettle();
      expect(find.text('卷1'), findsNothing);
      expect(find.text('卷2'), findsNothing);

      // 點經名＝展開本部，並自動打開卷號最小的一卷（卷1）；卷2 只有標題列。
      await tester.tap(find.textContaining('T0001').last);
      await tester.pumpAndSettle();
      expect(
        find.textContaining('卷1的般若波羅蜜多', findRichText: true),
        findsOneWidget,
      );
      expect(
        find.textContaining('卷2的般若波羅蜜多', findRichText: true),
        findsNothing,
      );
      expect(find.text('卷1'), findsOneWidget);
      expect(find.text('卷2'), findsOneWidget);

      // 點卷2 的標題列：收起卷1、展開卷2——同一時刻最多一卷有摘要。
      await tester.ensureVisible(find.text('卷2'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('卷2'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('卷2的般若波羅蜜多', findRichText: true),
        findsOneWidget,
      );
      expect(
        find.textContaining('卷1的般若波羅蜜多', findRichText: true),
        findsNothing,
      );

      // 再點當前卷＝收起。
      await tester.tap(find.text('卷2'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('卷2的般若波羅蜜多', findRichText: true),
        findsNothing,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, () => client);
  });

  testWidgets('offline search waits for the background index update', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({'search_offline_only': true});
    await scriptureDisplaySettings.load();
    await scriptureVolumeStore.write(
      const CachedScriptureVolume(
        work: 'T0001',
        juan: '1',
        html:
            '<div id="body">'
            '<p class="juan">索引等待測試經卷</p>'
            '<span class="lb" id="T01n0001_p0001a01"></span>'
            '<span class="t">等待索引完成再搜尋</span>'
            '</div>',
      ),
    );
    final fakeIndexUpdate = _FakeIndexUpdateService();
    final client = MockClient((request) async {
      throw const SocketException('offline');
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(
        CbetaSearchApp(indexUpdateService: fakeIndexUpdate),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, '等待索引完成');
      await tester.tap(find.byTooltip('搜尋經文'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final pageState = tester.state<ScriptureSearchPageState>(
        find.byType(ScriptureSearchPage),
      );
      expect(pageState.waitingForIndexUpdate, isTrue);
      expect(pageState.offlineSearchSession, isNull);
      expect(find.text('搜尋索引更新'), findsOneWidget);
      expect(find.textContaining('正在更新搜尋索引'), findsOneWidget);

      fakeIndexUpdate.complete();
      await tester.pumpAndSettle();

      expect(pageState.waitingForIndexUpdate, isFalse);
      expect(find.textContaining('等待索引完成'), findsWidgets);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, () => client);
  });

  testWidgets('联网连不上时提示改用离线，而不是自动切本地', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await scriptureVolumeStore.write(
      const CachedScriptureVolume(
        work: 'T0001',
        juan: '1',
        html:
            '<div id="body">'
            '<p class="juan">長阿含經卷第一</p>'
            '<span class="lb" id="T01n0001_p0001a01"></span>'
            '<span class="t">測試離線關鍵字</span>'
            '</div>',
      ),
    );
    final client = MockClient((request) async {
      if (request.url.path == '/stable/search/all_in_one') {
        throw const SocketException('offline');
      }
      return http.Response('{}', 404);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, '測試離線關鍵字');
      await tester.tap(find.byTooltip('搜尋經文'));
      await tester.pumpAndSettle();

      // 聯網模式連不上時不得自動顯示本地結果，要先由使用者決定。
      expect(find.textContaining('無法連接 CBETA 伺服器'), findsOneWidget);
      expect(find.textContaining('目前為離線模式'), findsNothing);
      expect(find.text('改用離線搜尋'), findsOneWidget);

      await tester.tap(find.text('改用離線搜尋'));
      await tester.pumpAndSettle();

      expect(find.textContaining('目前為離線模式'), findsOneWidget);
      expect(find.textContaining('長阿含經'), findsWidgets);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, () => client);
  });

  testWidgets('联网连不上且本地没有经卷时引导下载', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    final client = MockClient((request) async {
      if (request.url.path == '/stable/search/all_in_one') {
        throw const SocketException('offline');
      }
      return http.Response('{}', 404);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, '測試關鍵字');
      await tester.tap(find.byTooltip('搜尋經文'));
      await tester.pumpAndSettle();

      expect(find.textContaining('無法連接 CBETA 伺服器，本地也沒有已下載的經卷'), findsOneWidget);
      expect(find.text('前往下載'), findsOneWidget);
      expect(find.text('重試'), findsOneWidget);
      expect(find.text('改用離線搜尋'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, () => client);
  });

  testWidgets('离线模式下没有本地经卷时引导下载或切联网', (tester) async {
    SharedPreferences.setMockInitialValues({'search_offline_only': true});
    await scriptureDisplaySettings.load();
    var keywordRequests = 0;
    final client = MockClient((request) async {
      if (request.url.path == '/stable/search/all_in_one') {
        keywordRequests++;
      }
      return http.Response('{}', 404);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, '測試關鍵字');
      await tester.tap(find.byTooltip('搜尋經文'));
      await tester.pumpAndSettle();

      expect(find.textContaining('離線模式下沒有可搜尋的本地經卷'), findsOneWidget);
      expect(find.text('切換到聯網模式'), findsOneWidget);
      expect(keywordRequests, 0);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, () => client);
  });

  testWidgets('switching from offline to online reruns the keyword search', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({'search_offline_only': true});
    await scriptureDisplaySettings.load();
    await scriptureVolumeStore.write(
      const CachedScriptureVolume(
        work: 'T0001',
        juan: '1',
        html:
            '<div id="body">'
            '<p class="juan">長阿含經卷第一</p>'
            '<span class="lb" id="T01n0001_p0001a01"></span>'
            '<span class="t">本地般若內容</span>'
            '</div>',
      ),
    );
    var keywordRequests = 0;
    final client = MockClient((request) async {
      if (request.url.path == '/stable/search/all_in_one') {
        keywordRequests++;
        return http.Response(
          jsonEncode({
            'num_found': 1,
            'total_term_hits': 1,
            'results': [
              {
                'file': 'T0002',
                'work': 'T0002',
                'juan': 1,
                'title': '線上第一卷',
                'byline': '譯者',
                'juan_list': '1',
                'kwics': {
                  'results': [
                    {'kwic': '<em>般若</em>波羅蜜', 'vol': '1', 'lb': '0001a01'},
                  ],
                },
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (request.url.path == '/stable/search/toc') {
        return http.Response(
          jsonEncode({'num_found': 0, 'results': <Object>[]}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, '般若');
      await tester.tap(find.byTooltip('搜尋經文'));
      await tester.pumpAndSettle();

      expect(find.text('本地'), findsOneWidget);
      expect(keywordRequests, 0);
      expect(find.textContaining('線上第一卷'), findsNothing);

      await tester.tap(find.byIcon(Icons.cloud_off_rounded));
      await tester.pumpAndSettle();

      expect(offlineMode, isFalse);
      expect(keywordRequests, 1);
      expect(find.text('線上'), findsOneWidget);
      expect(find.textContaining('線上第一卷'), findsWidgets);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, () => client);
  });

  testWidgets('offline search scans local volumes incrementally', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({'search_offline_only': true});
    await scriptureDisplaySettings.load();
    for (var index = 1; index <= 70; index++) {
      final work = 'T${index.toString().padLeft(4, '0')}';
      await scriptureVolumeStore.write(
        CachedScriptureVolume(
          work: work,
          juan: '1',
          html:
              '<div id="body">'
              '<p class="juan">測試經$index卷第一</p>'
              '<span class="lb" id="${work.toLowerCase()}n0001_p0001a01"></span>'
              '<span class="t">般若波羅蜜多心經</span>'
              '</div>',
        ),
      );
    }
    final client = MockClient((request) async {
      throw const SocketException('offline');
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, '般若波羅蜜');
      await tester.tap(find.byTooltip('搜尋經文'));
      await tester.pumpAndSettle();

      // 連續掃描自己推進到掃完,不需要任何捲動或按鈕觸發。
      // 掃完後離線模式不再顯示「載入更多」頁尾,改由結果統計列交代筆數。
      expect(find.text('「般若波羅蜜」離線搜尋：已找到 70 部、70 卷，共 70 處出現'), findsOneWidget);
      expect(find.textContaining('離線模式'), findsWidgets);
      // 數百筆結果只渲染前 20 部作品,避免點擊最後一卷時整串卡片跟著重畫。
      expect(find.textContaining('測試經21'), findsNothing);
      // 捲到底就自動放行下一頁作品,不需要再按按鈕。
      await tester.drag(
        find.byType(CustomScrollView).first,
        const Offset(0, -10000),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('測試經21'), findsWidgets);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, () => client);
  });

  testWidgets('re-tapping the same offline search keeps the running scan', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({'search_offline_only': true});
    await scriptureDisplaySettings.load();
    for (var index = 1; index <= 300; index++) {
      final work = 'T${index.toString().padLeft(4, '0')}';
      await scriptureVolumeStore.write(
        CachedScriptureVolume(
          work: work,
          juan: '1',
          html:
              '<div id="body">'
              '<p class="juan">測試經$index卷第一</p>'
              '<span class="lb" id="${work.toLowerCase()}n0001_p0001a01"></span>'
              '<span class="t">般若波羅蜜多心經</span>'
              '</div>',
        ),
      );
    }
    final client = MockClient((request) async {
      throw const SocketException('offline');
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.pumpAndSettle();

      ScriptureSearchPageState pageState() => tester
          .state<ScriptureSearchPageState>(find.byType(ScriptureSearchPage));
      dynamic scanSession() => pageState().offlineSearchSession;
      int scannedNow() {
        final session = scanSession();
        return session == null ? 0 : session.scannedVolumes as int;
      }

      await tester.enterText(find.byType(TextField).first, '般若波羅蜜');
      await tester.tap(find.byTooltip('搜尋經文'));
      for (var attempt = 0; attempt < 120 && scannedNow() == 0; attempt++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      final first = scanSession();
      expect(first, isNotNull);
      final scannedBefore = scannedNow();
      expect(scannedBefore, greaterThan(0));

      // 同一個字再點一次：已掃過的卷不該從頭重掃，會話也不能換成新的。
      await tester.tap(find.byTooltip('搜尋經文'));
      for (var attempt = 0; attempt < 20; attempt++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(identical(scanSession(), first), isTrue);
      expect(first.scannedVolumes, greaterThanOrEqualTo(scannedBefore));
      expect(find.textContaining('離線模式'), findsWidgets);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, () => client);
  });

  testWidgets('scrolling reveals the next offline result groups', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({'search_offline_only': true});
    await scriptureDisplaySettings.load();
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (var index = 1; index <= 30; index++) {
      final work = 'T${index.toString().padLeft(4, '0')}';
      await scriptureVolumeStore.write(
        CachedScriptureVolume(
          work: work,
          juan: '1',
          html:
              '<div id="body">'
              '<p class="juan">測試經$index卷第一</p>'
              '<span class="lb" id="${work.toLowerCase()}n0001_p0001a01"></span>'
              '<span class="t">般若波羅蜜多心經</span>'
              '</div>',
        ),
      );
    }
    final client = MockClient((request) async {
      throw const SocketException('offline');
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, '般若波羅蜜');
      await tester.tap(find.byTooltip('搜尋經文'));
      await tester.pumpAndSettle();

      expect(find.text('「般若波羅蜜」離線搜尋：已找到 30 部、30 卷，共 30 處出現'), findsOneWidget);
      // 一次只渲染前 20 部作品；分頁按鈕在清單尾端，要捲到底才看得到。
      expect(find.textContaining('測試經25'), findsNothing);

      // 捲到底就自動放行下一頁作品,不需要再按按鈕；放行後清單變長，
      // 再捲一次才到得了尾端的「收合」按鈕。
      for (var round = 0; round < 2; round++) {
        await tester.drag(
          find.byType(CustomScrollView).first,
          const Offset(0, -10000),
        );
        await tester.pumpAndSettle();
      }

      expect(find.text('收合多顯示的作品'), findsOneWidget);
      expect(
        find.textContaining('測試經25'),
        findsWidgets,
        reason: '第 21 部以後的作品要放行第二頁才看得到',
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, () => client);
  });

  testWidgets('online search keeps loading batches while scrolling', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    // 首頁上方還有經目、字典分區；用預設 600 邏輯像素高時，第一筆結果
    // 就會落到視窗快取區，捲動與按鈕斷言都會受版面高度影響。
    tester.view.physicalSize = const Size(800, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Map<String, dynamic> row(String work, String title) => {
      'file': work,
      'work': work,
      'juan': 1,
      'title': title,
      'byline': '姚秦 佛陀耶舍譯',
      'juan_list': '1',
      'kwics': {
        'results': [
          {'kwic': '<em>般若</em>波羅蜜', 'vol': '1', 'lb': '0001a01'},
        ],
      },
    };
    final client = MockClient((request) async {
      if (request.url.path == '/stable/search/all_in_one') {
        final start = int.parse(request.url.queryParameters['start'] ?? '0');
        final rows = switch (start) {
          0 => [row('T0001', '第一批經'), row('T0002', '第二批經')],
          2 => [row('T0003', '第三批經')],
          _ => <Map<String, dynamic>>[],
        };
        return http.Response(
          jsonEncode({'num_found': 3, 'total_term_hits': 3, 'results': rows}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (request.url.path == '/stable/search/toc') {
        return http.Response(
          jsonEncode({'num_found': 0, 'results': <Object>[]}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, '般若');
      await tester.tap(find.byTooltip('搜尋經文'));
      await tester.pumpAndSettle();

      // 線上分批由「載入更多結果」負責,不再疊第二層作品上限。
      expect(find.textContaining('第一批經'), findsWidgets);
      expect(find.textContaining('第二批經'), findsWidgets);
      expect(find.textContaining('第三批經'), findsNothing);
      expect(find.textContaining('顯示更多作品'), findsNothing);

      // 默認展開第一部經的一卷後正文更長：反覆拖動直到捲動觸發下一批
      // （單次拖動可能到不了底）。
      for (
        var attempt = 0;
        attempt < 6 && find.textContaining('第三批經').evaluate().isEmpty;
        attempt++
      ) {
        await tester.drag(
          find.byType(CustomScrollView).first,
          const Offset(0, -600),
        );
        await tester.pumpAndSettle();
      }

      // 捲到底就自動索取下一批並直接渲染,不需要再按按鈕。
      expect(find.textContaining('第三批經'), findsWidgets);
      expect(find.text('已載入全部 3 筆結果'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, () => client);
  });

  testWidgets('repeat keyword search paints cached results before the API', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    var keywordRequests = 0;
    // facet 的防回歸意圖：新搜尋的首頁請求要帶 facet=1（chips 的全域精確
    // 計數來源），「載入更多」的分頁請求不該重複要（每頁多收 65～171KB）。
    var firstPageAskedFacet = false;
    var pagedRequestAskedFacet = false;
    var pagedRequests = 0;
    final gate = Completer<void>();
    final client = MockClient((request) async {
      if (request.url.path == '/stable/search/all_in_one') {
        final asksFacet = request.url.queryParameters.containsKey('facet');
        final isPaged =
            (int.tryParse(request.url.queryParameters['start'] ?? '0') ?? 0) >
            0;
        if (isPaged) {
          pagedRequests++;
          pagedRequestAskedFacet = pagedRequestAskedFacet || asksFacet;
        } else {
          firstPageAskedFacet = firstPageAskedFacet || asksFacet;
        }
        keywordRequests++;
        if (keywordRequests == 2) await gate.future;
        return http.Response(
          jsonEncode({
            // 比回傳筆數多，`hasMore` 才會成立、才發得出分頁請求。
            'num_found': 2,
            'total_term_hits': 1,
            'results': [
              {
                'file': 'T01n0001',
                'work': 'T0001',
                'juan': 1,
                'title': '長阿含經',
                'byline': '姚秦 佛陀耶舍譯',
                'juan_list': '1',
                'kwics': {
                  'results': [
                    {'kwic': '<em>般若</em>波羅蜜', 'vol': '1', 'lb': '0001a01'},
                  ],
                },
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (request.url.path == '/stable/search/toc') {
        return http.Response(
          jsonEncode({'num_found': 0, 'results': <Object>[]}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, '般若');
      await tester.tap(find.byTooltip('搜尋經文'));
      await tester.pumpAndSettle();
      expect(find.textContaining('長阿含經'), findsWidgets);
      expect(keywordRequests, 1);

      // 輸入沒變再點一次：整條管線不重跑，結果與各分區保持原樣。
      await tester.tap(find.byTooltip('搜尋經文'));
      await tester.pump(const Duration(seconds: 1));
      expect(keywordRequests, 1);
      expect(find.textContaining('長阿含經'), findsWidgets);

      // 清空後再搜同一個字才算新搜尋:先畫上次留下的結果,不再讓使用者等 API 數秒。
      await tester.tap(find.text('Fodian 閱讀'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '般若');
      await tester.tap(find.byTooltip('搜尋經文'));
      for (var attempt = 0; attempt < 60 && keywordRequests < 2; attempt++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(keywordRequests, 2);
      for (var attempt = 0; attempt < 4; attempt++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      // 第二次的 API 回覆仍被擋住,畫面已經用快取結果頂住了。
      expect(find.textContaining('長阿含經'), findsWidgets);

      gate.complete();
      await tester.pumpAndSettle();
      expect(find.textContaining('長阿含經'), findsWidgets);
      // 新搜尋的首頁請求帶 facet=1。
      expect(firstPageAskedFacet, isTrue);

      // num_found=2 > 已載入 1 筆 → 還有下一頁。直接呼叫 loadMore 而不是
      // 捲動／點按鈕：捲動會走 extentAfter 的自動載入判斷，把上面的
      // `keywordRequests` 計數一起攪動。
      final pageState = tester.state<ScriptureSearchPageState>(
        find.byType(ScriptureSearchPage),
      );
      expect(pageState.hasMore, isTrue);
      pageState.loadMore();
      for (var attempt = 0; attempt < 60 && pagedRequests < 1; attempt++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.pumpAndSettle();
      expect(pagedRequests, greaterThanOrEqualTo(1));
      // 分頁請求不重複要 facet。
      expect(pagedRequestAskedFacet, isFalse);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, () => client);
  });

  testWidgets('offline search shows local catalog matches separately', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({'search_offline_only': true});
    await scriptureDisplaySettings.load();
    await scriptureVolumeStore.write(
      const CachedScriptureVolume(
        work: 'T0001',
        juan: '1',
        html:
            '<div id="body">'
            '<p class="juan">長阿含經卷第一</p>'
            '<span class="lb" id="T01n0001_p0001a01"></span>'
            '<span class="t">正文內容</span>'
            '</div>',
      ),
    );
    final client = MockClient((request) async {
      throw const SocketException('offline');
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, '長阿含');
      await tester.tap(find.byTooltip('搜尋經文'));
      await tester.pumpAndSettle();

      expect(find.textContaining('離線模式'), findsWidgets);
      // 經目改由內建全量目錄回答:第一筆不一定是本地已下載的卷,
      // 展開後才看到 T0001。
      expect(find.text('經目搜尋結果'), findsOneWidget);
      expect(find.text('T0013 長阿含十報法經'), findsOneWidget);
      await tester.tap(find.text('顯示更多'));
      await tester.pumpAndSettle();
      expect(find.text('T0001 長阿含經'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, () => client);
  });

  testWidgets('catalog section is answered locally without toc request', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    var tocRequests = 0;
    final client = MockClient((request) async {
      if (request.url.path == '/stable/search/toc') {
        tocRequests++;
        return http.Response(
          jsonEncode({'num_found': 0, 'results': <Object>[]}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response(
        jsonEncode({
          'num_found': 1,
          'total_term_hits': 1,
          'results': [
            {
              'file': 'T01n0001',
              'work': 'T0001',
              'juan': 1,
              'title': '長阿含經',
              'byline': '姚秦 佛陀耶舍譯',
              'juan_list': '1',
              'kwics': {
                'results': [
                  {'kwic': '<em>般若</em>波羅蜜', 'vol': '1', 'lb': '0001a01'},
                ],
              },
            },
          ],
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, '長阿含');
      await tester.tap(find.byTooltip('搜尋經文'));
      await tester.pumpAndSettle();

      // toc 端點不吃分頁,常見字彙要回傳上千筆、一分鐘以上;
      // 本地經目已經能回答,就不該再打它。
      expect(find.text('經目搜尋結果'), findsOneWidget);
      expect(find.text('T0013 長阿含十報法經'), findsOneWidget);
      expect(find.textContaining('經目查詢'), findsNothing);
      expect(tocRequests, 0);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, () => client);
  });

  testWidgets('keyword search timeout keeps results instead of going offline', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    final client = MockClient((request) async {
      if (request.url.path == '/stable/search/all_in_one') {
        throw TimeoutException('too slow', const Duration(seconds: 45));
      }
      return http.Response('{}', 404);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, '長阿含');
      await tester.tap(find.byTooltip('搜尋經文'));
      await tester.pumpAndSettle();

      // 逾時只代表伺服端慢,不能因此把整頁切成離線掃描。
      expect(find.textContaining('全文搜尋逾時'), findsOneWidget);
      expect(find.textContaining('找不到'), findsNothing);
      expect(find.textContaining('離線模式'), findsNothing);
      expect(find.textContaining('離線搜尋'), findsNothing);
      expect(find.text('經目搜尋結果'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, () => client);
  });

  testWidgets('offline Goto search opens a locally saved line', (tester) async {
    SharedPreferences.setMockInitialValues({'search_offline_only': true});
    await scriptureDisplaySettings.load();
    await scriptureVolumeStore.write(
      const CachedScriptureVolume(
        work: 'T0001',
        juan: '1',
        html:
            '<div id="body">'
            '<span class="lb" id="T01n0001_p0001a01"></span>'
            '<span class="t">離線行號經文</span>'
            '</div>',
      ),
    );
    var cbetaRequests = 0;
    final client = MockClient((request) async {
      if (request.url.host == 'cbdata.dila.edu.tw') cbetaRequests++;
      throw const SocketException('offline');
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, 'T01n0001_p0001a01');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();

      expect(readerFirstBlockSpan(tester)!.toPlainText(), contains('離線行號經文'));
      expect(cbetaRequests, 0);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, () => client);
  });

  testWidgets('offline Goto of a finer line opens the nearest paragraph', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({'search_offline_only': true});
    await scriptureDisplaySettings.load();
    // 下載壓縮檔只有段落級錨點：兩段都標在 a01，引文卻是段中的 a03。
    await scriptureVolumeStore.write(
      const CachedScriptureVolume(
        work: 'T0001',
        juan: '1',
        html:
            '<div id="body">'
            '<span class="lb" id="T01n0001_p0001a01"></span>'
            '<span class="t">第一段經文</span>'
            '<span class="lb" id="T01n0001_p0001a01"></span>'
            '<span class="t">第二段目標句所在</span>'
            '<span class="lb" id="T01n0001_p0001a05"></span>'
            '<span class="t">第五行開始的段落</span>'
            '</div>',
      ),
    );
    final client = MockClient((request) async {
      throw const SocketException('offline');
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byType(TextField).first,
        'CBETA 2026.R2, T01, no. 1, p. 1a3',
      );
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();

      expect(find.textContaining('Goto 查詢失敗'), findsNothing);
      expect(readerFirstBlockSpan(tester)!.toPlainText(), contains('第二段目標句所在'));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, () => client);
  });

  testWidgets('homepage Goto search opens a passage without keyword search', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    final requestedPaths = <String>[];
    final client = MockClient((request) async {
      final path = request.url.path;
      requestedPaths.add(path);
      if (path == '/stable/juans/goto') {
        expect(request.url.queryParameters['linehead'], 'T01n0003_p0001a01');
        return http.Response(
          jsonEncode({
            'results': [
              {
                'work': 'T0003',
                'file': 'T01n0003',
                'juan': 1,
                'linehead': 'T01n0003_p0001a01',
                'title': '毘婆尸佛經',
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (path == '/stable/works/toc') {
        return http.Response(
          jsonEncode({
            'results': [
              {
                'juan': [
                  {'file': 'T01n0003', 'juan': 1, 'lb': '0001a01'},
                ],
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (path == '/stable/juans') {
        return http.Response(
          jsonEncode({
            'results': [
              '<div id="body"><span class="lb" '
                  'id="T01n0003_p0001a01"></span>'
                  '<span class="t">Goto 目標經文</span></div>',
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.enterText(find.byType(TextField).first, 'T01n0003_p0001a01');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();

      expect(
        readerFirstBlockSpan(tester)!.toPlainText(),
        contains('Goto 目標經文'),
      );
      expect(requestedPaths, contains('/stable/juans/goto'));
      expect(requestedPaths, contains('/stable/works/toc'));
      expect(requestedPaths, contains('/stable/juans'));
      expect(requestedPaths, isNot(contains('/stable/search/all_in_one')));
      expect(requestedPaths, isNot(contains('/stable/search/toc')));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, () => client);
  });

  testWidgets(
    'homepage searches keyword and catalog concurrently and keeps keyword order',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await scriptureDisplaySettings.load();
      tester.view.physicalSize = const Size(800, 1800);
      tester.view.devicePixelRatio = 1;
      const query = '經目匹配';
      // 經目分区只查內建目錄,用測試目錄代替 5747 部的真實資產。
      CatalogCache.instance.debugLoad(
        allWorks: {
          for (var index = 2; index <= 12; index++)
            'T${index.toString().padLeft(4, '0')}': AllWorksEntry(
              work: 'T${index.toString().padLeft(4, '0')}',
              title: '$query${index.toString().padLeft(2, '0')}',
              juans: const ['1'],
            ),
        },
      );
      var tocRequests = 0;
      final keywordResponse = Completer<http.Response>();
      final client = MockClient((request) {
        if (request.url.path == '/stable/search/all_in_one') {
          return keywordResponse.future;
        }
        if (request.url.path == '/stable/search/toc') {
          tocRequests++;
          return Future.value(http.Response('{}', 404));
        }
        return Future.value(http.Response('{}', 404));
      });

      await http.runWithClient(() async {
        await tester.pumpWidget(const CbetaSearchApp());
        await tester.enterText(find.byType(TextField).first, query);
        await tester.testTextInput.receiveAction(TextInputAction.search);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        // 全文請求還沒回來,經目分区已經由本地目錄回答完畢,且完全不打 toc。
        expect(tocRequests, 0);
        expect(find.text('經目搜尋結果'), findsOneWidget);
        expect(find.text('T0002 經目匹配02'), findsOneWidget);

        keywordResponse.complete(
          http.Response(
            jsonEncode({
              'num_found': 6,
              'total_term_hits': 6,
              'results': [
                {
                  'work': 'T0001',
                  'file': 'T01n0001',
                  'title': '一般命中',
                  'kwics': {
                    'results': [
                      {'kwic': '一般命中', 'lb': '0001a01'},
                    ],
                  },
                },
                {
                  'work': 'T0002',
                  'file': 'T01n0002',
                  'title': '經目匹配02',
                  'kwics': {
                    'results': [
                      {'kwic': '經目作品的全文命中', 'lb': '0001a01'},
                    ],
                  },
                },
                for (var index = 3; index <= 6; index++)
                  {
                    'work': 'B${index.toString().padLeft(4, '0')}',
                    'file': 'B01n${index.toString().padLeft(4, '0')}',
                    'title': '全文命中$index',
                    'kwics': {
                      'results': [
                        {'kwic': '全文命中片段$index', 'lb': '0001a01'},
                      ],
                    },
                  },
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('T0001 一般命中'), findsOneWidget);
        expect(find.text('T0002 經目匹配02'), findsNWidgets(2));
        // 全文區塊保持 API 回傳順序；經目命中不再被拉到前面。
        expect(
          tester.getTopLeft(find.text('T0001 一般命中')).dy,
          lessThan(tester.getTopLeft(find.text('T0002 經目匹配02').last).dy),
        );
        expect(find.text('B0003 全文命中3'), findsOneWidget);

        await tester.ensureVisible(find.text('顯示更多'));
        await tester.tap(find.text('顯示更多'));
        await tester.pumpAndSettle();
        expect(find.text('T0007 經目匹配07'), findsOneWidget);
        expect(find.text('T0012 經目匹配12'), findsOneWidget);
        expect(find.text('收起'), findsOneWidget);
        expect(find.text('經目匹配 · 點擊開啟'), findsNWidgets(11));
        expect(tocRequests, 0);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      }, () => client);
    },
  );

  testWidgets('work picker converts simplified text before TOC search', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await SimplifiedTraditionalConverter.load();
    String? tocQuery;
    final client = MockClient((request) async {
      if (request.url.path == '/stable/search/toc') {
        tocQuery = request.url.queryParameters['q'];
        return http.Response(
          jsonEncode({'num_found': 0, 'results': []}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.tap(find.byTooltip('選擇佛經'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('經目查詢'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, '简体经目发愿');
      await tester.pumpAndSettle();

      final preferredCandidate = find.widgetWithText(ListTile, '簡體經目發願');
      expect(preferredCandidate, findsOneWidget);
      await tester.tap(preferredCandidate);
      await tester.pumpAndSettle();

      expect(tocQuery, '簡體經目發願');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, () => client);
  });

  testWidgets('homepage ambiguous simplified input offers candidates', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await SimplifiedTraditionalConverter.load();
    String? keywordQuery;
    final client = MockClient((request) async {
      if (request.url.path == '/stable/search/all_in_one') {
        keywordQuery = request.url.queryParameters['q'];
        return http.Response(
          jsonEncode({
            'num_found': 0,
            'total_term_hits': 0,
            'results': <Object>[],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (request.url.path == '/stable/search/toc') {
        return http.Response(
          jsonEncode({'num_found': 0, 'results': <Object>[]}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.enterText(find.byType(TextField).first, '简体经目发愿');
      await tester.pumpAndSettle();

      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.textContaining('計算中'), findsNothing);
      final preferred = find.widgetWithText(ListTile, '簡體經目發願');
      expect(preferred, findsOneWidget);
      await tester.tap(preferred);
      await tester.pumpAndSettle();

      expect(keywordQuery, '簡體經目發願');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, () => client);
  });

  testWidgets(
    'multi-character ambiguous input offers cross-product candidates',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await scriptureDisplaySettings.load();
      await SimplifiedTraditionalConverter.load();
      String? keywordQuery;
      final client = MockClient((request) async {
        if (request.url.path == '/stable/search/all_in_one') {
          keywordQuery = request.url.queryParameters['q'];
          return http.Response(
            jsonEncode({
              'num_found': 0,
              'total_term_hits': 0,
              'results': <Object>[],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (request.url.path == '/stable/search/toc') {
          return http.Response(
            jsonEncode({'num_found': 0, 'results': <Object>[]}),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('{}', 404);
      });

      await http.runWithClient(() async {
        await tester.pumpWidget(const CbetaSearchApp());
        await tester.enterText(find.byType(TextField).first, '厂丑');
        await tester.pumpAndSettle();

        expect(find.byType(LinearProgressIndicator), findsNothing);
        for (final candidate in ['廠丑', '廠醜', '厂丑', '厂醜']) {
          expect(find.widgetWithText(ListTile, candidate), findsOneWidget);
        }
        await tester.tap(find.widgetWithText(ListTile, '廠醜'));
        await tester.pumpAndSettle();
        expect(keywordQuery, '廠醜');
        expect(find.text('找不到「廠醜」相關經文'), findsOneWidget);
        expect(find.textContaining('廠丑'), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      }, () => client);
    },
  );

  testWidgets(
    'homepage direct submit rewrites the field with the searched form',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await scriptureDisplaySettings.load();
      await SimplifiedTraditionalConverter.load();
      var keywordRequests = 0;
      final client = MockClient((request) async {
        if (request.url.path == '/stable/search/all_in_one') {
          keywordRequests++;
          return http.Response(
            jsonEncode({
              'num_found': 0,
              'total_term_hits': 0,
              'results': <Object>[],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (request.url.path == '/stable/search/toc') {
          return http.Response(
            jsonEncode({'num_found': 0, 'results': <Object>[]}),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('{}', 404);
      });

      await http.runWithClient(() async {
        await tester.pumpWidget(const CbetaSearchApp());
        await tester.enterText(find.byType(TextField).first, '厂丑');
        await tester.pumpAndSettle();

        await tester.tap(find.byTooltip('搜尋經文'));
        await tester.pumpAndSettle();

        expect(keywordRequests, 1);
        final field = tester.widget<TextField>(find.byType(TextField).first);
        expect(field.controller!.text, '廠丑');

        await tester.tap(find.byTooltip('搜尋經文'));
        await tester.pumpAndSettle();
        expect(keywordRequests, 1);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      }, () => client);
    },
  );

  testWidgets('tapping the CBETA logo clears search results to the homepage', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    final client = MockClient((request) async {
      if (request.url.path == '/stable/search/all_in_one') {
        return http.Response(
          jsonEncode({
            'num_found': 0,
            'total_term_hits': 0,
            'results': <Object>[],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '中阿含經');
      await tester.tap(find.byTooltip('搜尋經文'));
      await tester.pumpAndSettle();
      expect(find.textContaining('找不到'), findsOneWidget);
      expect(find.text('歡迎使用 Fodian 經典閱讀'), findsNothing);

      await tester.tap(find.text('Fodian 閱讀'));
      await tester.pumpAndSettle();

      expect(find.text('歡迎使用 Fodian 經典閱讀'), findsOneWidget);
      expect(find.textContaining('找不到'), findsNothing);
      expect(find.byType(TextField).first, findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField).first).controller!.text,
        isEmpty,
      );
    }, () => client);
  });

  testWidgets('system back clears search results before leaving the homepage', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    final client = MockClient((request) async {
      if (request.url.path == '/stable/search/all_in_one') {
        return http.Response(
          jsonEncode({
            'num_found': 0,
            'total_term_hits': 0,
            'results': <Object>[],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '長阿含經');
      await tester.tap(find.byTooltip('搜尋經文'));
      await tester.pumpAndSettle();
      expect(find.textContaining('找不到'), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      expect(find.text('歡迎使用 Fodian 經典閱讀'), findsOneWidget);
      expect(find.textContaining('找不到'), findsNothing);
      expect(
        tester.widget<TextField>(find.byType(TextField).first).controller!.text,
        isEmpty,
      );
    }, () => client);
  });

  testWidgets(
    'system back on the empty homepage moves the app to the background',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await scriptureDisplaySettings.load();
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        const channel = MethodChannel('xuefo/app_lifecycle');
        final messenger = tester.binding.defaultBinaryMessenger;
        var movedToBack = 0;
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'moveTaskToBack') movedToBack++;
          return true;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

        await tester.pumpWidget(const CbetaSearchApp());
        await tester.pumpAndSettle();

        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();

        expect(movedToBack, 1);
        expect(find.text('歡迎使用 Fodian 經典閱讀'), findsOneWidget);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets(
    'clearing recent reading asks for confirmation and keeps offline texts',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'reading_history': jsonEncode([
          {
            'work': 'T0001',
            'title': '測試經',
            'juan': '1',
            'linehead': 'T01n0001_p0001a01',
            'availableJuans': [1],
          },
        ]),
        'reader_bookmarks': jsonEncode([
          {
            'work': 'T0002',
            'title': '保留的書籤',
            'juan': '1',
            'linehead': 'T01n0002_p0001a01',
            'availableJuans': [1],
          },
        ]),
      });
      await scriptureVolumeStore.write(
        const CachedScriptureVolume(
          work: 'T0001',
          juan: '1',
          html: '<div id="body">離線經文</div>',
        ),
      );

      await tester.pumpWidget(const CbetaSearchApp());
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, '清空').first);
      await tester.pumpAndSettle();

      expect(find.text('清除最近閱讀記錄？'), findsOneWidget);
      expect(
        _dialogBackgroundColor(tester),
        tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor,
      );
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();
      expect(await scriptureVolumeStore.list(), hasLength(1));

      await tester.tap(find.widgetWithText(TextButton, '清空').first);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '清除'));
      await tester.pumpAndSettle();

      final preferences = await SharedPreferences.getInstance();
      expect(preferences.containsKey('reading_history'), isFalse);
      expect(
        jsonDecode(preferences.getString('reader_bookmarks')!) as List<dynamic>,
        hasLength(1),
      );
      expect(await scriptureVolumeStore.list(), hasLength(1));
      expect(find.text('最近閱讀'), findsNothing);
      expect(find.text('保留的書籤'), findsOneWidget);
      expect(find.text('已清除最近閱讀記錄'), findsOneWidget);
    },
  );

  testWidgets('homepage shows reading history and saved bookmarks', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'reading_history': jsonEncode([
        {
          'work': 'B0117',
          'title': '三藏法數',
          'juan': '1',
          'linehead': 'B22n0117_p0005a01',
          'availableJuans': [1],
        },
      ]),
      'reader_bookmarks': jsonEncode([
        {
          'work': 'T0003',
          'title': '毘婆尸佛經',
          'juan': '1',
          'linehead': 'T01n0003_p0154c20',
          'availableJuans': [1],
        },
      ]),
    });
    await tester.pumpWidget(const CbetaSearchApp());
    await tester.pumpAndSettle();

    expect(find.text('上次閱讀位置'), findsOneWidget);
    expect(find.text('最近閱讀'), findsOneWidget);
    expect(find.text('我的書籤'), findsOneWidget);
    expect(find.text('三藏法數'), findsAtLeastNWidgets(1));
    expect(find.text('毘婆尸佛經'), findsOneWidget);
    expect(
      tester.getTopLeft(find.byType(TextField).first).dy,
      lessThan(tester.getTopLeft(find.text('上次閱讀位置')).dy),
    );
  });

  testWidgets('work picker is a dismissible side drawer', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final client = MockClient((request) async => http.Response('{}', 404));

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.tap(find.byTooltip('選擇佛經'));
      await tester.pumpAndSettle();
      expect(find.text('選擇佛經'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AppBar).last,
          matching: find.byTooltip('介面設定'),
        ),
        findsNothing,
      );

      await tester.tapAt(const Offset(700, 40));
      await tester.pumpAndSettle();
      expect(find.text('選擇佛經'), findsNothing);
      expect(find.text('歡迎使用 Fodian 經典閱讀'), findsOneWidget);

      await tester.tap(find.byTooltip('選擇佛經'));
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(700, 40));
      await tester.pumpAndSettle();
    }, () => client);
  });

  testWidgets('work picker restores the previous tab and query on reopen', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    final client = MockClient((request) async => http.Response('{}', 404));

    await http.runWithClient(() async {
      await tester.pumpWidget(const CbetaSearchApp());
      await tester.tap(find.byTooltip('選擇佛經'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('作譯者'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, '一如');
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('返回'));
      await tester.pumpAndSettle();
      expect(find.text('選擇佛經'), findsNothing);

      await tester.tap(find.byTooltip('選擇佛經'));
      await tester.pumpAndSettle();
      final restoredField = tester.widget<TextField>(
        find.byType(TextField).last,
      );
      expect(restoredField.controller!.text, '一如');

      await tester.tap(find.byTooltip('返回'));
      await tester.pumpAndSettle();
      // 清除側欄快照，避免污染後續測試的 SharedPreferences 初始狀態。
      await (await SharedPreferences.getInstance()).remove('work_picker_state');
    }, () => client);
  });

  testWidgets(
    'work picker matches CBETA creator groups, identifiers, dynasty ranges, and Goto citations',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      await scriptureDisplaySettings.load();
      final requestedGotoQueries = <String>[];
      final client = MockClient((request) async {
        final path = request.url.path;
        final parameters = request.url.queryParameters;
        if (path == '/stable/search/toc') {
          return http.Response(
            jsonEncode({
              'num_found': 1,
              'results': [
                {
                  'type': 'work',
                  'work': 'B0117',
                  'file': 'B22n0117',
                  'title': '三藏法數',
                  'juan': 50,
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (path == '/stable/juans/goto') {
          requestedGotoQueries.add(parameters['linehead']!);
          return http.Response(
            jsonEncode({
              'num_found': 1,
              'results': [
                {
                  'work': 'B0117',
                  'file': 'B22n0117',
                  'juan': 1,
                  'lb': '0005a01',
                  'linehead': 'B22n0117_p0005a01',
                  'title': '三藏法數',
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (path == '/stable/juans') {
          return http.Response(
            jsonEncode({
              'results': [
                '<div id="body"><span class="lb" '
                    'id="B22n0117_p0005a01"></span>'
                    '<span class="t">三藏法數通檢序</span></div>',
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('{}', 404);
      });

      const passage = ScripturePassage(
        title: '測試經',
        reference: '卷 1',
        text: '',
        linehead: 'T01n0001_p0001a01',
        juan: '1',
        work: 'T0001',
      );
      CatalogCache.instance.debugLoad(
        cbetaTree: const CatalogNode(label: '部類目錄', query: 'CBETA'),
        origTree: const CatalogNode(label: '原書目錄', query: 'orig'),
        allWorks: {
          'B0117': const AllWorksEntry(
            work: 'B0117',
            title: '三藏法數',
            juans: ['1', '50'],
          ),
        },
        creators: {
          'A000007': const CreatorEntry(
            id: 'A000007',
            name: '一如',
            works: [
              CreatorWork(
                work: 'B0117',
                label: 'B0117 三藏法數',
                creators: '一如',
                file: 'B22n0117',
                juanStart: 1,
              ),
            ],
          ),
          'A000101': const CreatorEntry(id: 'A000101', name: '佛陀', works: []),
        },
        dynasties: [
          const DynastyEntry(
            name: '唐',
            start: '618',
            end: '907',
            works: [
              DynastyWork(
                work: 'B0117',
                label: '三藏法數',
                title: '三藏法數',
                byline: '一如等編',
                file: 'B22n0117',
                juan: 50,
              ),
            ],
          ),
        ],
      );
      await http.runWithClient(() async {
        await tester.pumpWidget(
          MaterialApp(
            home: ScriptureReaderPage(
              passage: passage,
              query: '',
              searchHits: const [],
              initialHitIndex: 0,
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('選擇佛經'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        await tester.tap(find.text('作譯者'));
        await tester.pumpAndSettle();
        expect(find.text('1 劃'), findsOneWidget);
        expect(find.text('7 劃'), findsOneWidget);
        await tester.tap(find.text('一如'));
        await tester.pumpAndSettle();
        expect(find.text('B0117 三藏法數'), findsOneWidget);
        await tester.tap(find.text('B0117 三藏法數'));
        await tester.pumpAndSettle();
        expect(readerFirstBlockSpan(tester)!.toPlainText(), contains('三藏法數'));
        expect(
          tester
              .widget<DropdownButton<int>>(find.byType(DropdownButton<int>))
              .value,
          1,
        );
        await tester.tap(find.byType(DropdownButton<int>));
        await tester.pumpAndSettle();
        expect(find.text('第 50 卷'), findsOneWidget);
        await tester.tap(find.text('第 50 卷').last);
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<DropdownButton<int>>(find.byType(DropdownButton<int>))
              .value,
          50,
        );
        await tester.tap(find.text('Fodian 閱讀'));
        await tester.pumpAndSettle();
        expect(find.text('Fodian 閱讀'), findsOneWidget);

        await tester.tap(find.byTooltip('選擇佛經'));
        await tester.pumpAndSettle();

        await tester.tap(find.text('年代'));
        await tester.pumpAndSettle();
        expect(find.text('618–907 CE · 1 部'), findsOneWidget);
        await tester.tap(find.text('唐'));
        await tester.pumpAndSettle();
        expect(find.text('B0117 三藏法數'), findsOneWidget);

        await tester.tap(find.text('經目查詢'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).last, '三藏法數');
        await tester.tap(find.text('搜尋'));
        await tester.pumpAndSettle();
        expect(find.text('B0117 三藏法數'), findsOneWidget);

        await tester.tap(find.text('Goto 查詢'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byType(TextField).last,
          '《三藏法數》卷1〈序〉：「三藏法數通檢序」'
          '(CBETA 2026.R2, B22, no. 117, p. 5a1)',
        );
        await tester.tap(find.text('到該行'));
        await tester.pumpAndSettle();
        expect(requestedGotoQueries, ['B22n0117_p0005a01']);
        expect(readerFirstBlockSpan(tester)!.toPlainText(), contains('三藏法數'));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      }, () => client);
    },
  );

  testWidgets('collation markers open their note from the loaded juan', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await SimplifiedTraditionalConverter.load();
    await scriptureDisplaySettings.update(
      showCollation: true,
      showLineBeginnings: false,
      backgroundTheme: 'default',
      showSimplifiedText: false,
    );
    final client = MockClient((request) async {
      if (request.url.path == '/stable/juans') {
        return http.Response(
          jsonEncode({
            'results': [
              '<html><body><div id="body">'
                  '<span class="lb" id="T01n0001_p0001a01"></span>'
                  '<p>甲<a class="noteAnchor" href="#n0001002"></a>乙五蘊經典</p>'
                  '<span class="lb" id="T01n0001_p0001a02"></span>'
                  '<div class="lg-row"><div class="lg-cell">毘婆尸太子，</div>'
                  '<div class="lg-cell">遊觀於園林，</div></div>'
                  '</div><div id="back" style="display:none">'
                  '<div class="footnote" id="n0001002">宋【明】</div>'
                  '</div></body></html>',
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });
    const passage = ScripturePassage(
      title: '測試經',
      reference: '卷 1',
      text: '甲乙',
      linehead: 'T01n0001_p0001a01',
      juan: '1',
      work: 'T0001',
    );

    await http.runWithClient(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: ScriptureReaderPage(
            passage: passage,
            query: '',
            searchHits: const [],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('繁'), findsOneWidget);
      expect(readerBodyText(tester), contains('甲[2]乙五蘊經典'));
      // 偈頌以文字呈現，才能逐字選取。
      expect(readerBodyText(tester), contains('毘婆尸太子，'));
      expect(readerBodyText(tester), contains('遊觀於園林，'));
      await tester.tap(find.text('繁'));
      await tester.pumpAndSettle();
      expect(scriptureDisplaySettings.showSimplifiedText, isTrue);
      expect(readerBodyText(tester), contains('甲[2]乙五蕴经典'));
      await tester.tap(find.text('简'));
      await tester.pumpAndSettle();
      expect(scriptureDisplaySettings.showSimplifiedText, isFalse);

      final collationParagraph = readerParagraphWith(tester, '[2]');
      final collationText = collationParagraph.text.toPlainText();
      final collationIndex = collationText.indexOf('[2]');
      expect(collationIndex, greaterThanOrEqualTo(0));
      final collationTapPos = collationParagraph.localToGlobal(
        readerCaretRect(collationParagraph, collationIndex).center,
      );
      await tester.tapAt(collationTapPos);
      await tester.pumpAndSettle();
      expect(find.text('宋【明】'), findsOneWidget);
      await tester.tap(find.text('關閉'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('介面設定'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('顯示首行'));
      await tester.pumpAndSettle();
      expect(scriptureDisplaySettings.showLineBeginnings, isTrue);
      expect(readerBodyText(tester), contains('[0001a01] '));
    }, () => client);
  });

  testWidgets('in-volume search highlights matches across collation markers', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await scriptureDisplaySettings.update(
      showCollation: true,
      showLineBeginnings: false,
      backgroundTheme: 'default',
    );
    final client = MockClient((request) async {
      if (request.url.path == '/stable/juans') {
        return http.Response(
          jsonEncode({
            'results': [
              '<div id="body"><span class="lb" id="T01n0001_p0001a01"></span>'
                  '<p>安<a class="noteAnchor" href="#n0001002"></a>置</p>'
                  '</div><div id="back"><div class="footnote" '
                  'id="n0001002">安置異文</div></div>',
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    const passage = ScripturePassage(
      title: '測試經',
      reference: '卷 1',
      text: '安置',
      linehead: 'T01n0001_p0001a01',
      juan: '1',
      work: 'T0001',
    );
    await http.runWithClient(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: ScriptureReaderPage(
            passage: passage,
            query: '',
            searchHits: const [],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('當卷搜尋'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, '安置');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();

      final text = readerFirstBlockSpan(tester)!;
      final highlightedText = <String>[];
      void collectHighlights(InlineSpan span) {
        if (span is! TextSpan) return;
        if (span.style?.backgroundColor == const Color(0xFFFFE08A)) {
          highlightedText.add(span.text ?? '');
        }
        for (final child in span.children ?? const <InlineSpan>[]) {
          collectHighlights(child);
        }
      }

      collectHighlights(text);
      expect(highlightedText, containsAll(['安', '置']));
      expect(find.text('1 / 1'), findsOneWidget);
    }, () => client);
    await scriptureDisplaySettings.update(
      showCollation: false,
      showLineBeginnings: false,
      backgroundTheme: 'default',
    );
  });

  testWidgets('in-volume search highlights later lines with line beginnings', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await scriptureDisplaySettings.update(
      showCollation: true,
      showLineBeginnings: true,
      backgroundTheme: 'default',
    );
    final client = MockClient((request) async {
      if (request.url.path == '/stable/juans') {
        final scriptureLines = List.generate(80, (index) {
          final lineNumber = index + 1;
          final linehead =
              'T01n0003_p0155a${lineNumber.toString().padLeft(2, '0')}';
          final text = lineNumber == 40
              ? '聞已不樂而歸，入定思惟實無免者，所以不'
              : '王聞是事，憶念往昔相師之言，若得在家必作輪王。';
          return '<span class="lb" id="$linehead"></span>'
              '<span class="t">$text</span>';
        }).join();
        return http.Response(
          jsonEncode({
            'results': ['<div id="body">$scriptureLines</div>'],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    const passage = ScripturePassage(
      title: '毘婆尸佛經',
      reference: '卷 1',
      text: '聞已不樂而歸，入定思惟實無免者，所以不',
      linehead: 'T01n0003_p0155a40',
      juan: '1',
      work: 'T0003',
    );
    await http.runWithClient(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: ScriptureReaderPage(
            passage: passage,
            query: '',
            searchHits: const [],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('當卷搜尋'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, '免者');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      final renderParagraph = readerParagraphWith(tester, '免者');
      final queryOffset = renderParagraph.text.toPlainText().indexOf('免者');
      expect(queryOffset, greaterThanOrEqualTo(0));
      final caret = renderParagraph.localToGlobal(
        readerCaretRect(renderParagraph, queryOffset).center,
      );
      final viewport = tester.renderObject<RenderBox>(
        find.byType(ListView).first,
      );
      final viewportRect = viewport.localToGlobal(Offset.zero) & viewport.size;
      // 命中行預設置中顯示。
      expect((caret.dy - viewportRect.center.dy).abs(), lessThan(60));

      final highlightedText = readerBodyHighlights(
        tester,
        const Color(0xFFFFE08A),
      );
      expect(highlightedText, contains('免者'));
      expect(readerBodyText(tester), contains('[0155a40] '));
      expect(find.text('1 / 1'), findsOneWidget);
    }, () => client);
    await scriptureDisplaySettings.update(
      showCollation: false,
      showLineBeginnings: false,
      backgroundTheme: 'default',
    );
  });

  testWidgets('reader centers a keyword search hit', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await scriptureDisplaySettings.update(
      showCollation: true,
      showLineBeginnings: false,
      backgroundTheme: 'default',
    );
    final client = MockClient((request) async {
      if (request.url.path == '/stable/juans') {
        final scriptureLines = List.generate(80, (index) {
          final lineNumber = index + 1;
          final linehead =
              'T01n0003_p0155a${lineNumber.toString().padLeft(2, '0')}';
          final text = lineNumber == 40
              ? '${List.filled(8, '聞已不樂而歸，').join()}實無免者，所以不'
              : '王聞是事，憶念往昔相師之言，若得在家必作輪王。';
          return '<span class="lb" id="$linehead"></span><p>$text</p>';
        }).join();
        return http.Response(
          jsonEncode({
            'results': ['<div id="body">$scriptureLines</div>'],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    const hit = ScripturePassage(
      title: '毘婆尸佛經',
      reference: '卷 1',
      text: '聞已不樂而歸，入定思惟實無免者',
      linehead: 'T01n0003_p0155a40',
      juan: '1',
      work: 'T0003',
    );
    const firstHit = ScripturePassage(
      title: '毘婆尸佛經',
      reference: '卷 1',
      text: '王聞是事',
      linehead: 'T01n0003_p0155a01',
      juan: '1',
      work: 'T0003',
    );

    await http.runWithClient(() async {
      await tester.pumpWidget(
        const MaterialApp(
          home: ScriptureReaderPage(
            passage: hit,
            query: '免者',
            searchHits: [firstHit, hit],
            initialHitIndex: 1,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final renderParagraph = readerParagraphWith(tester, '免者');
      final plainText = renderParagraph.text.toPlainText();
      final queryOffset = plainText.indexOf('免者');
      expect(queryOffset, greaterThanOrEqualTo(0));
      final lineStartOffset = plainText.indexOf('聞已不樂');
      expect(lineStartOffset, greaterThanOrEqualTo(0));
      final viewport = tester.renderObject<RenderBox>(
        find.byType(ListView).first,
      );
      final viewportRect = viewport.localToGlobal(Offset.zero) & viewport.size;
      // 長行換行時，置中的是命中所在行的行首。
      final lineCaret = renderParagraph.localToGlobal(
        readerCaretRect(renderParagraph, lineStartOffset).center,
      );
      expect((lineCaret.dy - viewportRect.center.dy).abs(), lessThan(60));
      final matchCaret = renderParagraph.localToGlobal(
        readerCaretRect(renderParagraph, queryOffset).center,
      );
      expect(matchCaret.dy, greaterThan(lineCaret.dy));
    }, () => client);
    await scriptureDisplaySettings.update(
      showCollation: false,
      showLineBeginnings: false,
      backgroundTheme: 'default',
    );
  });

  testWidgets('reader locates hits inside archive paragraph anchors', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await setOfflineMode(true);
    await scriptureDisplaySettings.update(
      showCollation: false,
      showLineBeginnings: true,
      backgroundTheme: 'default',
    );
    // 離線壓縮檔只有段落級錨點，搜尋結果卻是逐行行號。
    final buffer = StringBuffer('<div id="body">');
    for (var i = 0; i < 14; i++) {
      final lineNumber = (i * 2 + 1).toString().padLeft(2, '0');
      final text = switch (i) {
        6 =>
          '太子曰：云何名老？瑜誐答言：五蘊幻身四相遷變，名之為老。'
              '太子又問：云何名死？瑜誐答言：五蘊壞滅，名之為死。'
              '如是種種憂悲苦惱，皆由五蘊和合而生。',
        12 => '王聞是事，憶念往昔相師之言，五蘊皆空，得法眼淨。',
        _ =>
          '王聞是事，憶念往昔相師之言，若得在家必作輪王，'
              '如是輾轉乃至成佛，化度無量無邊眾生，皆令安住無上菩提。'
              '王聞是事，憶念往昔相師之言，若得在家必作輪王，'
              '如是輾轉乃至成佛，化度無量無邊眾生，皆令安住無上菩提。'
              '王聞是事，憶念往昔相師之言，若得在家必作輪王，'
              '如是輾轉乃至成佛，化度無量無邊眾生，皆令安住無上菩提。',
      };
      buffer.write(
        '<span class="lb" id="T01n0003_p0155a$lineNumber"></span>'
        '<p>$text</p>',
      );
    }
    buffer.write('</div>');
    await scriptureVolumeStore.write(
      CachedScriptureVolume(
        work: 'T0003',
        juan: '1',
        contentVersion: 'stored-version',
        html: buffer.toString(),
      ),
    );
    // 行號 0155a14 落在錨點 0155a13 的段落內；0155a26 落在 0155a25 的段落內。
    const firstHit = ScripturePassage(
      title: '毘婆尸佛經',
      reference: '卷 1 · 0155a14',
      text: '太子又問：云何名死？瑜誐答言：五蘊壞滅',
      linehead: 'T01n0003_p0155a14',
      juan: '1',
      work: 'T0003',
    );
    const secondHit = ScripturePassage(
      title: '毘婆尸佛經',
      reference: '卷 1 · 0155a26',
      text: '憶念往昔相師之言，五蘊皆空',
      linehead: 'T01n0003_p0155a26',
      juan: '1',
      work: 'T0003',
    );
    final client = MockClient((request) async => http.Response('{}', 404));

    await http.runWithClient(() async {
      await tester.pumpWidget(
        const MaterialApp(
          home: ScriptureReaderPage(
            passage: firstHit,
            query: '五蘊',
            searchHits: [firstHit, secondHit],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final viewport = tester.renderObject<RenderBox>(
        find.byType(ListView).first,
      );
      final viewportRect = viewport.localToGlobal(Offset.zero) & viewport.size;
      final scrollable = tester.state<ScrollableState>(
        find
            .descendant(
              of: find.byType(ListView).first,
              matching: find.byType(Scrollable),
            )
            .first,
      );

      void expectCentered(RenderParagraph paragraph, int offset) {
        final caret = paragraph.localToGlobal(
          readerCaretRect(paragraph, offset).center,
        );
        expect((caret.dy - viewportRect.center.dy).abs(), lessThan(60));
      }

      final firstParagraph = readerParagraphWith(tester, '五蘊壞滅');
      final first = readerBlockWithHighlights(
        tester,
        '五蘊壞滅',
        const Color(0xFFDDEDE8),
      );
      final deadIndex = first.plain.indexOf('五蘊壞滅');
      expect(deadIndex, greaterThanOrEqualTo(0));
      // 段落內有兩處「五蘊」，應依 kwic 前文選到第二處。
      expect(first.highlights.first, deadIndex);
      expectCentered(firstParagraph, deadIndex);
      final firstPixels = scrollable.position.pixels;
      expect(firstPixels, greaterThan(0));

      await tester.tap(find.byTooltip('下一筆'));
      await tester.pumpAndSettle();

      final secondParagraph = readerParagraphWith(tester, '五蘊皆空');
      final second = readerBlockWithHighlights(
        tester,
        '五蘊皆空',
        const Color(0xFFDDEDE8),
      );
      final emptyIndex = second.plain.indexOf('五蘊皆空');
      expect(emptyIndex, greaterThanOrEqualTo(0));
      expect(second.highlights.first, emptyIndex);
      expectCentered(secondParagraph, emptyIndex);
      expect(scrollable.position.pixels, greaterThan(firstPixels));
    }, () => client);
    await scriptureDisplaySettings.update(
      showCollation: false,
      showLineBeginnings: false,
      backgroundTheme: 'default',
    );
  });

  testWidgets('reader jumps to the exact offline source offset', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await setOfflineMode(true);
    await scriptureDisplaySettings.update(
      showCollation: false,
      showLineBeginnings: false,
      backgroundTheme: 'default',
    );
    final buffer = StringBuffer('<div id="body">');
    for (var i = 0; i < 12; i++) {
      buffer.write(
        '<span class="lb" id="T01n0003_p0155a${i.toString().padLeft(2, '0')}">'
        '</span><p>王聞是事，憶念往昔相師之言，若得在家必作輪王，'
        '如是輾轉乃至成佛，化度無量無邊眾生，皆令安住無上菩提。'
        '王聞是事，憶念往昔相師之言，若得在家必作輪王。</p>',
      );
    }
    const targetText =
        '太子曰：云何名老？瑜誐答言：五蘊幻身四相遷變，名之為老。'
        '太子又問：云何名死？瑜誐答言：五蘊壞滅，名之為死。';
    buffer.write(
      '<span class="lb" id="T01n0003_p0155a12"></span><p>$targetText</p>',
    );
    for (var i = 13; i < 20; i++) {
      buffer.write(
        '<span class="lb" id="T01n0003_p0155a$i"></span>'
        '<p>復次大眾聞是法已，歡喜奉行。</p>',
      );
    }
    buffer.write('</div>');
    final html = buffer.toString();
    final lines = parseScriptureHtml(html);
    final source = buildScriptureSearchSource(lines);
    final targetSourceOffset = source.indexOf('五蘊壞滅');
    expect(targetSourceOffset, greaterThan(0));
    expect(source.indexOf('五蘊幻身'), lessThan(targetSourceOffset));
    await scriptureVolumeStore.write(
      CachedScriptureVolume(
        work: 'T0003',
        juan: '1',
        contentVersion: 'stored-version',
        html: html,
      ),
    );
    final hit = ScripturePassage(
      title: '毘婆尸佛經',
      reference: '卷 1 · 0155a12',
      text: '五蘊壞滅',
      linehead: 'T01n0003_p0155a12',
      juan: '1',
      work: 'T0003',
      sourceOffset: targetSourceOffset,
      snippet: '五蘊',
    );

    await tester.pumpWidget(
      MaterialApp(
        home: ScriptureReaderPage(
          passage: hit,
          query: '五蘊',
          searchHits: [hit],
          initialHitIndex: 0,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final paragraph = readerParagraphWith(tester, '五蘊壞滅');
    final viewport = tester.renderObject<RenderBox>(
      find.byType(ListView).first,
    );
    final viewportRect = viewport.localToGlobal(Offset.zero) & viewport.size;

    final rendered = readerBlockWithHighlights(
      tester,
      '五蘊壞滅',
      const Color(0xFFDDEDE8),
    );
    final firstFive = rendered.plain.indexOf('五蘊幻身');
    final exactFive = rendered.plain.indexOf('五蘊壞滅');
    expect(firstFive, greaterThanOrEqualTo(0));
    expect(exactFive, greaterThan(firstFive));
    expect(rendered.highlights.first, exactFive);
    final caret = paragraph.localToGlobal(
      readerCaretRect(paragraph, exactFive).center,
    );
    expect((caret.dy - viewportRect.center.dy).abs(), lessThan(60));

    await tester.tap(find.byTooltip('書籤'));
    await tester.pumpAndSettle();
    final preferences = await SharedPreferences.getInstance();
    final saved =
        jsonDecode(preferences.getString('reader_bookmarks')!) as List<dynamic>;
    final bookmark = saved.single as Map<String, dynamic>;
    expect(bookmark['sourceOffset'], targetSourceOffset);
    expect(bookmark['snippet'], '五蘊');
  });

  testWidgets('reading history records the line at the top of the viewport', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await setOfflineMode(true);
    await scriptureDisplaySettings.update(
      showCollation: false,
      showLineBeginnings: false,
      backgroundTheme: 'default',
    );
    final buffer = StringBuffer('<div id="body">');
    for (var i = 0; i < 40; i++) {
      final lineNumber = (i + 1).toString().padLeft(2, '0');
      buffer.write(
        '<span class="lb" id="T01n0003_p0155a$lineNumber"></span>'
        '<p>第$lineNumber行經文內容，用來測試退出前視窗頂端的位置記錄。</p>',
      );
    }
    buffer.write('</div>');
    await scriptureVolumeStore.write(
      CachedScriptureVolume(
        work: 'T0003',
        juan: '1',
        contentVersion: 'stored-version',
        html: buffer.toString(),
      ),
    );

    const entry = ScripturePassage(
      title: '毘婆尸佛經',
      reference: '卷 1',
      text: '',
      linehead: 'T01n0003_p0155a01',
      juan: '1',
      work: 'T0003',
      availableJuans: [1],
    );

    await tester.pumpWidget(
      const MaterialApp(
        home: ScriptureReaderPage(
          passage: entry,
          query: '',
          searchHits: [],
          initialHitIndex: 0,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('離線經文'), findsOneWidget);
    final preferences = await SharedPreferences.getInstance();
    Map<String, dynamic> historyEntry() =>
        (jsonDecode(preferences.getString('reading_history')!) as List<dynamic>)
                .single
            as Map<String, dynamic>;
    expect(historyEntry()['linehead'], 'T01n0003_p0155a01');

    // 手動捲動到中段後停下，應該把視窗頂端那一行記成最近閱讀位置，
    // 而不是停留在進入時的第 1 行。
    await tester.drag(find.byType(ListView).first, const Offset(0, -400));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();

    final afterScroll = historyEntry();
    final scrolledLinehead = afterScroll['linehead'] as String;
    expect(scrolledLinehead, isNot('T01n0003_p0155a01'));

    // 用「最近閱讀」儲存的那筆位置重新進入：頂端應該落在同一行。
    final reopened = ReaderBookmark.fromJson(afterScroll).toPassage();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(
      MaterialApp(
        home: ScriptureReaderPage(
          passage: reopened,
          query: '',
          searchHits: const [],
          initialHitIndex: 0,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final targetLineNumber = int.parse(
      scrolledLinehead.substring(scrolledLinehead.length - 2),
    );
    expectLineNearViewportTop(
      tester,
      '第${targetLineNumber.toString().padLeft(2, '0')}行經文內容',
    );
  });

  testWidgets(
    'online search results read the online volume without overwriting '
    'the downloaded copy',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      await scriptureDisplaySettings.load();
      await scriptureDisplaySettings.update(
        showCollation: false,
        showLineBeginnings: false,
        backgroundTheme: 'default',
      );
      await scriptureVolumeStore.write(
        const CachedScriptureVolume(
          work: 'T0003',
          juan: '1',
          contentVersion: 'downloaded-version',
          html:
              '<div id="body">'
              '<span class="lb" id="T01n0003_p0155a01"></span>'
              '<p>本地已下載的經文內容。</p>'
              '</div>',
        ),
      );
      final client = MockClient((request) async {
        if (request.url.path == '/stable/juans') {
          return http.Response(
            jsonEncode({
              'content': 'online-version',
              'results': [
                '<div id="body">'
                    '<span class="lb" id="T01n0003_p0155a01"></span>'
                    '<p>線上即時經文內容。</p>'
                    '</div>',
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('{}', 404);
      });
      const hit = ScripturePassage(
        title: '毘婆尸佛經',
        reference: '卷 1 · 0155a01',
        text: '線上',
        linehead: 'T01n0003_p0155a01',
        juan: '1',
        work: 'T0003',
        snippet: '線上',
        fromOnlineIndex: true,
      );

      await http.runWithClient(() async {
        await tester.pumpWidget(
          const MaterialApp(
            home: ScriptureReaderPage(
              passage: hit,
              query: '線上',
              searchHits: [hit],
              initialHitIndex: 0,
            ),
          ),
        );
        await tester.pumpAndSettle();
        final plain = readerFirstBlockSpan(tester)!.toPlainText();
        expect(plain, contains('線上即時經文內容'));
      }, () => client);

      final stored = await scriptureVolumeStore.read('T0003', '1');
      expect(stored?.contentVersion, 'downloaded-version');
      expect(stored?.html, contains('本地已下載的經文內容'));
    },
  );

  String recentReadingVolumeHtml() {
    final buffer = StringBuffer('<div id="body">');
    for (var i = 1; i <= 40; i++) {
      final lineNumber = i.toString().padLeft(2, '0');
      final text = i == 20 ? '第二十行，最近閱讀應該回到這裡。' : '第$lineNumber行其餘正文。';
      buffer.write(
        '<span class="lb" id="T01n0003_p0155a$lineNumber"></span><p>$text</p>',
      );
    }
    buffer.write('</div>');
    return buffer.toString();
  }

  MockClient recentReadingClient(String html) => MockClient((request) async {
    if (request.url.path == '/stable/juans') {
      return http.Response(
        jsonEncode({
          'content': 'online-version',
          'results': [html],
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    }
    return http.Response('{}', 404);
  });

  testWidgets('recent reading opens the online volume at the saved linehead', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await scriptureDisplaySettings.update(
      showCollation: false,
      showLineBeginnings: false,
      backgroundTheme: 'default',
    );
    final html = recentReadingVolumeHtml();
    await scriptureVolumeStore.write(
      const CachedScriptureVolume(
        work: 'T0003',
        juan: '1',
        contentVersion: 'local-version',
        html:
            '<div id="body">'
            '<span class="lb" id="T01n0003_p0155a01"></span>'
            '<p>本地舊內容。</p></div>',
      ),
    );

    // 離線時期留下的 sourceOffset 指向卷首；線上重新取卷後應以行號為準。
    const entry = ScripturePassage(
      title: '毘婆尸佛經',
      reference: '卷 1',
      text: '',
      linehead: 'T01n0003_p0155a20',
      juan: '1',
      work: 'T0003',
      sourceOffset: 0,
    );

    await http.runWithClient(() async {
      await tester.pumpWidget(
        const MaterialApp(
          home: ScriptureReaderPage(
            passage: entry,
            query: '',
            searchHits: [],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('線上經文'), findsOneWidget);
      expectLineNearViewportTop(tester, '第二十行，最近閱讀應該回到這裡。');
    }, () => recentReadingClient(html));
  });

  testWidgets(
    'recent reading prefers a verified offset over the paragraph linehead',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      await scriptureDisplaySettings.load();
      await scriptureDisplaySettings.update(
        showCollation: false,
        showLineBeginnings: false,
        backgroundTheme: 'default',
      );
      final html = recentReadingVolumeHtml();
      final source = buildScriptureSearchSource(parseScriptureHtml(html));
      final targetOffset = source.indexOf('第二十行，最近閱讀應該回到這裡。');
      expect(targetOffset, greaterThan(0));

      // 離線壓縮檔的 linehead 只標到段首；存檔位移與摘要才是指真正的離開位置。
      final entry = ScripturePassage(
        title: '毘婆尸佛經',
        reference: '卷 1',
        text: '',
        linehead: 'T01n0003_p0155a01',
        juan: '1',
        work: 'T0003',
        sourceOffset: targetOffset,
        snippet: '第二十行，最近閱讀應該回到這裡。',
      );

      await http.runWithClient(() async {
        await tester.pumpWidget(
          MaterialApp(
            home: ScriptureReaderPage(
              passage: entry,
              query: '',
              searchHits: const [],
              initialHitIndex: 0,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expectLineNearViewportTop(tester, '第二十行，最近閱讀應該回到這裡。');
      }, () => recentReadingClient(html));
    },
  );

  testWidgets(
    'recent reading falls back to sourceOffset when the linehead is gone',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      await scriptureDisplaySettings.load();
      await scriptureDisplaySettings.update(
        showCollation: false,
        showLineBeginnings: false,
        backgroundTheme: 'default',
      );
      final html = recentReadingVolumeHtml();
      final source = buildScriptureSearchSource(parseScriptureHtml(html));
      final targetOffset = source.indexOf('第二十行，最近閱讀應該回到這裡。');
      expect(targetOffset, greaterThan(0));

      final entry = ScripturePassage(
        title: '毘婆尸佛經',
        reference: '卷 1',
        text: '',
        linehead: 'T01n0003_p0999a01',
        juan: '1',
        work: 'T0003',
        sourceOffset: targetOffset,
      );

      await http.runWithClient(() async {
        await tester.pumpWidget(
          MaterialApp(
            home: ScriptureReaderPage(
              passage: entry,
              query: '',
              searchHits: const [],
              initialHitIndex: 0,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expectLineNearViewportTop(tester, '第二十行，最近閱讀應該回到這裡。');
      }, () => recentReadingClient(html));
    },
  );

  testWidgets(
    'online reader failure offers offline reading when a copy exists',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      await scriptureDisplaySettings.load();
      await scriptureDisplaySettings.update(
        showCollation: false,
        showLineBeginnings: false,
        backgroundTheme: 'default',
      );
      await scriptureVolumeStore.write(
        const CachedScriptureVolume(
          work: 'T0003',
          juan: '1',
          contentVersion: 'local-version',
          html:
              '<div id="body">'
              '<span class="lb" id="T01n0003_p0155a01"></span>'
              '<p>本地離線內容。</p></div>',
        ),
      );
      final client = MockClient((request) async {
        throw const SocketException('offline');
      });

      await http.runWithClient(() async {
        await tester.pumpWidget(
          const MaterialApp(
            home: ScriptureReaderPage(
              passage: ScripturePassage(
                title: '毘婆尸佛經',
                reference: '卷 1',
                text: '',
                linehead: 'T01n0003_p0155a01',
                juan: '1',
                work: 'T0003',
              ),
              query: '',
              searchHits: [],
              initialHitIndex: 0,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 聯網模式連不上時不能靜默退回本地，只能由使用者選擇。
        expect(find.textContaining('無法連接 CBETA 伺服器'), findsOneWidget);
        expect(find.textContaining('本地離線內容'), findsNothing);
        expect(find.text('改用離線閱讀'), findsOneWidget);

        await tester.tap(find.text('改用離線閱讀'));
        await tester.pumpAndSettle();

        expect(readerFirstBlockSpan(tester)!.toPlainText(), contains('本地離線內容'));
        expect(offlineMode, isTrue);
      }, () => client);
    },
  );

  testWidgets('offline reader without the volume offers download or online', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await setOfflineMode(true);
    final client = MockClient((request) async {
      if (request.url.path == '/stable/juans') {
        return http.Response(
          jsonEncode({
            'content': 'online-version',
            'results': [
              '<div id="body">'
                  '<span class="lb" id="T01n0003_p0155a01"></span>'
                  '<p>切回聯網後補載的內容。</p></div>',
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    await http.runWithClient(() async {
      await tester.pumpWidget(
        const MaterialApp(
          home: ScriptureReaderPage(
            passage: ScripturePassage(
              title: '毘婆尸佛經',
              reference: '卷 1',
              text: '',
              linehead: 'T01n0003_p0155a01',
              juan: '1',
              work: 'T0003',
            ),
            query: '',
            searchHits: [],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('本地沒有已下載的'), findsOneWidget);
      expect(find.text('前往下載'), findsOneWidget);
      expect(find.text('切換到聯網'), findsOneWidget);

      await tester.tap(find.text('切換到聯網'));
      await tester.pumpAndSettle();

      expect(
        readerFirstBlockSpan(tester)!.toPlainText(),
        contains('切回聯網後補載的內容'),
      );
      expect(offlineMode, isFalse);
    }, () => client);
  });

  testWidgets('reader clamps hit scrolling at the start and end of a juan', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    final client = MockClient((request) async {
      if (request.url.path == '/stable/juans') {
        final scriptureLines = List.generate(80, (index) {
          final lineNumber = index + 1;
          final linehead =
              'T01n0003_p0155a${lineNumber.toString().padLeft(2, '0')}';
          final text = switch (lineNumber) {
            1 => '免者為首，王聞是事，憶念往昔相師之言。',
            80 => '王聞是事，憶念往昔相師之言，實無免者。',
            _ => '王聞是事，憶念往昔相師之言，若得在家必作輪王。',
          };
          return '<span class="lb" id="$linehead"></span><p>$text</p>';
        }).join();
        return http.Response(
          jsonEncode({
            'results': ['<div id="body">$scriptureLines</div>'],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    ScripturePassage hitAt(int lineNumber) => ScripturePassage(
      title: '毘婆尸佛經',
      reference: '卷 1',
      text: '免者',
      linehead: 'T01n0003_p0155a${lineNumber.toString().padLeft(2, '0')}',
      juan: '1',
      work: 'T0003',
    );

    Future<double> openAndMeasure(ScripturePassage passage) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ScriptureReaderPage(
            key: ValueKey<String>(passage.linehead!),
            passage: passage,
            query: '免者',
            searchHits: [passage],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final scrollable = tester.state<ScrollableState>(
        find.byType(Scrollable).last,
      );
      return scrollable.position.pixels;
    }

    await http.runWithClient(() async {
      // 命中在卷首：滑到最開頭。
      expect(await openAndMeasure(hitAt(1)), 0);
      // 命中在卷末：滑到最後面。
      final endPixels = await openAndMeasure(hitAt(80));
      final scrollable = tester.state<ScrollableState>(
        find.byType(Scrollable).last,
      );
      expect(
        (endPixels - scrollable.position.maxScrollExtent).abs(),
        lessThan(1),
      );
    }, () => client);
  });

  testWidgets('reader aligns hits that follow verse blocks', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    final buffer = StringBuffer('<div id="body">');
    for (var i = 0; i < 24; i++) {
      buffer.write(
        '<span class="lb" id="T01n0001_p0001a${i.toString().padLeft(2, '0')}">'
        '</span><div class="lg-row">'
        '<div class="lg-cell">自他俱入甘露城，</div>'
        '<div class="lg-cell">同證一如真法界。</div></div>',
      );
    }
    buffer.write(
      '<span class="lb" id="T01n0001_p0001b01"></span>'
      '<p>爾時樂遠離行菩薩，為諸大眾說是法已。</p>',
    );
    for (var i = 2; i < 20; i++) {
      buffer.write(
        '<span class="lb" id="T01n0001_p0001b${i.toString().padLeft(2, '0')}">'
        '</span><p>復次大眾聞是法已，歡喜奉行。</p>',
      );
    }
    buffer.write('</div>');
    final html = buffer.toString();
    final client = MockClient((request) async {
      if (request.url.path == '/stable/juans') {
        return http.Response(
          jsonEncode({
            'results': [html],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    const hit = ScripturePassage(
      title: '測試經',
      reference: '卷 1',
      text: '爾時樂遠離行菩薩，為諸大眾說是法已。',
      linehead: 'T01n0001_p0001b01',
      juan: '1',
      work: 'T0001',
    );

    await http.runWithClient(() async {
      await tester.pumpWidget(
        const MaterialApp(
          home: ScriptureReaderPage(
            passage: hit,
            query: '樂遠離行',
            searchHits: [hit],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final renderParagraph = readerParagraphWith(tester, '樂遠離行');
      final queryOffset = renderParagraph.text.toPlainText().indexOf('樂遠離行');
      expect(queryOffset, greaterThanOrEqualTo(0));
      final caret = renderParagraph.localToGlobal(
        readerCaretRect(renderParagraph, queryOffset).center,
      );
      final viewport = tester.renderObject<RenderBox>(
        find.byType(ListView).first,
      );
      final viewportRect = viewport.localToGlobal(Offset.zero) & viewport.size;
      // 偈頌 WidgetSpan 只佔 1 個純文字字元，位移不能被 cell 文字長度污染。
      expect((caret.dy - viewportRect.center.dy).abs(), lessThan(60));
    }, () => client);
  });

  testWidgets('in-volume search highlights text inside verse cells', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    const html =
        '<div id="body">'
        '<span class="lb" id="T01n0001_p0001a01"></span>'
        '<div class="lg-row">'
        '<div class="lg-cell">自他俱入甘露城，</div>'
        '<div class="lg-cell">同證一如真法界。</div></div>'
        '</div>';
    final client = MockClient((request) async {
      if (request.url.path == '/stable/juans') {
        return http.Response(
          jsonEncode({
            'results': [html],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    const passage = ScripturePassage(
      title: '測試經',
      reference: '卷 1',
      text: '甘露城',
      linehead: 'T01n0001_p0001a01',
      juan: '1',
      work: 'T0001',
    );

    await http.runWithClient(() async {
      await tester.pumpWidget(
        const MaterialApp(
          home: ScriptureReaderPage(
            passage: passage,
            query: '',
            searchHits: [],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('當卷搜尋'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, '甘露城');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();

      final highlights = <String>[];
      void collect(InlineSpan? span) {
        if (span == null) return;
        if (span is! TextSpan) return;
        if (span.style?.backgroundColor == const Color(0xFFFFE08A)) {
          highlights.add(span.text ?? '');
        }
        for (final child in span.children ?? const <InlineSpan>[]) {
          collect(child);
        }
      }

      collect(readerFirstBlockSpan(tester));
      expect(highlights, contains('甘露城'));
      expect(find.text('1 / 1'), findsOneWidget);
    }, () => client);
  });

  testWidgets('reader offers copy, citation, share and select-all for header '
      'and verse text', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    await scriptureDisplaySettings.update(
      showCollation: false,
      showLineBeginnings: false,
      backgroundTheme: 'default',
    );
    const html =
        '<div id="body">'
        '<p class="juan">佛說五蘊皆空經</p>'
        '<p class="byline">大唐三藏法師義淨奉制譯</p>'
        '<span class="lb" id="T01n0102_p0499c08"></span>'
        '<div class="lg-row">'
        '<div class="lg-cell">自他俱入甘露城，</div>'
        '<div class="lg-cell">同證一如真法界。</div></div>'
        '</div>';
    final client = MockClient((request) async {
      if (request.url.path == '/stable/juans') {
        return http.Response(
          jsonEncode({
            'results': [html],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    Future<void> expectSelectionMenuAt(
      RenderParagraph paragraph,
      int offset,
    ) async {
      final caret = paragraph.localToGlobal(
        readerCaretRect(paragraph, offset).center,
      );
      await tester.longPressAt(caret);
      await tester.pumpAndSettle();
      expect(find.text('全選'), findsWidgets);
      expect(find.text('複製'), findsWidgets);
      expect(find.text('複製引文'), findsWidgets);
      expect(find.text('分享到其他軟件'), findsWidgets);
    }

    await http.runWithClient(() async {
      await tester.pumpWidget(
        const MaterialApp(
          home: ScriptureReaderPage(
            passage: ScripturePassage(
              title: '佛說五蘊皆空經',
              reference: '卷 1',
              text: '',
              linehead: 'T01n0102_p0499c08',
              juan: '1',
              work: 'T0102',
            ),
            query: '',
            searchHits: [],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final paragraph = readerParagraphWith(tester, '佛說五蘊皆空經');
      final plain = paragraph.text.toPlainText();
      // 卷題（固定經名下方）。
      await expectSelectionMenuAt(paragraph, plain.indexOf('佛說五蘊皆空經') + 1);
      // 译者／年代。
      await expectSelectionMenuAt(paragraph, plain.indexOf('大唐三藏法師') + 1);
      // 偈頌正文。
      await expectSelectionMenuAt(paragraph, plain.indexOf('甘露城') + 1);
    }, () => client);
  });

  testWidgets('reader highlights a keyword hit spanning two lines', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    const html =
        '<div id="body">'
        '<span class="lb" id="T01n0001_p0001a01"></span>'
        '<p>如是災禍其數有三，四大五'
        '<span class="lb" id="T01n0001_p0001a02"></span>'
        '蘊遷變。寂靜安樂。'
        '</p></div>';
    final client = MockClient((request) async {
      if (request.url.path == '/stable/juans') {
        return http.Response(
          jsonEncode({
            'results': [html],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });

    const hit = ScripturePassage(
      title: '測試經',
      reference: '卷 1',
      text: '四大五蘊遷變',
      linehead: 'T01n0001_p0001a01',
      juan: '1',
      work: 'T0001',
    );

    await http.runWithClient(() async {
      await tester.pumpWidget(
        const MaterialApp(
          home: ScriptureReaderPage(
            passage: hit,
            query: '五蘊',
            searchHits: [hit],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final highlights = <String>[];
      void collect(InlineSpan? span) {
        if (span == null || span is! TextSpan) return;
        if (span.style?.backgroundColor == const Color(0xFFDDEDE8)) {
          highlights.add(span.text ?? '');
        }
        for (final child in span.children ?? const <InlineSpan>[]) {
          collect(child);
        }
      }

      for (final text in readerBlockTexts(tester)) {
        collect(text.textSpan);
      }
      // 「五」與「蘊」分別落在兩個經文行，仍要各自高亮。
      expect(highlights, containsAll(['五', '蘊']));
    }, () => client);
  });

  testWidgets('reader offers in-volume search, bookmarks, and work selection', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    CatalogCache.instance.debugLoad(
      cbetaTree: CatalogNode(
        label: '部類目錄',
        query: 'CBETA',
        works: const [
          CatalogWork(
            work: 'T0001',
            label: 'T0001 長阿含經 (2卷)',
            file: 'T01n0001',
            creators: '佛陀耶舍,竺佛念',
          ),
        ],
      ),
      origTree: const CatalogNode(label: '原書目錄', query: 'orig'),
      allWorks: {
        'T0001': const AllWorksEntry(
          work: 'T0001',
          title: '長阿含經',
          juans: ['1', '2'],
        ),
      },
    );
    final client = MockClient((request) async {
      if (request.url.path == '/stable/juans') {
        return http.Response(
          jsonEncode({
            'results': [
              '<div id="body">'
                  '<span class="lb" id="T01n0001_p0001a01"></span>'
                  '<span class="t">五蘊第一</span>'
                  '<span class="lb" id="T01n0001_p0001a02"></span>'
                  '<span class="t">五蘊第二</span>'
                  '</div>',
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });
    const passage = ScripturePassage(
      title: '長阿含經',
      reference: '卷 1',
      text: '五蘊第一',
      linehead: 'T01n0001_p0001a01',
      juan: '1',
      work: 'T0001',
      availableJuans: [1, 2],
    );

    await http.runWithClient(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: ScriptureReaderPage(
            passage: passage,
            query: '',
            searchHits: const [],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('當卷搜尋'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, '五蘊');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(find.text('1 / 2'), findsOneWidget);
      await tester.tap(find.byTooltip('下一筆'));
      await tester.pumpAndSettle();
      expect(find.text('2 / 2'), findsOneWidget);
      await tester.tap(find.byTooltip('關閉'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('書籤'));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.bookmark_added_rounded), findsOneWidget);
      final preferences = await SharedPreferences.getInstance();
      final savedBookmarks =
          jsonDecode(preferences.getString('reader_bookmarks')!)
              as List<dynamic>;
      expect(savedBookmarks, hasLength(1));

      await tester.tap(find.byTooltip('選擇佛經'));
      await tester.pumpAndSettle();
      for (final tab in ['部類', '冊別', '作譯者', '年代', '經目查詢', 'Goto 查詢']) {
        expect(find.text(tab), findsOneWidget);
      }
      await tester.tap(find.text('T0001 長阿含經 (2卷)'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('reader-fixed-title')), findsOneWidget);
      // 經名會跟隨簡繁設定顯示，只確認文字存在即可。
      expect(find.textContaining('阿含'), findsWidgets);
      expect(find.text('第 1 / 2 卷'), findsOneWidget);
    }, () => client);
  });

  testWidgets('display settings panel exposes typography and reading options', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();

    await tester.pumpWidget(const CbetaSearchApp());
    await tester.tap(find.byTooltip('介面設定'));
    await tester.pumpAndSettle();

    expect(find.text('經文字體大小'), findsOneWidget);
    expect(find.text('經文行高'), findsOneWidget);
    expect(find.text('明體'), findsOneWidget);
    expect(find.text('黑體'), findsOneWidget);
    expect(find.text('楷體'), findsOneWidget);
    expect(find.text('系統'), findsOneWidget);
    expect(find.text('宣紙'), findsOneWidget);
    expect(find.text('顯示勘校'), findsOneWidget);
    expect(find.text('顯示首行'), findsOneWidget);
    final settingsHeader = find.widgetWithText(ListTile, '介面設定');
    expect(
      find.descendant(of: settingsHeader, matching: find.byTooltip('切換簡體／繁體')),
      findsNothing,
    );
    expect(
      find.descendant(of: settingsHeader, matching: find.byTooltip('切换简体／繁体')),
      findsNothing,
    );
    await tester.scrollUntilVisible(
      find.text('離線資料管理'),
      200,
      scrollable: find.byType(Scrollable).last,
    );
    expect(find.text('離線資料管理'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('關於我們'),
      200,
      scrollable: find.byType(Scrollable).last,
    );
    expect(find.text('關於我們'), findsOneWidget);

    // 滚动回顶部，然后点击"黑體"
    await tester.scrollUntilVisible(
      find.text('經文字體大小'),
      -200,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(find.widgetWithText(ChoiceChip, '黑體'));
    await tester.pumpAndSettle();
    expect(scriptureDisplaySettings.fontFamily, 'sans');
    await tester.tap(find.byTooltip('關閉'));
    await tester.pumpAndSettle();
  });

  testWidgets(
    'search navigation stays at the bottom and switching hits reuses the loaded juan',
    (WidgetTester tester) async {
      var juanRequests = 0;
      final scriptureHtml =
          '<div id="body">'
          '${List.generate(60, (index) {
            final line = (index + 1).toString().padLeft(2, '0');
            return '<span class="lb" id="T01n0003_p0001a$line">'
                'T01n0003_p0001a$line</span>'
                '<span class="t">五蘊第${index + 1}句</span>';
          }).join()}'
          '</div>';
      final client = MockClient((request) async {
        if (request.url.path == '/stable/juans') {
          juanRequests++;
          return http.Response(
            jsonEncode({
              'results': [scriptureHtml],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('{}', 404);
      });

      const first = ScripturePassage(
        title: '毘婆尸佛經',
        reference: '卷 1 · T01 · 0001a01',
        text: '五蘊第一句',
        linehead: 'T01n0003_p0001a01',
        juan: '1',
        work: 'T0003',
        availableJuans: [1, 2],
      );
      const second = ScripturePassage(
        title: '毘婆尸佛經',
        reference: '卷 1 · T01 · 0001a02',
        text: '五蘊第二句',
        linehead: 'T01n0003_p0001a02',
        juan: '1',
        work: 'T0003',
        availableJuans: [1, 2],
      );

      await http.runWithClient(() async {
        await tester.pumpWidget(
          MaterialApp(
            home: ScriptureReaderPage(
              passage: first,
              query: '五蘊',
              searchHits: const [first, second],
              initialHitIndex: 0,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('1 / 2 筆'), findsOneWidget);
        expect(juanRequests, 1);
        final scriptureStyle = readerBlockTextStyle(tester);
        expect(scriptureStyle?.fontSize, 19);
        expect(scriptureStyle?.height, 1.9);
        expect(
          tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor,
          const Color(0xFFF5EFE0),
        );
        expect(
          tester.getCenter(find.text('1 / 2 筆')).dy,
          greaterThan(tester.getSize(find.byType(Scaffold)).height - 80),
        );
        final navY = tester.getCenter(find.text('1 / 2 筆')).dy;

        await tester.tap(find.byTooltip('下一筆'));
        await tester.pumpAndSettle();

        expect(find.text('2 / 2 筆'), findsOneWidget);
        expect(juanRequests, 1);
        await tester.scrollUntilVisible(
          find.text('下一卷'),
          300,
          scrollable: find
              .descendant(
                of: find.byType(ListView).first,
                matching: find.byType(Scrollable),
              )
              .first,
        );
        await tester.pumpAndSettle();
        expect(tester.getCenter(find.text('下一卷')).dy, lessThan(navY));
        expect(tester.getCenter(find.text('2 / 2 筆')).dy, closeTo(navY, 1));
      }, () => client);
    },
  );

  testWidgets('reader keeps only the current juan cached', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
    final requestedJuans = <String>[];
    final client = MockClient((request) async {
      if (request.url.path == '/stable/juans') {
        final juan = request.url.queryParameters['juan'] ?? '';
        requestedJuans.add(juan);
        final html =
            '<div id="body">'
            '<span class="lb" id="T01n0009_p0001a01"></span>'
            '<span class="t">juan-$juan</span>'
            '</div>';
        return http.Response(
          jsonEncode({
            'results': [html],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });
    const passage = ScripturePassage(
      title: '測試經',
      reference: '卷 1',
      text: 'juan-1',
      linehead: 'T01n0009_p0001a01',
      juan: '1',
      work: 'T0009',
      availableJuans: [1, 2, 3, 4, 5],
    );

    await http.runWithClient(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: ScriptureReaderPage(
            passage: passage,
            query: '',
            searchHits: const [],
            initialHitIndex: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state<ScriptureReaderPageState>(
        find.byType(ScriptureReaderPage),
      );
      Future<void> selectJuan(int juan) async {
        await tester.tap(find.byType(DropdownButton<int>));
        await tester.pumpAndSettle();
        await tester.tap(find.text('第 $juan 卷').last);
        await tester.pumpAndSettle();
      }

      expect(state.juanCache.length, 1);
      expect(requestedJuans, ['1']);

      await selectJuan(2);
      expect(state.juanCache.length, 1);
      expect(state.juanCache.keys, ['T0009:2:online']);
      expect(requestedJuans, ['1', '2']);

      await selectJuan(3);
      expect(state.juanCache.length, 1);
      expect(state.juanCache.keys, ['T0009:3:online']);
      expect(requestedJuans, ['1', '2', '3']);
      expect(find.text('juan-3'), findsOneWidget);

      // 第 1 卷已被淘汰，切回去要重新請求。
      await selectJuan(1);
      expect(requestedJuans, ['1', '2', '3', '1']);
      expect(state.juanCache.length, 1);
      expect(state.juanCache.keys, ['T0009:1:online']);
      expect(find.text('juan-1'), findsOneWidget);

      await selectJuan(4);
      expect(requestedJuans, ['1', '2', '3', '1', '4']);
      expect(state.juanCache.length, 1);
      expect(state.juanCache.keys, ['T0009:4:online']);
      expect(find.text('juan-4'), findsOneWidget);
    }, () => client);
  });
}
