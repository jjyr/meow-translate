import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meow_translate/src/jobs/output_file_allocator.dart';
import 'package:path/path.dart' as path;

void main() {
  test('long source names fit the reservation and staging files', () async {
    final directory = await Directory.systemTemp.createTemp('meow-long-name-');
    addTearDown(() => directory.delete(recursive: true));
    final title = 'a' * 222;
    final source = await File(
      path.join(directory.path, '$title.epub'),
    ).writeAsString('original epub');

    final reservation = await const OutputFileAllocator().reserve(
      directory: directory,
      sourcePath: source.path,
      targetLanguage: 'Simplified Chinese',
      jobId: '1796219425283454-0-deadbeef',
    );

    final outputName = path.basename(reservation.output.path);
    const outputSuffix = ' - Simplified-Chinese.epub';
    expect(outputName, endsWith(outputSuffix));
    final shortenedTitle = outputName.substring(
      0,
      outputName.length - outputSuffix.length,
    );
    expect(title, startsWith(shortenedTitle));
    expect(shortenedTitle.length, lessThan(title.length));
    expect(path.basename(reservation.staging.path).length, 255);

    await reservation.staging.writeAsString('translated epub');
    final output = await reservation.publish();
    await reservation.releaseOwnership();
    expect(await output.readAsString(), 'translated epub');
    expect(await source.readAsString(), 'original epub');
    expect(await directory.list().length, 2);
  });

  test('long Unicode names keep valid text, extensions and numbers', () async {
    final directory = await Directory.systemTemp.createTemp('meow-long-name-');
    addTearDown(() => directory.delete(recursive: true));
    const allocator = OutputFileAllocator();
    final source = '/books/${'翻译😀' * 50}.mobi';

    final first = await allocator.reserve(
      directory: directory,
      sourcePath: source,
      targetLanguage: 'French',
      jobId: 'job-a',
      outputExtension: 'mobi',
    );
    final second = await allocator.reserve(
      directory: directory,
      sourcePath: source,
      targetLanguage: 'French',
      jobId: 'job-b',
      outputExtension: 'mobi',
    );

    expect(path.basename(first.output.path), endsWith(' - French.mobi'));
    expect(path.basename(second.output.path), endsWith(' - French (2).mobi'));
    for (final reservation in [first, second]) {
      final name = path.basename(reservation.staging.path);
      final encoded = utf8.encode(name);
      expect(encoded.length, lessThanOrEqualTo(255));
      expect(utf8.decode(encoded), name);
      await reservation.staging.writeAsString('staged output');
    }
    expect(
      await allocator.cleanInterruptedReservation(
        outputPath: first.output.path,
        jobId: 'job-a',
      ),
      isTrue,
    );
    expect(await first.staging.exists(), isFalse);
    expect(await second.staging.exists(), isTrue);
    await second.cancel();
    expect(await directory.list().isEmpty, isTrue);
  });

  test('concurrent reservations always choose different files', () async {
    final temporaryDirectory = await Directory.systemTemp.createTemp(
      'meow-output-allocator-test-',
    );
    addTearDown(() => temporaryDirectory.delete(recursive: true));
    const allocator = OutputFileAllocator();

    final reservations = await Future.wait([
      for (var index = 0; index < 8; index++)
        allocator.reserve(
          directory: temporaryDirectory,
          sourcePath: '/books/shared.epub',
          targetLanguage: 'Simplified Chinese',
          jobId: 'job-$index',
        ),
    ]);

    expect(
      reservations.map((reservation) => reservation.output.path).toSet(),
      hasLength(8),
    );
    for (final reservation in reservations) {
      expect(await reservation.output.exists(), isFalse);
      await reservation.staging.writeAsString('complete epub');
      expect(await reservation.output.exists(), isFalse);
      final output = await reservation.publish();
      expect(await output.readAsString(), 'complete epub');
      await reservation.releaseOwnership();
    }
  });

  test('interrupted staging files can be cleaned and reserved again', () async {
    final temporaryDirectory = await Directory.systemTemp.createTemp(
      'meow-output-cleanup-test-',
    );
    addTearDown(() => temporaryDirectory.delete(recursive: true));
    const allocator = OutputFileAllocator();
    final interrupted = await allocator.reserve(
      directory: temporaryDirectory,
      sourcePath: '/books/shared.epub',
      targetLanguage: 'English',
      jobId: 'interrupted',
    );
    await interrupted.staging.writeAsString('partial zip');

    await allocator.cleanInterruptedReservation(
      outputPath: interrupted.output.path,
      jobId: 'interrupted',
    );
    final replacement = await allocator.reserve(
      directory: temporaryDirectory,
      sourcePath: '/books/shared.epub',
      targetLanguage: 'English',
      jobId: 'replacement',
    );

    expect(replacement.output.path, interrupted.output.path);
    expect(await interrupted.staging.exists(), isFalse);
    await replacement.cancel();
  });

  test('cleanup cannot delete output owned by a different job', () async {
    final temporaryDirectory = await Directory.systemTemp.createTemp(
      'meow-output-ownership-test-',
    );
    addTearDown(() => temporaryDirectory.delete(recursive: true));
    const allocator = OutputFileAllocator();
    final first = await allocator.reserve(
      directory: temporaryDirectory,
      sourcePath: '/books/shared.epub',
      targetLanguage: 'English',
      jobId: 'job-a',
    );
    await first.cancel();
    final second = await allocator.reserve(
      directory: temporaryDirectory,
      sourcePath: '/books/shared.epub',
      targetLanguage: 'English',
      jobId: 'job-b',
    );
    await second.staging.writeAsString('job b output');
    await second.publish();

    final cleaned = await allocator.cleanInterruptedReservation(
      outputPath: first.output.path,
      jobId: 'job-a',
    );

    expect(cleaned, isFalse);
    expect(await second.output.readAsString(), 'job b output');
    await second.releaseOwnership();
  });

  test('reserves output using a requested ebook extension', () async {
    final directory = await Directory.systemTemp.createTemp(
      'meow-output-extension-test-',
    );
    addTearDown(() => directory.delete(recursive: true));

    final reservation = await const OutputFileAllocator().reserve(
      directory: directory,
      sourcePath: '/books/book.mobi',
      targetLanguage: 'French',
      jobId: 'job-mobi',
      outputExtension: '.mobi',
    );

    expect(path.basename(reservation.output.path), 'book - French.mobi');
    await reservation.cancel();
  });
}
