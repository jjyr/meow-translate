import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meow_translate/src/ebook/ebook_codec.dart';
import 'package:meow_translate/src/ebook/calibre_service.dart';
import 'package:meow_translate/src/jobs/job_controller.dart';
import 'package:meow_translate/src/jobs/job_log_repository.dart';
import 'package:meow_translate/src/jobs/job_repository.dart';
import 'package:meow_translate/src/jobs/output_file_allocator.dart';
import 'package:meow_translate/src/jobs/translation_job.dart';
import 'package:meow_translate/src/platform/desktop_services.dart';
import 'package:meow_translate/src/settings/app_settings.dart';
import 'package:meow_translate/src/settings/settings_repository.dart';
import 'package:meow_translate/src/storage/app_paths.dart';
import 'package:meow_translate/src/translation/batch_congestion_window.dart';
import 'package:meow_translate/src/translation/translation_engine.dart';
import 'package:meow_translate/src/translation/translation_models.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const desktopChannel = MethodChannel('app.meow/desktop');
  late Directory temporaryDirectory;
  late AppPaths paths;
  late JobRepository jobRepository;
  late SettingsRepository settingsRepository;
  late Directory outputDirectory;

  setUp(() async {
    temporaryDirectory = await Directory.systemTemp.createTemp(
      'meow-job-controller-test-',
    );
    paths = AppPaths(
      supportDirectory: Directory('${temporaryDirectory.path}/support'),
      cacheDirectory: Directory('${temporaryDirectory.path}/cache'),
    );
    jobRepository = JobRepository(paths);
    settingsRepository = SettingsRepository(paths);
    outputDirectory = Directory('${temporaryDirectory.path}/output');
    await outputDirectory.create();
    await settingsRepository.save(
      AppSettings.defaults().copyWith(translationConcurrency: 1),
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(desktopChannel, (call) async {
          switch (call.method) {
            case 'startAccessingBookmark':
              final arguments = call.arguments as Map<dynamic, dynamic>;
              final bookmark = arguments['bookmark'] as String;
              return {'token': 'token-$bookmark', 'path': bookmark};
            case 'stopAccessingBookmark':
            case 'notifyCompleted':
              return null;
            default:
              throw PlatformException(
                code: 'unexpected_method',
                message: call.method,
              );
          }
        });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(desktopChannel, null);
    try {
      await temporaryDirectory.delete(recursive: true);
    } on PathNotFoundException {
      // A controller cleanup may remove the last workspace concurrently.
    }
  });

  JobController createController({
    required _FakeSession session,
    TranslationEngine? engine,
    TranslationEngineFactory? translationEngineFactory,
    BookConverter? bookConverter,
    JobLogRepository? jobLogRepository,
    int maximumConcurrentJobs = 1,
    int? maximumBatchCharacters,
  }) {
    assert(engine != null || translationEngineFactory != null);
    return JobController(
      paths: paths,
      settingsRepository: settingsRepository,
      jobRepository: jobRepository,
      desktopServices: DesktopServices(),
      maximumConcurrentJobs: maximumConcurrentJobs,
      maximumBatchCharacters:
          maximumBatchCharacters ?? BatchCongestionWindow.defaultMaxCwnd,
      codec: _FakeCodec(session),
      bookConverter: bookConverter ?? _FakeBookConverter(),
      jobLogRepository: jobLogRepository,
      translationEngineFactory: translationEngineFactory ?? (_) => engine!,
    );
  }

  test(
    'missing workspace resets persisted progress and retranslates all units',
    () async {
      final session = _FakeSession(units: [_unit('unit-1'), _unit('unit-2')]);
      final engine = _FakeEngine();
      await jobRepository.save([
        _job(
          outputDirectory: outputDirectory,
          totalUnits: 2,
          completedUnitIds: const {'unit-1'},
          keepOriginal: true,
        ),
      ]);
      final controller = createController(session: session, engine: engine);

      await controller.initialize();
      await _waitUntil(
        () =>
            controller.jobById('job-1')?.status ==
                TranslationJobStatus.completed &&
            !paths.workspaceFor('job-1').existsSync(),
      );

      final completed = controller.jobById('job-1')!;
      expect(engine.requestedUnitIds, ['unit-1', 'unit-2']);
      expect(completed.completedUnitIds, {'unit-1', 'unit-2'});
      expect(await File(completed.outputPath!).readAsString(), 'unit-1,unit-2');
      expect(session.repackKeepOriginal, isTrue);
      expect(await paths.workspaceFor('job-1').exists(), isFalse);
      expect(
        paths.workspacesDirectory.path,
        startsWith(paths.supportDirectory.path),
      );
    },
  );

  test(
    'pause cancels the active unit and resume skips no completed work',
    () async {
      final session = _FakeSession(units: [_unit('unit-1'), _unit('unit-2')]);
      final engine = _PauseOnceEngine();
      await jobRepository.save([_job(outputDirectory: outputDirectory)]);
      final controller = createController(session: session, engine: engine);

      await controller.initialize();
      await engine.firstRequestStarted.future;
      await controller.pause('job-1');
      await _waitUntil(
        () =>
            controller.jobById('job-1')?.status == TranslationJobStatus.paused,
        'job to become paused',
      );

      expect(controller.jobById('job-1')?.completedUnitIds, isEmpty);

      await controller.resume('job-1');
      await _waitUntil(
        () =>
            controller.jobById('job-1')?.status ==
                TranslationJobStatus.completed &&
            !controller.isJobRunning('job-1'),
        'resumed job to complete',
      );

      expect(engine.requestedUnitIds, ['unit-1', 'unit-2', 'unit-1', 'unit-2']);
      expect(controller.jobById('job-1')?.completedUnitIds, {
        'unit-1',
        'unit-2',
      });
    },
  );

  test(
    'resume reconstructs the exact two prior turns, including saved formatting',
    () async {
      final session = _FakeSession(
        units: [for (var i = 1; i <= 6; i++) _unit('unit-$i')],
      );
      final engine = _PauseThirdBatch();
      await jobRepository.save([_job(outputDirectory: outputDirectory)]);
      final controller = createController(
        session: session,
        maximumBatchCharacters: 12,
        translationEngineFactory: (_) => engine,
      );
      await controller.initialize();
      await engine.thirdStarted.future;
      await controller.pause('job-1');
      await _waitUntil(() => !controller.isJobRunning('job-1'));
      expect(controller.jobById('job-1')!.completedUnits, 4);
      final restored = createController(
        session: session,
        maximumBatchCharacters: 12,
        translationEngineFactory: (_) => engine,
      );
      await restored.initialize();
      await restored.resume('job-1');
      await _waitUntil(
        () =>
            restored.jobById('job-1')?.status == TranslationJobStatus.completed,
      );
      expect(engine.requests, hasLength(4));
      expect(engine.requests[2].history, hasLength(4));
      expect(engine.requests[3].history, engine.requests[2].history);
      expect(engine.requests[3].units.map((u) => u.id), ['unit-5', 'unit-6']);
    },
  );

  test('retry unblocks later units in the same chapter', () async {
    final session = _FakeSession(units: [_unit('unit-1'), _unit('unit-2')]);
    final engine = _FailOnceEngine('unit-1');
    await jobRepository.save([_job(outputDirectory: outputDirectory)]);
    final controller = createController(
      session: session,
      engine: engine,
      maximumBatchCharacters: 1,
    );

    await controller.initialize();
    await _waitUntil(
      () =>
          controller.jobById('job-1')?.status ==
          TranslationJobStatus.waitingForAction,
    );

    expect(controller.jobById('job-1')?.failedUnitIds, {'unit-1'});
    expect(controller.jobById('job-1')?.completedUnitIds, isEmpty);

    await controller.retry('job-1');
    await _waitUntil(
      () =>
          controller.jobById('job-1')?.status ==
              TranslationJobStatus.completed &&
          !controller.isJobRunning('job-1'),
    );

    expect(engine.requestedUnitIds, ['unit-1', 'unit-1', 'unit-2']);
    expect(controller.jobById('job-1')?.failedUnitIds, isEmpty);
  });

  test('keeps the worker engine after a unit failure', () async {
    final requestedUnitIds = <String>[];
    final engines = <_SelectiveFailureEngine>[];
    await jobRepository.save([_job(outputDirectory: outputDirectory)]);
    final controller = createController(
      session: _FakeSession(units: [_unit('unit-1'), _unit('unit-2')]),
      maximumBatchCharacters: 1,
      translationEngineFactory: (_) {
        final engine = _SelectiveFailureEngine(
          failedUnitIds: engines.isEmpty ? const {'unit-1'} : const {},
          requestedUnitIds: requestedUnitIds,
        );
        engines.add(engine);
        return engine;
      },
    );

    await controller.initialize();
    await _waitUntil(
      () =>
          controller.jobById('job-1')?.status ==
              TranslationJobStatus.waitingForAction &&
          !controller.isJobRunning('job-1'),
    );

    expect(requestedUnitIds, ['unit-1']);
    expect(engines, hasLength(1));
    expect(controller.jobById('job-1')?.failedUnitIds, {'unit-1'});
    expect(controller.jobById('job-1')?.completedUnitIds, isEmpty);
  });

  test('stops after consecutive translation engine failures', () async {
    final requestedUnitIds = <String>[];
    var engineCount = 0;
    await jobRepository.save([_job(outputDirectory: outputDirectory)]);
    final controller = createController(
      session: _FakeSession(
        units: [
          _unit('unit-1', 'chapter-1'),
          _unit('unit-2', 'chapter-2'),
          _unit('unit-3', 'chapter-3'),
          _unit('unit-4', 'chapter-4'),
        ],
      ),
      maximumBatchCharacters: 1,
      translationEngineFactory: (_) {
        engineCount++;
        return _SelectiveFailureEngine(
          failedUnitIds: const {'unit-1', 'unit-2', 'unit-3', 'unit-4'},
          requestedUnitIds: requestedUnitIds,
        );
      },
    );

    await controller.initialize();
    await _waitUntil(
      () =>
          controller.jobById('job-1')?.status ==
              TranslationJobStatus.waitingForAction &&
          !controller.isJobRunning('job-1'),
    );

    final failed = controller.jobById('job-1')!;
    expect(requestedUnitIds, ['unit-1', 'unit-2']);
    expect(engineCount, 1);
    expect(failed.failedUnitIds, {'unit-1', 'unit-2'});
    expect(failed.errorMessage, contains('repeated engine failures'));
  });

  test('successful units reset the consecutive failure breaker', () async {
    final requestedUnitIds = <String>[];
    await jobRepository.save([_job(outputDirectory: outputDirectory)]);
    final controller = createController(
      session: _FakeSession(
        units: [
          _unit('unit-1', 'chapter-1'),
          _unit('unit-2', 'chapter-2'),
          _unit('unit-3', 'chapter-3'),
          _unit('unit-4', 'chapter-4'),
        ],
      ),
      maximumBatchCharacters: 1,
      translationEngineFactory: (_) => _SelectiveFailureEngine(
        failedUnitIds: const {'unit-1', 'unit-3'},
        requestedUnitIds: requestedUnitIds,
      ),
    );

    await controller.initialize();
    await _waitUntil(
      () =>
          controller.jobById('job-1')?.status ==
              TranslationJobStatus.waitingForAction &&
          !controller.isJobRunning('job-1'),
    );

    expect(requestedUnitIds, ['unit-1', 'unit-2', 'unit-3', 'unit-4']);
    expect(controller.jobById('job-1')?.failedUnitIds, {'unit-1', 'unit-3'});
    expect(controller.jobById('job-1')?.completedUnitIds, {'unit-2', 'unit-4'});
  });

  test('a queued pause survives an in-flight preparation snapshot', () async {
    final sourceAccessStarted = Completer<void>();
    final allowSourceAccess = Completer<void>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(desktopChannel, (call) async {
          switch (call.method) {
            case 'startAccessingBookmark':
              if (!sourceAccessStarted.isCompleted) {
                sourceAccessStarted.complete();
              }
              await allowSourceAccess.future;
              final arguments = call.arguments as Map<dynamic, dynamic>;
              final bookmark = arguments['bookmark'] as String;
              return {'token': 'token-$bookmark', 'path': bookmark};
            case 'stopAccessingBookmark':
            case 'notifyCompleted':
              return null;
            default:
              throw PlatformException(
                code: 'unexpected_method',
                message: call.method,
              );
          }
        });
    final engine = _FakeEngine();
    await jobRepository.save([_job(outputDirectory: outputDirectory)]);
    final controller = createController(
      session: _FakeSession(units: [_unit('unit-1')]),
      engine: engine,
    );

    await controller.initialize();
    await sourceAccessStarted.future;
    expect(controller.jobById('job-1')?.status, TranslationJobStatus.queued);
    await controller.pause('job-1');
    allowSourceAccess.complete();
    await _waitUntil(() => !controller.isJobRunning('job-1'));

    expect(controller.jobById('job-1')?.status, TranslationJobStatus.paused);
    expect(engine.requestedUnitIds, isEmpty);
  });

  test('job log failures do not block the failure state transition', () async {
    final engine = _FakeEngine();
    await jobRepository.save([_job(outputDirectory: outputDirectory)]);
    final controller = createController(
      session: _FakeSession(
        units: [_unit('unit-1')],
        repackError: StateError('simulated repack failure'),
      ),
      engine: engine,
      jobLogRepository: _ThrowingJobLogRepository(paths),
    );

    await controller.initialize();
    await _waitUntil(
      () =>
          controller.jobById('job-1')?.status ==
              TranslationJobStatus.waitingForAction &&
          !controller.isJobRunning('job-1'),
    );

    expect(
      controller.jobById('job-1')?.errorMessage,
      contains('simulated repack failure'),
    );
  });

  test('an older Calibre check cannot clear a newer in-flight check', () async {
    final converter = _ControlledBookConverter();
    final controller = createController(
      session: _FakeSession(units: const []),
      engine: _FakeEngine(),
      bookConverter: converter,
    );
    controller.calibreInstallation = const CalibreInstallation(
      executable: '/initial/ebook-convert',
      version: 'initial',
    );

    final older = controller.refreshCalibre(
      customExecutable: '/older/ebook-convert',
    );
    final newer = controller.refreshCalibre(
      customExecutable: '/newer/ebook-convert',
    );
    converter.complete(
      '/older/ebook-convert',
      const CalibreInstallation(
        executable: '/older/ebook-convert',
        version: 'older',
      ),
    );
    await older;

    expect(controller.checkingCalibre, isTrue);
    expect(
      controller.calibreInstallation?.executable,
      '/initial/ebook-convert',
    );

    converter.complete(
      '/newer/ebook-convert',
      const CalibreInstallation(
        executable: '/newer/ebook-convert',
        version: 'newer',
      ),
    );
    await newer;

    expect(controller.checkingCalibre, isFalse);
    expect(controller.calibreInstallation?.executable, '/newer/ebook-convert');
  });

  test(
    'a slower older Calibre check cannot overwrite the latest result',
    () async {
      final converter = _ControlledBookConverter();
      final controller = createController(
        session: _FakeSession(units: const []),
        engine: _FakeEngine(),
        bookConverter: converter,
      );

      final older = controller.refreshCalibre(
        customExecutable: '/older/ebook-convert',
      );
      final newer = controller.refreshCalibre(
        customExecutable: '/newer/ebook-convert',
      );
      converter.complete(
        '/newer/ebook-convert',
        const CalibreInstallation(
          executable: '/newer/ebook-convert',
          version: 'newer',
        ),
      );
      await newer;
      converter.complete(
        '/older/ebook-convert',
        const CalibreInstallation(
          executable: '/older/ebook-convert',
          version: 'older',
        ),
      );
      await older;

      expect(controller.checkingCalibre, isFalse);
      expect(
        controller.calibreInstallation?.executable,
        '/newer/ebook-convert',
      );
    },
  );

  test('MOBI jobs convert input and preserve source output format', () async {
    final session = _FakeSession(units: [_unit('unit-1')]);
    final converter = _FakeBookConverter();
    await jobRepository.save([
      _job(
        outputDirectory: outputDirectory,
        sourcePath: '/books/book.mobi',
        preserveSourceFormat: true,
      ),
    ]);
    final controller = createController(
      session: session,
      engine: _FakeEngine(),
      bookConverter: converter,
    );

    await controller.initialize();
    await _waitUntil(
      () =>
          controller.jobById('job-1')?.status ==
              TranslationJobStatus.completed &&
          !controller.isJobRunning('job-1'),
    );

    final completed = controller.jobById('job-1')!;
    expect(converter.conversions, hasLength(2));
    expect(converter.conversions.first.$1, endsWith('.mobi'));
    expect(converter.conversions.first.$2, endsWith('input.epub'));
    expect(converter.conversions.last.$1, endsWith('translated.epub'));
    expect(converter.conversions.last.$2, endsWith('.mobi'));
    expect(completed.outputPath, endsWith('.mobi'));
    expect(await controller.readJobLog('job-1'), isNotEmpty);
  });

  test('PDF jobs always produce EPUB output', () async {
    final session = _FakeSession(units: [_unit('unit-1')]);
    final converter = _FakeBookConverter();
    await jobRepository.save([
      _job(
        outputDirectory: outputDirectory,
        sourcePath: '/books/book.pdf',
        preserveSourceFormat: true,
      ),
    ]);
    final controller = createController(
      session: session,
      engine: _FakeEngine(),
      bookConverter: converter,
    );

    await controller.initialize();
    await _waitUntil(
      () =>
          controller.jobById('job-1')?.status ==
              TranslationJobStatus.completed &&
          !controller.isJobRunning('job-1'),
    );

    final completed = controller.jobById('job-1')!;
    // Only the input conversion runs; the translated EPUB is published as-is.
    expect(converter.conversions, hasLength(1));
    expect(converter.conversions.single.$1, endsWith('.pdf'));
    expect(completed.outputPath, endsWith('.epub'));
  });

  test(
    'MOBI jobs report the Calibre install command when unavailable',
    () async {
      await jobRepository.save([
        _job(outputDirectory: outputDirectory, sourcePath: '/books/book.mobi'),
      ]);
      final controller = createController(
        session: _FakeSession(units: [_unit('unit-1')]),
        engine: _FakeEngine(),
        bookConverter: _MissingBookConverter(),
      );

      await controller.initialize();
      await _waitUntil(
        () =>
            controller.jobById('job-1')?.status ==
                TranslationJobStatus.waitingForAction &&
            !controller.isJobRunning('job-1'),
      );

      expect(
        controller.jobById('job-1')?.errorMessage,
        contains('brew install --cask calibre'),
      );
    },
  );

  test('a single queued job runs exactly once even with spare slots', () async {
    final session = _FakeSession(units: [_unit('unit-1')]);
    final engine = _FakeEngine();
    await jobRepository.save([_job(outputDirectory: outputDirectory)]);
    final controller = createController(
      session: session,
      engine: engine,
      maximumConcurrentJobs: 2,
    );

    await controller.initialize();
    await _waitUntil(
      () =>
          controller.jobById('job-1')?.status ==
              TranslationJobStatus.completed &&
          !controller.isJobRunning('job-1'),
    );

    // The pump must never spawn duplicate runs for the same queued job.
    expect(engine.requestedUnitIds, ['unit-1']);
  });

  test('small units are batched into one engine request', () async {
    final session = _FakeSession(
      units: [_unit('unit-1'), _unit('unit-2'), _unit('unit-3')],
    );
    final engine = _BatchInspectingEngine();
    await jobRepository.save([_job(outputDirectory: outputDirectory)]);
    final controller = createController(
      session: session,
      maximumConcurrentJobs: 1,
      translationEngineFactory: (settings) => engine,
    );

    await controller.initialize();
    await _waitUntil(
      () =>
          controller.jobById('job-1')?.status ==
              TranslationJobStatus.completed &&
          !controller.isJobRunning('job-1'),
    );

    expect(engine.batches, hasLength(1));
    expect(engine.batches.single.map((unit) => unit.id), [
      'unit-1',
      'unit-2',
      'unit-3',
    ]);
  });

  test(
    'an incomplete batch response falls back to single-unit requests',
    () async {
      final session = _FakeSession(units: [_unit('unit-1'), _unit('unit-2')]);
      final engine = _IncompleteOnceEngine();
      await jobRepository.save([_job(outputDirectory: outputDirectory)]);
      final controller = createController(
        session: session,
        maximumConcurrentJobs: 1,
        translationEngineFactory: (settings) => engine,
      );

      await controller.initialize();
      await _waitUntil(
        () =>
            controller.jobById('job-1')?.status ==
                TranslationJobStatus.completed &&
            !controller.isJobRunning('job-1'),
      );

      expect(
        controller.jobById('job-1')?.status,
        TranslationJobStatus.completed,
      );
      expect(engine.requests.length, 2);
      // First request is the incomplete batch; the second covers the gap.
      expect(engine.requests.first.units, hasLength(2));
      expect(engine.requests.last.units, hasLength(1));
      final history = engine.requests.last.history;
      expect(history.map((m) => m['role']), ['user', 'assistant']);
      expect(history.first['content'], contains('unit-1'));
      expect(history.first['content'], isNot(contains('unit-2')));
      expect(history.last['content'], contains('translated'));
    },
  );

  test(
    'a failed multi-unit batch shrinks the window and requeues as a batch',
    () async {
      final session = _FakeSession(units: [_unit('unit-1'), _unit('unit-2')]);
      final engine = _FailBatchOnceEngine();
      await jobRepository.save([_job(outputDirectory: outputDirectory)]);
      final controller = createController(
        session: session,
        maximumConcurrentJobs: 1,
        translationEngineFactory: (_) => engine,
      );

      await controller.initialize();
      await _waitUntil(
        () =>
            controller.jobById('job-1')?.status ==
                TranslationJobStatus.completed &&
            !controller.isJobRunning('job-1'),
      );

      expect(engine.requests.length, 2);
      expect(engine.requests.first.units, hasLength(2));
      expect(engine.requests.last.units, hasLength(2));
      expect(controller.jobById('job-1')?.failedUnitIds, isEmpty);
    },
  );

  test(
    'mapping failure at the floor falls back to single-unit requests',
    () async {
      final session = _FakeSession(units: [_unit('unit-1'), _unit('unit-2')]);
      final engine = _FailBatchOnceEngine();
      await jobRepository.save([_job(outputDirectory: outputDirectory)]);
      final controller = createController(
        session: session,
        maximumConcurrentJobs: 1,
        // max == floor ⇒ first multi-unit failure goes straight to singles.
        maximumBatchCharacters: 12,
        translationEngineFactory: (_) => engine,
      );

      await controller.initialize();
      await _waitUntil(
        () =>
            controller.jobById('job-1')?.status ==
                TranslationJobStatus.completed &&
            !controller.isJobRunning('job-1'),
      );

      expect(engine.requests.length, 3);
      expect(engine.requests.first.units, hasLength(2));
      expect(engine.requests[1].units, hasLength(1));
      expect(engine.requests[2].units, hasLength(1));
    },
  );

  test('translation concurrency runs multiple batches in parallel', () async {
    await settingsRepository.save(
      AppSettings.defaults().copyWith(translationConcurrency: 2),
    );
    final session = _FakeSession(
      units: [
        _unit('unit-1'),
        _unit('unit-2'),
        _unit('unit-3', 'next'),
        _unit('unit-4', 'next'),
      ],
    );
    final gate = Completer<void>();
    var inFlight = 0;
    var maxInFlight = 0;
    await jobRepository.save([_job(outputDirectory: outputDirectory)]);
    final controller = createController(
      session: session,
      // Two default test units are 12 characters; three would exceed.
      maximumBatchCharacters: 12,
      translationEngineFactory: (_) => _GatedBatchEngine(
        gate: gate,
        onStart: () {
          inFlight++;
          if (inFlight > maxInFlight) maxInFlight = inFlight;
        },
        onEnd: () {
          inFlight--;
        },
      ),
    );

    await controller.initialize();
    await _waitUntil(() => maxInFlight >= 2, 'two batches in flight');
    gate.complete();
    await _waitUntil(
      () =>
          controller.jobById('job-1')?.status ==
              TranslationJobStatus.completed &&
          !controller.isJobRunning('job-1'),
    );

    expect(maxInFlight, greaterThanOrEqualTo(2));
    expect(controller.jobById('job-1')?.completedUnitIds, {
      'unit-1',
      'unit-2',
      'unit-3',
      'unit-4',
    });
  });

  test('paused jobs remain paused after application restart', () async {
    await jobRepository.save([
      _job(
        outputDirectory: outputDirectory,
      ).copyWith(status: TranslationJobStatus.paused),
    ]);
    final controller = createController(
      session: _FakeSession(units: [_unit('unit-1')]),
      engine: _FakeEngine(),
    );

    await controller.initialize();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(controller.jobById('job-1')?.status, TranslationJobStatus.paused);
  });

  test(
    'retranslate all clears progress and requests every unit again',
    () async {
      final session = _FakeSession(units: [_unit('unit-1'), _unit('unit-2')]);
      final engine = _FakeEngine();
      await jobRepository.save([_job(outputDirectory: outputDirectory)]);
      final controller = createController(session: session, engine: engine);

      await controller.initialize();
      await _waitUntil(
        () =>
            controller.jobById('job-1')?.status ==
                TranslationJobStatus.completed &&
            !controller.isJobRunning('job-1'),
      );
      await controller.retranslateAll('job-1');
      await _waitUntil(
        () =>
            controller.jobById('job-1')?.status ==
                TranslationJobStatus.completed &&
            engine.requestedUnitIds.length == 4 &&
            !controller.isJobRunning('job-1'),
      );

      expect(engine.requestedUnitIds, ['unit-1', 'unit-2', 'unit-1', 'unit-2']);
      expect(controller.jobById('job-1')?.completedUnitIds, {
        'unit-1',
        'unit-2',
      });
    },
  );

  test('cancel during translation persistence remains abandoned', () async {
    final saveStarted = Completer<void>();
    final allowSave = Completer<void>();
    final session = _FakeSession(
      units: [_unit('unit-1')],
      saveStarted: saveStarted,
      allowSave: allowSave,
    );
    final engine = _FakeEngine();
    await jobRepository.save([_job(outputDirectory: outputDirectory)]);
    final controller = createController(session: session, engine: engine);

    await controller.initialize();
    await saveStarted.future;
    await controller.abandon('job-1');
    allowSave.complete();
    await engine.closed.future;
    await _waitUntil(() => !paths.workspaceFor('job-1').existsSync());

    expect(controller.jobById('job-1')?.status, TranslationJobStatus.abandoned);
    expect(outputDirectory.listSync().whereType<File>(), isEmpty);
  });

  test('missing transcript entries reset persisted completion state', () async {
    final workspace = paths.workspaceFor('job-1');
    await workspace.create(recursive: true);
    await File(
      '${workspace.path}/epub-workspace.json',
    ).writeAsString('fake manifest');
    final session = _FakeSession(
      units: [_unit('unit-1'), _unit('unit-2')],
      recordedUnitIds: const {},
    );
    final engine = _FakeEngine();
    await jobRepository.save([
      _job(
        outputDirectory: outputDirectory,
        totalUnits: 2,
        completedUnitIds: const {'unit-1'},
      ),
    ]);
    final controller = createController(session: session, engine: engine);

    await controller.initialize();
    await _waitUntil(
      () =>
          controller.jobById('job-1')?.status ==
              TranslationJobStatus.completed &&
          !workspace.existsSync(),
    );

    expect(engine.requestedUnitIds, ['unit-1', 'unit-2']);
    expect(controller.jobById('job-1')?.completedUnitIds, {'unit-1', 'unit-2'});
  });

  test('unfinished legacy cache workspace is migrated and resumed', () async {
    final legacyWorkspace = paths.legacyWorkspaceFor('job-1');
    final incompleteCurrentWorkspace = paths.workspaceFor('job-1');
    await legacyWorkspace.create(recursive: true);
    await incompleteCurrentWorkspace.create(recursive: true);
    await File(
      '${incompleteCurrentWorkspace.path}/incomplete',
    ).writeAsString('stale');
    await File(
      '${legacyWorkspace.path}/epub-workspace.json',
    ).writeAsString('fake manifest');
    final session = _FakeSession(
      units: [_unit('unit-1'), _unit('unit-2')],
      recordedUnitIds: const {'unit-1'},
    );
    final engine = _FakeEngine();
    await jobRepository.save([
      _job(
        outputDirectory: outputDirectory,
        totalUnits: 2,
        completedUnitIds: const {'unit-1'},
      ),
    ]);
    final controller = createController(session: session, engine: engine);

    await controller.initialize();
    await _waitUntil(
      () =>
          controller.jobById('job-1')?.status == TranslationJobStatus.completed,
    );

    expect(engine.requestedUnitIds, ['unit-2']);
    expect(session.savedUnitIds, ['unit-2']);
    expect(await legacyWorkspace.exists(), isFalse);
  });

  test('repack failure clears the cancelled output reservation path', () async {
    final session = _FakeSession(
      units: [_unit('unit-1')],
      repackError: StateError('repack failed'),
    );
    final engine = _FakeEngine();
    await jobRepository.save([_job(outputDirectory: outputDirectory)]);
    final controller = createController(session: session, engine: engine);

    await controller.initialize();
    await _waitUntil(
      () =>
          controller.jobById('job-1')?.status ==
          TranslationJobStatus.waitingForAction,
    );
    await engine.closed.future;
    await _waitUntilAsync(() async {
      final stored = (await jobRepository.load()).single;
      return stored.status == TranslationJobStatus.waitingForAction &&
          stored.outputPath == null;
    });

    expect(controller.jobById('job-1')?.outputPath, isNull);
    expect(outputDirectory.listSync(), isEmpty);
  });

  test(
    'cancel during repack removes staging and never publishes output',
    () async {
      final repackStarted = Completer<void>();
      final allowRepack = Completer<void>();
      final session = _FakeSession(
        units: [_unit('unit-1')],
        repackStarted: repackStarted,
        allowRepack: allowRepack,
      );
      await jobRepository.save([_job(outputDirectory: outputDirectory)]);
      final controller = createController(
        session: session,
        engine: _FakeEngine(),
      );

      await controller.initialize();
      await repackStarted.future;
      await controller.abandon('job-1');
      allowRepack.complete();
      await _waitUntil(
        () =>
            !paths.workspaceFor('job-1').existsSync() &&
            outputDirectory.listSync().isEmpty,
      );

      expect(
        controller.jobById('job-1')?.status,
        TranslationJobStatus.abandoned,
      );
      expect(controller.jobById('job-1')?.outputPath, isNull);
      expect(outputDirectory.listSync(), isEmpty);
    },
  );

  test(
    'startup cleans an interrupted output only when its marker is owned',
    () async {
      const allocator = OutputFileAllocator();
      final reservation = await allocator.reserve(
        directory: outputDirectory,
        sourcePath: '/books/book.epub',
        targetLanguage: 'English',
        jobId: 'job-1',
      );
      await reservation.staging.writeAsString('complete but interrupted');
      await reservation.publish();
      expect(await reservation.output.exists(), isTrue);
      await jobRepository.save([
        _job(outputDirectory: outputDirectory).copyWith(
          status: TranslationJobStatus.repacking,
          outputPath: reservation.output.path,
        ),
      ]);
      final controller = createController(
        session: _FakeSession(units: [_unit('unit-1')]),
        engine: _FakeEngine(),
      );

      await controller.initialize();

      final recovered = controller.jobById('job-1')!;
      expect(recovered.status, TranslationJobStatus.waitingForAction);
      expect(recovered.outputPath, isNull);
      expect(await reservation.staging.exists(), isFalse);
      expect(await reservation.output.exists(), isFalse);
      expect(outputDirectory.listSync(), isEmpty);
    },
  );

  test(
    'startup removes current and legacy workspaces for completed jobs',
    () async {
      final currentWorkspace = paths.workspaceFor('job-1');
      final legacyWorkspace = paths.legacyWorkspaceFor('job-1');
      await currentWorkspace.create(recursive: true);
      await legacyWorkspace.create(recursive: true);
      await jobRepository.save([
        _job(
          outputDirectory: outputDirectory,
        ).copyWith(status: TranslationJobStatus.completed),
      ]);
      final controller = createController(
        session: _FakeSession(units: const <TranslationUnit>[]),
        engine: _FakeEngine(),
      );

      await controller.initialize();

      expect(await currentWorkspace.exists(), isFalse);
      expect(await legacyWorkspace.exists(), isFalse);
      expect(
        controller.jobById('job-1')?.status,
        TranslationJobStatus.completed,
      );
    },
  );
}

