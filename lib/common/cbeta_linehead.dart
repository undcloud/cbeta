/// CBETA 檔名前綴（linehead 的 `<book>n<num>` 段）的正規化。
///
/// 正規形態是「冊號 + `n` + 經號」，經號**不含**藏別字母：
/// `YP20n0026`、`GA035n0036`、`CC001n0001`（見 CBETA `xml-p5` 的檔名、
/// `/stable/search` 回傳的 `file`、`/stable/works/toc` 的 `file`）。
///
/// 但 J 系列（`J01nA001`）與帶字母尾號的別本（`T02n0128a`）裡，`n` 之後的字母
/// 是**經號本身的一部分**，不能動。兩者的區別在於：只有當 `n` 之後第一個字母
/// 正好等於藏別前綴的最後一個字母、且藏別是兩個以上字母時，那個字母才是重複
/// 貼上去的（舊版 `assets/cbeta_catalog/work_files.json` 用 `work.n[1:]` 推經號，
/// 只去掉一個字母，於是 `YP0026` 變成 `P0026`、`GAa001` 變成 `Aa001`）。
///
/// 這個形態一旦進入離線 HTML 的行錨點，`citationLineheadPattern` 就解析不出
/// 卷號／頁碼，引文複製會整段退回只有 `(CBETA 2026.R1)`；Goto 與搜尋跳轉也會
/// 因為本地錨點前綴和線上 API 給的前綴不一致而落空。
library;

final _duplicatedCanonLetterPattern = RegExp(r'^([A-Z]{2,})(\d+)n([A-Z])');

/// 去掉檔名前綴裡重複一次的藏別字母；其他形态原樣回傳。
String canonicalCbetaFilePrefix(String value) {
  final match = _duplicatedCanonLetterPattern.firstMatch(value);
  if (match == null) return value;
  final canon = match.group(1)!;
  if (match.group(3) != canon[canon.length - 1]) return value;
  return '$canon${match.group(2)}n${value.substring(match.end)}';
}
