import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'sidx_norm.dart';
import 'sidx_segment.dart';

/// 段級倒排（`.cpi`）：字 → 這一卷出現的每個位移。
///
/// 單字與詞組查詢都不必把整段正文讀出來（全藏約 0.8GB／次）：單字只讀
/// 「卷、次數、第一處」的摘要；詞組才需要完整位置清單，用各槽位候選字的
/// 位置做相鄰性驗證——正規化正文是連續位元組，槽位之間的間隔就是前一個字
/// 的 UTF-8 寬度，所以只要「某個候選字是否從這個位移開始」的成員查詢，
/// 不必讀正文。
///
/// 檔案佈局（little endian）：
/// - 32 B 標頭：magic、version、segmentId、卷數、字數、三段偏移；
/// - 卷目錄：`[keyLen u8][work:juan][sourceStamp u32]`，順序即 postings 的卷序號；
/// - 字目錄：固定 16 B `[rune u32][offset u32][byteLength u32][count u32]`，按 rune 排序；
/// - postings：每字一段，先摘要再位置：
///   `[summaryByteLength u32][summary][positions]`。
///   摘要逐卷 `[volDelta varint][posCount varint][firstPos varint]`，卷序號遞增
///   所以只存差值；位置段逐卷 `[posDelta varint…]`（略過第一處）。位置是
///   正規化正文的位元組位移，同字嚴格遞增。
///
/// 摘要與位置分開存：常用字一輪會命中上萬卷、幾百萬處，單字查詢只讀摘要，
/// 不必把整個位置段（可能好幾 MB）讀進來再走一遍。
///
/// 位置佔用約為正文的三分之二（一處平均 1～2 Byte），全藏約 0.5GB。
/// `.cpi` 是可重建的派生檔：任何一筆卷戳記對不上，掃描就退回舊路徑；
/// 段清單的卷數變了，下一次查詢會整段重建；檔案結構壞掉則本輪整段改成
/// 逐卷掃描，不在殘缺的索引上給出「沒命中」。
class SidxPostings {
  SidxPostings._({
    required this.segmentId,
    required this.volumeKeys,
    required this.volumeStamps,
    required RandomAccessFile? file,
    required Uint8List? bytes,
    required int charDirOffset,
    required int charCount,
    required int postingsOffset,
  }) : _file = file,
       _bytes = bytes,
       _charDirOffset = charDirOffset,
       _charCount = charCount,
       _postingsOffset = postingsOffset;

  static const int magic = 0x58504953; // "SPIX"
  // v2: postings 由「次數 + 第一處」改成完整位置清單，詞組查詢也能走倒排。
  // v3: 每字再拆成摘要段與位置段，單字查詢只讀摘要。
  static const int version = 3;
  static const int _headerSize = 32;
  static const int _charRecordSize = 16;

  final int segmentId;
  final List<String> volumeKeys;
  final List<int> volumeStamps;
  final RandomAccessFile? _file;
  final Uint8List? _bytes;
  final int _charDirOffset;
  final int _charCount;

  /// 字目錄裡的位移是相對 postings 段起點，讀取時才換成檔內絕對位置。
  final int _postingsOffset;

  int get volumeCount => volumeKeys.length;

  late final Map<String, int> _ordinalByKey = {
    for (var index = 0; index < volumeKeys.length; index++)
      volumeKeys[index]: index,
  };

  int? ordinalFor(String key) => _ordinalByKey[key];

  int? stampFor(String key) {
    final ordinal = _ordinalByKey[key];
    return ordinal == null ? null : volumeStamps[ordinal];
  }

  /// 這一卷是否真的在這份倒排裡、且戳記與段清單一致。
  ///
  /// 只有兩者都成立時，「postings 沒查到」才可以當成「這卷沒有命中」；
  /// 否則呼叫端要退回逐卷掃描。
  bool covers(String key, int sourceStamp) => stampFor(key) == sourceStamp;

