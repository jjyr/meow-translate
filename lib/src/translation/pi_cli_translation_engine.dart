import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'cli_executable_resolver.dart';
import 'cli_response.dart';
import 'translation_engine.dart';
import 'translation_models.dart';
import 'unit_batch.dart';

typedef PiProcessStarter =
    Future<Process> Function(String executable, List<String> arguments);

final class PiCliTranslationEngine implements TranslationEngine {
  PiCliTranslationEngine({
    required this.executable,
    required this.model,
    PiProcessStarter? processStarter,
  }) : _processStarter = processStarter ?? _startProcess;

  final String executable;

  /// Empty means pi resolves its own default logged-in model.
  final String model;

  final PiProcessStarter _processStarter;
  Process? _process;

  @override
  String get id => 'pi_cli';

  @override
  Stream<TranslationEvent> translate(TranslationRequest request) async* {
    try {
      final resolvedExecutable = await resolveCliExecutable(
        executable,
        defaultCommand: 'pi',
      );
      request.cancellationToken.throwIfCancelled();
      final arguments = [
        '-p',
        '--mode',
        'json',
        '--system-prompt',
        translationMessages(request).first['content']!,
        '--no-session',
        '--no-tools',
        '--no-extensions',
        '--no-skills',
        '--no-prompt-templates',
        '--no-themes',
        '--no-context-files',
        if (model.trim().isNotEmpty) ...['--model', model.trim()],
      ];
      final process = await _processStarter(resolvedExecutable, arguments);
      _process = process;
      final stderrFuture = _boundedJoin(process.stderr.transform(utf8.decoder));
      unawaited(
        request.cancellationToken.whenCancelled.then((_) {
          process.kill();
        }),
      );

      // Piped stdin merges into the initial prompt.
      process.stdin.write(buildPlainPrompt(request, includeSystem: false));
      await process.stdin.close();

      var raw = '';
      var complete = false;
      await for (final event in cliEvents(process.stdout)) {
        request.cancellationToken.throwIfCancelled();
        if (event['type'] != 'message_end') continue;
        final message = event['message'];
        if (message is! Map || message['role'] != 'assistant') continue;
        final usage = piUsage(message['usage']);
        if (usage != null) yield usage;
        if (message['stopReason'] == 'error' ||
            message['stopReason'] == 'aborted') {
          throw TranslationEngineException(
            'Pi: ${message['errorMessage'] ?? message['stopReason']}',
          );
        }
        final content = message['content'];
        if (content is List) {
          raw = content
              .whereType<Map>()
              .where((block) => block['type'] == 'text')
              .map((block) => block['text'] as String)
              .join();
        }
        complete = message['stopReason'] == 'stop';
      }
      final exitCode = await process.exitCode;
      final stderr = await stderrFuture;
      request.cancellationToken.throwIfCancelled();
      if (exitCode != 0) {
        throw TranslationEngineException(
          'pi CLI exited with code $exitCode: ${stderr.trim()}',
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
          'pi CLI returned a response that could not be mapped back to the '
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
