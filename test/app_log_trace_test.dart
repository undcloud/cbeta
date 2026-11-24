import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:xuefo/common/app_log.dart';

void main() {
  test('every traced entry has a fixed code in the debug table', () {
    final pattern = RegExp(r"AppLog\.traced(?:Sync)?\(\s*'([^']+)'");
    final found = <String, String>{};
    for (final file in Directory('lib').listSync(recursive: true)) {
      if (file is! File || !file.path.endsWith('.dart')) continue;
      for (final match in pattern.allMatches(file.readAsStringSync())) {
        found[match.group(1)!] = file.path;
      }
    }
    expect(found, isNotEmpty, reason: 'lib/ 下應該掃得到 AppLog.traced 入口');
    final missing = {
      for (final entry in found.entries)
        if (!AppLog.callCodes.containsKey(entry.key)) entry.key: entry.value,
    };
    expect(
      missing,
      isEmpty,
      reason: '補進 AppLog.callCodes 與 docs/debug_logs.md',
    );
    final unused = AppLog.callCodes.keys.toSet().difference(found.keys.toSet());
    expect(unused, isEmpty, reason: '入口已移除，編號表要一起清掉');
  });

  // 日誌檔在測試裡不會初始化（需要 path_provider）。呼叫級統計必須默默工作，
  // 不改變被包住代碼的任何行為。
  test('traced returns the body result and waits for it', () async {
    var done = false;
    final value = await AppLog.traced('test.value', () async {
      await Future<void>.delayed(Duration.zero);
      done = true;
      return 42;
    });
    expect(value, 42);
    expect(done, isTrue);
  });

  test('traced propagates errors unchanged', () async {
    final error = StateError('boom');
    Object? caught;
    try {
      await AppLog.traced<void>('test.fail', () async => throw error);
    } catch (e) {
      caught = e;
    }
    expect(identical(caught, error), isTrue);
  });

  test('concurrent calls keep their own completion order', () async {
    final finished = <String>[];
    await Future.wait([
      AppLog.traced('test.slow', () async {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        finished.add('slow');
      }),
      AppLog.traced('test.fast', () async {
        await Future<void>.delayed(const Duration(milliseconds: 1));
        finished.add('fast');
      }),
    ]);
    expect(finished, ['fast', 'slow']);
  });

  test(
    'nested and overlapping calls keep their bookkeeping straight',
    () async {
      var inner = 0;
      await Future.wait([
        for (var i = 0; i < 20; i++)
          AppLog.traced<void>(
            'test.outer',
            () => AppLog.traced<void>('test.inner', () async {
              await Future<void>.delayed(Duration.zero);
              inner++;
            }),
          ),
      ]);
      expect(inner, 20);
      // 計數歸零後才能再包同一個作用域，否則下一輪會帶著上一輪的 `x<N>`。
      expect(
        AppLog.tracedSync(
          'test.outer',
          () => AppLog.tracedSync('test.inner', () => 'ok'),
        ),
        'ok',
      );
    },
  );

  test('tracedSync keeps return value and rethrows', () {
    expect(AppLog.tracedSync('test.sync', () => 'ok'), 'ok');
    expect(
      () => AppLog.tracedSync<String>('test.sync.fail', () => throw 'x'),
      throwsA('x'),
    );
  });

  test('a call still in flight is never flushed as an empty row', () async {
    AppLog.debugResetCallWindow();
    final gate = Completer<int>();
    final running = AppLog.traced('test.inflight', () => gate.future);
    // 2026-11-22 那輪 279 列 `calls=0 ms=0 d=+0.0` 就是開始時登記統計造成的。
    expect(AppLog.debugPendingCallStats, 0);
    AppLog.debugTick();
    expect(AppLog.debugPendingCallStats, 0);

    gate.complete(7);
    expect(await running, 7);
    expect(AppLog.debugPendingCallStats, 1);
  });

  test('call stats flush on the 60 second beat, not every tick', () async {
    AppLog.debugResetCallWindow();
    await AppLog.traced('test.beat', () async {});
    expect(AppLog.debugPendingCallStats, 1);
    // 節拍對齊後，前 11 次（55 秒）都該把統計留在累積區裡。
    for (var i = 1; i < AppLog.debugCallFlushEveryTicks; i++) {
      AppLog.debugTick();
      expect(AppLog.debugPendingCallStats, 1, reason: 'tick $i 不該 flush');
    }
    AppLog.debugTick();
    expect(AppLog.debugPendingCallStats, 0);
  });

  test('debugHeapProfile degrades silently without a VM service', () async {
    // release／測試環境拿不到 VM service 時必須靜默跳過：不寫列、不拋錯。
    await AppLog.debugHeapProfile('t');
  });

  test('memory log rotates within a session instead of going silent', () {
    final directory = Directory.systemTemp.createTempSync('app_log_rotate');
    AppLog.debugSetMemoryCap(64 * 1024);
    AppLog.debugStartMemorySession(directory);
    try {
      final filler = 'x' * 180;
      for (var i = 0; i < 1600; i++) {
        AppLog.memoryTick(phase: 'extract', works: i, juans: i, note: filler);
      }
      AppLog.memoryEnd('tail-marker', works: 1600, juans: 1600);

      final rotated = File(
        '${directory.path}${Platform.pathSeparator}memory.log.1',
      );
      final current = File(
        '${directory.path}${Platform.pathSeparator}memory.log',
      ).readAsLinesSync();
      // 2026-11-22 的症狀：超過額度後靜音，匯入最後 67 秒與 end 列全丟。
      expect(rotated.existsSync(), isTrue, reason: '超過額度要輪替，不是停寫');
      expect(rotated.lengthSync(), greaterThan(50 * 1024));
      expect(current.first, startsWith('sec,event'));
      expect(current, anyElement(contains(',rotate,')));
      expect(current, anyElement(contains('tail-marker')));
    } finally {
      AppLog.debugSetMemoryCap(4 * 1024 * 1024);
      AppLog.debugCloseMemoryLog();
      directory.deleteSync(recursive: true);
    }
  });

  test('tickLater coalesces bursts per label and keeps labels apart', () async {
    final directory = Directory.systemTemp.createTempSync('app_log_settle');
    AppLog.debugStartMemorySession(directory);
    try {
      // 字體滑桿一次拖動會連續觸發 update，同一 label 只該留最後一次。
      AppLog.tickLater('settings.display', note: 'font=20', delayMs: 20);
      AppLog.tickLater('settings.display', note: 'font=21', delayMs: 20);
      // 不同 label 各自計時，不能被別的操作吃掉。
      AppLog.tickLater('search.keyword', note: 'q=test', delayMs: 20);
      await Future<void>.delayed(const Duration(milliseconds: 200));

      final lines = File(
        '${directory.path}${Platform.pathSeparator}memory.log',
      ).readAsLinesSync();
      final settled = lines.where((line) => line.contains(',after.')).toList();
      expect(settled, hasLength(2), reason: '同一標籤合併、不同標籤各自取樣');
      expect(
        settled.singleWhere((l) => l.contains('after.settings.display')),
        contains('font=21'),
      );
      expect(
        settled.singleWhere((l) => l.contains('after.search.keyword')),
        contains('q=test'),
      );
    } finally {
      AppLog.debugCloseMemoryLog();
      directory.deleteSync(recursive: true);
    }
  });
}