  static SidxPostings? openSync(RandomAccessFile file) {
    try {
      file.setPositionSync(0);
      final header = file.readSync(_headerSize);
      final parsed = _parseHeader(Uint8List.fromList(header));
      if (parsed == null) return null;
      final volumeDir = _readVolumeDir(parsed, (offset, length) {
        file.setPositionSync(offset);
        return file.readSync(length);
      });
      if (volumeDir == null) return null;
      return SidxPostings._(
        segmentId: parsed.segmentId,
        volumeKeys: volumeDir.keys,
        volumeStamps: volumeDir.stamps,
        file: file,
        bytes: null,
        charDirOffset: parsed.charDirOffset,
        charCount: parsed.charCount,
        postingsOffset: parsed.postingsOffset,
      );
    } catch (_) {
      return null;
    }
  }

  static SidxPostings? decode(Uint8List bytes) {
    final parsed = _parseHeader(bytes);
    if (parsed == null) return null;
    final volumeDir = _readVolumeDir(
      parsed,
      (offset, length) => Uint8List.sublistView(bytes, offset, offset + length),
    );
    if (volumeDir == null) return null;
    return SidxPostings._(
      segmentId: parsed.segmentId,
      volumeKeys: volumeDir.keys,
      volumeStamps: volumeDir.stamps,
      file: null,
      bytes: bytes,
      charDirOffset: parsed.charDirOffset,
      charCount: parsed.charCount,
      postingsOffset: parsed.postingsOffset,
    );
  }

  void close() {
    try {
      _file?.closeSync();
    } catch (_) {
      // 已經關掉或檔案被刪都不影響結果。
    }
  }

  /// 查這幾個候選字在段內各卷的命中總數與第一處位移。
  ///
  /// 只讀每字的摘要段，位置段完全不碰。回傳只含真的有命中的卷；同一個 key
  /// 的候選字次數相加。第一處沿用 `countNormMatches` 的口徑：按候選順序，
  /// 取第一個有命中的候選字的最早位移，而不是跨候選取全域最小值。
  ///
  /// 回傳 null 代表倒排結構壞掉：呼叫端必須整段退回逐卷掃描，不能把
  /// 「讀不到」當成「沒命中」。
  Map<String, SidxPostingsHit>? collect(Iterable<int> runes) {
    final result = <String, SidxPostingsHit>{};
    final seen = <int>{};
    for (final rune in runes) {
      if (!seen.add(rune)) continue;
      final record = _findChar(rune);
      if (record == null || record.count == 0) continue;
      final summary = _readSummary(record);
      if (summary == null) return null;
      var cursor = 0;
      var ordinal = -1;
      for (var index = 0; index < record.count; index++) {
        final delta = _readVarintStrict(summary, cursor);
        if (delta == null) return null;
        cursor += delta.length;
        final count = _readVarintStrict(summary, cursor);
        if (count == null) return null;
        cursor += count.length;
        final firstOffset = _readVarintStrict(summary, cursor);
        if (firstOffset == null) return null;
        cursor += firstOffset.length;
        if (delta.value < 1 || count.value <= 0) return null;
        ordinal += delta.value;
        if (ordinal >= volumeKeys.length) return null;
        final key = volumeKeys[ordinal];
        final existing = result[key];
        if (existing == null) {
          result[key] = SidxPostingsHit(
            count: count.value,
            firstOffset: firstOffset.value,
          );
        } else {
          result[key] = SidxPostingsHit(
            count: existing.count + count.value,
            firstOffset: existing.firstOffset,
          );
        }
      }
      if (cursor != summary.length) return null;
    }
    return result;
  }

