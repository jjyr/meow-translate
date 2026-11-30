import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meow_translate/src/ebook/epub/epub_codec.dart';
import 'package:meow_translate/src/translation/translation_models.dart';

import '../support/epub_fixture.dart';

void main() {
  late Directory temporaryDirectory;
  late File source;
  const codec = EpubCodec();

  setUp(() async {
    temporaryDirectory = await Directory.systemTemp.createTemp(
      'meow-epub-test-',
    );
    source = await createEpubFixture(temporaryDirectory);
  });

  tearDown(() async {
    if (await temporaryDirectory.exists()) {
      await temporaryDirectory.delete(recursive: true);
    }
  });

  test('unpack discovers publication metadata and streaming units', () async {
    final workspace = Directory('${temporaryDirectory.path}/workspace');
    final session = await codec.unpack(source, workspace: workspace);

    expect(session.packageInfo.title, fixtureTitle);
    expect(session.packageInfo.identifier, fixtureIdentifier);
    expect(session.packageInfo.format, 'epub');

    final units = await session.readTranslationUnits().toList();
    expect(units.map((unit) => unit.kind), ['h1', 'p']);
    expect(units.last.sourceText, 'Hello world.');

    final restored = await codec.restore(workspace);
    expect(restored.packageInfo.identifier, fixtureIdentifier);
    expect(
      (await restored.readTranslationUnits().toList()).map((unit) => unit.id),
      units.map((unit) => unit.id),
    );
  });

  test('no-op repack preserves every uncompressed entry payload', () async {
    final original = readArchiveSnapshot(source);
    final session = await codec.unpack(
      source,
      workspace: Directory('${temporaryDirectory.path}/workspace'),
    );
    final output = File('${temporaryDirectory.path}/round-trip.epub');
    await output.writeAsString('reserved');

    await session.repack(output);
    final repacked = readArchiveSnapshot(output);

    expect(repacked.names, original.names);
    expect(repacked.entries.keys, original.entries.keys);
    for (final entry in original.entries.entries) {
      expect(
        repacked.entries[entry.key],
        entry.value,
        reason: 'Entry ${entry.key} changed during a no-op round trip.',
      );
    }
    expect(repacked.names.first, 'mimetype');
    expect(repacked.firstCompression, CompressionType.none);
  });

  test(
    'program maps a plain translation onto the original XHTML structure',
    () async {
      final session = await codec.unpack(
        source,
        workspace: Directory('${temporaryDirectory.path}/workspace'),
      );
      final paragraph = (await session.readTranslationUnits().toList())
          .singleWhere((unit) => unit.kind == 'p');
      await session.saveTranslation(
        paragraph,
        TranslatedUnit(unitId: paragraph.id, text: '你好⟦1⟧世界⟦/1⟧。'),
      );
      expect(await session.recordedTranslationUnitIds(), {paragraph.id});
      final transcript =
          jsonDecode(
                (await File(
                  '${session.workspace.path}/translations.jsonl',
                ).readAsLines()).single,
              )
              as Map<String, dynamic>;
      expect(transcript['source'], paragraph.sourceText);
      expect(transcript['translation'], '你好⟦1⟧世界⟦/1⟧。');

      final output = File('${temporaryDirectory.path}/translated.epub');
      await session.repack(output);
      final original = readArchiveSnapshot(source);
      final repacked = readArchiveSnapshot(output);

      for (final entry in original.entries.entries) {
        if (entry.key == fixtureChapterPath) {
          continue;
        }
        expect(
          repacked.entries[entry.key],
          entry.value,
          reason: 'Untranslated entry ${entry.key} changed.',
        );
      }
      final translatedChapter = utf8.decode(
        repacked.entries[fixtureChapterPath]!,
      );
      expect(
        translatedChapter,
        fixtureChapter.replaceFirst(
          'Hello <em data-mark="yes">world</em>.',
          '你好<em data-mark="yes">世界</em>。',
        ),
      );
      expect(
        translatedChapter,
        contains('<h1 id="chapter-one">Chapter One</h1>'),
      );
      expect(translatedChapter, contains('<em data-mark="yes">世界</em>'));
    },
  );

  test(
    'bilingual repack keeps the original block before an id-free clone',
    () async {
      const originalBlock =
          '<p id="p1" class="lead">Hello '
          '<em id="em1" data-mark="yes"><span xml:id="word">world</span></em>.'
          '</p>';
      const translatedBlock =
          '<p class="lead">你好'
          '<em data-mark="yes"><span>世界</span></em>。</p>';
      source = await createEpubFixture(
        temporaryDirectory,
        chapter: fixtureChapter.replaceFirst(
          '<p id="p1">Hello <em data-mark="yes">world</em>.</p>',
          originalBlock,
        ),
      );
      final original = readArchiveSnapshot(source);
      final session = await codec.unpack(
        source,
        workspace: Directory('${temporaryDirectory.path}/workspace'),
      );
      final paragraph = (await session.readTranslationUnits().toList())
          .singleWhere((unit) => unit.kind == 'p');
      await session.saveTranslation(
        paragraph,
        TranslatedUnit(unitId: paragraph.id, text: '你好⟦1⟧⟦2⟧世界⟦/2⟧⟦/1⟧。'),
      );

      final output = File('${temporaryDirectory.path}/bilingual.epub');
      await session.repack(output, keepOriginal: true);
      final repacked = readArchiveSnapshot(output);
      final chapter = utf8.decode(repacked.entries[fixtureChapterPath]!);

      expect(chapter, contains('$originalBlock\n$translatedBlock'));
      expect(chapter.split(originalBlock), hasLength(2));
      expect(chapter.split(translatedBlock), hasLength(2));
      for (final entry in original.entries.entries) {
        if (entry.key == fixtureChapterPath) {
          continue;
        }
        expect(
          repacked.entries[entry.key],
          entry.value,
          reason: 'Untouched entry ${entry.key} changed.',
        );
      }
    },
  );

  test('bilingual output clones split and nested blocks once', () async {
    final words = List.filled(600, 'wind ').join();
    final original = '<blockquote id="q">First<p>$words</p>Last</blockquote>';
    source = await createEpubFixture(
      temporaryDirectory,
      chapter: '<html><body>$original</body></html>',
    );
    final session = await codec.unpack(
      source,
      workspace: Directory('${temporaryDirectory.path}/workspace'),
    );
    final units = await session.readTranslationUnits().toList();
    expect(units.length, greaterThan(3));
    for (final unit in units) {
      await session.saveTranslation(
        unit,
        TranslatedUnit(
          unitId: unit.id,
          text: unit.modelText
              .replaceAll('wind', '风')
              .replaceAll('First', '始')
              .replaceAll('Last', '终'),
        ),
      );
    }
    final output = await session.repack(
      File('${temporaryDirectory.path}/nested.epub'),
      keepOriginal: true,
    );
    final chapter = utf8.decode(
      readArchiveSnapshot(output).entries[fixtureChapterPath]!,
    );
    expect(
      chapter,
      contains(
        '$original\n<blockquote>始<p>${words.replaceAll('wind', '风')}</p>终</blockquote>',
      ),
    );
  });

  test('translated repack does not double-escape named entities', () async {
    source = await createEpubFixture(
      temporaryDirectory,
      chapter: fixtureChapter.replaceFirst(
        'Hello <em data-mark="yes">world</em>.',
        'One&nbsp;thing',
      ),
    );
    final session = await codec.unpack(
      source,
      workspace: Directory('${temporaryDirectory.path}/workspace'),
    );
    final paragraph = (await session.readTranslationUnits().toList())
        .singleWhere((unit) => unit.kind == 'p');
    expect(paragraph.sourceText, 'One\u00a0thing');
    await session.saveTranslation(
      paragraph,
      TranslatedUnit(unitId: paragraph.id, text: paragraph.modelText),
    );

    final output = File('${temporaryDirectory.path}/named-entities.epub');
    await session.repack(output);
    final chapter = utf8.decode(
      readArchiveSnapshot(output).entries[fixtureChapterPath]!,
    );

    expect(chapter, contains('One\u00a0thing'));
    expect(chapter, isNot(contains('&amp;nbsp;')));
  });

  test('recovery truncates an interrupted final translation record', () async {
    final workspace = Directory('${temporaryDirectory.path}/workspace');
    final session = await codec.unpack(source, workspace: workspace);
    final paragraph = (await session.readTranslationUnits().toList())
        .singleWhere((unit) => unit.kind == 'p');
    await session.saveTranslation(
      paragraph,
      TranslatedUnit(unitId: paragraph.id, text: paragraph.modelText),
    );
    final transcript = File('${workspace.path}/translations.jsonl');
    await transcript.writeAsString(
      '{"unit_id":"interrupted',
      mode: FileMode.append,
      flush: true,
    );

    expect(await session.recordedTranslationUnitIds(), {paragraph.id});
    final repaired = await transcript.readAsString();
    expect(repaired, endsWith('\n'));
    expect(repaired, isNot(contains('interrupted')));

    final output = File('${temporaryDirectory.path}/recovered.epub');
    await session.repack(output);
    expect(readArchiveSnapshot(output).entries, contains(fixtureChapterPath));
  });

  test('unpack rejects a ZIP path traversal entry', () async {
    final archive = Archive()
      ..add(
        ArchiveFile.noCompress(
          'mimetype',
          'application/epub+zip'.length,
          'application/epub+zip'.codeUnits,
        ),
      )
      ..add(ArchiveFile.string('../outside.txt', 'unsafe'));
    final unsafe = File('${temporaryDirectory.path}/unsafe.epub');
    await unsafe.writeAsBytes(ZipEncoder().encodeBytes(archive));

    expect(
      () => codec.unpack(
        unsafe,
        workspace: Directory('${temporaryDirectory.path}/unsafe-workspace'),
      ),
      throwsA(isA<Exception>()),
    );
  });
}
