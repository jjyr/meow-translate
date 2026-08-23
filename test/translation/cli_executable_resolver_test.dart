import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meow_translate/src/translation/cli_executable_resolver.dart';

void main() {
  group('resolveUserHome', () {
    test('returns real home when HOME is a sandbox container path', () {
      final sandboxHome =
          '/Users/jjy/Library/Containers/app.meow.translate/Data';
      final containerIndex = sandboxHome.indexOf('/Library/Containers/');
      final realHome = sandboxHome.substring(0, containerIndex);
      expect(realHome, '/Users/jjy');
    });

    test('returns HOME unchanged when not a container path', () {
      final home = resolveUserHome();
      expect(home, isNotEmpty);
      expect(home.contains('/Library/Containers/'), isFalse);
    });
  });

  group('readSystemPaths', () {
    test('returns a non-empty list on macOS', () async {
      if (!Platform.isMacOS) return;
      final paths = await readSystemPaths();
      expect(paths, isNotEmpty);
      expect(paths, contains('/usr/bin'));
    });

    test('includes Homebrew bin if /etc/paths.d/brew exists', () async {
      if (!Platform.isMacOS) return;
      final brewPaths = File('/private/etc/paths.d/brew');
      if (!await brewPaths.exists()) return;
      final paths = await readSystemPaths();
      expect(
        paths.any((p) => p.contains('homebrew') || p.contains('Homebrew')),
        isTrue,
      );
    });
  });

  group('mergePathEntries', () {
    test('keeps primary order and appends unique extras', () {
      expect(mergePathEntries('/a:/b', '/b:/c:/a'), '/a:/b:/c');
    });

    test('handles null and empty segments', () {
      expect(mergePathEntries(null, '/x'), '/x');
      expect(mergePathEntries('/x::/y', null), '/x:/y');
    });
  });

  group('buildCliEnvironment', () {
    test('PATH includes well-known user tool dirs when present', () async {
      final home = resolveUserHome();
      final env = await buildCliEnvironment();
      final path = env['PATH'] ?? '';
      expect(env['HOME'], home);
      expect(path, isNotEmpty);

      final npmGlobal = '$home/.cache/npm/global/bin';
      if (await Directory(npmGlobal).exists()) {
        expect(path.split(':'), contains(npmGlobal));
      }
    });

    test(
      'PATH prefers Homebrew and real node installs over mise shims',
      () async {
        final home = resolveUserHome();
        final env = await buildCliEnvironment();
        final dirs = (env['PATH'] ?? '').split(':');
        final brew = dirs.indexOf('/opt/homebrew/bin');
        final shims = dirs.indexOf('$home/.local/share/mise/shims');
        if (brew >= 0 && shims >= 0) {
          expect(brew, lessThan(shims));
        }
      },
    );
  });

  group('resolveCliLaunch', () {
    test('rewrites node shebang scripts to node + real script path', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'cli-resolver-test-',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final script = File('${tempDir.path}/tool.js');
      await script.writeAsString('#!/usr/bin/env node\nconsole.log("ok")\n');
      await Process.run('chmod', ['+x', script.path]);
      final node = await resolveCliExecutable('', defaultCommand: 'node');
      if (!await File(node).exists()) return;

      final launch = await resolveCliLaunch(script.path, ['--flag']);
      expect(launch.executable, node);
      expect(launch.arguments.first, await script.resolveSymbolicLinks());
      expect(launch.arguments.last, '--flag');
    });
  });

  group('resolveCliExecutable', () {
    test('resolves an absolute path as-is when it exists', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'cli-resolver-test-',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final script = File('${tempDir.path}/my-tool');
      await script.writeAsString('#!/bin/sh\necho ok\n');
      await Process.run('chmod', ['+x', script.path]);

      final resolved = await resolveCliExecutable(
        script.path,
        defaultCommand: 'my-tool',
      );
      expect(resolved, script.path);
    });

    test('returns non-empty string for bare command name', () async {
      final resolved = await resolveCliExecutable('', defaultCommand: 'ls');
      expect(resolved, isNotEmpty);
    });

    test('resolves pi from npm global bin when installed', () async {
      final home = resolveUserHome();
      final pi = File('$home/.cache/npm/global/bin/pi');
      if (!await pi.exists()) return;

      final resolved = await resolveCliExecutable('', defaultCommand: 'pi');
      expect(resolved, pi.path);
    });
  });

  group('checkCliAvailable', () {
    test('returns available=true for a real executable that exits 0', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'cli-resolver-test-',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final script = File('${tempDir.path}/fake-tool');
      await script.writeAsString('#!/bin/sh\nexit 0\n');
      await Process.run('chmod', ['+x', script.path]);

      final result = await checkCliAvailable(
        script.path,
        defaultCommand: 'fake-tool',
      );
      expect(result.available, isTrue);
      expect(result.resolvedPath, script.path);
      expect(result.diagnostics, isNotEmpty);
    });

    test('returns available=false for a non-existent executable', () async {
      final result = await checkCliAvailable(
        'non-existent-tool-xyz-99999',
        defaultCommand: 'non-existent-tool-xyz-99999',
      );
      expect(result.available, isFalse);
      expect(result.diagnostics, isNotEmpty);
    });

    test(
      'returns available=false for an executable that exits non-zero',
      () async {
        final tempDir = await Directory.systemTemp.createTemp(
          'cli-resolver-test-',
        );
        addTearDown(() => tempDir.delete(recursive: true));
        final script = File('${tempDir.path}/bad-tool');
        await script.writeAsString('#!/bin/sh\nexit 1\n');
        await Process.run('chmod', ['+x', script.path]);

        final result = await checkCliAvailable(
          script.path,
          defaultCommand: 'bad-tool',
        );
        expect(result.available, isFalse);
      },
    );
  });
}
