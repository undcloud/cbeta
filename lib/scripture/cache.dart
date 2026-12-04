import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../cbeta_api_headers.dart';
import '../common/app_log.dart';
import '../common/cbeta_http_client.dart';
import 'sidx_store.dart';

class CachedScriptureVolume {
  const CachedScriptureVolume({
    required this.work,
    required this.juan,
    required this.html,
    this.contentVersion,
  });

  final String work;
  final String juan;
  final String html;
  final String? contentVersion;

  String get key => '$work:$juan';

  factory CachedScriptureVolume.fromJson(Map<String, dynamic> json) {
    final work = json['work'];
    final juan = json['juan'];
    final html = json['html'];
    final contentVersion = json['contentVersion'];
    if (work is! String ||
        juan is! String ||
        html is! String ||
        (contentVersion != null && contentVersion is! String)) {
      throw const FormatException('離線經文資料格式無效');
    }
    return CachedScriptureVolume(
      work: work,
      juan: juan,
      html: html,
      contentVersion: contentVersion as String?,
    );
  }

  Map<String, Object?> toJson() => {
    'work': work,
    'juan': juan,
    'html': html,
    'contentVersion': contentVersion,
  };
}

class ScriptureVolumeRef {
  const ScriptureVolumeRef({required this.work, required this.juan, this.path});

  final String work;
  final String juan;
  final String? path;

  String get key => '$work:$juan';
}

class ScriptureVolumeStore {
  ScriptureVolumeStore({Future<Directory> Function()? directoryProvider})
    : _directoryProvider = directoryProvider ?? getApplicationSupportDirectory;

  static const _webKeyPrefix = 'cbeta_scripture_volume:';
  static final RegExp _workPattern = RegExp(r'^[A-Za-z0-9]+$');
  static final RegExp _juanPattern = RegExp(r'^\d+$');
  final Future<Directory> Function() _directoryProvider;

  /// 經卷清單只跟「經卷世代」有關；兩萬卷時每次搜尋重掃目錄要上百毫秒，
  /// 世代沒變就直接重用。任何一次寫入／清空都會推進世代或清掉這份快取。
  List<ScriptureVolumeRef>? _refsCache;
  int? _refsGeneration;

  /// 正在進行的目錄掃描：搜尋開始時 `_hasLocalVolumes()` 與掃描會話的
  /// `prepare()` 緊接著各呼叫一次 `listRefs()`，冷目錄（兩萬多檔實測 ~2s）
  /// 不合併的話這段等待直接翻倍。第二個呼叫者共用同一個 future；
  /// 掃描期間即使世代推進也不另起一輪目錄掃描（用戶決定：宁可清單
  /// 短時間內偏舊，也不要並行多掃一遍；剛下載完就搜尋的邊緣情形，
  /// 由用戶再搜一次刷新）。
  Future<List<ScriptureVolumeRef>>? _refsInFlight;

  String _validateKey(String work, String juan) {
    if (!_workPattern.hasMatch(work) || !_juanPattern.hasMatch(juan)) {
      throw FormatException('無效的經卷識別碼：$work 卷 $juan');
    }
    return '$work-$juan';
  }

  Future<Directory> _cacheDirectory() async {
    final supportDirectory = await _directoryProvider();
    final directory = Directory(
      '${supportDirectory.path}${Platform.pathSeparator}cbeta_scripture',
    );
    await directory.create(recursive: true);
    return directory;
  }

  Future<CachedScriptureVolume?> read(String work, String juan) =>
      AppLog.traced('cache.read', () => _readImpl(work, juan));

  Future<CachedScriptureVolume?> _readImpl(String work, String juan) async {
    final fileKey = _validateKey(work, juan);
    final String? stored;
    if (kIsWeb) {
      stored = (await SharedPreferences.getInstance()).getString(
        '$_webKeyPrefix$fileKey',
      );
    } else {
      final directory = await _cacheDirectory();
      final file = File(
        '${directory.path}${Platform.pathSeparator}$fileKey.json',
      );
      stored = await file.exists() ? await file.readAsString() : null;
    }
    if (stored == null) return null;
    final volume = CachedScriptureVolume.fromJson(
      jsonDecode(stored) as Map<String, dynamic>,
    );
    if (volume.work != work || volume.juan != juan) {
      throw FormatException('離線經卷識別碼不符：$work 卷 $juan');
    }
    return volume;
  }

  /// 經卷實際落盤目錄；鏡像匯入的背景 worker 拿到路徑後自己寫檔，
  /// 不必把整卷 HTML 傳回主 isolate。
  Future<String> directoryPath() async => (await _cacheDirectory()).path;

