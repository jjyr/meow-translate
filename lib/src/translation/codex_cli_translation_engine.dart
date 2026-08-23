import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'cli_executable_resolver.dart';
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

      final prompt = buildPlainPrompt(
        prompt: request.prompt,
        targetLanguage: request.targetLanguage,
        units: request.units,
      );
      process.stdin.write(prompt);
      await process.stdin.close();

      final buffer = StringBuffer();
      await for (final text in process.stdout.transform(utf8.decoder)) {
        request.cancellationToken.throwIfCancelled();
        buffer.write(text);
        if (buffer.length > _maximumOutputCharacters) {
          process.kill();
          throw const TranslationEngineException(
            'Codex CLI produced excessive output for a single translation '
            'unit.',
          );
        }
        yield TranslationDelta(text);
      }
      final exitCode = await process.exitCode;
      final stderr = await stderrFuture;
      request.cancellationToken.throwIfCancelled();
      if (exitCode != 0) {
        throw TranslationEngineException(
          'Codex CLI exited with code $exitCode: ${stderr.trim()}',
        );
      }
      final raw = buffer.toString();
      final completed = mapResponseToUnits(
        response: raw,
        units: request.units,
      );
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
      _process = null;
    }
  }

  @override
  void close() {
    _process?.kill();
  }

  /// A single translation unit is paragraph-sized. Anything beyond this bound
  /// means the child process is error-looping, so kill it before it can
  /// exhaust memory.
  static const _maximumOutputCharacters = 1 << 20;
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
