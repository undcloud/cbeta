import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show FontLoader;
import 'package:http/http.dart' as http;

import '../common/app_log.dart';
import 'fodict_catalog.dart';

/// 公有字典字體包（dictfont.zip，HanaMin 子集，SIL OFL）。
///
/// 內建 `CBETA Supplement`（1.4 萬字）之外的字典生僻字（康熙頭字 2.4 萬
/// 個擴展 B 區、CEDICT 零星擴展 A 區等，並集約 2.45 萬碼位）由發布側
/// `cbeta-fodict/tools/make_dict_fontpack.py` 子集化打包，清單頂層
/// `font_pack` 欄位描述版本與校驗。用戶安裝任何非內建詞典後隱式下載到
/// `<baseDir>/_fontpack/`，註冊為 `Dict HanaMin` 字族。
///
/// 字典渲染 fallback 鏈：`CBETA Supplement` → `Dict HanaMin`。主題字型
/// 與 Supplement 有字形時輪不到第三級，對既有顯示零影響；悉曇/蘭札
/// 不進鏈（其 PUA 碼位全為空字形，放進去只會把方框變成空白）。
/// 無法渲染的碼位（如字典 PUA）維持方框。
class DictionaryFontLoader {
  DictionaryFontLoader._();

  static const _familyPrefix = 'Dict HanaMin';

  /// **每個 ttf 檔註冊為獨立字族**：同一 `FontLoader` 家族放多個同字型
  /// （regular）的 ttf 時，引擎只保留一個 face，會把 HanaMinB（擴展 B 區，
  /// 康熙頭字主力）整個丟掉 → 那些字變方框。故 A/B 分族註冊，
  /// [fallbackChain] 依註冊順序全部列出。
  static final List<String> _registeredFamilies = [];

  /// 字典條目統一的字體 fallback 鏈（含已註冊的每個隨包字族）。
  static List<String> get fallbackChain => [
    'CBETA Supplement',
    ..._registeredFamilies,
  ];

  /// 僅隨包字族（供已自帶 `CBETA Supplement` 的經文字型鏈尾追加，避免重複）。
  static List<String> get packFamilies => List.unmodifiable(_registeredFamilies);

  static const packDirName = '_fontpack';
  static const _versionFile = 'version.txt';

  /// 已註冊的 font_pack 版本（進程內去重；-1 = 尚未註冊）。
  static int _registeredVersion = -1;
  static Future<void>? _inflight;

  /// 註冊成功後遞增。詞典 UI（首頁/選經面板）監聽並重建，否則字體下載
  /// 完成前渲染的條目會因 keepAlive 快取永遠停在方框。
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  /// 啟動時呼叫：本地已有字體包則直接註冊（不觸網）。
  static Future<void> ensureLoaded(String baseDir) => AppLog.traced(
    'dictionary.loadFonts',
    () => _ensureLoadedImpl(baseDir),
  );

  /// 安裝任何非內建詞典後呼叫：清單有新版字體包（或本地缺失）則下載、
  /// 校驗 sha256、解壓並註冊。失敗靜默（log），下次觸發重試。
  static Future<void> syncPack(String baseDir) => AppLog.traced(
    'dictionary.syncFontPack',
    () => _syncPackImpl(baseDir),
  );

  static Future<void> _ensureLoadedImpl(String baseDir) async {
    if (_registeredVersion >= 0) return;
    final packDir = _packDir(baseDir);
    final version = await _localVersion(packDir);
    if (version != null) {
      await _registerFrom(packDir, version);
      return;
    }
    // 舊版隨包方案遷移：043.kangxi 目錄裡可能還有 HanaMin*-kangxi.ttf，
    // 直接註冊免重下載（下次 syncPack 有 _fontpack 後以公有包為準）。
    final legacy = await _legacyFontPaths(baseDir);
    if (legacy.isNotEmpty) {
      await _registerPaths(legacy, 0);
    }
  }

  static final _validId = RegExp(r'^[0-9A-Za-z][0-9A-Za-z._-]*$');

  static Future<List<String>> _legacyFontPaths(String baseDir) async {
    final root = Directory(baseDir);
    if (!await root.exists()) return const [];
    final paths = <String>[];
    try {
      await for (final dict in root.list()) {
        if (dict is! Directory) continue;
        final name =
            dict.uri.pathSegments[dict.uri.pathSegments.length - 2];
        if (!_validId.hasMatch(name)) continue;
        await for (final entity in dict.list()) {
          if (entity is File && entity.path.toLowerCase().endsWith('.ttf')) {
            paths.add(entity.path);
          }
        }
      }
    } catch (error) {
      debugPrint('掃描舊隨包字體失敗：$error');
    }
    return paths;
  }

  static Future<void> _syncPackImpl(String baseDir) async {
    final inflight = _inflight;
    if (inflight != null) return inflight;
    final future = _syncPackOnce(baseDir);
    _inflight = future;
    try {
      await future;
    } finally {
      _inflight = null;
    }
  }

