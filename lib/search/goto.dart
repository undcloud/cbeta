String extractCbetaGotoQuery(String input) {
  final trimmed = input.trim();
  final citation = RegExp(
    r'[\(（]\s*(CBETA\b[^)）]*?)\s*[\)）]',
    caseSensitive: false,
  ).firstMatch(trimmed);
  return citation?.group(1)?.trim() ?? trimmed;
}

String normalizeCbetaGotoLinehead(String input) {
  // 經號允許字母前綴／尾綴（`A001`、`0128a`、`a001`），與 citationLineheadPattern
  // 及 CBReader2X `_parser_linehead` 的 `[AB]?\d{3,4}[a-z]?` 對齊。
  final linehead = RegExp(
    r'\b([A-Z]+\d{1,3})\s*,?\s*no\.?\s*([A-Za-z]*\d+[A-Za-z]?)\s*,?\s*'
    r'p{1,2}\.?\s*([a-z]?)(\d{1,4})([a-z])(\d{1,2})',
    caseSensitive: false,
  ).firstMatch(input);
  if (linehead == null) return input.trim();
  // 經號可能是：
  //   - 純數字：`3` → `0003`（補到 4 位）
  //   - 數字＋別本尾字母：`3A` → `0003A`、`128a` → `0128a`（數字段補到 4 位）
  //   - 字母＋3 位數字（J 藏）：`A001` → `A001`（數字段補到 **3** 位）
  //   - 字母＋3 位數字（小寫前綴）：`a001` → `a001`
  // 補到 4 位會把 `A001` 變 `A0001`，補零位數必須看字母在前還是在後。
  final sutra = linehead.group(2)!;
  final digitsMatch = RegExp(r'\d+').firstMatch(sutra)!;
  final digits = digitsMatch.group(0)!;
  final hasLetterPrefix = digitsMatch.start > 0;
  final width = hasLetterPrefix ? 3 : 4;
  return '${linehead.group(1)!.toUpperCase()}n'
      '${sutra.replaceRange(digitsMatch.start, digitsMatch.end, digits.padLeft(width, '0'))}_p'
      '${linehead.group(3)!.toLowerCase()}'
      '${linehead.group(4)!.padLeft(linehead.group(3)!.isEmpty ? 4 : 3, '0')}'
      '${linehead.group(5)!.toLowerCase()}'
      '${linehead.group(6)!.padLeft(2, '0')}';
}

bool isCbetaGotoExpression(String input) {
  final candidate = normalizeCbetaGotoLinehead(extractCbetaGotoQuery(input));
  // 與 citationLineheadPattern 的經號段一致：允許字母前後綴。
  return RegExp(
    r'^[A-Z]+\d{1,3}n[A-Za-z]*\d{4}[A-Za-z]?_p[a-z]?\d{3,4}[a-z]\d{2}$',
  ).hasMatch(candidate);
}
