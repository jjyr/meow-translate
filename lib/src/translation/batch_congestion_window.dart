import 'translation_models.dart';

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

/// Removes and returns the next batch from [queue], packing until [budget]
/// characters would be exceeded. A single unit is never split; the first unit
/// is always taken even when larger than [budget].
List<TranslationUnit> takeCharacterBatch(
  List<TranslationUnit> queue,
  int budget,
) {
  if (queue.isEmpty) return const [];
  final batch = <TranslationUnit>[];
  var characters = 0;
  while (queue.isNotEmpty) {
    final unit = queue.first;
    final length = unit.sourceText.length;
    if (batch.isNotEmpty && characters + length > budget) {
      break;
    }
    queue.removeAt(0);
    batch.add(unit);
    characters += length;
  }
  return batch;
}
