/// CBETA 經卷 HTML 末端的版權區塊。
///
/// 線上 `/stable/juans` 與離線 `download/html/*.zip` 的每卷 HTML 都在
/// `</body>` 前帶一段與 `#body` 平級的
/// `<div id='cbeta-copyright'>…</div>`（實測覆蓋 T/X/K/G/JB/ZW 等各藏）。
/// 閱讀器只解析 `#body`，这块内容原本被整块丢弃；這裡把它单独抽成
/// metadata，**不進 `ScriptureLine` 清單**，因此不影響 layout 位移、
/// 離線索引與關鍵字跳轉的準確性。
class ScriptureCopyright {
  const ScriptureCopyright({
    required this.lines,
    this.link,
    this.linkLabel = '',
  });

  /// 逐行文字（【經文資訊】【版本記錄】…），已剝除標籤並解實體。
  final List<String> lines;

  /// 版權宣告連結（通常指向 https://www.cbeta.org/copyright）。
  final Uri? link;

  /// 連結在原文中的顯示文字；[lines] 裡包含它的行可點擊開啟 [link]。
  final String linkLabel;

  bool get isEmpty => lines.every((line) => line.trim().isEmpty);
}

final _copyrightBlockPattern = RegExp(
  '<div\\b[^>]*\\bid\\s*=\\s*["\']?cbeta-copyright["\']?[^>]*>([\\s\\S]*?)</div>',
  caseSensitive: false,
);
final _lineBreakPattern = RegExp(r'<br\s*/?>', caseSensitive: false);
final _tagPattern = RegExp(r'<[^>]*>');
final _anchorPattern = RegExp(
  '<a\\b[^>]*href\\s*=\\s*["\']?(https?://[^"\'\\s>]+)["\']?[^>]*>([\\s\\S]*?)</a>',
  caseSensitive: false,
);
final _horizontalSpacePattern = RegExp(r'[ \t\u00A0]+');

/// 從整卷 HTML 抽取版權區塊；沒有該區塊時回傳 null。
///
/// 只做字串級正則，不起 DOM：一卷（100–500 KB）實測約 0.03 ms，
/// 放在主 isolate 的取卷路徑上跑一次即可，不进 parse isolate，
/// 避免 `Isolate.run` 返回值結構變動。
ScriptureCopyright? extractScriptureCopyright(String html) {
  if (!html.contains('cbeta-copyright')) return null;
  final block = _copyrightBlockPattern.firstMatch(html);
  if (block == null) return null;
  final anchor = _anchorPattern.firstMatch(block.group(1)!);
  Uri? link;
  try {
    link = anchor == null ? null : Uri.tryParse(anchor.group(1)!);
  } on FormatException {
    link = null;
  }
  final linkLabel = anchor == null
      ? ''
      : _decodeEntities(
          anchor.group(2)!.replaceAll(_tagPattern, ''),
        ).replaceAll(_horizontalSpacePattern, ' ').trim();
  final segments = block.group(1)!.split(_lineBreakPattern);
  final lines = segments
      .map(
        (segment) => _decodeEntities(
          segment.replaceAll(_tagPattern, ''),
        ).replaceAll(_horizontalSpacePattern, ' ').trim(),
      )
      .where((line) => line.isNotEmpty)
      .toList();
  if (lines.isEmpty) return null;
  return ScriptureCopyright(lines: lines, link: link, linkLabel: linkLabel);
}

/// 版權區塊常見的是 `&nbsp;` 與引號類實體；其餘少見寫法原樣保留即可。
String _decodeEntities(String source) {
  if (!source.contains('&')) return source;
  return source
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'");
}
