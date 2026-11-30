import 'package:flutter_test/flutter_test.dart';
import 'package:meow_translate/src/translation/batch_congestion_window.dart';
import 'package:meow_translate/src/translation/translation_models.dart';

TranslationUnit _unit(String id, String text) => TranslationUnit(
  id: id,
  resourcePath: 'chapter.xhtml',
  kind: 'p',
  fragments: [
    TranslationFragment(
      id: '$id-f0',
      sourceText: text,
      sourceHash: 'hash',
      startOffset: 0,
      endOffset: text.length,
    ),
  ],
);

void main() {
  group('BatchCongestionWindow', () {
    test('slow start doubles until ssthresh then adds', () {
      final window = BatchCongestionWindow(
        maxCwnd: 8000,
        initialCwnd: 2000,
        floorCwnd: 500,
        additiveStep: 1000,
      );

      expect(window.cwnd, 2000);
      expect(window.onSuccess().slowStart, isTrue);
      expect(window.cwnd, 4000);
      expect(window.onSuccess().slowStart, isTrue);
      expect(window.cwnd, 8000);
      // At ssthresh (== max), further growth is congestion avoidance.
      final growth = window.onSuccess();
      expect(growth.slowStart, isFalse);
      expect(window.cwnd, 8000);
    });

    test('loss halves cwnd and ssthresh down to the floor', () {
      final window = BatchCongestionWindow(
        maxCwnd: 8000,
        initialCwnd: 8000,
        floorCwnd: 500,
      );

      final shrink = window.onLoss();
      expect(shrink.previousCwnd, 8000);
      expect(shrink.cwnd, 4000);
      expect(window.ssthresh, 4000);
      expect(window.atFloor, isFalse);

      window.onLoss();
      expect(window.cwnd, 2000);
      window.onLoss();
      expect(window.cwnd, 1000);
      window.onLoss();
      expect(window.cwnd, 500);
      expect(window.atFloor, isTrue);
      window.onLoss();
      expect(window.cwnd, 500);
    });

    test('clamps initial and floor to maxCwnd', () {
      final window = BatchCongestionWindow(
        maxCwnd: 12,
        initialCwnd: 2000,
        floorCwnd: 500,
      );
      expect(window.cwnd, 12);
      expect(window.floorCwnd, 12);
      expect(window.atFloor, isTrue);
    });

    test('slow start resumes below a lowered ssthresh', () {
      final window = BatchCongestionWindow(
        maxCwnd: 8000,
        initialCwnd: 4000,
        floorCwnd: 500,
        additiveStep: 1000,
      );
      window.onLoss(); // cwnd=2000, ssthresh=2000
      expect(window.cwnd, 2000);
      // Equal to ssthresh → congestion avoidance, not slow start.
      expect(window.onSuccess().slowStart, isFalse);
      expect(window.cwnd, 3000);
    });
  });

  group('batchEnd', () {
    test('packs until the character budget would be exceeded', () {
      final queue = [
        _unit('a', '12345'),
        _unit('b', '12345'),
        _unit('c', '12345'),
      ];
      final batch = queue.take(batchEnd(queue, start: 0, characterBudget: 10));
      expect(batch.map((unit) => unit.id), ['a', 'b']);
      expect(queue.length, 3);
    });

    test('never splits a unit that exceeds the budget alone', () {
      final queue = [_unit('big', 'abcdefghijk'), _unit('small', 'x')];
      final batch = queue.take(batchEnd(queue, start: 0, characterBudget: 5));
      expect(batch.map((unit) => unit.id), ['big']);
      expect(queue.length, 2);
    });
  });
}
