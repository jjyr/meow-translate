import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'cli_executable_resolver.dart';
import 'cli_response.dart';
import 'translation_engine.dart';
import 'translation_models.dart';
import 'unit_batch.dart';

typedef CodexProcessStarter =
    Future<Process> Function(String executable, List<String> arguments);

final class CodexCliTranslationEngine implements TranslationEngine {
  CodexCliTranslationEngine({
    required this.executable,
    required this.model,
    CodexProcessStarter? processStarter,
  }) : _processStarter = processStarter ?? _startProcess;

  final String executable;
  final String model;
  final CodexProcessStarter _processStarter;
  Process? _process;

  @override
  String get id => 'codex_cli';

  @override
  Stream<TranslationEvent> translate(TranslationRequest request) async* {
    try {
      if (executable.trim().isEmpty) {
        throw const TranslationEngineException(
          'The Codex executable path is empty.',
        );
      }
      if (model.trim().isEmpty) {
        throw const TranslationEngineException('The model name is empty.');
      }
      final resolvedExecutable = await resolveCliExecutable(
        executable,
        defaultCommand: 'codex',
      );
      final process = await _processStarter(resolvedExecutable, [
        'exec',
        '--json',
        '--model',
        model,
        '--sandbox',
        'read-only',
        '--skip-git-repo-check',
        '--color',
        'never',
        '-',
      ]);
      _process = process;
      final stderrFuture = _boundedJoin(process.stderr.transform(utf8.decoder));
      unawaited(
        request.cancellationToken.whenCancelled.then((_) {
          process.kill();
        }),
      );

      final prompt = buildPlainPrompt(request);
      process.stdin.write(prompt);
      await process.stdin.close();

      var raw = '';
      var complete = false;
      await for (final event in cliEvents(process.stdout)) {
        request.cancellationToken.throwIfCancelled();
        if (event['type'] == 'item.completed') {
          final item = event['item'];
          if (item is Map && item['type'] == 'agent_message') {
            raw = item['text'] as String;
          }
        } else if (event['type'] == 'turn.completed') {
          complete = true;
          final usage = event['usage'];
          if (usage is Map) {
            yield TranslationUsage(
              usage['input_tokens'] as int?,
              usage['cached_input_tokens'] as int?,
              usage['output_tokens'] as int?,
            );
          }
        } else if (event['type'] == 'turn.failed') {
          throw TranslationEngineException('Codex: ${event['error']}');
        }
      }
      final exitCode = await process.exitCode;
      final stderr = await stderrFuture;
      request.cancellationToken.throwIfCancelled();
      if (exitCode != 0) {
        throw TranslationEngineException(
          'Codex CLI exited with code $exitCode: ${stderr.trim()}',
        );
      }
      if (raw.isNotEmpty) yield TranslationDelta(raw);
      final completed = mapResponseToUnits(response: raw, units: request.units);
      if (!complete &&
          completed.isNotEmpty &&
          completed.length == request.units.length) {
        completed.removeLast();
      }
      if (completed.isEmpty) {
        throw TranslationEngineException(
          'Codex CLI returned a response that could not be mapped back to the '
          'requested units.\n'
          '${formatMappingFailureDiagnostic(units: request.units, response: raw)}',
        );
      }
      for (final unit in completed) {
        yield TranslationCompleted(unit);
      }
    } catch (error) {
      if (request.cancellationToken.isCancelled ||
          error is TranslationCancelledException) {
        yield const TranslationCancelled();
      } else {
        yield TranslationFailed(error.toString(), cause: error);
      }
    } finally {
      _process?.kill();
      _process = null;
    }
  }

  @override
  void close() {
    _process?.kill();
  }

  static const _maximumStderrCharacters = 64 * 1024;

  static Future<String> _boundedJoin(Stream<String> chunks) async {
    final buffer = StringBuffer();
    await for (final chunk in chunks) {
      if (buffer.length >= _maximumStderrCharacters) {
        continue;
      }
      final remaining = _maximumStderrCharacters - buffer.length;
      buffer.write(
        chunk.length <= remaining ? chunk : chunk.substring(0, remaining),
      );
    }
    return buffer.toString();
  }

  static Future<Process> _startProcess(
    String executable,
    List<String> arguments,
  ) => startProcessViaLoginShell(executable, arguments);
}