  static Future<void> _syncPackOnce(String baseDir) async {
    final FodictFontPack? pack;
    try {
      pack = await FodictCatalogService.instance.fontPack();
    } catch (error) {
      debugPrint('字典字體清單取得失敗：$error');
      return;
    }
    if (pack == null || !pack.available || pack.version <= 0) return;

    final packDir = _packDir(baseDir);
    final local = await _localVersion(packDir);
    if (local != null && local >= pack.version) {
      // 檔已是最新，只需保證已註冊。
      await _registerFrom(packDir, local);
      return;
    }

    final tmpZip = File(
      '${packDir.parent.path}${Platform.pathSeparator}.dictfont.zip',
    );
    try {
      await tmpZip.parent.create(recursive: true);
      await _download(pack, tmpZip);
      final digest = sha256.convert(await tmpZip.readAsBytes()).toString();
      if (pack.sha256.isNotEmpty && digest != pack.sha256) {
        throw Exception('字典字體校驗失敗：$digest');
      }
      final tempDir = Directory(
        '${packDir.parent.path}${Platform.pathSeparator}.dictfont_tmp',
      );
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
      await tempDir.create(recursive: true);
      try {
        await Isolate.run(
          () => extractFileToDisk(
            tmpZip.path,
            tempDir.path,
            maxSize: 1 << 30,
          ),
        );
        final extracted = Directory(
          '${tempDir.path}${Platform.pathSeparator}dictfont',
        );
        final source = await extracted.exists() ? extracted : tempDir;
        if (await packDir.exists()) await packDir.delete(recursive: true);
        await source.rename(packDir.path);
      } finally {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      }
      await File(
        '${packDir.path}${Platform.pathSeparator}$_versionFile',
      ).writeAsString('${pack.version}');
      await _registerFrom(packDir, pack.version);
      debugPrint('字典字體包已更新到 v${pack.version}');
    } catch (error, stackTrace) {
      debugPrint('字典字體包更新失敗：$error\n$stackTrace');
    } finally {
      if (await tmpZip.exists()) {
        try {
          await tmpZip.delete();
        } catch (_) {}
      }
    }
  }

  static Future<void> _download(FodictFontPack pack, File target) async {
    final part = File('${target.path}.part');
    var existing = await part.exists() ? await part.length() : 0;
    final client = http.Client();
    try {
      final request = http.Request('GET', Uri.parse(pack.downloadUrl));
      request.headers['User-Agent'] = 'xuefo-app';
      if (existing > 0) request.headers['Range'] = 'bytes=$existing-';
      final response = await client.send(request);
      if (response.statusCode != 200 && response.statusCode != 206) {
        throw Exception('HTTP ${response.statusCode}');
      }
      final append = response.statusCode == 206 && existing > 0;
      if (!append) {
        existing = 0;
        if (await part.exists()) await part.delete();
      }
      final sink = part.openWrite(
        mode: append ? FileMode.append : FileMode.write,
      );
      try {
        await for (final chunk in response.stream) {
          sink.add(chunk);
        }
      } finally {
        await sink.close();
      }
      if (pack.zipSize > 0 && await part.length() < pack.zipSize) {
        throw Exception('字典字體下載不完整');
      }
      if (await target.exists()) await target.delete();
      await part.rename(target.path);
    } finally {
      client.close();
    }
  }

  static Future<void> _registerFrom(Directory packDir, int version) async {
    if (_registeredVersion >= version) return;
    if (!await packDir.exists()) return;
    final ttfPaths = <String>[];
    await for (final entity in packDir.list()) {
      if (entity is File && entity.path.toLowerCase().endsWith('.ttf')) {
        ttfPaths.add(entity.path);
      }
    }
    await _registerPaths(ttfPaths, version);
  }

  static Future<void> _registerPaths(List<String> ttfPaths, int version) async {
    if (_registeredVersion >= version) return;
    if (ttfPaths.isEmpty) return;
    final families = <String>[];
    try {
      for (final path in ttfPaths) {
        // 每個檔一個字族，避免同族多 regular face 被引擎丟棄。
        final stem = path
            .split(Platform.pathSeparator)
            .last
            .replaceAll(RegExp(r'\.ttf$', caseSensitive: false), '')
            .replaceAll(RegExp(r'[^0-9A-Za-z]'), '');
        final family = '$_familyPrefix$stem';
        final bytes = await File(path).readAsBytes();
        final loader = FontLoader(family);
        loader.addFont(
          Future.value(
            ByteData.view(
              bytes.buffer,
              bytes.offsetInBytes,
              bytes.lengthInBytes,
            ),
          ),
        );
        await loader.load();
        families.add(family);
      }
      _registeredFamilies
        ..clear()
        ..addAll(families);
      _registeredVersion = version;
      revision.value++;
      debugPrint(
        '字典字體已註冊：${families.length} 族 $families (v$version)',
      );
    } catch (error, stackTrace) {
      // 部分成功也要讓已註冊的字族生效，避免整批作廢。
      if (families.isNotEmpty) {
        _registeredFamilies
          ..clear()
          ..addAll(families);
        revision.value++;
      }
      debugPrint('字典字體註冊失敗：$error\n$stackTrace');
    }
  }

  static Directory _packDir(String baseDir) => Directory(
    '$baseDir${Platform.pathSeparator}$packDirName',
  );

  static Future<int?> _localVersion(Directory packDir) async {
    final file = File(
      '${packDir.path}${Platform.pathSeparator}$_versionFile',
    );
    if (!await file.exists()) return null;
    try {
      return int.tryParse((await file.readAsString()).trim());
    } catch (_) {
      return null;
    }
  }

  @visibleForTesting
  static void resetForTest() => _registeredVersion = -1;
}
