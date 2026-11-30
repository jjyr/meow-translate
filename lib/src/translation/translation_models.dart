import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';

final class TranslationFragment {
  const TranslationFragment({
    required this.id,
    required this.sourceText,
    required this.sourceHash,
    required this.startOffset,
    required this.endOffset,
  });

  final String id;
  final String sourceText;
  final String sourceHash;
  final int startOffset;
  final int endOffset;
}

final class TranslationUnit {
  const TranslationUnit({
    required this.id,
    required this.resourcePath,
    required this.kind,
    required this.fragments,
    this.markedText,
    this.markup = const {},
  });

  final String id;
  final String resourcePath;
  final String kind;
  final List<TranslationFragment> fragments;

  final String? markedText;
  final Map<String, String> markup;
  String get modelText => markedText ?? sourceText;

  bool accepts(String text) {
    if (text.trim().isEmpty) return false;
    final marker = RegExp(r'⟦(/?)([0-9]+)(/?)⟧');
    if (markup.isEmpty) return !marker.hasMatch(text);
    // Preserve the source nesting and reject links/emphasis emptied by the model.
    Map<String, (String?, bool)>? structure(String value) {
      final seen = <String>{};
      final result = <String, (String?, bool)>{};
      final stack = <String>[];
      final starts = <String, int>{};
      for (final match in marker.allMatches(value)) {
        final token = match[0]!;
        final id = match[2]!;
        if (!markup.containsKey(token) || !seen.add(token)) return null;
        if (match[1] == '/') {
          if (stack.isEmpty || stack.removeLast() != id) return null;
          final body = value.substring(starts[id]!, match.start);
          result[id] = (
            stack.lastOrNull,
            body.replaceAll(marker, '').trim().isNotEmpty,
          );
        } else if (match[3] == '/') {
          result[id] = (stack.lastOrNull, false);
        } else {
          starts[id] = match.end;
          stack.add(id);
        }
      }
      return stack.isEmpty && seen.length == markup.length ? result : null;
    }

    final actual = structure(text);
    if (actual == null) return false;
    final expected = structure(modelText);
    return expected != null &&
        expected.entries.every((entry) => actual[entry.key] == entry.value);
  }

  String get sourceText =>
      fragments.map((fragment) => fragment.sourceText).join();
}

final class TranslationRequest {
  TranslationRequest({
    required List<TranslationUnit> units,
    required this.targetLanguage,
    required this.prompt,
    this.history = const [],
    this.glossary = const {},
    TranslationCancellationToken? cancellationToken,
  }) : units = List.unmodifiable(units),
       cancellationToken = cancellationToken ?? TranslationCancellationToken();

  /// One request may carry a batch of units; engines frame them with
  /// program-controlled markers and map the response back per unit.
  final List<TranslationUnit> units;
  final List<Map<String, String>> history;
  final Map<String, String> glossary;
  final String targetLanguage;
  final String prompt;
  final TranslationCancellationToken cancellationToken;
}

final class TranslationCancellationToken {
  final Completer<void> _cancelled = Completer<void>();

  bool get isCancelled => _cancelled.isCompleted;

  Future<void> get whenCancelled => _cancelled.future;

  void cancel() {
    if (!_cancelled.isCompleted) {
      _cancelled.complete();
    }
  }

  void throwIfCancelled() {
    if (isCancelled) {
      throw const TranslationCancelledException();
    }
  }
}

final class TranslatedUnit {
  const TranslatedUnit({
    required this.unitId,
    required this.text,
    this.responseLine,
    this.batchId,
  });

  final String? responseLine;
  final String? batchId;
  final String unitId;
  final String text;
}

sealed class TranslationEvent {
  const TranslationEvent();
}

final class TranslationDelta extends TranslationEvent {
  const TranslationDelta(this.text);

  final String text;
}

final class TranslationCompleted extends TranslationEvent {
  const TranslationCompleted(this.unit);

  final TranslatedUnit unit;
}

final class TranslationFailed extends TranslationEvent {
  const TranslationFailed(this.message, {this.cause});

  final String message;
  final Object? cause;
}

final class TranslationCancelled extends TranslationEvent {
  const TranslationCancelled();
}

final class TranslationCancelledException implements Exception {
  const TranslationCancelledException();

  @override
  String toString() => 'Translation was cancelled.';
}

final class TranslationTimeoutException implements Exception {
  const TranslationTimeoutException(this.message);

  final String message;

  @override
  String toString() => message;
}

String stableTranslationId(String value) =>
    sha256.convert(utf8.encode(value)).toString().substring(0, 20);

final class TranslationUsage extends TranslationEvent {
  const TranslationUsage(
    this.input,
    this.cached,
    this.output, {
    this.estimatedUsd,
  });
  final double? estimatedUsd;
  final int? input;
  final int? cached;
  final int? output;
}
