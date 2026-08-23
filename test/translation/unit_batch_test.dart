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

      expect(mapped, hasLength(2));
      expect(mapped[0].unitId, 'u1');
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

        expect(mapped, hasLength(2));
        expect(mapped[1].text, 'Dos');
      },
    );

    test('keeps a contiguous prefix when a later segment is missing', () {
      final units = [
        _unit('u1', 'One'),
        _unit('u2', 'Two'),
        _unit('u3', 'Three'),
      ];
      final mapped = mapResponseToUnits(
        response: '<<<1>>>\nUno\n<<<2>>>\nDos',
        units: units,
      );

      expect(mapped.map((unit) => unit.unitId), ['u1', 'u2']);
      expect(mapped.map((unit) => unit.text), ['Uno', 'Dos']);
    });

    test('discards from a duplicated marker onward', () {
      final units = [_unit('u1', 'One'), _unit('u2', 'Two')];
      final mapped = mapResponseToUnits(
        response: '<<<1>>>\nA\n<<<1>>>\nB',
        units: units,
      );

      expect(mapped.single.unitId, 'u1');
      expect(mapped.single.text, 'A');
    });

    test('discards from an out-of-range marker onward', () {
      final units = [_unit('u1', 'One'), _unit('u2', 'Two')];
      final mapped = mapResponseToUnits(
        response: '<<<1>>>\nA\n<<<9>>>\nZ\n<<<2>>>\nB',
        units: units,
      );

      expect(mapped.single.text, 'A');
    });

    test('returns empty when nothing can be salvaged', () {
      final units = [_unit('u1', 'One'), _unit('u2', 'Two')];

      expect(mapResponseToUnits(response: '<<<9>>>\nA', units: units), isEmpty);
      expect(mapResponseToUnits(response: '   \n', units: units), isEmpty);
    });

    test('stops the prefix at an empty segment body', () {
      final units = [
        _unit('u1', 'One'),
        _unit('u2', 'Two'),
        _unit('u3', 'Three'),
      ];
      final mapped = mapResponseToUnits(
        response: '<<<1>>>\nUno\n<<<2>>>\n   \n<<<3>>>\nTres',
        units: units,
      );

      expect(mapped.single.unitId, 'u1');
      expect(mapped.single.text, 'Uno');
    });

    test('formatMappingFailureDiagnostic includes truncated I/O', () {
      final units = [_unit('u1', 'Hello world')];
      final dump = formatMappingFailureDiagnostic(
        units: units,
        response: 'not a valid batch',
      );

      expect(dump, contains('source[0] id=u1'));
      expect(dump, contains('Hello world'));
      expect(dump, contains('response: not a valid batch'));
    });

    test('a single-unit response needs no markers', () {
      final units = [_unit('u1', 'One')];
      final mapped = mapResponseToUnits(response: ' Uno ', units: units);

      expect(mapped.single.text, 'Uno');
    });
  });
}