TranslationJob _job({
  required Directory outputDirectory,
  String sourcePath = '/books/book.epub',
  int totalUnits = 0,
  Set<String> completedUnitIds = const {},
  bool keepOriginal = false,
  bool preserveSourceFormat = false,
}) => TranslationJob(
  id: 'job-1',
  sourcePath: sourcePath,
  sourceBookmark: sourcePath,
  outputDirectory: outputDirectory.path,
  outputDirectoryBookmark: outputDirectory.path,
  targetLanguage: 'English',
  keepOriginal: keepOriginal,
  preserveSourceFormat: preserveSourceFormat,
  provider: TranslationProvider.deepseek,
  createdAt: DateTime.utc(2026),
  status: TranslationJobStatus.queued,
  totalUnits: totalUnits,
  completedUnitIds: completedUnitIds,
  failedUnitIds: const {},
);

TranslationUnit _unit(String id, [String chapter = 'chapter.xhtml']) =>
    TranslationUnit(
      id: id,
      resourcePath: chapter,
      kind: 'p',
      fragments: [
        TranslationFragment(
          id: 'fragment-$id',
          sourceText: id,
          sourceHash: 'hash-$id',
          startOffset: 0,
          endOffset: id.length,
        ),
      ],
    );

Future<void> _waitUntil(bool Function() condition, [String? what]) async {
  for (var attempt = 0; attempt < 200; attempt++) {
    if (condition()) {
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  final suffix = what == null ? '.' : ': $what';
  fail('Timed out waiting for the job state to change$suffix');
}

Future<void> _waitUntilAsync(Future<bool> Function() condition) async {
  for (var attempt = 0; attempt < 200; attempt++) {
    if (await condition()) {
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('Timed out waiting for the persisted job state to change.');
}

final class _FakeCodec implements EbookCodec {
  const _FakeCodec(this.session);

  final _FakeSession session;

  @override
  String get format => 'epub';

  @override
  bool supports(File source) => true;

  @override
  Future<EbookSession> unpack(
    File source, {
    required Directory workspace,
  }) async {
    session.savedTranslations.clear();
    session.currentWorkspace = workspace;
    await workspace.create(recursive: true);
    await File(
      '${workspace.path}/epub-workspace.json',
    ).writeAsString('fake manifest');
    return session;
  }

  @override
  Future<EbookSession> restore(Directory workspace) async {
    session.currentWorkspace = workspace;
    return session;
  }
}

final class _FakeSession implements EbookSession {
  _FakeSession({
    required this.units,
    Set<String>? recordedUnitIds,
    this.saveStarted,
    this.allowSave,
    this.repackStarted,
    this.allowRepack,
    this.repackError,
  }) : recordedUnitIds = recordedUnitIds ?? {};

  final List<TranslationUnit> units;
  final Set<String> recordedUnitIds;
  final Completer<void>? saveStarted;
  final Completer<void>? allowSave;
  final Completer<void>? repackStarted;
  final Completer<void>? allowRepack;
  final Object? repackError;
  final List<String> savedUnitIds = [];
  bool? repackKeepOriginal;
  Directory currentWorkspace = Directory.systemTemp;

  @override
  EbookPackageInfo get packageInfo => const EbookPackageInfo(
    format: 'epub',
    title: 'Test book',
    identifier: 'test-book',
    sourcePath: '/books/book.epub',
    resourceCount: 1,
  );

  @override
  Directory get workspace => currentWorkspace;

  @override
  Stream<TranslationUnit> readTranslationUnits() => Stream.fromIterable(units);

  @override
  Future<Set<String>> recordedTranslationUnitIds() async => {
    ...recordedUnitIds,
    ...savedUnitIds,
  };

  @override
  Future<Map<String, TranslatedUnit>> readRecordedTranslations() async => {
    for (final id in recordedUnitIds)
      id: TranslatedUnit(unitId: id, text: 'saved $id'),
    if (currentWorkspace.existsSync() &&
        File('${currentWorkspace.path}/epub-workspace.json').existsSync())
      ...savedTranslations,
  };
  final savedTranslations = <String, TranslatedUnit>{};

  @override
  Future<void> saveTranslation(
    TranslationUnit source,
    TranslatedUnit translation,
  ) async {
    if (saveStarted != null && !saveStarted!.isCompleted) {
      saveStarted!.complete();
    }
    await allowSave?.future;
    savedTranslations[source.id] = translation;
    savedUnitIds.add(source.id);
  }

  @override
  Future<File> repack(File output, {bool keepOriginal = false}) async {
    repackKeepOriginal = keepOriginal;
    if (repackStarted != null && !repackStarted!.isCompleted) {
      repackStarted!.complete();
    }
    await output.writeAsString('partial');
    if (repackError != null) {
      throw repackError!;
    }
    await allowRepack?.future;
    await output.writeAsString(savedUnitIds.join(','));
    return output;
  }
}

/// Records every request's units and answers with framed per-unit completions.
final class _BatchInspectingEngine implements TranslationEngine {
  final List<List<TranslationUnit>> batches = [];

  @override
  String get id => 'batch-inspecting';

  @override
  Stream<TranslationEvent> translate(TranslationRequest request) async* {
    batches.add(request.units);
    for (var index = 0; index < request.units.length; index++) {
      yield TranslationCompleted(
        TranslatedUnit(unitId: request.units[index].id, text: 't$index'),
      );
    }
  }

  @override
  void close() {}
}

/// Answers the first (batched) request with a completion for only some units
/// so the controller must fall back to single-unit requests for the rest.
final class _IncompleteOnceEngine implements TranslationEngine {
  final List<TranslationRequest> requests = [];
  var _seenBatch = false;

  @override
  String get id => 'incomplete-once';

  @override
  Stream<TranslationEvent> translate(TranslationRequest request) async* {
    requests.add(request);
    if (!_seenBatch && request.units.length > 1) {
      _seenBatch = true;
      yield TranslationCompleted(
        TranslatedUnit(
          unitId: request.units.first.id,
          text: 'translated ${request.units.first.id}',
        ),
      );
      return;
    }
    for (final unit in request.units) {
      yield TranslationCompleted(
        TranslatedUnit(unitId: unit.id, text: 'translated ${unit.id}'),
      );
    }
  }

  @override
  void close() {}
}

/// Fails the first multi-unit request entirely, then succeeds on singles.
final class _FailBatchOnceEngine implements TranslationEngine {
  final List<TranslationRequest> requests = [];
  var _failedBatch = false;

  @override
  String get id => 'fail-batch-once';

  @override
  Stream<TranslationEvent> translate(TranslationRequest request) async* {
    requests.add(request);
    if (!_failedBatch && request.units.length > 1) {
      _failedBatch = true;
      yield const TranslationFailed(
        'simulated mapping failure\nsource[0] id=unit-1 Hello',
      );
      return;
    }
    for (final unit in request.units) {
      yield TranslationCompleted(
        TranslatedUnit(unitId: unit.id, text: 'translated ${unit.id}'),
      );
    }
  }

  @override
  void close() {}
}

/// Holds each batch open until [gate] completes so concurrency can be observed.
final class _GatedBatchEngine implements TranslationEngine {
  _GatedBatchEngine({
    required this.gate,
    required this.onStart,
    required this.onEnd,
  });

  final Completer<void> gate;
  final void Function() onStart;
  final void Function() onEnd;

  @override
  String get id => 'gated-batch';

  @override
  Stream<TranslationEvent> translate(TranslationRequest request) async* {
    onStart();
    try {
      await gate.future;
      for (final unit in request.units) {
        yield TranslationCompleted(
          TranslatedUnit(unitId: unit.id, text: 'translated ${unit.id}'),
        );
      }
    } finally {
      onEnd();
    }
  }

  @override
  void close() {}
}

final class _FakeEngine implements TranslationEngine {
  final List<String> requestedUnitIds = [];
  final Completer<void> closed = Completer<void>();

  @override
  String get id => 'fake';

  @override
  Stream<TranslationEvent> translate(TranslationRequest request) async* {
    for (final unit in request.units) {
      requestedUnitIds.add(unit.id);
      yield TranslationCompleted(
        TranslatedUnit(unitId: unit.id, text: 'translated ${unit.sourceText}'),
      );
    }
  }

  @override
  void close() {
    if (!closed.isCompleted) {
      closed.complete();
    }
  }
}

final class _PauseOnceEngine implements TranslationEngine {
  final Completer<void> firstRequestStarted = Completer<void>();
  final List<String> requestedUnitIds = [];
  var _pausedOnce = false;

  @override
  String get id => 'pause-once';

  @override
  Stream<TranslationEvent> translate(TranslationRequest request) async* {
    for (final u in request.units) {
      requestedUnitIds.add(u.id);
    }
    if (!_pausedOnce) {
      _pausedOnce = true;
      firstRequestStarted.complete();
      await request.cancellationToken.whenCancelled;
      yield const TranslationCancelled();
      return;
    }
    for (final unit in request.units) {
      yield TranslationCompleted(
        TranslatedUnit(unitId: unit.id, text: 'translated ${unit.sourceText}'),
      );
    }
  }

  @override
  void close() {}
}

final class _FailOnceEngine implements TranslationEngine {
  _FailOnceEngine(this.unitToFail);

  final String unitToFail;
  final List<String> requestedUnitIds = [];
  var _failed = false;

  @override
  String get id => 'fail-once';

  @override
  Stream<TranslationEvent> translate(TranslationRequest request) async* {
    for (final u in request.units) {
      requestedUnitIds.add(u.id);
    }
    if (!_failed && request.units.first.id == unitToFail) {
      _failed = true;
      yield const TranslationFailed('simulated failure');
      return;
    }
    yield TranslationCompleted(
      TranslatedUnit(
        unitId: request.units.first.id,
        text: 'translated ${request.units.first.sourceText}',
      ),
    );
  }

  @override
  void close() {}
}

final class _SelectiveFailureEngine implements TranslationEngine {
  _SelectiveFailureEngine({
    required this.failedUnitIds,
    required this.requestedUnitIds,
  });

  final Set<String> failedUnitIds;
  final List<String> requestedUnitIds;
  bool closed = false;

  @override
  String get id => 'selective-failure';

  @override
  Stream<TranslationEvent> translate(TranslationRequest request) async* {
    for (final u in request.units) {
      requestedUnitIds.add(u.id);
    }
    if (failedUnitIds.any(request.units.map((u) => u.id).contains)) {
      yield const TranslationFailed('simulated engine failure');
      return;
    }
    yield TranslationCompleted(
      TranslatedUnit(
        unitId: request.units.first.id,
        text: 'translated ${request.units.first.sourceText}',
      ),
    );
  }

  @override
  void close() {
    closed = true;
  }
}

final class _ThrowingJobLogRepository extends JobLogRepository {
  _ThrowingJobLogRepository(super.paths);

  @override
  Future<void> append(
    String jobId,
    String message, {
    JobLogLevel level = JobLogLevel.info,
    Iterable<String> secrets = const [],
  }) async {
    throw const FileSystemException('simulated read-only log directory');
  }
}

final class _ControlledBookConverter implements BookConverter {
  final Map<String, Completer<CalibreInstallation?>> _responses = {};

  @override
  Future<CalibreInstallation?> detect({String customExecutable = ''}) =>
      _responses
          .putIfAbsent(
            customExecutable,
            () => Completer<CalibreInstallation?>(),
          )
          .future;

  void complete(String executable, CalibreInstallation? installation) {
    _responses[executable]!.complete(installation);
  }

  @override
  Future<void> convert({
    required String executable,
    required File input,
    required File output,
    List<String> extraArguments = const [],
  }) => throw UnsupportedError('Conversion is not used by this test.');
}

final class _FakeBookConverter implements BookConverter {
  final List<(String, String)> conversions = [];

  @override
  Future<CalibreInstallation?> detect({String customExecutable = ''}) async =>
      const CalibreInstallation(
        executable: '/fake/ebook-convert',
        version: 'ebook-convert test',
      );

  @override
  Future<void> convert({
    required String executable,
    required File input,
    required File output,
    List<String> extraArguments = const [],
  }) async {
    conversions.add((input.path, output.path));
    await output.parent.create(recursive: true);
    await output.writeAsString('converted');
  }
}

final class _MissingBookConverter implements BookConverter {
  @override
  Future<CalibreInstallation?> detect({String customExecutable = ''}) async =>
      null;

  @override
  Future<void> convert({
    required String executable,
    required File input,
    required File output,
    List<String> extraArguments = const [],
  }) => throw StateError('convert should not be called');
}

final class _PauseThirdBatch implements TranslationEngine {
  final requests = <TranslationRequest>[];
  final thirdStarted = Completer<void>();
  @override
  String get id => 'pause-third';
  @override
  Stream<TranslationEvent> translate(TranslationRequest request) async* {
    requests.add(request);
    if (requests.length == 3) {
      thirdStarted.complete();
      await request.cancellationToken.whenCancelled;
      yield const TranslationCancelled();
      return;
    }
    for (final unit in request.units) {
      final text = 'translation ${unit.id}';
      yield TranslationCompleted(
        TranslatedUnit(
          unitId: unit.id,
          text: text,
          responseLine: '{ "id": "${unit.id}", "text": "$text" }',
        ),
      );
    }
  }

  @override
  void close() {}
}
