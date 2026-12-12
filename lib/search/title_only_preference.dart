import 'package:shared_preferences/shared_preferences.dart';

/// 「僅匹配經目標題」的持久化開關。
///
/// 使用者勾過之後，下次啟動／下次搜尋直接走經目搜尋，不再發全文請求、
/// 不跑離線掃描。與全域離線模式（`search_offline_only`）是兩個獨立設定。
const String searchTitleOnlyKey = 'search_title_only';

/// 首頁狀態的初值來源；讀不到設定時預設關閉（走全文搜尋）。
Future<bool> loadSearchTitleOnly() async {
  try {
    final preferences = await SharedPreferences.getInstance();
    return preferences.getBool(searchTitleOnlyKey) ?? false;
  } catch (_) {
    return false;
  }
}

Future<void> saveSearchTitleOnly(bool value) async {
  try {
    final preferences = await SharedPreferences.getInstance();
    await preferences.setBool(searchTitleOnlyKey, value);
  } catch (_) {
    // 存不下也只影響下次啟動，本次切換照常生效。
  }
}
