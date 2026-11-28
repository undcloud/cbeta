import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:path_provider/path_provider.dart';

import 'sidx_norm.dart';
import 'sidx_postings.dart';
import 'sidx_store.dart';

/// 段數固定，段號只由作品決定：同一部經的所有卷永遠落在同一段，
/// 更新某卷時只要重寫一段，掃描時也不會把一部經拆到多個 worker。
const int sidxSegmentCount = 256;

const List<int> _metaHeaderMagic = <int>[0x43, 0x53, 0x58, 0x48]; // CSXH
const List<int> _metaRecordMagic = <int>[0x43, 0x53, 0x58, 0x52]; // CSXR
const int _metaHeaderSize = 16;
const String _volumesMarkerName = 'volumes.gen';
const int _metaRecordFixedSize = 24;
const Endian _endian = Endian.little;

/// 段檔案內的索引位置；字符集一併放在 meta，跳卷判定不必碰 blob。
class SidxSegmentEntry {
  const SidxSegmentEntry({
    required this.work,
    required this.juan,
    required this.sourceStamp,
    required this.offset,
    required this.byteLength,
    required this.charSetBytes,
  });

  final String work;
  final String juan;
  final int sourceStamp;
  final int offset;
  final int byteLength;

  /// `encodeRuneSet` 的原始位元組；不展開成 Set，掃描時直接串流比對。
  final Uint8List charSetBytes;

  String get key => '$work:$juan';

  /// 詞組要求每一個槽位都至少有一個候選字出現在本卷；任一槽位全缺即
  /// 不可能命中。單字查詢退化為「候補與本卷字符集有無交集」。
  bool canSkipSlots(List<Int32List> slots) {
    if (slots.isEmpty) return true;
    final single = slots.length == 1 ? slots.first : null;
    if (single != null && single.isEmpty) return true;
    final matched = single == null
        ? List<bool>.filled(slots.length, false)
        : null;
    var remaining = slots.length;
    var rune = 0;
    var value = 0;
    var shift = 0;
    for (final byte in charSetBytes) {
      value += (byte & 0x7F) << shift;
      if (byte & 0x80 != 0) {
        shift += 7;
        continue;
      }
      rune += value;
      if (single != null) {
        if (single.contains(rune)) return false;
      } else {
        for (var slot = 0; slot < slots.length; slot++) {
          if (matched![slot]) continue;
          if (!slots[slot].contains(rune)) continue;
          matched[slot] = true;
          remaining--;
          if (remaining == 0) return false;
        }
      }
      value = 0;
      shift = 0;
    }
    return true;
  }
}

/// 掃描一卷後真正需要留下的東西。
///
/// 命中數、第一處行首與標題都是小物件；正文視圖不留，區塊緩衝才能重複使用。
class SidxVolumeScanFacts {
  const SidxVolumeScanFacts({
    required this.matches,
    this.linehead = '',
    this.title = '',
  });

  final int matches;
  final String linehead;
  final String title;
}

/// 倒排查詢只補「命中卷的標題與第一處行首」，不含命中數。
class SidxVolumePrefix {
  const SidxVolumePrefix({required this.title, required this.linehead});

  final String title;
  final String linehead;
}

/// 一段的旁車清單。同一卷在追加式檔案裡可能出現多次，只保留最後一筆。
class SidxSegmentMeta {
  SidxSegmentMeta(this.segmentId, [Map<String, SidxSegmentEntry>? entries])
    : entries = entries ?? <String, SidxSegmentEntry>{};

  final int segmentId;
  final Map<String, SidxSegmentEntry> entries;

  SidxSegmentEntry? entryFor(String work, String juan) =>
      entries['$work:$juan'];

  void add(SidxSegmentEntry entry) => entries[entry.key] = entry;
}

/// 由作品名穩定推導段號；卷號不參與，否則同一部經會散到不同段。
int sidxSegmentId(String work) {
  var hash = 0x811C9DC5;
  for (final unit in work.codeUnits) {
    hash = ((hash ^ unit) * 0x01000193) & 0xFFFFFFFF;
  }
  return hash % sidxSegmentCount;
}

String _segmentFileStem(int id) => 'seg-${id.toString().padLeft(4, '0')}';

/// 卷索引的分段儲存。
///
/// `.sidx` 仍是每一卷的獨立編碼，只是把成千上萬個小檔合并成少量段檔：
/// blob 檔按卷追加，meta 檔按卷追加「戳記 + 偏移 + 字符集」。掃描時先讀
/// meta（可快取），字符集判定跳卷後才按偏移讀 blob，因此常見字的整藏掃描
/// 只剩少量檔案開啟與順序讀取，罕見字連 blob 都不用碰。
class SidxSegmentStore {
  SidxSegmentStore({
    Future<Directory> Function()? directoryProvider,
    this.blockingIo = false,
  }) : _directoryProvider = directoryProvider ?? getApplicationSupportDirectory;

  final Future<Directory> Function() _directoryProvider;

  /// 背景 worker isolate 設為 true：檔案讀取改用同步 API，省掉每卷一次
  /// 事件迴圈往返。主 isolate 必須保持 false，否則會卡住畫面。
  final bool blockingIo;

  String? _directoryPath;

  Future<String> directoryPath() async {
    final cached = _directoryPath;
    if (cached != null) return cached;
    final support = await _directoryProvider();
    final directory = Directory(
      '${support.path}${Platform.pathSeparator}cbeta_sidx',
    );
    await directory.create(recursive: true);
    return _directoryPath = directory.path;
  }

