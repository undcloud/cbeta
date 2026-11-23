import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../common/app_log.dart';
import 'download_models.dart';

class DownloadStore {
  DownloadStore({Future<Directory> Function()? directoryProvider})
    : _directoryProvider = directoryProvider ?? getApplicationSupportDirectory;

  static const _webQueueKey = 'cbeta_download_queue';
  static const _webVersionsKey = 'cbeta_download_versions';
  static const _webWorkJuansKey = 'cbeta_download_work_juans';
  final Future<Directory> Function() _directoryProvider;

  Future<Directory> _storeDirectory() async {
    final base = await _directoryProvider();
    final dir = Directory(
      '${base.path}${Platform.pathSeparator}cbeta_downloads',
    );
    await dir.create(recursive: true);
    return dir;
  }

  Future<void> saveQueue(List<DownloadGroup> groups) async {
    final json = jsonEncode(groups.map((g) => g.toJson()).toList());
    if (kIsWeb) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_webQueueKey, json);
      return;
    }
    final dir = await _storeDirectory();
    final file = File('${dir.path}${Platform.pathSeparator}queue.json');
    await file.writeAsString(json, flush: true);
  }

  Future<List<DownloadGroup>> loadQueue() async {
    if (kIsWeb) {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_webQueueKey);
      if (raw == null) return const [];
      return _decodeGroups(raw);
    }
    final dir = await _storeDirectory();
    final file = File('${dir.path}${Platform.pathSeparator}queue.json');
    if (!await file.exists()) return const [];
    return _decodeGroups(await file.readAsString());
  }

  Future<void> clearQueue() async {
    if (kIsWeb) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_webQueueKey);
      return;
    }
    final dir = await _storeDirectory();
    final file = File('${dir.path}${Platform.pathSeparator}queue.json');
    if (await file.exists()) await file.delete();
  }

  Future<void> saveVersions(Map<String, LocalVersion> versions) =>
      AppLog.traced('store.saveVersions', () => _saveVersionsImpl(versions));

  Future<void> _saveVersionsImpl(Map<String, LocalVersion> versions) async {
    if (kIsWeb) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _webVersionsKey,
        jsonEncode(versions.map((key, value) => MapEntry(key, value.toJson()))),
      );
      return;
    }
    final dir = await _storeDirectory();
    // 兩萬多條記錄一次 jsonEncode 會同時存活「巢狀 Map 副本 + 整份字串」十餘
    // MB，导入期间每几十部重演一次，debug VM 的堆高水位就被一路推高且不归还；
    // 逐條編碼、湊滿緩衝區才落盤，讓峰值與記錄數無關。
    await _writeJson('${dir.path}${Platform.pathSeparator}versions.json', (
      out,
    ) {
      out.write('{');
      var first = true;
      for (final entry in versions.entries) {
        if (!first) out.write(',');
        first = false;
        out.write('${_jsonString(entry.key)}:${_versionJson(entry.value)}');
      }
      out.write('}');
    });
  }

  String _versionJson(LocalVersion version) {
    final release = version.release;
    final buffer = StringBuffer('{')
      ..write('"work":${_jsonString(version.work)}')
      ..write(',"juan":${_jsonString(version.juan)}')
      ..write(',"ver":${_jsonString(version.ver)}');
    if (release != null && release.isNotEmpty) {
      buffer.write(',"release":${_jsonString(release)}');
    }
    buffer
      ..write(',"savedAt":${_jsonString(version.savedAt.toIso8601String())}')
      ..write('}');
    return buffer.toString();
  }

  /// 先寫同目錄的暫存檔再 rename：中途被殺掉時舊檔仍完整可讀。
  Future<void> _writeJson(
    String path,
    void Function(_ChunkedJsonWriter out) write,
  ) => AppLog.traced('store.writeJson', () => _writeJsonImpl(path, write));

  Future<void> _writeJsonImpl(
    String path,
    void Function(_ChunkedJsonWriter out) write,
  ) async {
    final temp = File('$path.tmp');
    final sink = temp.openWrite();
    final out = _ChunkedJsonWriter(sink);
    try {
      write(out);
      out.flush();
      await sink.flush();
    } finally {
      await sink.close();
    }
    await temp.rename(path);
  }

  Future<Map<String, LocalVersion>> loadVersions() async {
    if (kIsWeb) {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_webVersionsKey);
      if (raw == null) return {};
      return _decodeVersions(raw);
    }
    final dir = await _storeDirectory();
    final file = File('${dir.path}${Platform.pathSeparator}versions.json');
    if (!await file.exists()) return {};
    return _decodeVersions(await file.readAsString());
  }

  Future<void> clearVersions() async {
    if (kIsWeb) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_webVersionsKey);
      return;
    }
    final dir = await _storeDirectory();
    final file = File('${dir.path}${Platform.pathSeparator}versions.json');
    if (await file.exists()) await file.delete();
  }

  /// 各作品在壓縮檔中的真實卷號。經目標題只給卷數，不能當作下載依據。
  Future<void> saveWorkJuans(Map<String, List<String>> workJuans) =>
      AppLog.traced('store.saveWorkJuans', () => _saveWorkJuansImpl(workJuans));

  Future<void> _saveWorkJuansImpl(Map<String, List<String>> workJuans) async {
    if (kIsWeb) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_webWorkJuansKey, jsonEncode(workJuans));
      return;
    }
    final dir = await _storeDirectory();
    await _writeJson('${dir.path}${Platform.pathSeparator}work_juans.json', (
      out,
    ) {
      out.write('{');
      var first = true;
      for (final entry in workJuans.entries) {
        if (!first) out.write(',');
        first = false;
        out.write(
          '${_jsonString(entry.key)}:'
          '[${entry.value.map(_jsonString).join(',')}]',
        );
      }
      out.write('}');
    });
  }

  Future<Map<String, List<String>>> loadWorkJuans() async {
    if (kIsWeb) {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_webWorkJuansKey);
      if (raw == null) return {};
      return _decodeWorkJuans(raw);
    }
    final dir = await _storeDirectory();
    final file = File('${dir.path}${Platform.pathSeparator}work_juans.json');
    if (!await file.exists()) return {};
    return _decodeWorkJuans(await file.readAsString());
  }

  List<DownloadGroup> _decodeGroups(String raw) {
    try {
      final list = jsonDecode(raw) as List<dynamic>;
      return list
          .whereType<Map<String, dynamic>>()
          .map(DownloadGroup.fromJson)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  Map<String, List<String>> _decodeWorkJuans(String raw) {
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final result = <String, List<String>>{};
      for (final entry in map.entries) {
        final value = entry.value;
        if (value is! List) continue;
        final juans = value
            .map((juan) => '$juan'.trim())
            .where((juan) => juan.isNotEmpty)
            .toList();
        if (juans.isNotEmpty) result[entry.key] = juans;
      }
      return result;
    } catch (_) {
      return {};
    }
  }

  Map<String, LocalVersion> _decodeVersions(String raw) {
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      return map.map((key, value) {
        if (value is Map<String, dynamic>) {
          return MapEntry(key, LocalVersion.fromJson(value));
        }
        return MapEntry(
          key,
          LocalVersion(work: '', juan: '', ver: '', savedAt: DateTime.now()),
        );
      });
    } catch (_) {
      return {};
    }
  }
}

/// 只有引號、反斜線與控制字元需要跳脫；其餘字串 `"..."` 與 `jsonEncode`
/// 結果相同，不必為每個欄位新建一個 JsonEncoder。
final _jsonEscapes = RegExp(r'["\\\x00-\x1F]');

String _jsonString(String value) =>
    _jsonEscapes.hasMatch(value) ? jsonEncode(value) : '"$value"';

/// IOSink 每次 `write` 都會排一次非同步寫入工作：22150 條記錄逐條寫入時，
/// `close` 要等 160 ms 以上（手機上接近 5 s）。湊滿 64 KB 再交出去只需十幾次。
class _ChunkedJsonWriter {
  _ChunkedJsonWriter(this._sink);

  static const _chunkChars = 64 * 1024;

  final IOSink _sink;
  final StringBuffer _buffer = StringBuffer();
  int _length = 0;

  void write(String value) {
    if (_length >= _chunkChars) flush();
    _buffer.write(value);
    _length += value.length;
  }

  void flush() {
    if (_length == 0) return;
    _sink.write(_buffer.toString());
    _buffer.clear();
    _length = 0;
  }
}

var downloadStore = DownloadStore();