  /// 詞組查詢：用各槽位候選字的位置清單驗證相鄰性。
  ///
  /// 錨點與候選順序跟 `scanNormSpans` 一致：錨定槽位的每個候選字逐位移
  /// 嘗試，先向左、再向右，每一步只查「下一個槽位的某個候選字是否正好從
  /// 這個位元組開始」。重疊命中與多候補語義因此與正文掃描完全相同。
  ///
  /// 回傳 null 代表倒排結構壞掉，呼叫端整段退回逐卷掃描。
  Map<String, SidxPostingsHit>? collectPhrase(QueryPattern pattern) {
    final result = <String, SidxPostingsHit>{};
    if (pattern.isBlank) return result;
    final cache = <int, _RunePositionsOutcome>{};
    _RunePositionsOutcome positionsFor(int rune) =>
        cache.putIfAbsent(rune, () => _positionsFor(rune));
    final slots = <List<_RunePositionsOutcome>>[
      for (final slot in pattern.slots)
        [for (final rune in slot) positionsFor(rune)],
    ];
    for (final slot in slots) {
      for (final outcome in slot) {
        if (outcome.isCorrupt) return null;
      }
    }
    final anchor = pattern.anchorSlot;
    final anchorRunes = pattern.slots[anchor];
    for (var candidate = 0; candidate < anchorRunes.length; candidate++) {
      final anchorPositions = slots[anchor][candidate].positions;
      if (anchorPositions == null) continue;
      final anchorWidth = utf8ByteLength(anchorRunes[candidate]);
      for (var ordinal = 0; ordinal < volumeKeys.length; ordinal++) {
        final anchorLength = anchorPositions.lengths[ordinal];
        if (anchorLength == 0) continue;
        final key = volumeKeys[ordinal];
        final anchorStart = anchorPositions.starts[ordinal];
        var count = 0;
        var first = -1;
        for (var index = 0; index < anchorLength; index++) {
          final position = anchorPositions.positions[anchorStart + index];
          var left = position;
          var matched = true;
          for (var slot = anchor - 1; slot >= 0 && matched; slot--) {
            final runes = pattern.slots[slot];
            matched = false;
            for (var runeIndex = 0; runeIndex < runes.length; runeIndex++) {
              final start = left - utf8ByteLength(runes[runeIndex]);
              if (start < 0) continue;
              final positions = slots[slot][runeIndex].positions;
              if (positions != null &&
                  _containsPosition(positions, ordinal, start)) {
                left = start;
                matched = true;
                break;
              }
            }
          }
          if (!matched) continue;
          var right = position + anchorWidth;
          for (
            var slot = anchor + 1;
            slot < pattern.slots.length && matched;
            slot++
          ) {
            final runes = pattern.slots[slot];
            matched = false;
            for (var runeIndex = 0; runeIndex < runes.length; runeIndex++) {
              final positions = slots[slot][runeIndex].positions;
              if (positions != null &&
                  _containsPosition(positions, ordinal, right)) {
                right += utf8ByteLength(runes[runeIndex]);
                matched = true;
                break;
              }
            }
          }
          if (!matched) continue;
          count += 1;
          if (first < 0) first = left;
        }
        if (count == 0) continue;
        final existing = result[key];
        if (existing == null) {
          result[key] = SidxPostingsHit(count: count, firstOffset: first);
        } else {
          result[key] = SidxPostingsHit(
            count: existing.count + count,
            firstOffset: existing.firstOffset,
          );
        }
      }
    }
    return result;
  }

