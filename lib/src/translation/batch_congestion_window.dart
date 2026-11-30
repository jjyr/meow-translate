import 'translation_models.dart';
import 'unit_batch.dart';

/// TCP Reno-style congestion window for translation batch character budgets.
///
/// Slow start doubles [cwnd] on success until [ssthresh]; then additive
/// increase. On loss, [ssthresh] and [cwnd] are halved (floored).
final class BatchCongestionWindow {
  BatchCongestionWindow({
    this.maxCwnd = defaultMaxCwnd,
    int initialCwnd = defaultInitialCwnd,
    int floorCwnd = defaultFloorCwnd,
    this.additiveStep = defaultAdditiveStep,
  }) : floorCwnd = floorCwnd.clamp(1, maxCwnd),
       ssthresh = maxCwnd,
       cwnd = initialCwnd.clamp(floorCwnd.clamp(1, maxCwnd), maxCwnd);

  static const defaultMaxCwnd = 8000;
  static const defaultInitialCwnd = 2000;
  static const defaultFloorCwnd = 500;
  static const defaultAdditiveStep = 1000;

  final int maxCwnd;
  final int floorCwnd;
  final int additiveStep;

  int cwnd;
  int ssthresh;

  bool get atFloor => cwnd <= floorCwnd;

  /// Grows the window after a successful batch. Returns the previous cwnd and
  /// whether slow start applied.
  BatchWindowGrowth onSuccess() {
    final previous = cwnd;
    final slowStart = cwnd < ssthresh;
    if (slowStart) {
      cwnd = _clampCwnd(cwnd * 2);
    } else {
      cwnd = _clampCwnd(cwnd + additiveStep);
    }
    return BatchWindowGrowth(
      previousCwnd: previous,
      cwnd: cwnd,
      slowStart: slowStart,
    );
  }

  /// Shrinks the window after a mapping / incomplete / engine failure.
  BatchWindowShrink onLoss() {
    final previous = cwnd;
    ssthresh = _clampCwnd(cwnd ~/ 2);
    cwnd = ssthresh;
    return BatchWindowShrink(previousCwnd: previous, cwnd: cwnd);
  }

  int _clampCwnd(int value) => value.clamp(floorCwnd, maxCwnd);
}

final class BatchWindowGrowth {
  const BatchWindowGrowth({
    required this.previousCwnd,
    required this.cwnd,
    required this.slowStart,
  });

  final int previousCwnd;
  final int cwnd;
  final bool slowStart;
}

final class BatchWindowShrink {
  const BatchWindowShrink({required this.previousCwnd, required this.cwnd});

  final int previousCwnd;
  final int cwnd;
}

/// Bound the dynamic source payload and reserve space for expanded translations.
/// An oversized atomic unit runs alone. The EPUB segmenter splits long runs.
int batchEnd(
  List<TranslationUnit> units, {
  required int start,
  required int characterBudget,
  Set<String> completedIds = const {},
  bool single = false,
  int outputTokenBudget = 4000,
}) {
  var end = start;
  var characters = 0;
  var estimatedOutput = 0;
  while (end < units.length && !completedIds.contains(units[end].id)) {
    final unit = units[end];
    final size = unit.modelText.length;
    final output = 2 * estimatedTokens(sourceLine(unit));
    if (end > start &&
        (single ||
            characters + size > characterBudget ||
            estimatedOutput + output > outputTokenBudget)) {
      break;
    }
    characters += size;
    estimatedOutput += output;
    end++;
  }
  return end;
}
