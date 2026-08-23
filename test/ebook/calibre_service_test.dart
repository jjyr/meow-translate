import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meow_translate/src/ebook/calibre_service.dart';

void main() {
  late Directory temporaryDirectory;
  late File executable;

  setUp(() async {
    temporaryDirectory = await Directory.systemTemp.createTemp(
      'meow-calibre-test-',
    );
    executable = File('${temporaryDirectory.path}/ebook-convert');
    await executable.writeAsString('''
#!/bin/sh
if [ "\$1" = "--version" ]; then
  echo "ebook-convert (calibre 9.0.0)"
  exit 0
fi
cp "\$1" "\$2"
''');
    await Process.run('chmod', ['755', executable.path]);
  });

  tearDown(() => temporaryDirectory.delete(recursive: true));

  test('terminates a converter that floods its output streams', () async {
    final flooding = File('${temporaryDirectory.path}/flooding-convert');
    await flooding.writeAsString('''
#!/bin/sh
while true; do
  echo "Internal Error: xref num 6 not found but needed, try to reconstruct"
done
''');
    await Process.run('chmod', ['755', flooding.path]);
    final input = File('${temporaryDirectory.path}/book.pdf');
    await input.writeAsString('pdf payload');
    final output = File('${temporaryDirectory.path}/book.epub');

    await expectLater(
      const CalibreService(
        conversionTimeout: Duration(seconds: 2),
      ).convert(executable: flooding.path, input: input, output: output),
      throwsA(
        isA<BookConversionException>().having(
          (error) => error.message,
          'message',
          contains('did not finish'),
        ),
      ),
      reason:
          'The flooded conversion must fail instead of growing without '
          'bound.',
    );
  });

  test('detects a custom ebook-convert executable and version', () async {
    const service = CalibreService();

    final installation = await service.detect(
      customExecutable: executable.path,
    );

    expect(installation, isNotNull);
    expect(installation!.executable, executable.path);
    expect(installation.version, contains('calibre 9.0.0'));
  });

  test(
    'detection timeout terminates and reaps the probe process tree',
    () async {
      final parentPidFile = File('${temporaryDirectory.path}/parent.pid');
      final childPidFile = File('${temporaryDirectory.path}/child.pid');
      addTearDown(() async {
        for (final pidFile in [parentPidFile, childPidFile]) {
          if (await pidFile.exists()) {
            final processId = int.tryParse(
              (await pidFile.readAsString()).trim(),
            );
            if (processId != null) {
              Process.killPid(processId, ProcessSignal.sigkill);
            }
          }
        }
      });
      await executable.writeAsString('''
#!/bin/sh
echo \$\$ > "${parentPidFile.path}"
/bin/sleep 30 &
child=\$!
echo \$child > "${childPidFile.path}"
wait \$child
''');
      await Process.run('chmod', ['755', executable.path]);
      final service = CalibreService(
        detectionTimeout: const Duration(seconds: 2),
      );

      await service.detect(customExecutable: executable.path);

      expect(await parentPidFile.exists(), isTrue);
      expect(await childPidFile.exists(), isTrue);
      for (final pidFile in [parentPidFile, childPidFile]) {
        final processId = (await pidFile.readAsString()).trim();
        final running = await Process.run('/bin/kill', ['-0', processId]);
        expect(
          running.exitCode,
          isNot(0),
          reason:
              'The timed-out ebook-convert process tree must not remain alive.',
        );
      }
    },
  );

  test('converts a book through ebook-convert', () async {
    const service = CalibreService();
    final input = File('${temporaryDirectory.path}/book.mobi');
    final output = File('${temporaryDirectory.path}/book.epub');
    await input.writeAsString('book payload');

    await service.convert(
      executable: executable.path,
      input: input,
      output: output,
    );

    expect(await output.readAsString(), 'book payload');
    expect(
      temporaryDirectory
          .listSync()
          .whereType<File>()
          .map((file) => file.path)
          .where((filePath) => filePath.contains('.converting.')),
      isEmpty,
    );
  });

  test(
    'failed conversion removes the partial file and preserves existing output',
    () async {
      const service = CalibreService();
      final input = File('${temporaryDirectory.path}/book.mobi');
      final output = File('${temporaryDirectory.path}/book.epub');
      await input.writeAsString('book payload');
      await output.writeAsString('previous valid output');
      await executable.writeAsString('''
#!/bin/sh
echo "partial conversion" > "\$2"
echo "simulated failure" >&2
exit 7
''');

      await expectLater(
        service.convert(
          executable: executable.path,
          input: input,
          output: output,
        ),
        throwsA(
          isA<BookConversionException>().having(
            (error) => error.message,
            'message',
            contains('simulated failure'),
          ),
        ),
      );

      expect(await output.readAsString(), 'previous valid output');
      expect(
        temporaryDirectory
            .listSync()
            .whereType<File>()
            .map((file) => file.path)
            .where((filePath) => filePath.contains('.converting.')),
        isEmpty,
      );
    },
  );

  test(
    'successful conversion atomically replaces an existing output',
    () async {
      const service = CalibreService();
      final input = File('${temporaryDirectory.path}/book.mobi');
      final output = File('${temporaryDirectory.path}/book.epub');
      await input.writeAsString('new payload');
      await output.writeAsString('old payload');

      await service.convert(
        executable: executable.path,
        input: input,
        output: output,
      );

      expect(await output.readAsString(), 'new payload');
    },
  );
}