  /// 經卷檔案的预期路徑（不保證存在）。背景索引工作只需要字串路徑，
  /// 不該為了找一卷的檔案而把整個目錄列一遍。
  Future<String> pathFor(String work, String juan) async {
    final fileKey = _validateKey(work, juan);
    final directory = await _cacheDirectory();
    return '${directory.path}${Platform.pathSeparator}$fileKey.json';
  }

  /// 只列出已儲存經卷的識別碼，不讀取經文內容，供大量經卷搜尋使用。
  Future<List<ScriptureVolumeRef>> listRefs() async {
    if (kIsWeb) {
      final preferences = await SharedPreferences.getInstance();
      final refs = <ScriptureVolumeRef>[];
      for (final key in preferences.getKeys()) {
        if (!key.startsWith(_webKeyPrefix)) continue;
        final ref = _refFromKey(key.substring(_webKeyPrefix.length));
        if (ref != null) refs.add(ref);
      }
      return refs;
    }
    final directory = await _cacheDirectory();
    if (!await directory.exists()) return const [];
    final generation = await readVolumesGeneration(directory);
    final cached = _refsCache;
    if (cached != null && _refsGeneration == generation) return cached;
    final inFlight = _refsInFlight;
    if (inFlight != null) {
      return inFlight;
    }
    final future = _scanRefs(directory, generation);
    _refsInFlight = future;
    try {
      return await future;
    } finally {
      if (identical(_refsInFlight, future)) _refsInFlight = null;
    }
  }

  Future<List<ScriptureVolumeRef>> _scanRefs(
    Directory directory,
    int generation,
  ) async {
    // 先試持久化清單：兩萬多檔的目錄掃描在低端機要 ~4s，而經卷只在
    // 下載／匯入時才變動，世代沒動就沒有必要重掃。清單檔頭記著建它時
    // 的世代，對不上（或損壞）才退回掃目錄，掃完補寫一份。
    // 任何繞過 `write()` 的建檔（鏡像匯入）都會推進世代，舊清單自動失效，
    // 不會漏卷。
    final persisted = await _loadPersistedRefs(directory, generation);
    if (persisted != null) {
      _refsCache = persisted;
      _refsGeneration = generation;
      return persisted;
    }
    final refs = <ScriptureVolumeRef>[];
    await for (final entity in directory.list()) {
      if (entity is! File || !entity.path.endsWith('.json')) continue;
      final name = entity.uri.pathSegments.last;
      final ref = _refFromKey(name.substring(0, name.length - 5));
      if (ref != null) {
        refs.add(
          ScriptureVolumeRef(work: ref.work, juan: ref.juan, path: entity.path),
        );
      }
    }
    _refsCache = refs;
    _refsGeneration = generation;
    await _persistRefs(directory, generation, refs);
    // `write()` 是先推進世代、再落盤經卷檔的：若掃目錄期間剛好卡在這個
    // 空檔（世代已前進、檔案還沒出現），清單會少這一卷卻標著新世代。
    // 補一次檢查：寫完清單後世代動過就刪掉它，下次重掃目錄。
    // （極窄的殘餘窗口——bump 正好早於掃描讀世代、寫檔又晚於目錄走訪——
    // 留給下一次寫入自動失效，用戶已拍板這種邊緣情形不必多掃目錄。）
    final after = await readVolumesGeneration(directory);
    if (after != generation) {
      try {
        await File(
          '${directory.path}${Platform.pathSeparator}$_refsManifestName',
        ).delete();
      } catch (_) {}
    }
    return refs;
  }

  static const _refsManifestName = '.refs_manifest';

  /// 讀取持久化清單；世代不符、檔不存在或格式損壞回傳 null（呼叫端重掃目錄）。
  Future<List<ScriptureVolumeRef>?> _loadPersistedRefs(
    Directory directory,
    int generation,
  ) async {
    try {
      final file = File(
        '${directory.path}${Platform.pathSeparator}$_refsManifestName',
      );
      if (!await file.exists()) return null;
      final text = await file.readAsString();
      final newline = text.indexOf('\n');
      if (newline < 0) return null;
      if (int.tryParse(text.substring(0, newline).trim()) != generation) {
        return null;
      }
      final refs = <ScriptureVolumeRef>[];
      for (final line in const LineSplitter().convert(
        text.substring(newline + 1),
      )) {
        if (line.isEmpty) continue;
        final ref = _refFromKey(line);
        if (ref == null) return null;
        refs.add(
          ScriptureVolumeRef(
            work: ref.work,
            juan: ref.juan,
            path: '${directory.path}${Platform.pathSeparator}$line.json',
          ),
        );
      }
      return refs;
    } catch (_) {
      return null;
    }
  }

