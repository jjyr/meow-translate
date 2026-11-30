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
  final units = [_unit('u1', 'One'), _unit('u2', 'Two')];
  test(
    'rollover carries verified terminology without changing earlier prompts',
    () {
      final context = ChapterContext(tokenBudget: 1);
      final unit = _unit('u1', 'Tidekeeper');
      final result = TranslatedUnit(
        unitId: 'u1',
        text: '守潮者',
        responseLine:
            '{"id":"u1","text":"守潮者","terms":{"Tidekeeper":"守潮者","absent":"伪"}}',
      );
      context.remember([unit], [result]);
      expect(context.glossary, isEmpty);
      context.remember([unit], [result]);
      expect(context.history, hasLength(2));
      expect(context.glossary, {'Tidekeeper': '守潮者'});
    },
  );
  test(
    'single and packed requests share the same instructions and replay prefix',
    () {
      TranslationRequest request(
        List<TranslationUnit> batch, [
        List<Map<String, String>> history = const [],
      ]) => TranslationRequest(
        units: batch,
        targetLanguage: 'French',
        prompt: 'Translate.',
        history: history,
      );
      final first = translationMessages(request(units));
      final next = translationMessages(
        request(
          [_unit('u3', 'Three')],
          [
            first.last,
            {'role': 'assistant', 'content': 'answer'},
          ],
        ),
      );
      expect(next.take(2), first);
      expect(first.last['content'], contains('\n'));
    },
  );
  test(
    'only complete ordered records survive truncation, wrong ids and malformed text',
    () {
      const first = '{"id":"u1","text":"Uno"}';
      for (final tail in [
        '{"id":"u2","text":"Do',
        '{"id":"u1","text":"extra"}',
        '{"id":"u2","text":" "}',
      ]) {
        expect(
          mapResponseToUnits(
            response: '$first\n$tail',
            units: units,
          ).map((u) => u.text),
          ['Uno'],
        );
      }
      expect(
        mapResponseToUnits(
          response: '$first\n{"id":"u2","text":"Dos"}',
          units: units,
        ),
        hasLength(2),
      );
      expect(
        mapResponseToUnits(response: 'unframed', units: [units.first]),
        isEmpty,
      );
    },
  );
}
