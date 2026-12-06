import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import '../cbeta_api_headers.dart';
import '../common/app_log.dart';
import '../common/cbeta_http_client.dart';
import '../scripture/models.dart';
import '../common/text_patterns.dart';

class SearchBatch {
  const SearchBatch({
    required this.results,
    required this.nextStart,
    required this.totalFound,
    required this.totalTermHits,
    this.hasMore = false,
    this.facetRaw,
  });

  final List<ScriptureSearchResult> results;
  final int nextStart;
  final int totalFound;
  final int totalTermHits;
  final bool hasMore;

  /// `withFacet: true` 時回傳的伺服端分面區塊（`facet` 欄位的原始 Map）。
  /// 全域精確計數來源，交 `search_facets.buildFacetDataFromServer` 解讀；
  /// 未請求或伺服端沒回時為 null。
  final Map<String, dynamic>? facetRaw;
}

/// 判斷錯誤是否來自網路連線不可用，而非遠端服務回傳的錯誤。
bool isNetworkFailure(Object error) =>
    error is CbetaConnectionException ||
    error is SocketException ||
    error is TimeoutException ||
    error is http.ClientException ||
    error is HandshakeException;

/// 逾時只代表「伺服端還在算」,不代表沒有網路。搜尋結果頁要用這個判別,
/// 才不會在第 20 秒把使用者悄悄丟進本地掃描。
bool isRequestTimeout(Object error) => error is TimeoutException;

/// 全文請求的服務端篩選條件（對應 `all_in_one` 的直接欄位參數）。
///
/// 2026-12-05 實測：`fq` 被忽略，但 `canon=T`、`category=…`、`dynasty=…`、
/// `creator=A0xxxxx` 生效，**組內逗號＝OR、組間＝AND**（`canon=T&canon=X`
/// 是覆寫只留最後一個，必須用逗號；`creator=` 只認 A 編號、傳人名會被忽略）。
/// 帶篩選的請求不比基礎查詢慢（念佛 2～6 秒）。
///
/// `facet=1` 補充實測（2026-12-05 覆核）：伺服端碼錶只有 **12～19ms**
/// （Solr 的 facet 計數近乎免費），多出來的是**回應體**——gzip 後 65～171KB
/// （未壓縮 182～522KB）。開發容器到伺服端的鏈路只有 ~9KB/s，所以牆鐘被
/// 拉成 7～19 秒，**這不是伺服端慢**。已採用 CBETA 網頁同模型：新搜尋與
/// 套用篩選的首頁請求帶 `facet=1`（`withFacet`），分頁請求不帶。
class FacetServerFilters {
  const FacetServerFilters({
    this.canons = const {},
    this.categories = const {},
    this.dynasties = const {},
    this.creatorIds = const {},
  });

  static const empty = FacetServerFilters();

  final Set<String> canons;
  final Set<String> categories;
  final Set<String> dynasties;

  /// 作譯者要用 `creators_with_id` 的 A 編號（人名服務端不認）。
  final Set<String> creatorIds;

  bool get isEmpty =>
      canons.isEmpty &&
      categories.isEmpty &&
      dynasties.isEmpty &&
      creatorIds.isEmpty;

  /// 轉成 query 參數；空組不寫（寫了空值會被伺服端當條件吞成 0 筆）。
  Map<String, String> toQueryParameters() => {
    if (canons.isNotEmpty) 'canon': _joinOr(canons),
    if (categories.isNotEmpty) 'category': _joinOr(categories),
    if (dynasties.isNotEmpty) 'dynasty': _joinOr(dynasties),
    if (creatorIds.isNotEmpty) 'creator': _joinOr(creatorIds),
  };

  /// `Uri.https` 會把逗號 percent-encode 成 `%2C`，實測伺服端照常解析。
  static String _joinOr(Set<String> values) => values.join(',');
}

Future<SearchBatch> fetchSearchBatch(
  String query, {
  int start = 0,
  FacetServerFilters filters = FacetServerFilters.empty,
  bool withFacet = false,
  http.Client? client,
}) => AppLog.traced(
  'search.fetchBatch',
  () => _fetchSearchBatchImpl(
    query,
    start: start,
    filters: filters,
    withFacet: withFacet,
    client: client,
  ),
);

