/// 熱路徑上的正則表達式只構造一次。`new RegExp` 每次都會重新編譯模式,
/// 而離線掃描與結果分組會在同一幀內成千上万次地呼叫這些輔助函式。
final collapseWhitespacePattern = RegExp(r'\s+');
final leadingParentheticalPattern = RegExp(r'^\s*（[^）]*）\s*');
final workIdPattern = RegExp(r'^([A-Z]+\d+)');

/// 經號可能以字母開頭或結尾，比 `\d+[A-Z]?` 寬：
/// - `J01nA001`（J 藏，經號 A001）
/// - `T02n0128a`（別本，經號 0128a）
/// - `ZW01na001`（小寫前綴 a001）
/// 官方 CBReader2X `_parser_linehead` 用 `[AB]?\d{3,4}[a-z]?`，這裡放寬成
/// 任意字母前後綴，兩者都能涵蓋。
final _numberWithLetters = r'[A-Za-z]*\d+[A-Za-z]*';
final fileWorkIdPattern = RegExp('^([A-Z]+)\\d+n($_numberWithLetters)');
final citationBrPattern = RegExp(r'<br\s*/?>', caseSensitive: false);
final htmlTagPattern = RegExp(r'<[^>]*>');

/// 引文行號解析，形態靠齊 CBReader2X `cbreader.js` 的 `_parser_linehead`：
/// `/([A-Z]+\d{2,3})n([AB]?\d{3,4}[a-z]?)_?p([a-z]?\d{3,4})([a-z])(\d\d)/gi`。
///
/// 該正則 `n` 之後允許 `[AB]?` 前綴與小寫尾綴，因此 `J01nA001`、
/// `T02n0128a`、`ZW01na001` 在 CBReader2X 都能正常輸出卷號頁碼；本 App
/// 早期把經號寫成 `\d+[A-Z]?`，上述書目會靜默退回只有 `(CBETA ...)`，
/// 引文整段沒有卷號／經號／頁碼。這裡放寬成任意字母前後綴。
///
/// 頁碼可帶字母前綴（卍續／史部的 `ph017`）、`_p` 的底線可省
/// （梵語千字文 `T54n2133Ap1190a13`），這兩項原本就已支援。
final citationLineheadPattern = RegExp(
  '^([A-Z]+\\d+)n($_numberWithLetters)_?p([a-z]?\\d{3,4})([a-z])(\\d+)\$',
);

/// 引文頁碼／行號的前導零（字母前綴之後）。
final citationPaddingZeroPattern = RegExp(r'^([a-z]?)0+(?=\d)');