  /// 讀整段（摘要 + 位置）並攤平成一塊位置陣列；卷不存在就是沒命中。
  _RunePositionsOutcome _positionsFor(int rune) {
    final record = _findChar(rune);
    if (record == null || record.count == 0) {
      return _RunePositionsOutcome.missing;
    }
    if (record.byteLength < 4) return _RunePositionsOutcome.corrupt;
    final block = _readAt(_postingsOffset + record.offset, record.byteLength);
    if (block.length != record.byteLength) {
      return _RunePositionsOutcome.corrupt;
    }
    final summaryLength = ByteData.sublistView(
      block,
      0,
      4,
    ).getUint32(0, Endian.little);
    if (summaryLength == 0 || summaryLength > block.length - 4) {
      return _RunePositionsOutcome.corrupt;
    }
    final summary = Uint8List.sublistView(block, 4, 4 + summaryLength);
    final ordinals = <int>[];
    final counts = <int>[];
    final firsts = <int>[];
    var total = 0;
    var cursor = 0;
    var ordinal = -1;
    for (var index = 0; index < record.count; index++) {
      final delta = _readVarintStrict(summary, cursor);
      if (delta == null) return _RunePositionsOutcome.corrupt;
      cursor += delta.length;
      final count = _readVarintStrict(summary, cursor);
      if (count == null) return _RunePositionsOutcome.corrupt;
      cursor += count.length;
      final first = _readVarintStrict(summary, cursor);
      if (first == null) return _RunePositionsOutcome.corrupt;
      cursor += first.length;
      if (delta.value < 1 || count.value <= 0) {
        return _RunePositionsOutcome.corrupt;
      }
      ordinal += delta.value;
      if (ordinal >= volumeKeys.length) {
        return _RunePositionsOutcome.corrupt;
      }
      ordinals.add(ordinal);
      counts.add(count.value);
      firsts.add(first.value);
      total += count.value;
      // 每個位置至少要一個位元組（第一處的位移在摘要裡），
      // 超過「整段長度 + 卷數」一定是壞檔，也避免先配置一大塊記憶體才
      // 發現讀不完。
      if (total > block.length + record.count) {
        return _RunePositionsOutcome.corrupt;
      }
    }
    if (cursor != summary.length) return _RunePositionsOutcome.corrupt;
    final positions = Uint32List(total);
    final starts = Uint32List(volumeKeys.length);
    final lengths = Uint32List(volumeKeys.length);
    var write = 0;
    var positionCursor = 4 + summaryLength;
    for (var index = 0; index < ordinals.length; index++) {
      final ordinalIndex = ordinals[index];
      final count = counts[index];
      starts[ordinalIndex] = write;
      lengths[ordinalIndex] = count;
      var value = firsts[index];
      positions[write++] = value;
      for (var position = 1; position < count; position++) {
        final step = _readVarintStrict(block, positionCursor);
        if (step == null) return _RunePositionsOutcome.corrupt;
        positionCursor += step.length;
        value += step.value;
        positions[write++] = value;
      }
    }
    if (positionCursor != block.length) {
      return _RunePositionsOutcome.corrupt;
    }
    return _RunePositionsOutcome.found(
      _RunePositions(positions, starts, lengths),
    );
  }

  /// 只讀一個字的摘要段；結構不對回傳 null。
  Uint8List? _readSummary(_CharRecord record) {
    if (record.byteLength < 4) return null;
    final lengthBytes = _readAt(_postingsOffset + record.offset, 4);
    if (lengthBytes.length != 4) return null;
    final summaryLength = ByteData.sublistView(
      lengthBytes,
    ).getUint32(0, Endian.little);
    if (summaryLength == 0 || summaryLength > record.byteLength - 4) {
      return null;
    }
    final summary = _readAt(_postingsOffset + record.offset + 4, summaryLength);
    if (summary.length != summaryLength) return null;
    return summary;
  }

  static bool _containsPosition(
    _RunePositions positions,
    int ordinal,
    int target,
  ) {
    final length = positions.lengths[ordinal];
    if (length == 0) return false;
    final start = positions.starts[ordinal];
    var low = start;
    var high = start + length - 1;
    final flat = positions.positions;
    while (low <= high) {
      final middle = (low + high) >> 1;
      final value = flat[middle];
      if (value == target) return true;
      if (value < target) {
        low = middle + 1;
      } else {
        high = middle - 1;
      }
    }
    return false;
  }

