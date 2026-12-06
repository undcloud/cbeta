#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

dart format lib test
dart analyze lib test/widget_test.dart

# 全量檢查經目前綴（引文／Goto 鏈路）。純 Dart，約 0.1 秒；失敗會 exit 1。
dart run tool/check_linehead_prefixes.dart

if [[ $# -gt 0 ]]; then
  flutter test test/widget_test.dart --name "$1"
else
  flutter test test/widget_test.dart
fi
