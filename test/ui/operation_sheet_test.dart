import 'package:flutter/widgets.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:meow_translate/src/l10n/app_localizations.dart';
import 'package:meow_translate/src/settings/app_settings.dart';
import 'package:meow_translate/src/ui/operation_sheet.dart';

void main() {
  testWidgets('PDF only and mixed imports show their actual output choices', (
    tester,
  ) async {
    var includesMobi = false;
    await tester.pumpWidget(
      MacosApp(
        theme: MacosThemeData.light(),
        locale: const Locale('en'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        home: Builder(
          builder: (context) => PushButton(
            controlSize: ControlSize.regular,
            child: const Text('Import'),
            onPressed: () => showOperationSheet(
              context: context,
              fileCount: includesMobi ? 2 : 1,
              settings: AppSettings.defaults(),
              hasPdf: true,
              hasConvertibleInput: includesMobi,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    for (final mixed in [false, true]) {
      includesMobi = mixed;
      await tester.tap(find.text('Import'));
      await tester.pumpAndSettle();
      expect(find.text('PDF → EPUB'), findsOneWidget);
      expect(
        find.text('Convert the result back to the source format'),
        mixed ? findsOneWidget : findsNothing,
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
    }
  });

  test('legacy output paths without bookmarks require reselection', () {
    final settings = AppSettings.defaults().copyWith(
      outputDirectory: '/legacy/output',
    );

    expect(rememberedOutputDirectory(settings), isEmpty);
  });

  test('bookmarked output paths remain available as the remembered choice', () {
    final settings = AppSettings.defaults().copyWith(
      outputDirectory: '/bookmarked/output',
      outputDirectoryBookmark: 'bookmark',
    );

    expect(rememberedOutputDirectory(settings), '/bookmarked/output');
  });

  test('bilingual output uses the remembered setting', () {
    final settings = AppSettings.defaults().copyWith(keepOriginal: true);

    expect(rememberedKeepOriginal(settings), isTrue);
  });

  test('source format output preference is persisted in settings', () {
    final settings = AppSettings.defaults().copyWith(
      preserveSourceFormat: true,
    );

    expect(settings.preserveSourceFormat, isTrue);
  });
}