Future<SearchBatch> _fetchSearchBatchImpl(
  String query, {
  required int start,
  required FacetServerFilters filters,
  required bool withFacet,
  required http.Client? client,
}) async {
  const pageSize = 20;
  // 分面計數只在「新搜尋／套用篩選」的首頁請求帶（`withFacet: true`），
  // 「載入更多」不帶——與 CBETA 網頁端 doSearch 的行為一致。伺服端碼錶顯示
  // facet 計算本身只要 ~15ms，成本全在回應體（gzip 後 65～171KB）。
  final ownsClient = client == null;
  final httpClient = client ?? createCbetaHttpClient();
  final http.Response response;
  try {
    final request = http.Request(
      'GET',
      Uri.https('cbdata.dila.edu.tw', '/stable/search/all_in_one', {
        'q': query,
        'start': '$start',
        'rows': '$pageSize',
        'around': '30',
        if (withFacet) 'facet': '1',
        ...filters.toQueryParameters(),
      }),
    )..headers.addAll(cbetaApiHeaders);
    final http.StreamedResponse streamed;
    try {
      // 連線本身由 client 的 5 秒 connectionTimeout 控制；這裡管的是
      // 「連上後等伺服器算完、送回標頭」的整體上限。
      streamed = await httpClient.send(request).timeout(keywordSearchTimeout);
    } on TimeoutException {
      // 伺服端慢與連線失敗要分開：逾時只提示重試，不引導切離線。
      rethrow;
    } catch (error) {
      throw asCbetaConnectionException(error);
    }
    try {
      response = await http.Response.fromStream(
        streamed,
      ).timeout(keywordSearchTimeout);
    } on TimeoutException {
      rethrow;
    } catch (error) {
      if (isCbetaConnectionFailure(error)) {
        throw asCbetaConnectionException(error);
      }
      rethrow;
    }
  } finally {
    if (ownsClient) httpClient.close();
  }
  if (response.statusCode != 200) {
    throw Exception('全文檢索 API 回傳 ${response.statusCode}');
  }

  final payload =
      jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;
  if (payload['success'] == false) {
    throw Exception('全文檢索失敗：${payload['error'] ?? '未知錯誤'}');
  }
  final rows = (payload['results'] as List<dynamic>? ?? const [])
      .whereType<Map<String, dynamic>>()
      .toList();
  final facet = withFacet ? payload['facet'] : null;
  return SearchBatch(
    results: rows.map(parseSearchResult).toList(),
    nextStart: start + rows.length,
    totalFound: payload['num_found'] as int? ?? start + rows.length,
    totalTermHits: (payload['total_term_hits'] as num?)?.toInt() ?? 0,
    hasMore:
        rows.isNotEmpty &&
        start + rows.length < (payload['num_found'] as int? ?? 0),
    facetRaw: facet is Map<String, dynamic> ? facet : null,
  );
}

ScriptureSearchResult parseSearchResult(Map<String, dynamic> row) {
  final work = '${row['work'] ?? row['file'] ?? ''}';
  final juan = row['juan']?.toString();
  final title = '${row['title'] ?? ''}';
  final byline = '${row['byline'] ?? ''}';
  final dynasty = '${row['time_dynasty'] ?? ''}';
  final canon = '${row['canon'] ?? ''}';
  final category = '${row['category'] ?? ''}';
  final creators = '${row['creators'] ?? ''}';
  final creatorsWithId = '${row['creators_with_id'] ?? ''}';
  final availableJuans = '${row['juan_list'] ?? ''}'
      .split(',')
      .map(int.tryParse)
      .whereType<int>()
      .toList();
  final kwics = row['kwics'];
  final kwicRows = kwics is Map<String, dynamic>
      ? (kwics['results'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
      : const <Map<String, dynamic>>[];
  final passages = kwicRows
      .map((kwic) {
        final rawKwic = '${kwic['kwic'] ?? ''}';
        final text = stripSearchMarkup(rawKwic);
        final volume = '${kwic['vol'] ?? ''}';
        final line = '${kwic['lb'] ?? ''}';
        final linehead =
            kwic['linehead']?.toString() ??
            (line.isEmpty ? null : '${row['file']}_p$line');
        final reference = [
          if (juan != null) '卷$juan',
          if (volume.isNotEmpty) volume,
          if (line.isNotEmpty) line,
        ].join(' · ');
        return ScripturePassage(
          title: title,
          reference: reference,
          text: text,
          linehead: linehead,
          juan: juan,
          work: work,
          availableJuans: availableJuans,
          snippet: searchMarkedTerm(rawKwic),
          fromOnlineIndex: true,
        );
      })
      .where((passage) => passage.text.isNotEmpty)
      .toList();

  return ScriptureSearchResult(
    title: '$work $title'.trim(),
    description: [
      if (byline.isNotEmpty) byline,
      if (dynasty.isNotEmpty && dynasty != 'unknown') dynasty,
      if (juan != null) '卷 $juan',
    ].join(' '),
    passages: passages,
    canon: canon,
    category: category,
    dynasty: dynasty == 'unknown' ? '' : dynasty,
    creators: creators,
    creatorsWithId: creatorsWithId,
  );
}

String searchMarkedTerm(String rawKwic) {
  final match = markPattern.firstMatch(rawKwic);
  return match == null ? '' : stripSearchMarkup(match.group(1) ?? '').trim();
}

final markPattern = RegExp(
  r'<mark>(.*?)</mark>',
  caseSensitive: false,
  dotAll: true,
);

String stripSearchMarkup(String text) => text
    .replaceAll(htmlTagPattern, '')
    .replaceAll('&nbsp;', ' ')
    .replaceAll('&quot;', '"')
    .replaceAll('&#39;', "'")
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&amp;', '&')
    .trim();

/// 結果區一次展開的列數上限。單幀內對整段命中列表做版式計算會直接
/// 造成滑動卡頓,因此所有結果列表都以分頁方式增長。
const resultSectionPageSize = 20;

/// 全文 API 對常用單字動輒二十幾秒（實測「來」26 秒／283 KB），原本的
/// 20 秒上限都在伺服端算完之前就放弃了。
const keywordSearchTimeout = Duration(seconds: 45);
const localCatalogResultLimit = 200;