  /// 上次「完整驗證過所有卷索引」時的經卷世代；null 表示沒有可信標記。
  Future<int?> readVolumesGenerationMarker() async {
    if (kIsWeb) return null;
    try {
      final file = File(
        '${await directoryPath()}${Platform.pathSeparator}$_volumesMarkerName',
      );
      if (!await file.exists()) return null;
      return int.tryParse(await file.readAsString());
    } catch (_) {
      return null;
    }
  }

  int? readVolumesGenerationMarkerSync() {
    if (kIsWeb) return null;
    try {
      final dir = _directoryPath;
      if (dir == null) return null;
      final file = File('$dir${Platform.pathSeparator}$_volumesMarkerName');
      if (!file.existsSync()) return null;
      return int.tryParse(file.readAsStringSync());
    } catch (_) {
      return null;
    }
  }

  Future<void> writeVolumesGenerationMarker(int generation) async {
    if (kIsWeb) return;
    try {
      final file = File(
        '${await directoryPath()}${Platform.pathSeparator}$_volumesMarkerName',
      );
      await file.writeAsString('$generation', flush: true);
    } catch (_) {
      // 標記寫不了只會讓下次搜尋重新 stat，不影響結果。
    }
  }

  Future<String> blobPath(int id) async =>
      '${await directoryPath()}${Platform.pathSeparator}'
      '${_segmentFileStem(id)}.csb';

  Future<String> metaPath(int id) async =>
      '${await directoryPath()}${Platform.pathSeparator}'
      '${_segmentFileStem(id)}.csm';

  Future<String> postingsPath(int id) async =>
      '${await directoryPath()}${Platform.pathSeparator}'
      '${_segmentFileStem(id)}.cpi';

  /// 讀取一段的清單；檔案不存在或版本不符時回傳 null（呼叫端重建）。
  Future<SidxSegmentMeta?> readMeta(int id) async {
    if (kIsWeb) return null;
    try {
      final path = await metaPath(id);
      final file = File(path);
      final stat = blockingIo ? file.statSync() : await file.stat();
      if (stat.type != FileSystemEntityType.file) return null;
      final cached = _metaCache[path];
      if (cached != null &&
          cached.size == stat.size &&
          cached.modified == stat.modified.millisecondsSinceEpoch) {
        _rememberMeta(path, cached);
        return cached.meta;
      }
      final bytes = blockingIo
          ? file.readAsBytesSync()
          : await file.readAsBytes();
      final meta = decodeSidxSegmentMeta(id, bytes);
      if (meta == null) return null;
      final entry = _MetaCacheEntry(
        meta,
        size: stat.size,
        modified: stat.modified.millisecondsSinceEpoch,
      );
      _rememberMeta(path, entry);
      return meta;
    } catch (_) {
      return null;
    }
  }

  Future<SidxSegmentReader?> openReader(int id) async {
    if (kIsWeb) return null;
    try {
      final path = await blobPath(id);
      final cached = _rememberReader(path);
      if (cached != null) return cached;
      final file = File(path);
      if (blockingIo) {
        if (!file.existsSync()) return null;
      } else if (!await file.exists()) {
        return null;
      }
      final handle = blockingIo ? file.openSync() : await file.open();
      final reader = SidxSegmentReader._(handle, blockingIo);
      _readerCache[path] = reader;
      while (_readerCache.length > _readerCacheLimit) {
        final eldest = _readerCache.keys.first;
        await _readerCache.remove(eldest)?.close();
      }
      return reader;
    } catch (_) {
      return null;
    }
  }

  /// 打開一段的倒排；不存在或損毀時回傳 null。
  Future<SidxPostings?> openPostings(int id) async {
    if (kIsWeb) return null;
    try {
      final path = await postingsPath(id);
      final file = File(path);
      final stat = blockingIo ? file.statSync() : await file.stat();
      if (stat.type != FileSystemEntityType.file) return null;
      final modified = stat.modified.millisecondsSinceEpoch;
      final cached = _postingsCache.remove(path);
      if (cached != null) {
        if (cached.size == stat.size && cached.modified == modified) {
          _postingsCache[path] = cached;
          return cached.postings;
        }
        cached.postings.close();
      }
      final handle = blockingIo ? file.openSync() : await file.open();
      final postings = SidxPostings.openSync(handle);
      if (postings == null || postings.segmentId != id) {
        postings?.close();
        if (postings == null) {
          try {
            handle.closeSync();
          } catch (_) {}
        }
        return null;
      }
      _postingsCache[path] = _PostingsCacheEntry(
        postings,
        size: stat.size,
        modified: modified,
      );
      while (_postingsCache.length > _postingsCacheLimit) {
        _postingsCache.remove(_postingsCache.keys.first)?.postings.close();
      }
      return postings;
    } catch (_) {
      return null;
    }
  }

  /// 取得（必要時現場建置）一段的倒排。
  ///
  /// 建置要把整段正文讀一遍，只在背景 worker 裡做；主 isolate 或搶不到
  /// `.cpilock` 時回傳 null，呼叫端退回原本的逐卷掃描。[force] 用在
  /// 現有倒排已大面積過期時：跳過「檔案還讀得到就沿用」的短路，直接重建。
  Future<SidxPostings?> ensurePostings(
    int id,
    SidxSegmentMeta meta, {
    bool force = false,
  }) async {
    if (kIsWeb || meta.entries.isEmpty) return null;
    File? lock;
    try {
      lock = await _acquireLock(
        id,
        const Duration(seconds: 2),
        suffix: 'cpilock',
      );
      if (lock == null) return null;
      final existing = force ? null : await openPostings(id);
      if (existing != null) return existing;
      final reader = await openReader(id);
      if (reader == null) return null;
      final bytes = await buildSidxPostingsForSegment(
        segmentId: id,
        meta: meta,
        reader: reader,
      );
      if (bytes == null) return null;
      final path = await postingsPath(id);
      final temporary = File('$path.tmp');
      await temporary.writeAsBytes(bytes, flush: true);
      await temporary.rename(path);
      _invalidatePostings(id);
      return await openPostings(id);
    } catch (_) {
      return null;
    } finally {
      await _releaseLock(lock);
    }
  }