  /// 把清單寫回磁碟（暫存檔＋改名，避免半截檔）。失敗只影響下次要不要
  /// 重掃目錄，不影響正確性，吞掉。
  Future<void> _persistRefs(
    Directory directory,
    int generation,
    List<ScriptureVolumeRef> refs,
  ) async {
    try {
      final buffer = StringBuffer('$generation\n');
      for (final ref in refs) {
        buffer
          ..write(ref.work)
          ..write('-')
          ..write(ref.juan)
          ..write('\n');
      }
      final temp = File(
        '${directory.path}${Platform.pathSeparator}$_refsManifestName.tmp',
      );
      await temp.writeAsString(buffer.toString(), flush: true);
      await temp.rename(
        '${directory.path}${Platform.pathSeparator}$_refsManifestName',
      );
    } catch (_) {
      // 寫不進去就當沒有快取，下次照舊掃目錄。
    }
  }

  Future<CachedScriptureVolume?> readRef(ScriptureVolumeRef ref) async {
    try {
      if (kIsWeb) {
        return read(ref.work, ref.juan);
      }
      final path = ref.path ?? '';
      if (path.isEmpty) return read(ref.work, ref.juan);
      final file = File(path);
      if (!await file.exists()) return null;
      return CachedScriptureVolume.fromJson(
        jsonDecode(await file.readAsString()) as Map<String, dynamic>,
      );
    } catch (_) {
      return null;
    }
  }

  static ScriptureVolumeRef? _refFromKey(String fileKey) {
    final separator = fileKey.lastIndexOf('-');
    if (separator <= 0 || separator >= fileKey.length - 1) return null;
    final work = fileKey.substring(0, separator);
    final juan = fileKey.substring(separator + 1);
    if (!_workPattern.hasMatch(work) || !_juanPattern.hasMatch(juan)) {
      return null;
    }
    return ScriptureVolumeRef(work: work, juan: juan);
  }

  /// 寫入經卷並回傳檔案路徑（網頁版回傳空字串）；下載流程用它把索引工作
  /// 直接交給背景建置佇列，不必再推一次路徑。
  Future<String> write(CachedScriptureVolume volume) =>
      AppLog.traced('cache.write', () => _writeImpl(volume));

  Future<String> _writeImpl(CachedScriptureVolume volume) async {
    final fileKey = _validateKey(volume.work, volume.juan);
    final stored = jsonEncode(volume.toJson());
    if (kIsWeb) {
      final saved = await (await SharedPreferences.getInstance()).setString(
        '$_webKeyPrefix$fileKey',
        stored,
      );
      if (!saved) throw StateError('無法儲存離線經文：${volume.key}');
      return '';
    }
    final directory = await _cacheDirectory();
    // 先推進世代再寫檔：掃描端讀到新世代就會重新 stat；反過來（先寫檔）
    // 若中途斷電會留下「內容已換、世代沒動」的窗口，舊索引會被誤信。
    await bumpVolumesGeneration(directory);
    final file = File(
      '${directory.path}${Platform.pathSeparator}$fileKey.json',
    );
    await file.writeAsString(stored, flush: true);
    // 寫入期間可能已有 listRefs 讀到「世代已前進、檔案還沒出現」的空窗，
    // 這裡清一次，讓下一次清單重建時一定看得到這一卷。
    _refsCache = null;
    // 經卷是真相源，`.sidx` 只是派生物；內容換了就丟（含記憶體裡那一份），
    // 下次掃描或建置佇列會重建。
    await scriptureIndexStore.deleteAt(work: volume.work, juan: volume.juan);
    return file.path;
  }

  Future<List<CachedScriptureVolume>> list() =>
      AppLog.traced('cache.list', _listImpl);

  Future<List<CachedScriptureVolume>> _listImpl() async {
    if (kIsWeb) {
      final preferences = await SharedPreferences.getInstance();
      final volumes = <CachedScriptureVolume>[];
      for (final key in preferences.getKeys().where(
        (key) => key.startsWith(_webKeyPrefix),
      )) {
        final stored = preferences.getString(key);
        if (stored != null) {
          volumes.add(
            CachedScriptureVolume.fromJson(
              jsonDecode(stored) as Map<String, dynamic>,
            ),
          );
        }
      }
      return volumes;
    }
    final directory = await _cacheDirectory();
    if (!await directory.exists()) return const [];
    final files = await directory
        .list()
        .where((entity) => entity is File && entity.path.endsWith('.json'))
        .cast<File>()
        .toList();
    final volumes = <CachedScriptureVolume>[];
    for (final file in files) {
      volumes.add(
        CachedScriptureVolume.fromJson(
          jsonDecode(await file.readAsString()) as Map<String, dynamic>,
        ),
      );
    }
    return volumes;
  }