  _CharRecord? _findChar(int rune) {
    var low = 0;
    var high = _charCount - 1;
    final record = Uint8List(_charRecordSize);
    while (low <= high) {
      final middle = (low + high) >> 1;
      final bytes = _readAt(
        _charDirOffset + middle * _charRecordSize,
        _charRecordSize,
      );
      if (bytes.length != _charRecordSize) return null;
      record.setAll(0, bytes);
      final data = ByteData.sublistView(record);
      final value = data.getUint32(0, Endian.little);
      if (value == rune) {
        return _CharRecord(
          offset: data.getUint32(4, Endian.little),
          byteLength: data.getUint32(8, Endian.little),
          count: data.getUint32(12, Endian.little),
        );
      }
      if (value < rune) {
        low = middle + 1;
      } else {
        high = middle - 1;
      }
    }
    return null;
  }

  Uint8List _readAt(int offset, int length) {
    final bytes = _bytes;
    if (bytes != null) {
      if (offset < 0 || offset + length > bytes.length) return Uint8List(0);
      return Uint8List.sublistView(bytes, offset, offset + length);
    }
    final file = _file;
    if (file == null) return Uint8List(0);
    try {
      file.setPositionSync(offset);
      final read = file.readSync(length);
      debugSidxPostingsReadBytes += read.length;
      return read;
    } catch (_) {
      return Uint8List(0);
    }
  }

  static _PostingsHeader? _parseHeader(Uint8List bytes) {
    if (bytes.length < _headerSize) return null;
    final data = ByteData.sublistView(bytes);
    if (data.getUint32(0, Endian.little) != magic) return null;
    if (data.getUint16(4, Endian.little) != version) return null;
    final volumeDirOffset = data.getUint32(20, Endian.little);
    final charDirOffset = data.getUint32(24, Endian.little);
    final postingsOffset = data.getUint32(28, Endian.little);
    if (volumeDirOffset < _headerSize ||
        charDirOffset < volumeDirOffset ||
        postingsOffset < charDirOffset) {
      return null;
    }
    return _PostingsHeader(
      segmentId: data.getUint32(8, Endian.little),
      volumeCount: data.getUint32(12, Endian.little),
      charCount: data.getUint32(16, Endian.little),
      volumeDirOffset: volumeDirOffset,
      charDirOffset: charDirOffset,
      postingsOffset: postingsOffset,
    );
  }

  static ({List<String> keys, List<int> stamps})? _readVolumeDir(
    _PostingsHeader header,
    Uint8List Function(int offset, int length) readAt,
  ) {
    if (header.volumeDirOffset < _headerSize ||
        header.charDirOffset < header.volumeDirOffset) {
      return null;
    }
    final bytes = readAt(
      header.volumeDirOffset,
      header.charDirOffset - header.volumeDirOffset,
    );
    final keys = <String>[];
    final stamps = <int>[];
    var cursor = 0;
    for (var index = 0; index < header.volumeCount; index++) {
      if (cursor >= bytes.length) return null;
      final length = bytes[cursor++];
      if (cursor + length + 4 > bytes.length) return null;
      keys.add(
        String.fromCharCodes(
          Uint8List.sublistView(bytes, cursor, cursor + length),
        ),
      );
      cursor += length;
      final data = ByteData.sublistView(bytes, cursor, cursor + 4);
      stamps.add(data.getUint32(0, Endian.little));
      cursor += 4;
    }
    return (keys: keys, stamps: stamps);
  }
}

class SidxPostingsHit {
  const SidxPostingsHit({required this.count, required this.firstOffset});

  final int count;
  final int firstOffset;
}

class _PostingsHeader {
  const _PostingsHeader({
    required this.segmentId,
    required this.volumeCount,
    required this.charCount,
    required this.volumeDirOffset,
    required this.charDirOffset,
    required this.postingsOffset,
  });

  final int segmentId;
  final int volumeCount;
  final int charCount;
  final int volumeDirOffset;
  final int charDirOffset;
  final int postingsOffset;
}

class _CharRecord {
  const _CharRecord({
    required this.offset,
    required this.byteLength,
    required this.count,
  });

  final int offset;
  final int byteLength;
  final int count;
}