  /// 取得一段的寫入權並打開追加檔；拿不到鎖時回傳 null（本次不落盤）。
  Future<SidxSegmentWriter?> beginWrite(
    int id, {
    Duration timeout = const Duration(seconds: 2),
  }) async {
    if (kIsWeb) return null;
    final lock = await _acquireLock(id, timeout);
    if (lock == null) return null;
    try {
      final blobFile = File(await blobPath(id));
      final metaFile = File(await metaPath(id));
      var freshMeta = true;
      if (await metaFile.exists()) {
        final existing = await metaFile.readAsBytes();
        freshMeta = !isValidSidxSegmentMetaHeader(existing);
        if (freshMeta && existing.isNotEmpty) {
          // 舊版或損毀的清單不能繼續追加，整份換新；blob 垃圾由清理流程回收。
          await metaFile.writeAsBytes(const <int>[], flush: true);
        } else if (!freshMeta) {
          freshMeta = existing.isEmpty;
        }
      }
      final metaHandle = await metaFile.open(mode: FileMode.append);
      if (freshMeta) {
        await metaHandle.writeFrom(encodeSidxSegmentMetaHeader());
      }
      final blobHandle = await blobFile.open(mode: FileMode.append);
      return SidxSegmentWriter._(this, id, lock, blobHandle, metaHandle);
    } catch (_) {
      await _releaseLock(lock);
      return null;
    }
  }

  /// 目前段內有效的卷數（同一卷只看最後一筆）。
  Future<int> countVolumes() async {
    if (kIsWeb) return 0;
    try {
      final directory = Directory(await directoryPath());
      if (!await directory.exists()) return 0;
      var count = 0;
      await for (final entity in directory.list()) {
        if (entity is! File || !entity.path.endsWith('.csm')) continue;
        final id = _segmentIdFromPath(entity.path);
        if (id == null) continue;
        count += (await readMeta(id))?.entries.length ?? 0;
      }
      return count;
    } catch (_) {
      return 0;
    }
  }

  Future<void> clearAll() async {
    clearSidxSegmentCaches();
    if (kIsWeb) return;
    try {
      final directory = Directory(await directoryPath());
      if (!await directory.exists()) return;
      await for (final entity in directory.list()) {
        if (entity is! File) continue;
        final name = entity.path;
        if (!name.endsWith('.csb') &&
            !name.endsWith('.csm') &&
            !name.endsWith('.cpi') &&
            !name.endsWith('.cpi.tmp') &&
            !name.endsWith('.lock') &&
            !name.endsWith('.cpilock')) {
          continue;
        }
        try {
          await entity.delete();
        } catch (_) {
          // 派生物刪不掉就留著，下次讀取會依版本／戳記決定重建。
        }
      }
    } catch (_) {
      // 同上。
    }
  }

  Future<File?> _acquireLock(
    int id,
    Duration timeout, {
    String suffix = 'lock',
  }) async {
    final directory = await directoryPath();
    final file = File(
      '$directory${Platform.pathSeparator}${_segmentFileStem(id)}.$suffix',
    );
    final deadline = DateTime.now().add(timeout);
    while (true) {
      try {
        await file.create(exclusive: true);
        return file;
      } on FileSystemException {
        try {
          final stat = await file.stat();
          if (stat.type == FileSystemEntityType.file &&
              DateTime.now().difference(stat.modified) >
                  const Duration(seconds: 60)) {
            await file.delete();
            continue;
          }
        } catch (_) {
          // 鎖檔剛被別人刪掉，直接重試。
        }
        if (!DateTime.now().isBefore(deadline)) return null;
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }
  }

  Future<void> _releaseLock(File? lock) async {
    if (lock == null) return;
    try {
      if (await lock.exists()) await lock.delete();
    } catch (_) {
      // 鎖檔留著也會在 60 秒後被當成過期。
    }
  }

  void _invalidateSegment(int id) {
    // 寫入後清單換了內容，快取與已開的讀取句柄都必須作廢；否則同一個
    // isolate 之後會從舊 inode 讀到已刪除／已重建的段。
    final stem = _segmentFileStem(id);
    final removedMeta = _metaCache.keys
        .where((path) => path.endsWith('$stem.csm'))
        .toList();
    for (final path in removedMeta) {
      _metaCacheBytes -= _metaCache.remove(path)?.size ?? 0;
    }
    final removedReaders = _readerCache.keys
        .where((path) => path.endsWith('$stem.csb'))
        .toList();
    for (final path in removedReaders) {
      _readerCache.remove(path)?.closeSync();
    }
  }

  void _rememberMeta(String path, _MetaCacheEntry entry) {
    final previous = _metaCache.remove(path);
    if (previous != null) _metaCacheBytes -= previous.size;
    _metaCache[path] = entry;
    _metaCacheBytes += entry.size;
    while (_metaCacheBytes > _metaCacheBudgetBytes && _metaCache.length > 1) {
      final eldest = _metaCache.keys.first;
      _metaCacheBytes -= _metaCache.remove(eldest)!.size;
    }
  }
}

/// 一段的讀取器；同一段內多卷共用一個檔案控制代碼。
///
/// 控制代碼由 [SidxSegmentStore.openReader] 跨塊重用，掃描時不再每塊重開
/// 檔；同一 worker 可能同時被派到掃描與建置工作，讀寫位置必須排隊。
class SidxSegmentReader {
  SidxSegmentReader._(this._file, this._blockingIo);

