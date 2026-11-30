import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meow_translate/src/translation/pi_cli_translation_engine.dart';
import 'package:meow_translate/src/translation/translation_models.dart';

void main() {
  late Directory temporaryDirectory;

  setUp(() async {
    temporaryDirectory = await Directory.systemTemp.createTemp(
      'meow-pi-cli-test-',
    );
  });

  tearDown(() => temporaryDirectory.delete(recursive: true));

  test('returns the pi CLI stdout as translated text', () async {
    final executable = await _makeExecutable(
      temporaryDirectory,
      'success.sh',
      '''
#!/bin/sh
cat >/dev/null
cat <<'EVENTS'
{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"{\\"id\\":\\"unit-1\\",\\"text\\":\\"translated text\\"}"}],"stopReason":"stop","usage":{"input":30,"output":10,"cacheRead":200}}}
EVENTS
''',
    );
    final engine = PiCliTranslationEngine(
      executable: executable.path,
      model: 'anthropic/claude-*',
    );

    final events = await engine.translate(_request()).toList();

    expect(events.whereType<TranslationUsage>().single.cached, 200);
    expect(
      events.whereType<TranslationCompleted>().single.unit.text,
      'translated text',
    );
  });

  test('passes the source text and flags to pi', () async {
    final argumentsFile = File('${temporaryDirectory.path}/arguments');
    final executable = await _makeExecutable(
      temporaryDirectory,
      'record.sh',
      '''
#!/bin/sh
printf '%s\\n' "\$@" >> "${argumentsFile.path}"
cat
''',
    );
    final engine = PiCliTranslationEngine(
      executable: executable.path,
      model: 'test-model',
    );

    await engine.translate(_request()).toList();

    final arguments = await argumentsFile.readAsLines();
    expect(arguments.first, '-p');
    expect(arguments, contains('--no-session'));
    expect(arguments, contains('--no-tools'));
    expect(arguments, contains('--no-context-files'));
    final modelIndex = arguments.indexOf('--model');
    expect(modelIndex, isNot(-1));
    expect(arguments[modelIndex + 1], 'test-model');
    expect(arguments.join('\n'), contains('Target language: French'));
  });

  test(
    'an empty model omits the --model flag so pi uses its default',
    () async {
      final argumentsFile = File('${temporaryDirectory.path}/arguments');
      final executable = await _makeExecutable(
        temporaryDirectory,
        'default.sh',
        '''
#!/bin/sh
printf '%s\\n' "\$@" >> "${argumentsFile.path}"
cat >/dev/null
cat <<'EVENTS'
{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"{\\"id\\":\\"unit-1\\",\\"text\\":\\"ok\\"}"}],"stopReason":"stop","usage":{"input":30,"output":10,"cacheRead":200}}}
EVENTS
''',
      );
      final engine = PiCliTranslationEngine(
        executable: executable.path,
        model: '',
      );

      final events = await engine.translate(_request()).toList();

      expect(events.whereType<TranslationCompleted>(), hasLength(1));
      final arguments = await argumentsFile.readAsLines();
      expect(arguments, isNot(contains('--model')));
    },
  );

  test('fails fast when pi CLI error-loops and floods stdout', () async {
    final executable = await _makeExecutable(
      temporaryDirectory,
      'flood.sh',
      '''#!/bin/sh
cat >/dev/null
while true; do
  printf '0123456789abcdef'
done
''',
    );
    final engine = PiCliTranslationEngine(
      executable: executable.path,
      model: '',
    );

    final events = await engine
        .translate(_request())
        .timeout(const Duration(seconds: 30))
        .toList();

    final failed = events.whereType<TranslationFailed>().single;
    expect(failed.message, contains('excessive output'));
  });

  test('cancellation terminates the active pi CLI process', () async {
    final marker = File('${temporaryDirectory.path}/started');
    final executable = await _makeExecutable(temporaryDirectory, 'stall.sh', '''
#!/bin/sh
echo started > "${marker.path}"
trap "exit 0" TERM
while :; do
  sleep 1
done
''');
    final token = TranslationCancellationToken();
    final engine = PiCliTranslationEngine(
      executable: executable.path,
      model: '',
    );
    final eventsFuture = engine
        .translate(_request(cancellationToken: token))
        .toList();
    await _waitForFile(marker);

    token.cancel();
    final events = await eventsFuture.timeout(const Duration(seconds: 3));

    expect(events.whereType<TranslationCancelled>(), hasLength(1));
  });
}

TranslationRequest _request({
  TranslationCancellationToken? cancellationToken,
}) => TranslationRequest(
  units: const [
    TranslationUnit(
      id: 'unit-1',
      resourcePath: 'chapter.xhtml',
      kind: 'p',
      fragments: [
        TranslationFragment(
          id: 'fragment-1',
          sourceText: 'Hello',
          sourceHash: 'hash',
          startOffset: 0,
          endOffset: 5,
        ),
      ],
    ),
  ],
  targetLanguage: 'French',
  prompt: 'Translate.',
  cancellationToken: cancellationToken,
);

Future<File> _makeExecutable(
  Directory directory,
  String name,
  String contents,
) async {
  final file = File('${directory.path}/$name');
  await file.writeAsString(contents);
  await Process.run('chmod', ['755', file.path]);
  return file;
}

Future<void> _waitForFile(File file) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    if (await file.exists()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('The fake pi CLI did not start.');
}
