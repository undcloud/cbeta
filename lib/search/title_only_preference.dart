import 'package:shared_preferences/shared_preferences.dart';

/// 「僅匹配經目標題」的持久化開關。
///
/// **首次使用預設開啟**（key 尚未寫過時回 true）：新用戶第一次搜尋就走經目，
/// 不打全文請求、不跑離線掃描；之後一律沿用使用者上次的選擇。與全域離線
/// 模式（`search_offline_only`）是兩個獨立設定。
const String searchTitleOnlyKey = 'search_title_only';

/// 首頁狀態的初值來源；沒有記錄（首次使用）時預設開啟。
Future<bool> loadSearchTitleOnly() async {
  try {
    final preferences = await SharedPreferences.getInstance();
    return preferences.getBool(searchTitleOnlyKey) ?? true;
  } catch (_) {
    // 讀不到設定時與首次使用同口徑（預設開啟），不擋搜尋。
    return true;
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
