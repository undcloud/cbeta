// 全量檢查：assets/cbeta_catalog/work_files.json 裡每一部作品的前綴，
// 能不能走完「引文複製 → 貼回 Goto」這條完整鏈路。
//
// 用法（約 0.1 秒，純 Dart，不需要 Flutter）：
//   dart run tool/check_linehead_prefixes.dart
//
// 檢查四件事：
//   1. canonicalCbetaFilePrefix 能把舊版經目產生的畸形前綴救回來
//      （`YP20nP0026` → `YP20n0026`），這是本次修復的回歸門禁；
//   2. citationLineheadPattern 能否解析該前綴（引文複製的必要條件）；
//   3. 解析出的頁碼／欄／行號欄位是否正確；
//   4. 拼出的引文再走 normalizeCbetaGotoLinehead（貼回 Goto）是否回到原行號。
//
// 有失敗時 exit code 為 1，可直接接進 CI。
import 'dart:convert';
import 'dart:io';

import 'package:xuefo/common/cbeta_linehead.dart';
import 'package:xuefo/common/text_patterns.dart';
import 'package:xuefo/search/goto.dart';

/// 頁碼形態：一般（0123）、字母前綴（h017，卍續／史部）。
/// 真實行號永遠補零，行號固定兩位數（0502 → 05）、單位數補成 05。
const _pageForms = <String>['0123', 'h017'];

/// 行號形態：一般（05）、兩位數（45）。
const _lineForms = <String>['05', '45'];

class _Result {
  int ok = 0;
  int repaired = 0;
  final Map<String, List<String>> unsupported = {};
  final List<String> fieldBroken = [];
  final List<String> gotoBroken = [];
  final List<String> notRepairable = [];
}

/// 還原成「舊版經目會產生的畸形形態」：`YP20n0026` → `YP20nP0026`。
String _simulateLegacyMalformed(String prefix) {
  final match = RegExp(r'^([A-Z]{2,})(\d+)n(\d)').firstMatch(prefix);
  if (match == null) return prefix;
  final canon = match.group(1)!;
  return '$canon${match.group(2)}n'
      '${canon[canon.length - 1]}${prefix.substring(match.end - 1)}';
}

String _stripZeros(String value) {
  final match = citationPaddingZeroPattern.matchAsPrefix(value);
  return match == null ? value : value.substring(match.end);
}

/// 引文裡的頁碼：保留字母前綴（`h017` → `h17`），只去數字段的前導零。
/// 與 `reader_citations.dart` 的 `_stripCitationPadding` 一致。
String _citationPage(String value) {
  final match = citationPaddingZeroPattern.matchAsPrefix(value);
  if (match == null) return value;
  return '${match.group(1)!}${value.substring(match.end)}';
}

void main() {
  final stopwatch = Stopwatch()..start();
  final file = File('assets/cbeta_catalog/work_files.json');
  if (!file.existsSync()) {
    stderr.writeln('找不到 ${file.path}（先跑 tool/crawl_cbeta_catalog.py）');
    exitCode = 1;
    return;
  }
  final works = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
  final result = _Result();

  for (final entry in works.entries) {
    final work = entry.key;
    final rawPrefix = '${entry.value}';
    final prefix = canonicalCbetaFilePrefix(rawPrefix);
    if (prefix != rawPrefix) result.repaired++;

    // 舊版經目產生的畸形前綴必須被正規化回同一形態。
    final malformed = _simulateLegacyMalformed(prefix);
    if (canonicalCbetaFilePrefix(malformed) != prefix) {
      result.notRepairable.add(
        '$work: $malformed → ${canonicalCbetaFilePrefix(malformed)}'
        '（應為 $prefix）',
      );
    }

    var workOk = true;
    for (final page in _pageForms) {
      for (final line in _lineForms) {
        final linehead = '${prefix}_p${page}a$line';
        final match = citationLineheadPattern.firstMatch(linehead);
        if (match == null) {
          workOk = false;
          final number =
              RegExp(r'^[A-Z]+\d+n(.+)$').firstMatch(prefix)?.group(1) ?? '';
          final reason = RegExp(r'^[A-Z]').hasMatch(number)
              ? '經號以大寫字母開頭（JA/JB）'
              : RegExp(r'^[a-z]').hasMatch(number)
              ? '經號以小寫字母開頭'
              : RegExp(r'[A-Za-z]$').hasMatch(number)
              ? '經號帶字母尾號（T0128a 等）'
              : '其他';
          final bucket = result.unsupported.putIfAbsent(reason, () => []);
          if (!bucket.contains('$work=$prefix')) bucket.add('$work=$prefix');
          break;
        }
        // 欄位完整性：頁碼／欄／行號必須原樣取回。
        final actualPage = _stripZeros(match.group(3)!);
        if (actualPage != _stripZeros(page) ||
            match.group(4) != 'a' ||
            _stripZeros(match.group(5)!) != _stripZeros(line)) {
          workOk = false;
          result.fieldBroken.add(
            '$work: $linehead → '
            '${match.group(3)}${match.group(4)}${match.group(5)}',
          );
          continue;
        }
        // 引文 → 貼回 Goto 的往返必須回到同一個行號。
        final citation =
            'CBETA 2026.R1, ${match.group(1)}, no. ${match.group(2)}, '
            'p. ${_citationPage(match.group(3)!)}'
            '${match.group(4)}${_stripZeros(match.group(5)!)}';
        if (normalizeCbetaGotoLinehead(citation) != linehead) {
          workOk = false;
          result.gotoBroken.add(
            '$work: $citation → ${normalizeCbetaGotoLinehead(citation)}'
            '（應為 $linehead）',
          );
        }
      }
    }
    if (workOk) result.ok++;
  }

  stopwatch.stop();
  stdout
    ..writeln('作品總數            : ${works.length}')
    ..writeln('已由正規化修正      : ${result.repaired}')
    ..writeln('引文鏈路完整        : ${result.ok}')
    ..writeln('欄位解析錯誤        : ${result.fieldBroken.length}')
    ..writeln('Goto 往返失敗       : ${result.gotoBroken.length}')
    ..writeln('畸形前綴救不回來    : ${result.notRepairable.length}')
    ..writeln('耗時                : ${stopwatch.elapsedMilliseconds} ms');

  final unsupportedTotal = result.unsupported.values.fold<int>(
    0,
    (sum, list) => sum + list.length,
  );
  if (unsupportedTotal > 0) {
    stdout
      ..writeln('\n[citationLineheadPattern 不支援的形態] 合計 $unsupportedTotal')
      ..writeln(
        '（這些本來就複製不出頁碼，限制來自 CBReader2X 的 _parser_linehead；'
        '本次修復不需要動它）',
      );
    result.unsupported.forEach((reason, items) {
      stdout.writeln('  $reason：${items.length} 筆，例 ${items.first}');
    });
  }

  void dump(String title, List<String> items) {
    if (items.isEmpty) return;
    stdout.writeln('\n[$title] ${items.length} 筆');
    for (final item in items.take(20)) {
      stdout.writeln('  $item');
    }
    if (items.length > 20) {
      stdout.writeln('  …（其餘 ${items.length - 20} 筆）');
    }
  }

  dump('欄位解析錯誤', result.fieldBroken);
  dump('Goto 往返失敗', result.gotoBroken);
  dump('畸形前綴救不回來', result.notRepairable);

  if (result.fieldBroken.isNotEmpty ||
      result.gotoBroken.isNotEmpty ||
      result.notRepairable.isNotEmpty) {
    exitCode = 1;
  }
}
