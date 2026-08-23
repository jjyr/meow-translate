import 'package:flutter_test/flutter_test.dart';
import 'package:meow_translate/src/translation/translation_models.dart';
import 'package:meow_translate/src/translation/unit_batch.dart';

TranslationUnit _unit(String id, String text) => TranslationUnit(
  id: id,
  resourcePath: 'chapter.xhtml',
  kind: 'p',
  fragments: [
    TranslationFragment(
      id: '$id-f0',
      sourceText: text,
      sourceHash: 'hash',
      startOffset: 0,
      endOffset: text.length,
    ),
  ],
);

void main() {
  group('buildPlainPrompt', () {
    test('a single unit keeps the unframed single-source format', () {
      final prompt = buildPlainPrompt(
        prompt: 'Translate.',
        targetLanguage: 'French',
        units: [_unit('u1', 'Hello')],
      );

      expect(prompt, contains('<source>\nHello\n</source>'));
      expect(prompt, isNot(contains('<<<1>>>')));
    });

    test('a batch frames every unit with numbered markers', () {
      final prompt = buildPlainPrompt(
        prompt: 'Translate.',
        targetLanguage: 'French',
        units: [_unit('u1', 'One'), _unit('u2', 'Two')],
      );

      expect(prompt, contains('<<<1>>>\n<source>\nOne\n</source>'));
      expect(prompt, contains('<<<2>>>\n<source>\nTwo\n</source>'));
      expect(prompt, contains('marker lines'));
    });
  });

  group('mapResponseToUnits', () {
    test('maps a well-formed batched response in order', () {
      final units = [_unit('u1', 'One'), _unit('u2', 'Two')];
      final mapped = mapResponseToUnits(
        response: '<<<1>>>\nUno\n<<<2>>>\nDos',
        units: units,
      );

      expect(mapped, isNotNull);
      expect(mapped![0].unitId, 'u1');
      expect(mapped[0].text, 'Uno');
      expect(mapped[1].unitId, 'u2');
      expect(mapped[1].text, 'Dos');
    });

    test(
      'tolerates blank lines and surrounding commentary-free whitespace',
      () {
        final units = [_unit('u1', 'One'), _unit('u2', 'Two')];
        final mapped = mapResponseToUnits(
          response: '\n<<<1>>>\n\nUno\n\n<<<2>>>\nDos\n\n',
          units: units,
        );

        expect(mapped, isNotNull);
        expect(mapped![1].text, 'Dos');
      },
    );

    test('returns null when a segment is missing', () {
      final units = [_unit('u1', 'One'), _unit('u2', 'Two')];

      expect(
        mapResponseToUnits(response: '<<<1>>>\nUno', units: units),
        isNull,
      );
    });

    test('returns null when a marker is duplicated or out of range', () {
      final units = [_unit('u1', 'One'), _unit('u2', 'Two')];

      expect(
        mapResponseToUnits(response: '<<<1>>>\nA\n<<<1>>>\nB', units: units),
        isNull,
      );
      expect(mapResponseToUnits(response: '<<<9>>>\nA', units: units), isNull);
    });

    test('returns null for an empty response', () {
      final units = [_unit('u1', 'One')];

      expect(mapResponseToUnits(response: '   \n', units: units), isNull);
    });

    test('a single-unit response needs no markers', () {
      final units = [_unit('u1', 'One')];
      final mapped = mapResponseToUnits(response: ' Uno ', units: units);

      expect(mapped, isNotNull);
      expect(mapped!.single.text, 'Uno');
    });
  });
}