/// 一個字在段內的位置：所有卷攤平成一塊，`starts/lengths` 以卷序號定位。
///
/// 逐卷各配一個 `Uint32List` 會讓常用字一輪產生上萬個小物件；攤平後配置
/// 次數等於「查詢字數 × 段數」，GC 壓力小一個量級。
class _RunePositions {
  const _RunePositions(this.positions, this.starts, this.lengths);

  final Uint32List positions;
  final Uint32List starts;
  final Uint32List lengths;
}

class _RunePositionsOutcome {
  const _RunePositionsOutcome._(this.positions, this.isCorrupt);

  static const _RunePositionsOutcome missing = _RunePositionsOutcome._(
    null,
    false,
  );
  static const _RunePositionsOutcome corrupt = _RunePositionsOutcome._(
    null,
    true,
  );

  factory _RunePositionsOutcome.found(_RunePositions positions) =>
      _RunePositionsOutcome._(positions, false);

  final _RunePositions? positions;
  final bool isCorrupt;
}

/// 邊讀邊寫的倒排建置器：每讀完一卷就把它壓成 varint 追加進各字緩衝，
/// 不再保留整段的「卷 → 位置」對映。
///
/// 以前整段所有卷的位置陣列（每個位置 4 Byte）同時活著，加上輸出緩衝，
/// 建一段的峰值是正文的好幾倍；改成逐卷串流後峰值只剩壓縮後的摘要＋位置
/// 段與最終檔案。
class SidxPostingsBuilder {
  SidxPostingsBuilder({required this.segmentId});

  final int segmentId;
  final List<String> _keys = <String>[];
  final List<int> _stamps = <int>[];
  final Map<int, _RuneSink> _sinks = <int, _RuneSink>{};

  int get volumeCount => _keys.length;

  /// 追加一卷；[positions] 必須是這卷在正規化正文裡的完整位置清單。
  /// 回傳 false 代表 key 過長（不該發生），整段不要寫入半套索引。
  bool addVolume({
    required String key,
    required int stamp,
    required Map<int, Int32List> positions,
  }) {
    if (key.codeUnits.length > 255) return false;
    final ordinal = _keys.length;
    _keys.add(key);
    _stamps.add(stamp);
    for (final entry in positions.entries) {
      final values = entry.value;
      if (values.isEmpty) continue;
      (_sinks[entry.key] ??= _RuneSink()).addVolume(ordinal, values);
    }
    return true;
  }

  /// 組出完整 `.cpi`；沒有卷或 key 過長時回傳 null。
  Uint8List? finish() {
    if (_keys.isEmpty) return null;
    final volumeDir = BytesBuilder(copy: false);
    for (var index = 0; index < _keys.length; index++) {
      final encoded = _keys[index].codeUnits;
      if (encoded.length > 255) return null;
      volumeDir.addByte(encoded.length);
      volumeDir.add(encoded);
      volumeDir.add(_u32(_stamps[index]));
    }
    final volumeDirBytes = volumeDir.takeBytes();

    final runes = _sinks.keys.toList()..sort();
    final charDirBytes = Uint8List(runes.length * 16);
    final charData = ByteData.sublistView(charDirBytes);
    var postingOffset = 0;
    for (var index = 0; index < runes.length; index++) {
      final sink = _sinks[runes[index]]!;
      final blockLength = 4 + sink.summary.length + sink.positions.length;
      charData
        ..setUint32(index * 16, runes[index], Endian.little)
        ..setUint32(index * 16 + 4, postingOffset, Endian.little)
        ..setUint32(index * 16 + 8, blockLength, Endian.little)
        ..setUint32(index * 16 + 12, sink.count, Endian.little);
      postingOffset += blockLength;
    }

    const headerSize = 32;
    final charDirOffset = headerSize + volumeDirBytes.length;
    final postingsOffset = charDirOffset + charDirBytes.length;
    final out = Uint8List(postingsOffset + postingOffset);
    final data = ByteData.sublistView(out);
    data
      ..setUint32(0, SidxPostings.magic, Endian.little)
      ..setUint16(4, SidxPostings.version, Endian.little)
      ..setUint32(8, segmentId, Endian.little)
      ..setUint32(12, _keys.length, Endian.little)
      ..setUint32(16, runes.length, Endian.little)
      ..setUint32(20, headerSize, Endian.little)
      ..setUint32(24, charDirOffset, Endian.little)
      ..setUint32(28, postingsOffset, Endian.little);
    out
      ..setRange(headerSize, charDirOffset, volumeDirBytes)
      ..setRange(charDirOffset, postingsOffset, charDirBytes);
    var cursor = postingsOffset;
    for (final rune in runes) {
      final sink = _sinks[rune]!;
      final summaryLength = sink.summary.length;
      data.setUint32(cursor, summaryLength, Endian.little);
      cursor += 4;
      out.setRange(cursor, cursor + summaryLength, sink.summary.view());
      cursor += summaryLength;
      final positionsLength = sink.positions.length;
      if (positionsLength > 0) {
        out.setRange(cursor, cursor + positionsLength, sink.positions.view());
        cursor += positionsLength;
      }
    }
    return out;
  }
}