  final RandomAccessFile _file;
  final bool _blockingIo;
  Future<void> _gate = Future<void>.value();

  /// 一個 isolate 共用一塊掃描緩衝。worker 的命令本來就一條條跑，區塊讀與
  /// 解碼之間沒有 await，不會被別的讀取蓋掉；主 isolate 走非同步讀，不碰
  /// 這塊緩衝。上限 32 MB，超過就退回單次 read，不讓常駐緩衝跟著最大段長大。
  static Uint8List? _scanScratch;
  static const int _scanScratchLimitBytes = 32 * 1024 * 1024;

  static Uint8List? _scratchFor(int length) {
    if (length <= 0 || length > _scanScratchLimitBytes) return null;
    final current = _scanScratch;
    if (current != null && current.length >= length) {
      return Uint8List.sublistView(current, 0, length);
    }
    return _scanScratch = Uint8List(length);
  }

  /// 同一段內有多卷要讀時，合併成一次區塊讀並在區塊還熱時直接掃描。
  ///
  /// 回傳 `entry.key -> 摘要`，呼叫端不必再持有正文視圖。以前把每卷的
  /// `sublistView` 放進快取，視圖會釘住整個區塊；2 萬卷一輪下來 scudo
  /// 高水位一路疊到 GB 級。現在區塊讀進共用緩衝，解碼掃完就覆蓋，只留
  /// 幾十 Byte 的摘要。
  Future<Map<String, SidxVolumeScanFacts>> prefetchScan(
    Iterable<SidxSegmentEntry> entries,
    QueryPattern pattern,
  ) {
    final pending = <SidxSegmentEntry>[];
    var needed = 0;
    for (final entry in entries) {
      pending.add(entry);
      needed += entry.byteLength;
    }
    if (pending.length < _prefetchMinVolumes) {
      return Future<Map<String, SidxVolumeScanFacts>>.value(const {});
    }
    pending.sort((left, right) => left.offset.compareTo(right.offset));
    final start = pending.first.offset;
    final end = pending.last.offset + pending.last.byteLength;
    final span = end - start;
    if (span <= 0 || needed < span * _prefetchMinDensity) {
      return Future<Map<String, SidxVolumeScanFacts>>.value(const {});
    }
    final next = _gate.then(
      (_) => _readRangeFacts(pending, start, end, pattern),
    );
    _gate = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  static const int _prefetchMinVolumes = 6;
  static const double _prefetchMinDensity = 0.5;

  Future<Map<String, SidxVolumeScanFacts>> _readRangeFacts(
    List<SidxSegmentEntry> entries,
    int start,
    int end,
    QueryPattern pattern,
  ) async {
    final facts = <String, SidxVolumeScanFacts>{};
    try {
      final Uint8List block;
      if (_blockingIo) {
        final scratch = _scratchFor(end - start);
        if (scratch != null) {
          _file.setPositionSync(start);
          final read = _file.readIntoSync(scratch);
          if (read != end - start) return facts;
          block = scratch;
        } else {
          _file.setPositionSync(start);
          block = _file.readSync(end - start);
        }
      } else {
        await _file.setPosition(start);
        block = await _file.read(end - start);
      }
      if (block.length != end - start) return facts;
      debugSidxRangeReads += 1;
      debugSidxRangeBytes += block.length;
      for (final entry in entries) {
        final local = entry.offset - start;
        if (local < 0 || local + entry.byteLength > block.length) continue;
        final volume = decodeSidxForScan(
          Uint8List.sublistView(block, local, local + entry.byteLength),
          work: entry.work,
          juan: entry.juan,
        );
        if (volume == null || volume.sourceStamp != entry.sourceStamp) continue;
        debugSidxBodyReads += 1;
        facts[entry.key] = _factsFor(volume, pattern);
      }
    } catch (_) {
      // 區塊讀失敗就退回逐卷讀，不影響結果。
    }
    return facts;
  }

  /// 零星幾卷不走整段預讀，但仍只留摘要，不把卷視圖帶出去。
  Future<SidxVolumeScanFacts?> scanVolume(
    SidxSegmentEntry entry,
    QueryPattern pattern,
  ) {
    final next = _gate.then((_) => _scanVolume(entry, pattern));
    _gate = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  Future<SidxVolumeScanFacts?> _scanVolume(
    SidxSegmentEntry entry,
    QueryPattern pattern,
  ) async {
    try {
      final Uint8List bytes;
      if (_blockingIo) {
        final scratch = _scratchFor(entry.byteLength);
        if (scratch != null) {
          _file.setPositionSync(entry.offset);
          final read = _file.readIntoSync(scratch);
          if (read != entry.byteLength) return null;
          bytes = scratch;
        } else {
          _file.setPositionSync(entry.offset);
          bytes = _file.readSync(entry.byteLength);
        }
      } else {
        await _file.setPosition(entry.offset);
        bytes = await _file.read(entry.byteLength);
      }
      if (bytes.length != entry.byteLength) return null;
      debugSidxBodyReads += 1;
      debugSidxBodyBytes += bytes.length;
      final volume = decodeSidxForScan(
        bytes,
        work: entry.work,
        juan: entry.juan,
      );
      if (volume == null || volume.sourceStamp != entry.sourceStamp) {
        return null;
      }
      return _factsFor(volume, pattern);
    } catch (_) {
      return null;
    }
  }

  /// 建倒排時讀整卷正文；回傳的正文是共用緩衝的視圖，呼叫端必須在下一次
  /// 讀取前用完（[buildSidxPostingsForSegment] 讀完立刻同步統計，符合約定）。
  Future<SidxScanVolume?> readVolumeForPostings(SidxSegmentEntry entry) {
    final next = _gate.then((_) => _readVolumeForPostings(entry));
    _gate = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  Future<SidxScanVolume?> _readVolumeForPostings(SidxSegmentEntry entry) async {
    try {
      final Uint8List bytes;
      if (_blockingIo) {
        final scratch = _scratchFor(entry.byteLength);
        if (scratch != null) {
          _file.setPositionSync(entry.offset);
          final read = _file.readIntoSync(scratch);
          if (read != entry.byteLength) return null;
          bytes = scratch;
        } else {
          _file.setPositionSync(entry.offset);
          bytes = _file.readSync(entry.byteLength);
        }
      } else {
        await _file.setPosition(entry.offset);
        bytes = await _file.read(entry.byteLength);
      }
      if (bytes.length != entry.byteLength) return null;
      debugSidxBodyReads += 1;
      debugSidxBodyBytes += bytes.length;
      final volume = decodeSidxForScan(
        bytes,
        work: entry.work,
        juan: entry.juan,
      );
      if (volume == null || volume.sourceStamp != entry.sourceStamp) {
        return null;
      }
      return volume;
    } catch (_) {
      return null;
    }
  }

  /// 倒排命中後只讀「標頭 + 標題 + 行定位表 + 行首池」。
  ///
  /// 這些段在正文之前、位置連續，一次區塊讀進共用緩衝後在記憶體裡做二分
  /// 搜尋。以前每卷要十幾次 setPosition/read，常用字一輪幾萬卷就是幾十萬
  /// 次系統呼叫；現在固定兩次（標頭 + 區塊），讀入量也只有幾百 KB。
  Future<SidxVolumePrefix?> prefixFacts(
    SidxSegmentEntry entry,
    int firstOffset,
  ) {
    final next = _gate.then((_) => _readPrefixFacts(entry, firstOffset));
    _gate = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  /// 倒排命中後只需要標題的情況：讀標頭與標題欄，不碰行定位表與行首池。
  ///
  /// 離線結果卡不顯示行首，若仍走 [prefixFacts] 就會為每一部命中的卷多讀
  /// 幾十 KB（一輪七千卷就是數百 MB 的隱形 I/O）。標題按卷與戳記在
  /// isolate 內快取，連續查詢同一批常用字時幾乎不再讀檔。
  Future<String?> titleFacts(SidxSegmentEntry entry) {
    final cached = _titleCache[entry.key];
    if (cached != null &&
        cached.stamp == entry.sourceStamp &&
        cached.offset == entry.offset) {
      return Future<String?>.value(cached.title);
    }
    final next = _gate.then((_) => _readTitle(entry));
    _gate = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  /// 標題欄位異常長時放棄快取，避免一份壞索引把字串池撐大。
  static const int _titleReadLimitBytes = 8 * 1024;

  Future<String?> _readTitle(SidxSegmentEntry entry) async {
    try {
      debugSidxTitleReads += 1;
      debugSidxTitleBytes += sidxHeaderSize;
      final header = await _readRange(entry.offset, sidxHeaderSize);
      if (header.length != sidxHeaderSize) return null;
      final layout = decodeSidxPrefixLayout(header);
      if (layout == null || layout.sourceStamp != entry.sourceStamp) {
        return null;
      }
      var title = '';
      if (layout.titleLength > 0 &&
          layout.titleLength <= _titleReadLimitBytes) {
        final bytes = await _readRange(
          entry.offset + layout.titleOffset,
          layout.titleLength,
        );
        if (bytes.length != layout.titleLength) return null;
        debugSidxTitleReads += 1;
        debugSidxTitleBytes += bytes.length;
        title = utf8.decode(bytes, allowMalformed: true);
      }
      _rememberTitle(entry, title);
      return title;
    } catch (_) {
      return null;
    }
  }

  void _rememberTitle(SidxSegmentEntry entry, String title) {
    _titleCache.remove(entry.key);
    _titleCache[entry.key] = _TitleCacheEntry(
      entry.sourceStamp,
      entry.offset,
      title,
    );
    while (_titleCache.length > _titleCacheLimit) {
      _titleCache.remove(_titleCache.keys.first);
    }
  }

  /// 標頭到標題結束的跨距上限；超過就退回逐段小讀，避免異常索引把整段
  /// 拉進記憶體。
  static const int _prefixSpanLimitBytes = 512 * 1024;

  Future<SidxVolumePrefix?> _readPrefixFacts(
    SidxSegmentEntry entry,
    int firstOffset,
  ) async {
    try {
      final header = await _readRange(entry.offset, sidxHeaderSize);
      if (header.length != sidxHeaderSize) return null;
      final layout = decodeSidxPrefixLayout(header);
      if (layout == null || layout.sourceStamp != entry.sourceStamp) {
        return null;
      }
      final spanLength = layout.titleOffset + layout.titleLength;
      if (spanLength < sidxHeaderSize || spanLength > _prefixSpanLimitBytes) {
        return await _readPrefixFactsScalar(entry, layout, firstOffset);
      }
      final span = await _readSpan(entry.offset, spanLength);
      if (span == null) return null;
      return _prefixFromSpan(span, layout, firstOffset);
    } catch (_) {
      return null;
    }
  }

  SidxVolumePrefix _prefixFromSpan(
    Uint8List span,
    SidxPrefixLayout layout,
    int firstOffset,
  ) {
    var title = '';
    if (layout.titleLength > 0) {
      title = utf8.decode(
        Uint8List.sublistView(
          span,
          layout.titleOffset,
          layout.titleOffset + layout.titleLength,
        ),
        allowMalformed: true,
      );
    }
    var linehead = '';
    if (layout.lineCount > 0) {
      final data = ByteData.sublistView(span);
      var low = 0;
      var high = layout.lineCount - 1;
      while (low < high) {
        final middle = (low + high + 1) >> 1;
        final byteOffset = data.getUint32(
          layout.lineTableOffset + middle * sidxLineRecordSize,
          Endian.little,
        );
        if (byteOffset <= firstOffset) {
          low = middle;
        } else {
          high = middle - 1;
        }
      }
      final recordOffset = layout.lineTableOffset + low * sidxLineRecordSize;
      if (data.getUint32(recordOffset, Endian.little) <= firstOffset) {
        final headOffset = data.getUint32(recordOffset + 12, Endian.little);
        final headLength = data.getUint16(recordOffset + 16, Endian.little);
        if (headLength > 0 &&
            headOffset + headLength <= layout.headPoolLength) {
          linehead = utf8.decode(
            Uint8List.sublistView(
              span,
              layout.headPoolOffset + headOffset,
              layout.headPoolOffset + headOffset + headLength,
            ),
            allowMalformed: true,
          );
        }
      }
    }
    return SidxVolumePrefix(title: title, linehead: linehead);
  }

  /// 跨距異常時的退路：逐段小讀，語義與舊版完全相同。
  Future<SidxVolumePrefix?> _readPrefixFactsScalar(
    SidxSegmentEntry entry,
    SidxPrefixLayout layout,
    int firstOffset,
  ) async {
    var title = '';
    if (layout.titleLength > 0) {
      final bytes = await _readRange(
        entry.offset + layout.titleOffset,
        layout.titleLength,
      );
      if (bytes.length != layout.titleLength) return null;
      title = utf8.decode(bytes, allowMalformed: true);
    }
    var linehead = '';
    if (layout.lineCount > 0) {
      var low = 0;
      var high = layout.lineCount - 1;
      while (low < high) {
        final middle = (low + high + 1) >> 1;
        final record = await _readRange(
          entry.offset + layout.lineTableOffset + middle * sidxLineRecordSize,
          sidxLineRecordSize,
        );
        if (record.length != sidxLineRecordSize) return null;
        final byteOffset = ByteData.sublistView(
          record,
        ).getUint32(0, Endian.little);
        if (byteOffset <= firstOffset) {
          low = middle;
        } else {
          high = middle - 1;
        }
      }
      final record = await _readRange(
        entry.offset + layout.lineTableOffset + low * sidxLineRecordSize,
        sidxLineRecordSize,
      );
      if (record.length != sidxLineRecordSize) return null;
      final recordData = ByteData.sublistView(record);
      if (recordData.getUint32(0, Endian.little) <= firstOffset) {
        final headOffset = recordData.getUint32(12, Endian.little);
        final headLength = recordData.getUint16(16, Endian.little);
        if (headLength > 0 &&
            headOffset + headLength <= layout.headPoolLength) {
          final bytes = await _readRange(
            entry.offset + layout.headPoolOffset + headOffset,
            headLength,
          );
          if (bytes.length != headLength) return null;
          linehead = utf8.decode(bytes, allowMalformed: true);
        }
      }
    }
    return SidxVolumePrefix(title: title, linehead: linehead);
  }

  /// worker 內用共用掃描緩衝讀一段；主 isolate 非同步讀則另配（不能共用
  /// 靜態緩衝，多個讀取器可能交錯）。
  Future<Uint8List?> _readSpan(int offset, int length) async {
    if (length <= 0) return Uint8List(0);
    if (_blockingIo) {
      final scratch = _scratchFor(length);
      if (scratch != null) {
        _file.setPositionSync(offset);
        final read = _file.readIntoSync(scratch);
        if (read != length) return null;
        return scratch;
      }
      _file.setPositionSync(offset);
      final bytes = _file.readSync(length);
      return bytes.length == length ? bytes : null;
    }
    await _file.setPosition(offset);
    final bytes = await _file.read(length);
    return bytes.length == length ? bytes : null;
  }

  Future<Uint8List> _readRange(int offset, int length) async {
    if (length <= 0) return Uint8List(0);
    if (_blockingIo) {
      _file.setPositionSync(offset);
      return _file.readSync(length);
    }
    await _file.setPosition(offset);
    return _file.read(length);
  }

  static SidxVolumeScanFacts _factsFor(
    SidxScanVolume volume,
    QueryPattern pattern,
  ) {
    final tally = countNormMatches(volume.bytes, pattern);
    if (tally.count == 0) {
      return const SidxVolumeScanFacts(matches: 0);
    }
    return SidxVolumeScanFacts(
      matches: tally.count,
      linehead: tally.firstStart < 0
          ? ''
          : volume.lineheadAt(tally.firstStart) ?? '',
      title: volume.title,
    );
  }

  Future<void> close() async {
    try {
      await _file.close();
    } catch (_) {
      // 已經關掉或檔案被刪都不影響結果。
    }
  }

  void closeSync() {
    try {
      _file.closeSync();
    } catch (_) {
      // 同上。
    }
  }
}

/// 一段的追加寫入器；持有段鎖直到 [close]。
///
/// blob 立即寫入，meta 先緩衝到 [close] 再一次寫完：中途斷電最多留下
/// 沒有 meta 的 blob，下一輪掃描會把它當成缺索引重建，不會讀到半截資料。
class SidxSegmentWriter {
  SidxSegmentWriter._(
    this._store,
    this.segmentId,
    this._lock,
    this._blob,
    this._meta,
  );

  final SidxSegmentStore _store;
  final int segmentId;
  final File _lock;
  final RandomAccessFile _blob;
  final RandomAccessFile _meta;
  final BytesBuilder _pendingMeta = BytesBuilder(copy: false);
  bool _closed = false;

  Future<SidxSegmentEntry?> append(SidxVolume volume) async {
    if (_closed) return null;
    try {
      final bytes = encodeSidx(volume);
      final offset = await _blob.length();
      await _blob.writeFrom(bytes);
      final entry = SidxSegmentEntry(
        work: volume.work,
        juan: volume.juan,
        sourceStamp: volume.sourceStamp,
        offset: offset,
        byteLength: bytes.length,
        charSetBytes: encodeRuneSet(volume.charSet),
      );
      _pendingMeta.add(encodeSidxSegmentMetaRecord(entry));
      return entry;
    } catch (_) {
      return null;
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      // 先讓 blob 落盤，再寫指向它的 meta：反過來的話崩潰會留下
      // 「有清單、沒有正文」的記錄。
      await _blob.flush();
      if (_pendingMeta.isNotEmpty) {
        await _meta.writeFrom(_pendingMeta.takeBytes());
        await _meta.flush();
      }
    } catch (_) {
      // 寫入失敗時索引留在舊狀態，下次掃描重建。
    } finally {
      try {
        await _blob.close();
      } catch (_) {}
      try {
        await _meta.close();
      } catch (_) {}
      _store._invalidateSegment(segmentId);
      await _store._releaseLock(_lock);
    }
  }
}

var scriptureSidxSegmentStore = SidxSegmentStore();

/// 把一段的 meta 清單編碼成追加式記錄。
Uint8List encodeSidxSegmentMetaRecord(SidxSegmentEntry entry) {
  final work = utf8.encode(entry.work);
  final juan = utf8.encode(entry.juan);
  final charset = entry.charSetBytes;
  final total =
      _metaRecordFixedSize + work.length + juan.length + charset.length + 4;
  final out = Uint8List(total);
  _writeMagic(out, 0, _metaRecordMagic);
  ByteData.sublistView(out, 0, _metaRecordFixedSize)
    ..setUint16(4, work.length, _endian)
    ..setUint16(6, juan.length, _endian)
    ..setUint32(8, entry.sourceStamp, _endian)
    ..setUint32(12, entry.offset, _endian)
    ..setUint32(16, entry.byteLength, _endian)
    ..setUint32(20, charset.length, _endian);
  var cursor = _metaRecordFixedSize;
  out.setRange(cursor, cursor + work.length, work);
  cursor += work.length;
  out.setRange(cursor, cursor + juan.length, juan);
  cursor += juan.length;
  out.setRange(cursor, cursor + charset.length, charset);
  cursor += charset.length;
  ByteData.sublistView(
    out,
    cursor,
    cursor + 4,
  ).setUint32(0, crc32(out, 0, cursor), _endian);
  return out;
}

Uint8List encodeSidxSegmentMetaHeader() {
  final out = Uint8List(_metaHeaderSize);
  _writeMagic(out, 0, _metaHeaderMagic);
  ByteData.sublistView(out, 0, _metaHeaderSize)
    ..setUint16(4, 1, _endian)
    ..setUint16(6, sidxFormatVersion, _endian)
    ..setUint16(8, sidxNormVersion, _endian);
  return out;
}

bool isValidSidxSegmentMetaHeader(Uint8List bytes) {
  if (bytes.length < _metaHeaderSize) return false;
  for (var index = 0; index < _metaHeaderMagic.length; index++) {
    if (bytes[index] != _metaHeaderMagic[index]) return false;
  }
  final header = ByteData.sublistView(bytes, 0, _metaHeaderSize);
  if (header.getUint16(4, _endian) != 1) return false;
  if (header.getUint16(6, _endian) != sidxFormatVersion) return false;
  if (header.getUint16(8, _endian) != sidxNormVersion) return false;
  return true;
}

/// 解析追加式清單；尾部半截記錄直接忽略。
SidxSegmentMeta? decodeSidxSegmentMeta(int segmentId, Uint8List bytes) {
  if (!isValidSidxSegmentMetaHeader(bytes)) return null;
  final entries = <String, SidxSegmentEntry>{};
  var cursor = _metaHeaderSize;
  while (cursor + _metaRecordFixedSize + 4 <= bytes.length) {
    final start = cursor;
    for (var index = 0; index < _metaRecordMagic.length; index++) {
      if (bytes[start + index] != _metaRecordMagic[index]) return null;
    }
    final record = ByteData.sublistView(
      bytes,
      start,
      start + _metaRecordFixedSize,
    );
    final workLength = record.getUint16(4, _endian);
    final juanLength = record.getUint16(6, _endian);
    final charsetLength = record.getUint32(20, _endian);
    final end =
        start +
        _metaRecordFixedSize +
        workLength +
        juanLength +
        charsetLength +
        4;
    if (end > bytes.length) break;
    final crcOffset = end - 4;
    if (ByteData.sublistView(bytes, crcOffset, end).getUint32(0, _endian) !=
        crc32(bytes, start, crcOffset)) {
      break;
    }
    var offset = start + _metaRecordFixedSize;
    final work = utf8.decode(
      Uint8List.sublistView(bytes, offset, offset + workLength),
      allowMalformed: true,
    );
    offset += workLength;
    final juan = utf8.decode(
      Uint8List.sublistView(bytes, offset, offset + juanLength),
      allowMalformed: true,
    );
    offset += juanLength;
    // 直接指向清單位元組，不複製也不展開成 Set：2 萬卷的清單約 30 MB，
    // 展開成 Set 會多出上百 MB，且每次重讀都要重新配置。
    final charSetBytes = Uint8List.sublistView(
      bytes,
      offset,
      offset + charsetLength,
    );
    final entry = SidxSegmentEntry(
      work: work,
      juan: juan,
      sourceStamp: record.getUint32(8, _endian),
      offset: record.getUint32(12, _endian),
      byteLength: record.getUint32(16, _endian),
      charSetBytes: charSetBytes,
    );
    entries[entry.key] = entry;
    cursor = end;
  }
  return SidxSegmentMeta(segmentId, entries);
}

void _writeMagic(Uint8List out, int offset, List<int> magic) {
  for (var index = 0; index < magic.length; index++) {
    out[offset + index] = magic[index];
  }
}

int? _segmentIdFromPath(String path) {
  final name = path.replaceAll('\\', '/').split('/').last;
  if (!name.startsWith('seg-') || !name.endsWith('.csm')) return null;
  final digits = name.substring(4, name.length - 4);
  final id = int.tryParse(digits);
  if (id == null || id < 0 || id >= sidxSegmentCount) return null;
  return id;
}

class _MetaCacheEntry {
  const _MetaCacheEntry(
    this.meta, {
    required this.size,
    required this.modified,
  });

  final SidxSegmentMeta meta;
  final int size;
  final int modified;
}

final LinkedHashMap<String, _MetaCacheEntry> _metaCache = LinkedHashMap();
var _metaCacheBytes = 0;

/// 每個 worker 只會碰到一部分段；2 萬卷時一段清單約 120 KB，
/// 16 MB 足以讓固定分配給本 worker 的段清單全程留在記憶體。
const int _metaCacheBudgetBytes = 16 * 1024 * 1024;

final LinkedHashMap<String, SidxSegmentReader> _readerCache = LinkedHashMap();

/// 2 核裝置上每個 worker 會分到 128 段，留一點餘裕避免同一次掃描內重開。
const int _readerCacheLimit = 160;

class _TitleCacheEntry {
  const _TitleCacheEntry(this.stamp, this.offset, this.title);

  final int stamp;
  final int offset;
  final String title;
}

/// 倒排命中卷的標題快取：一輪常用字約七千卷，8192 條足以涵蓋，
/// 每個字串幾十 Byte，常駐池跨查詢重用時不必重讀標頭與標題欄。
final LinkedHashMap<String, _TitleCacheEntry> _titleCache = LinkedHashMap();
const int _titleCacheLimit = 8192;

/// 診斷計數：倒排命中後補標題的讀取次數與位元組數。
int debugSidxTitleReads = 0;
int debugSidxTitleBytes = 0;

class _PostingsCacheEntry {
  const _PostingsCacheEntry(
    this.postings, {
    required this.size,
    required this.modified,
  });

  final SidxPostings postings;
  final int size;
  final int modified;
}

final LinkedHashMap<String, _PostingsCacheEntry> _postingsCache =
    LinkedHashMap();

/// 倒排也占檔案控制代碼；同一個 worker 一次查詢只會碰到自己那一批段，
/// 快取 64 段就足以跨塊重用，不必和段正文的 160 個名額疊上去。
const int _postingsCacheLimit = 64;

void _invalidatePostings(int id) {
  final stem = _segmentFileStem(id);
  final removed = _postingsCache.keys
      .where((path) => path.endsWith('$stem.cpi'))
      .toList();
  for (final path in removed) {
    _postingsCache.remove(path)?.postings.close();
  }
}

SidxSegmentReader? _rememberReader(String path) {
  final cached = _readerCache.remove(path);
  if (cached == null) return null;
  _readerCache[path] = cached;
  return cached;
}

void clearSidxSegmentCaches() {
  for (final reader in _readerCache.values) {
    reader.closeSync();
  }
  _readerCache.clear();
  for (final entry in _postingsCache.values) {
    entry.postings.close();
  }
  _postingsCache.clear();
  _metaCache.clear();
  _metaCacheBytes = 0;
  _titleCache.clear();
  SidxSegmentReader._scanScratch = null;
}

/// 掃描收尾用：只關掉段正文的控制代碼、丟掉掃描緩衝。
///
/// 清單、倒排、標題都快取都帶檔案的 size+mtime（或戳記）驗證，檔案被重建後
/// 下一次讀到會自己重讀，留著跨查詢重用是安全的；每輪清空再重讀一輪
/// （清單 5MB/worker、倒排句柄重開）才是收尾後 RSS 仍往上爬的主因。
void trimSidxScanState() {
  for (final reader in _readerCache.values) {
    reader.closeSync();
  }
  _readerCache.clear();
  SidxSegmentReader._scanScratch = null;
}

/// 診斷用：目前 isolate 累積的讀取量與快取實際佔用。
///
/// 掃描命令前後各取一次相減，就能把 worker 的 I/O 與快取歸因到單次查詢，
/// 而不是只從整程 RSS 猜。
({
  int rangeReads,
  int rangeBytes,
  int bodyReads,
  int bodyBytes,
  int metaBytes,
  int scratchBytes,
  int readers,
  int postingsGroups,
  int postingsVolumes,
  int postingsBytes,
  int postingsBuilds,
  int titleReads,
  int titleBytes,
})
debugSidxScanStats() => (
  rangeReads: debugSidxRangeReads,
  rangeBytes: debugSidxRangeBytes,
  bodyReads: debugSidxBodyReads,
  bodyBytes: debugSidxBodyBytes,
  metaBytes: _metaCacheBytes,
  scratchBytes: SidxSegmentReader._scanScratch?.length ?? 0,
  readers: _readerCache.length,
  postingsGroups: debugSidxPostingsGroups,
  postingsVolumes: debugSidxPostingsVolumes,
  postingsBytes: debugSidxPostingsReadBytes,
  postingsBuilds: debugSidxPostingsBuilds,
  titleReads: debugSidxTitleReads,
  titleBytes: debugSidxTitleBytes,
);
