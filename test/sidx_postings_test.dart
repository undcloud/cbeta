import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:xuefo/scripture/offline_scan.dart';
import 'package:xuefo/scripture/parser.dart';
import 'package:xuefo/scripture/sidx_norm.dart';
import 'package:xuefo/scripture/sidx_postings.dart';
import 'package:xuefo/scripture/sidx_segment.dart';
import 'package:xuefo/scripture/sidx_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    clearSidxSegmentCaches();
    debugSidxPostingsGroups = 0;
    debugSidxPostingsVolumes = 0;
    debugSidxPostingsReadBytes = 0;
    debugSidxPostingsBuilds = 0;
    debugSidxTitleReads = 0;
    debugSidxTitleBytes = 0;
  });

  test('位置清單與 countNormMatches 的單槽位口徑一致', () {
    for (final text in ['般若波羅蜜多', '佛說心經佛說般若', '佛佛佛佛']) {
      final bytes = Uint8List.fromList(utf8.encode(text));
      final positions = collectRunePositions(bytes);
      expect(positions, isNotNull, reason: text);
      for (final rune in text.runes) {
        final tally = countNormMatches(
          bytes,
          QueryPattern.fromSlotCandidates([
            [rune],
          ]),
        );
        final list = positions![rune] ?? const <int>[];
        expect(list.length, tally.count, reason: text);
        expect(list.isEmpty ? -1 : list.first, tally.firstStart, reason: text);
      }
    }
  });

  test('非法 UTF-8 整卷退回舊路徑，不在索引裡猜', () {
    expect(collectRunePositions(Uint8List.fromList([0xE4, 0xBD])), isNull);
    expect(collectRunePositions(Uint8List.fromList([0x80])), isNull);
    expect(collectRunePositions(Uint8List.fromList([0xFF, 0x41])), isNull);
  });

  test('倒排往返：多卷命中次數、第一處位移與卷戳記', () {
    final first = collectRunePositions(
      Uint8List.fromList(utf8.encode('般若佛般若')),
    )!;
    final second = collectRunePositions(
      Uint8List.fromList(utf8.encode('佛說般若')),
    )!;
    final bytes = encodeSidxPostings(
      segmentId: 7,
      keys: ['T0001:1', 'T0002:1'],
      stamps: [11, 22],
      positionsByVolume: [first, second],
    );
    expect(bytes, isNotNull);
    final postings = SidxPostings.decode(bytes!)!;
    expect(postings.segmentId, 7);
    expect(postings.volumeCount, 2);
    expect(postings.stampFor('T0001:1'), 11);
    expect(postings.stampFor('T0009:1'), isNull);
    expect(postings.covers('T0001:1', 11), isTrue);
    expect(postings.covers('T0001:1', 12), isFalse);

    final hits = postings.collect([0x822C])!; // 般
    expect(hits['T0001:1']!.count, 2);
    expect(hits['T0001:1']!.firstOffset, 0);
    expect(hits['T0002:1']!.count, 1);
    expect(hits['T0002:1']!.firstOffset, 6); // 佛說 = 6 bytes
    expect(postings.collect([0x9999]), isEmpty);
  });

  test('v3 摘要與位置分開：位置壞掉只影響詞組，摘要壞掉才整段退回', () {
    final positions = collectRunePositions(
      Uint8List.fromList(utf8.encode('般若般')),
    )!;
    final bytes = encodeSidxPostings(
      segmentId: 2,
      keys: ['T0001:1'],
      stamps: [5],
      positionsByVolume: [positions],
    )!;
    expect(ByteData.sublistView(bytes).getUint16(4, Endian.little), 3);
    final header = ByteData.sublistView(bytes, 0, 32);
    final charDirOffset = header.getUint32(24, Endian.little);
    final charCount = header.getUint32(16, Endian.little);
    final postingsOffset = header.getUint32(28, Endian.little);
    var blockOffset = -1;
    var blockLength = 0;
    for (var index = 0; index < charCount; index++) {
      final recordOffset = charDirOffset + index * 16;
      final record = ByteData.sublistView(
        bytes,
        recordOffset,
        recordOffset + 16,
      );
      if (record.getUint32(0, Endian.little) != 0x822C) continue;
      blockOffset = postingsOffset + record.getUint32(4, Endian.little);
      blockLength = record.getUint32(8, Endian.little);
      break;
    }
    expect(blockOffset, greaterThanOrEqualTo(0));
    final summaryLength = ByteData.sublistView(
      bytes,
      blockOffset,
      blockOffset + 4,
    ).getUint32(0, Endian.little);
    expect(summaryLength, greaterThan(0));

    // 位置段最後一個 delta 換成未結束的 varint：摘要仍完好，單字查詢
    // 照樣有答案，詞組查詢整段退回。
    final corruptedPositions = Uint8List.fromList(bytes);
    corruptedPositions[blockOffset + blockLength - 1] = 0x80;
    final postings = SidxPostings.decode(corruptedPositions)!;
    expect(postings.collect([0x822C])!['T0001:1']!.count, 2);
    expect(
      postings.collectPhrase(
        QueryPattern.fromSlotCandidates([
          [0x822C],
          [0x82E5],
        ]),
      ),
      isNull,
    );

    // 摘要本身壞掉：連單字都不能信，collect 回 null 讓呼叫端逐卷重掃。
    final corruptedSummary = Uint8List.fromList(bytes);
    corruptedSummary[blockOffset + 4] = 0x80;
    final broken = SidxPostings.decode(corruptedSummary)!;
    expect(broken.collect([0x822C]), isNull);
  });

  test('詞組倒排與 countNormMatches 的次數、第一處完全一致', () {
    final texts = [
      '佛說般若波羅蜜多心經般若波羅蜜多心經佛說般若',
      '佛佛佛佛說說佛',
      'ahahah ahaha',
      '若般波若般波',
      'a佛a佛',
      '佛a佛a',
    ];
    final patterns = <QueryPattern>[
      QueryPattern.fromSlotCandidates([
        [0x822C, 0x82E5], // 般/若
        [0x6CE2], // 波
      ]),
      QueryPattern.fromSlotCandidates([
        [0x4F5B], // 佛
        [0x4F5B],
        [0x4F5B],
      ]),
      QueryPattern.fromSlotCandidates([
        [0x61], // a
        [0x68], // h
      ]),
      QueryPattern.fromSlotCandidates([
        [0x822C],
        [0x82E5],
      ]),
      QueryPattern.fromSlotCandidates([
        [0x822C], // 般
        [0x82E5], // 若
        [0x6CE2], // 波
      ]),
      // 混用 1 Byte 與 3 Byte 字的槽位，驗證前後相鄰靠 UTF-8 寬度換算。
      QueryPattern.fromSlotCandidates([
        [0x61], // a
        [0x4F5B], // 佛
      ]),
      QueryPattern.fromSlotCandidates([
        [0x4F5B],
        [0x61],
      ]),
      QueryPattern.fromSlotCandidates([
        [0x61, 0x4F5B], // a 或 佛
        [0x61],
      ]),
    ];
    final positions = [
      for (final text in texts)
        collectRunePositions(Uint8List.fromList(utf8.encode(text)))!,
    ];
    final postings = SidxPostings.decode(
      encodeSidxPostings(
        segmentId: 3,
        keys: [for (var index = 0; index < texts.length; index++) 'T$index:1'],
        stamps: [for (var index = 0; index < texts.length; index++) index],
        positionsByVolume: positions,
      )!,
    )!;
    for (final pattern in patterns) {
      final hits = postings.collectPhrase(pattern)!;
      for (var index = 0; index < texts.length; index++) {
        final tally = countNormMatches(
          Uint8List.fromList(utf8.encode(texts[index])),
          pattern,
        );
        final hit = hits['T$index:1'];
        expect(
          hit?.count ?? 0,
          tally.count,
          reason: '${texts[index]} / slots=${pattern.slotCount}',
        );
        if (tally.count > 0) {
          expect(
            hit!.firstOffset,
            tally.firstStart,
            reason: '${texts[index]} / slots=${pattern.slotCount}',
          );
        }
      }
    }
  });

  test('v1 倒排標頭會被拒絕，下次查詢整段重建', () {
    final positions = collectRunePositions(
      Uint8List.fromList(utf8.encode('般若')),
    )!;
    final bytes = encodeSidxPostings(
      segmentId: 1,
      keys: ['T0001:1'],
      stamps: [1],
      positionsByVolume: [positions],
    )!;
    ByteData.sublistView(bytes).setUint16(4, 1, Endian.little);
    expect(SidxPostings.decode(bytes), isNull);
  });

  test('多候補的第一處沿用候選順序，而不是跨候選取最小值', () {
    final positions = collectRunePositions(
      Uint8List.fromList(utf8.encode('若般')),
    )!;
    final postings = SidxPostings.decode(
      encodeSidxPostings(
        segmentId: 1,
        keys: ['T0001:1'],
        stamps: [3],
        positionsByVolume: [positions],
      )!,
    )!;
    // 「般」排在候選第一位，雖然它的位移較後，第一處仍取它，
    // 與 countNormMatches 逐候選掃描的結果一致。
    final tally = countNormMatches(
      Uint8List.fromList(utf8.encode('若般')),
      QueryPattern.fromSlotCandidates([
        [0x822C, 0x82E5],
      ]),
    );
    final hit = postings.collect([0x822C, 0x82E5])!['T0001:1']!;
    expect(hit.count, tally.count);
    expect(hit.firstOffset, tally.firstStart);
    expect(hit.firstOffset, 3);
  });

  test('標頭版面可定位標題與行表，不必解碼正文', () {
    final volume = buildSidxVolume(
      work: 'T0001',
      juan: '1',
      sourceStamp: 9,
      lines: parseScriptureHtml(
        '<div id="body">'
        '<p class="juan">倒排測試經卷第一</p>'
        '<span class="lb" id="t0001n0001_p0001a01"></span>'
        '<span class="t">般若波羅蜜多心經</span>'
        '</div>',
      ),
    );
    final bytes = encodeSidx(volume);
    final layout = decodeSidxPrefixLayout(
      Uint8List.sublistView(bytes, 0, sidxHeaderSize),
    );
    expect(layout, isNotNull);
    expect(layout!.sourceStamp, 9);
    expect(layout.lineCount, volume.lines.length);
    expect(
      utf8.decode(
        bytes.sublist(
          layout.titleOffset,
          layout.titleOffset + layout.titleLength,
        ),
      ),
      volume.title,
    );
    final record = ByteData.sublistView(
      bytes,
      layout.lineTableOffset,
      layout.lineTableOffset + sidxLineRecordSize,
    );
    expect(record.getUint32(0, Endian.little), volume.lines.first.byteOffset);
  });

  test('段倒排建置、查詢與 prefix 取回標題行首', () async {
    final directory = await Directory.systemTemp.createTemp('sidx_postings');
    addTearDown(() => directory.delete(recursive: true));
    final store = SidxSegmentStore(
      directoryProvider: () async => directory,
      blockingIo: true,
    );
    final writer = await store.beginWrite(5);
    expect(writer, isNotNull);
    final entries = <SidxSegmentEntry>[];
    for (var index = 0; index < 3; index++) {
      final work = 'T${8000 + index}';
      final volume = buildSidxVolume(
        work: work,
        juan: '1',
        sourceStamp: 5 + index,
        lines: parseScriptureHtml(
          '<div id="body">'
          '<p class="juan">倒排測試$index</p>'
          '<span class="lb" id="${work.toLowerCase()}n0001_p0001a01"></span>'
          '<span class="t">般若波羅蜜多心經</span>'
          '</div>',
        ),
      );
      entries.add((await writer!.append(volume))!);
    }
    await writer!.close();

    final meta = await store.readMeta(5);
    expect(meta, isNotNull);
    expect(await store.openPostings(5), isNull);
    final postings = await store.ensurePostings(5, meta!);
    expect(postings, isNotNull);
    expect(postings!.volumeCount, 3);
    expect(debugSidxPostingsBuilds, 1);

    final reader = await store.openReader(5);
    expect(reader, isNotNull);
    final hits = postings.collect([0x822C])!; // 般
    expect(hits, hasLength(3));
    for (final entry in entries) {
      final hit = hits[entry.key];
      expect(hit, isNotNull);
      final prefix = await reader!.prefixFacts(entry, hit!.firstOffset);
      expect(prefix, isNotNull);
      expect(prefix!.title, isNotEmpty);
      expect(prefix.linehead, '${entry.work.toLowerCase()}n0001_p0001a01');
    }

    // 倒排結果只需要標題：第一次讀標頭＋標題兩次，第二次命中快取。
    final titleReadsBefore = debugSidxTitleReads;
    final firstTitle = await reader!.titleFacts(entries.first);
    expect(firstTitle, isNotEmpty);
    expect(await reader.titleFacts(entries.first), firstTitle);
    expect(debugSidxTitleReads, titleReadsBefore + 2);

    // 關掉快取後仍要能從磁碟讀回同一份倒排。
    clearSidxSegmentCaches();
    final reopened = await store.openPostings(5);
    expect(reopened, isNotNull);
    expect(reopened!.collect([0x822C]), hasLength(3));

    await store.clearAll();
    expect(await store.openPostings(5), isNull);
  });

  test('維護批次只補缺的段倒排，重跑是無害的', () async {
    final directory = await Directory.systemTemp.createTemp('sidx_warm');
    addTearDown(() => directory.delete(recursive: true));
    final volumes = await Directory(
      '${directory.path}/cbeta_scripture',
    ).create();
    final store = SidxSegmentStore(
      directoryProvider: () async => directory,
      blockingIo: true,
    );
    final writer = await store.beginWrite(9);
    expect(writer, isNotNull);
    final entry = await writer!.append(
      buildSidxVolume(
        work: 'T9001',
        juan: '1',
        sourceStamp: 4,
        lines: parseScriptureHtml(
          '<div id="body">'
          '<span class="t">般若波羅蜜多心經</span>'
          '</div>',
        ),
      ),
    );
    await writer.close();
    expect(entry, isNotNull);
    expect(await store.openPostings(9), isNull);

    final request = OfflinePostingsBuildRequest(
      samplePath: '${volumes.path}/T9001-1.json',
      segmentIds: const [9],
    );
    expect(await buildSegmentPostingsBatch(request, blockingIo: true), 1);
    final postings = await store.openPostings(9);
    expect(postings, isNotNull);
    expect(
      postings!.collectPhrase(
        QueryPattern.fromSlotCandidates([
          [0x822C], // 般
          [0x82E5], // 若
        ]),
      )!,
      hasLength(1),
    );

    // 已存在的段倒排不重建。
    expect(await buildSegmentPostingsBatch(request, blockingIo: true), 0);
  });
}