class _RuneSink {
  final _ByteSink summary = _ByteSink();
  final _ByteSink positions = _ByteSink();
  int _previousOrdinal = -1;
  int count = 0;

  void addVolume(int ordinal, Int32List values) {
    summary.writeVarint(ordinal - _previousOrdinal);
    summary.writeVarint(values.length);
    summary.writeVarint(values[0]);
    var previous = values[0];
    for (var index = 1; index < values.length; index++) {
      final value = values[index];
      positions.writeVarint(value - previous);
      previous = value;
    }
    _previousOrdinal = ordinal;
    count += 1;
  }
}

/// 可增長的位元組緩衝；逐位元組寫入，避免每卷一塊小物件。
class _ByteSink {
  Uint8List _buffer = Uint8List(64);
  int _length = 0;

  int get length => _length;

  void writeVarint(int value) {
    var remaining = value;
    while (remaining >= 0x80) {
      _writeByte((remaining & 0x7F) | 0x80);
      remaining >>= 7;
    }
    _writeByte(remaining);
  }

  void _writeByte(int byte) {
    if (_length == _buffer.length) {
      final grown = Uint8List(_buffer.length * 2);
      grown.setRange(0, _length, _buffer);
      _buffer = grown;
    }
    _buffer[_length++] = byte;
  }

  Uint8List view() => Uint8List.sublistView(_buffer, 0, _length);
}

/// 把一段所有卷的「字 → 位置清單」編成 `.cpi`。
///
/// [positionsByVolume] 與 [keys]/[stamps] 同序；位置是正規化正文的位元組
/// 位移。有卷缺資料時回傳 null，讓查詢退回舊路徑。
Uint8List? encodeSidxPostings({
  required int segmentId,
  required List<String> keys,
  required List<int> stamps,
  required List<Map<int, Int32List>?> positionsByVolume,
}) {
  if (keys.length != stamps.length) return null;
  if (keys.length != positionsByVolume.length) return null;
  final builder = SidxPostingsBuilder(segmentId: segmentId);
  for (var index = 0; index < keys.length; index++) {
    final positions = positionsByVolume[index];
    if (positions == null) return null;
    if (!builder.addVolume(
      key: keys[index],
      stamp: stamps[index],
      positions: positions,
    )) {
      return null;
    }
  }
  return builder.finish();
}

