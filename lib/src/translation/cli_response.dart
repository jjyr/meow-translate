import 'dart:convert';

import 'translation_engine.dart';
import 'translation_models.dart';

/// Read newline-delimited CLI events without buffering the entire event
/// stream (some CLIs repeat the partial response in every delta).
Stream<Map<String, dynamic>> cliEvents(Stream<List<int>> bytes) async* {
  final pending = StringBuffer();
  await for (final chunk in bytes.transform(utf8.decoder)) {
    var start = 0;
    while (start < chunk.length) {
      final newline = chunk.indexOf('\n', start);
      pending.write(
        chunk.substring(start, newline < 0 ? chunk.length : newline),
      );
      if (pending.length > 1 << 20) {
        throw const TranslationEngineException(
          'CLI produced excessive output for a single event.',
        );
      }
      if (newline < 0) break;
      final line = pending.toString();
      pending.clear();
      if (line.trim().isNotEmpty) {
        yield jsonDecode(line) as Map<String, dynamic>;
      }
      start = newline + 1;
    }
  }
  if (pending.toString().trim().isNotEmpty) {
    yield jsonDecode(pending.toString()) as Map<String, dynamic>;
  }
}

TranslationUsage? piUsage(dynamic value) {
  if (value is! Map || value['input'] is! int) return null;
  final cached = value['cacheRead'] as int?;
  final cost = value['cost'];
  return TranslationUsage(
    (value['input'] as int) +
        (cached ?? 0) +
        (value['cacheWrite'] as int? ?? 0),
    cached,
    value['output'] as int?,
    estimatedUsd: cost is Map ? (cost['total'] as num?)?.toDouble() : null,
  );
}