  Future<void> clearAll() async {
    if (kIsWeb) {
      final preferences = await SharedPreferences.getInstance();
      for (final key in preferences.getKeys().where(
        (key) => key.startsWith(_webKeyPrefix),
      )) {
        final removed = await preferences.remove(key);
        if (!removed) throw StateError('無法清除離線經文快取：$key');
      }
      return;
    }
    final directory = await _cacheDirectory();
    if (!await directory.exists()) return;
    await bumpVolumesGeneration(directory);
    _refsCache = null;
    await for (final entity in directory.list()) {
      if (entity is File && entity.path.endsWith('.json')) {
        await entity.delete();
      }
    }
    // 清單檔不付 .json 結尾，上面不會碰到它；世代已推進，舊清單本来
    // 就不會被讀到（`_loadPersistedRefs` 的世代比對），這裡只是不留垃圾。
    try {
      await File(
        '${directory.path}${Platform.pathSeparator}$_refsManifestName',
      ).delete();
    } catch (_) {}
    await scriptureIndexStore.clearAll();
  }
}

String _volumesGenerationFilePath(Directory directory) =>
    '${directory.path}${Platform.pathSeparator}.generation';

/// 經卷目錄的世代：檔案長度就是寫入次數。
///
/// 掃描用它判斷「上次完整建索引之後，有沒有任何一卷被寫過」，不必逐卷
/// `stat` 兩萬個 `.json`。只追加、不改寫，並發寫入也不會互相覆蓋。
Future<void> bumpVolumesGeneration(Directory directory) async {
  try {
    await File(
      _volumesGenerationFilePath(directory),
    ).writeAsBytes(const <int>[1], mode: FileMode.append, flush: true);
  } catch (_) {
    // 世代檔寫不了只會讓下次掃描多做一點 stat，不影響正確性。
  }
}

/// 背景 worker 用：整批經卷已寫完再推進一次世代即可，
/// 省掉每卷一次 fsync。
void bumpVolumesGenerationSync(Directory directory) {
  try {
    File(
      _volumesGenerationFilePath(directory),
    ).writeAsBytesSync(const <int>[1], mode: FileMode.append);
  } catch (_) {
    // 同上：世代寫不進去不影響正確性。
  }
}

int readVolumesGenerationSync(Directory directory) {
  try {
    final file = File(_volumesGenerationFilePath(directory));
    return file.existsSync() ? file.lengthSync() : 0;
  } catch (_) {
    return 0;
  }
}

Future<int> readVolumesGeneration(Directory directory) async {
  try {
    final file = File(_volumesGenerationFilePath(directory));
    return await file.exists() ? await file.length() : 0;
  } catch (_) {
    return 0;
  }
}

var scriptureVolumeStore = ScriptureVolumeStore();

Future<CachedScriptureVolume> fetchScriptureVolume(
  String work,
  String juan, {
  void Function(int bytes)? onBytesReceived,
  http.Client? client,
}) async {
  final ownsClient = client == null;
  final httpClient = client ?? createCbetaHttpClient();
  final Map<String, dynamic> payload;
  try {
    final request = http.Request(
      'GET',
      Uri.https('cbdata.dila.edu.tw', '/stable/juans', {
        'work': work,
        'juan': juan,
      }),
    )..headers.addAll(cbetaApiHeaders);
    final http.StreamedResponse response;
    try {
      response = await httpClient
          .send(request)
          .timeout(const Duration(seconds: 20));
    } on TimeoutException {
      rethrow;
    } catch (error) {
      if (isCbetaConnectionFailure(error)) {
        throw asCbetaConnectionException(error);
      }
      rethrow;
    }
    if (response.statusCode != 200) {
      throw Exception('經卷 API 回傳 ${response.statusCode}');
    }
    final bytes = BytesBuilder(copy: false);
    await response.stream
        .forEach((chunk) {
          bytes.add(chunk);
          onBytesReceived?.call(chunk.length);
        })
        .timeout(const Duration(seconds: 20));
    payload =
        jsonDecode(utf8.decode(bytes.takeBytes())) as Map<String, dynamic>;
  } finally {
    if (ownsClient) httpClient.close();
  }
  if (payload['success'] == false) {
    throw Exception('CBETA 經卷下載失敗：${payload['error'] ?? '未知錯誤'}');
  }
  final html = (payload['results'] as List<dynamic>? ?? const [])
      .whereType<String>()
      .firstOrNull;
  if (html == null || html.isEmpty) {
    throw FormatException('CBETA 未回傳經卷內容：$work 卷 $juan');
  }
  return CachedScriptureVolume(
    work: work,
    juan: juan,
    html: html,
    contentVersion: payload['content'] as String?,
  );
}