/// 掃一遍正規化正文，收集每個字的位元組位移。
///
/// 遇到非法的 UTF-8 直接回傳 null（整段退回舊路徑），不在索引裡猜。
Map<int, Int32List>? collectRunePositions(Uint8List text) {
  final positions = <int, List<int>>{};
  var index = 0;
  while (index < text.length) {
    final byte = text[index];
    int rune;
    int width;
    if (byte < 0x80) {
      rune = byte;
      width = 1;
    } else if (byte < 0xC0) {
      return null;
    } else if (byte < 0xE0) {
      if (index + 1 >= text.length) return null;
      rune = ((byte & 0x1F) << 6) | (text[index + 1] & 0x3F);
      width = 2;
      if ((text[index + 1] & 0xC0) != 0x80) return null;
    } else if (byte < 0xF0) {
      if (index + 2 >= text.length) return null;
      if ((text[index + 1] & 0xC0) != 0x80 ||
          (text[index + 2] & 0xC0) != 0x80) {
        return null;
      }
      rune =
          ((byte & 0x0F) << 12) |
          ((text[index + 1] & 0x3F) << 6) |
          (text[index + 2] & 0x3F);
      width = 3;
    } else if (byte < 0xF8) {
      if (index + 3 >= text.length) return null;
      if ((text[index + 1] & 0xC0) != 0x80 ||
          (text[index + 2] & 0xC0) != 0x80 ||
          (text[index + 3] & 0xC0) != 0x80) {
        return null;
      }
      rune =
          ((byte & 0x07) << 18) |
          ((text[index + 1] & 0x3F) << 12) |
          ((text[index + 2] & 0x3F) << 6) |
          (text[index + 3] & 0x3F);
      width = 4;
    } else {
      return null;
    }
    (positions[rune] ??= <int>[]).add(index);
    index += width;
  }
  return {
    for (final entry in positions.entries)
      entry.key: Int32List.fromList(entry.value),
  };
}

int debugSidxPostingsBuilds = 0;
int debugSidxPostingsBuildMs = 0;
int debugSidxPostingsBytes = 0;

/// 診斷：用倒排回答過的段數、卷數，以及實際向 `.cpi` 讀了多少位元組。
int debugSidxPostingsGroups = 0;
int debugSidxPostingsVolumes = 0;
int debugSidxPostingsReadBytes = 0;

/// 建一段的 postings；讀不到任何一卷就回傳 null，不寫半套索引。
Future<Uint8List?> buildSidxPostingsForSegment({
  required int segmentId,
  required SidxSegmentMeta meta,
  required SidxSegmentReader reader,
}) async {
  final started = DateTime.now();
  final builder = SidxPostingsBuilder(segmentId: segmentId);
  for (final entry in meta.entries.values) {
    final volume = await reader.readVolumeForPostings(entry);
    if (volume == null || volume.sourceStamp != entry.sourceStamp) return null;
    final collected = collectRunePositions(volume.bytes);
    if (collected == null) return null;
    if (!builder.addVolume(
      key: entry.key,
      stamp: entry.sourceStamp,
      positions: collected,
    )) {
      return null;
    }
  }
  final bytes = builder.finish();
  if (bytes != null && kDebugMode) {
    debugSidxPostingsBuilds += 1;
    debugSidxPostingsBytes += bytes.length;
    debugSidxPostingsBuildMs += DateTime.now()
        .difference(started)
        .inMilliseconds;
  }
  return bytes;
}

_ReadVarint? _readVarintStrict(Uint8List bytes, int offset) {
  if (offset < 0 || offset >= bytes.length) return null;
  var value = 0;
  var shift = 0;
  var cursor = offset;
  while (cursor < bytes.length) {
    final byte = bytes[cursor++];
    value |= (byte & 0x7F) << shift;
    if ((byte & 0x80) == 0) {
      return _ReadVarint(value, cursor - offset);
    }
    shift += 7;
    if (shift > 28) return null;
  }
  return null;
}

class _ReadVarint {
  const _ReadVarint(this.value, this.length);

  final int value;
  final int length;
}

Uint8List _u32(int value) {
  final bytes = Uint8List(4);
  ByteData.sublistView(bytes).setUint32(0, value & 0xFFFFFFFF, Endian.little);
  return bytes;
}
