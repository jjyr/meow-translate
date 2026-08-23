import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as path;

/// Resolves the real user home directory even when running inside a macOS App Sandbox.
///
/// In App Sandbox, [HOME] is the container path
/// (`~/Library/Containers/<bundle-id>/Data`), not the user's actual home.
/// We strip the container suffix to get the real home so that tool paths like
/// `~/.local/share/mise/shims` resolve correctly.
String resolveUserHome() {
  final envHome = Platform.environment['HOME'];
  if (envHome != null && envHome.isNotEmpty) {
    final containerIndex = envHome.indexOf('/Library/Containers/');
    if (containerIndex != -1) {
      return envHome.substring(0, containerIndex);
    }
    return envHome;
  }
  final user = Platform.environment['USER'] ?? Platform.environment['LOGNAME'];
  if (user != null && user.isNotEmpty) {
    if (Platform.isMacOS) return '/Users/$user';
    if (Platform.isLinux) return '/home/$user';
  }
  return '';
}

// ---------------------------------------------------------------------------
// CLI environment
// ---------------------------------------------------------------------------

/// Cached CLI environment. Populated lazily on first call.
Map<String, String>? _cliEnvCache;

/// Builds the environment used for CLI resolution and subprocesses.
///
/// Always merges well-known user tool directories (npm global, mise, …) into
/// PATH. A non-interactive `zsh -l` often succeeds with a minimal PATH because
/// many users only extend PATH in `.zshrc` (interactive), so login-shell env
/// alone is not trustworthy inside the App Sandbox.
///
/// Requires App Sandbox home-relative temporary exceptions so Node-based CLIs
/// (e.g. `pi`) can read npm `lib/node_modules` and config dirs (see macos
/// entitlements).
Future<Map<String, String>> buildCliEnvironment() async {
  if (_cliEnvCache != null) return _cliEnvCache!;

  final augmented = await _buildAugmentedEnvironment();
  final login = await _captureLoginShellEnvironment();
  if (login == null) {
    _cliEnvCache = augmented;
    return augmented;
  }

  final home = resolveUserHome();
  final merged = <String, String>{
    ...augmented,
    ...login,
    if (home.isNotEmpty) 'HOME': home,
    'PATH': mergePathEntries(login['PATH'], augmented['PATH']),
  };
  _cliEnvCache = merged;
  return merged;
}

/// Visible for tests. Prefers [primary] order, then appends unique [extra] dirs.
String mergePathEntries(String? primary, String? extra) {
  final sep = Platform.isWindows ? ';' : ':';
  final seen = <String>{};
  final out = <String>[];
  for (final raw in [primary ?? '', extra ?? '']) {
    for (final dir in raw.split(sep)) {
      final trimmed = dir.trim();
      if (trimmed.isEmpty || !seen.add(trimmed)) continue;
      out.add(trimmed);
    }
  }
  return out.join(sep);
}

Future<Map<String, String>?> _captureLoginShellEnvironment() async {
  final home = resolveUserHome();
  final baseEnv = <String, String>{
    ...Platform.environment,
    if (home.isNotEmpty) 'HOME': home,
  };

  for (final shell in ['/bin/zsh', '/bin/bash']) {
    if (!await File(shell).exists()) continue;
    try {
      final result = await Process.run(shell, [
        '-l',
        '-c',
        'env',
      ], environment: baseEnv).timeout(const Duration(seconds: 5));

      if (result.exitCode == 0) {
        final env = _parseEnvOutput(result.stdout.toString());
        if (env.isNotEmpty) {
          if (home.isNotEmpty) env['HOME'] = home;
          return env;
        }
      }
    } on Object {
      // Try next shell
    }
  }
  return null;
}

/// Retained name for callers/tests; delegates to [buildCliEnvironment].
Future<Map<String, String>> getLoginShellEnvironment() => buildCliEnvironment();

Map<String, String> _parseEnvOutput(String output) {
  final env = <String, String>{};
  for (final line in output.split('\n')) {
    final idx = line.indexOf('=');
    if (idx > 0) {
      env[line.substring(0, idx)] = line.substring(idx + 1);
    }
  }
  return env;
}

// ---------------------------------------------------------------------------
// Augmented PATH: /etc/paths + well-known user dirs
// ---------------------------------------------------------------------------

/// Reads `/etc/paths` and all files in `/etc/paths.d/` — the macOS canonical
/// source of system PATH entries used by `/usr/libexec/path_helper`.
Future<List<String>> readSystemPaths() async {
  final paths = <String>[];
  await _appendPathFile(File('/private/etc/paths'), paths);
  final pathsD = Directory('/private/etc/paths.d');
  if (await pathsD.exists()) {
    try {
      await for (final entity in pathsD.list()) {
        if (entity is File) await _appendPathFile(entity, paths);
      }
    } on Object {
      // ignore
    }
  }
  return paths;
}

Future<void> _appendPathFile(File file, List<String> out) async {
  try {
    if (!await file.exists()) return;
    final lines = (await file.readAsString()).split('\n');
    out.addAll(lines.map((l) => l.trim()).where((l) => l.isNotEmpty));
  } on Object {
    // ignore unreadable files
  }
}

/// Scans well-known user tool directories and returns those that exist.
///
/// Real interpreter installs are listed before mise/nvm shims so
/// `#!/usr/bin/env node` does not pick a shim that only dispatches through
/// another binary.
Future<List<String>> _getUserToolPaths(String home) async {
  if (home.isEmpty) return [];

  final preferred = <String>[
    '$home/.cache/npm/global/bin',
    '$home/.npm-global/bin',
    '$home/.local/bin',
    '$home/bin',
    '$home/.cargo/bin',
    '$home/.bun/bin',
    '$home/.yarn/bin',
    '$home/.deno/bin',
    '$home/go/bin',
    '$home/.npm/bin',
  ];

  final shims = <String>[
    '$home/.local/share/mise/shims',
  ];

  // Scan mise node installs: ~/.local/share/mise/installs/node/*/bin
  final miseNodeBins = <String>[];
  final miseNodeDir = Directory('$home/.local/share/mise/installs/node');
  if (await miseNodeDir.exists()) {
    try {
      await for (final ver in miseNodeDir.list()) {
        if (ver is Directory) {
          final binDir = Directory('${ver.path}/bin');
          if (await binDir.exists()) miseNodeBins.add(binDir.path);
        }
      }
    } on Object {
      // ignore
    }
  }

  // Scan nvm: ~/.nvm/versions/node/*/bin
  final nvmNodeBins = <String>[];
  final nvmNodeDir = Directory('$home/.nvm/versions/node');
  if (await nvmNodeDir.exists()) {
    try {
      await for (final ver in nvmNodeDir.list()) {
        if (ver is Directory) {
          final binDir = Directory('${ver.path}/bin');
          if (await binDir.exists()) nvmNodeBins.add(binDir.path);
        }
      }
    } on Object {
      // ignore
    }
  }

  final ordered = <String>[
    ...miseNodeBins,
    ...nvmNodeBins,
    ...preferred,
    ...shims,
  ];
  final existing = <String>[];
  for (final dir in ordered) {
    try {
      if (await Directory(dir).exists()) existing.add(dir);
    } on Object {
      // ignore
    }
  }
  return existing;
}

Future<Map<String, String>> _buildAugmentedEnvironment() async {
  final home = resolveUserHome();
  final systemPaths = await readSystemPaths();
  final userPaths = await _getUserToolPaths(home);

  final envPathDirs = (Platform.environment['PATH'] ?? '')
      .split(Platform.isWindows ? ';' : ':')
      .map((d) => d.trim())
      .where((d) => d.isNotEmpty)
      .where((d) => !d.endsWith('/.local/share/mise/shims'))
      .toList();

  // Homebrew and real node installs before any leftover shim directories from
  // the process environment.
  final allPaths = <String>{
    '/opt/homebrew/bin',
    '/opt/homebrew/sbin',
    '/usr/local/bin',
    ...userPaths,
    ...envPathDirs,
    ...systemPaths,
    '/usr/bin',
    '/bin',
    '/usr/sbin',
    '/sbin',
  }.toList();

  return {
    ...Platform.environment,
    if (home.isNotEmpty) 'HOME': home,
    'PATH': allPaths.join(Platform.isWindows ? ';' : ':'),
  };
}

// ---------------------------------------------------------------------------
// Executable resolution
// ---------------------------------------------------------------------------

/// Resolves the absolute path of a CLI command.
///
/// Strategy:
/// 1. Walk the augmented PATH from [buildCliEnvironment] (sandbox-reliable).
/// 2. Login shell `which` as a secondary hint.
/// 3. Return the bare command name if unresolved.
Future<String> resolveCliExecutable(
  String customExecutable, {
  required String defaultCommand,
}) async {
  var target = customExecutable.trim();
  if (target.isEmpty) target = defaultCommand;

  final home = resolveUserHome();

  // Tilde expansion
  if (target.startsWith('~/') && home.isNotEmpty) {
    target = path.join(home, target.substring(2));
  }

  // Absolute / relative path — return as-is
  if (target.contains(Platform.pathSeparator)) return target;

  // 1. Walk augmented PATH (includes npm global / mise even when .zshrc is skipped)
  final env = await buildCliEnvironment();
  final dirs = (env['PATH'] ?? '')
      .split(Platform.isWindows ? ';' : ':')
      .where((d) => d.isNotEmpty);
  for (final dir in dirs) {
    final candidate = path.join(dir, target);
    if (await _isRunnable(candidate)) return candidate;
  }

  // 2. Login shell which (may help outside sandbox / when PATH lives in profiles)
  final shellResolved = await _resolveViaLoginShell(target, home: home);
  if (shellResolved != null) return shellResolved;

  return target;
}

Future<bool> _isRunnable(String candidate) async {
  try {
    final type = await FileSystemEntity.type(candidate, followLinks: false);
    if (type == FileSystemEntityType.notFound) return false;
    // Symlink or file: confirm the path is usable (followLinks for the target).
    return await File(candidate).exists();
  } on Object {
    return false;
  }
}

Future<String?> _resolveViaLoginShell(
  String command, {
  required String home,
}) async {
  final env = await buildCliEnvironment();
  const shells = ['/bin/zsh', '/bin/bash'];
  for (final shell in shells) {
    if (!await File(shell).exists()) continue;
    try {
      final result = await Process.run(
        shell,
        ['-l', '-c', 'which ${shellQuote(command)}'],
        environment: env,
      ).timeout(const Duration(seconds: 5));
      if (result.exitCode == 0) {
        final resolved = result.stdout.toString().trim();
        if (resolved.isNotEmpty && await _isRunnable(resolved)) {
          return resolved;
        }
      }
    } on Object {
      // Try next shell
    }
  }
  return null;
}

/// POSIX-safe single-quote wrapping.
String shellQuote(String s) => "'${s.replaceAll("'", "'\\''")}'";

/// Result of a CLI availability check, including diagnostic information.
final class CliCheckResult {
  const CliCheckResult({
    required this.available,
    this.resolvedPath = '',
    this.diagnostics = '',
  });

  final bool available;
  final String resolvedPath;
  final String diagnostics;
}

/// Checks whether a CLI tool is runnable.
///
/// Prefers direct execution with the augmented environment. Node shebang
/// scripts are launched via an explicit `node` interpreter when possible.
Future<CliCheckResult> checkCliAvailable(
  String customExecutable, {
  required String defaultCommand,
  Duration timeout = const Duration(seconds: 8),
}) async {
  final log = StringBuffer();
  final home = resolveUserHome();
  log.writeln('HOME(env): ${Platform.environment['HOME']}');
  log.writeln('HOME(resolved): $home');

  final resolved = await resolveCliExecutable(
    customExecutable,
    defaultCommand: defaultCommand,
  );
  log.writeln('Resolved executable: $resolved');

  final fileExists = await _isRunnable(resolved);
  log.writeln('File exists: $fileExists');

  final env = await buildCliEnvironment();
  log.writeln('PATH: ${env['PATH']}');

  final launch = await resolveCliLaunch(resolved, const ['--version']);
  log.writeln(
    'Trying direct: ${launch.executable} ${launch.arguments.join(' ')}',
  );
  try {
    final result = await Process.run(
      launch.executable,
      launch.arguments,
      environment: env,
    ).timeout(timeout);
    log.writeln('Direct exit code: ${result.exitCode}');
    final stdout = result.stdout.toString().trim();
    final stderr = result.stderr.toString().trim();
    if (stdout.isNotEmpty) log.writeln('stdout: $stdout');
    if (stderr.isNotEmpty) log.writeln('stderr: $stderr');
    if (result.exitCode == 0) {
      return CliCheckResult(
        available: true,
        resolvedPath: resolved,
        diagnostics: log.toString(),
      );
    }
  } on TimeoutException {
    log.writeln('Direct timed out after $timeout');
  } on Object catch (e) {
    log.writeln('Direct exception: $e');
  }

  return CliCheckResult(
    available: false,
    resolvedPath: resolved,
    diagnostics: log.toString(),
  );
}

// ---------------------------------------------------------------------------
// Process starter (for translation engines)
// ---------------------------------------------------------------------------

/// How to invoke a resolved CLI path (may expand a Node shebang).
final class CliLaunch {
  const CliLaunch({required this.executable, required this.arguments});

  final String executable;
  final List<String> arguments;
}

/// Rewrites Node shebang scripts to `node <realpath(script)> …args`.
///
/// Avoids `/usr/bin/env node` looking up mise shims, which macOS App Sandbox
/// cannot execute even when the script file itself is readable.
Future<CliLaunch> resolveCliLaunch(
  String executable,
  List<String> arguments,
) async {
  final shebang = await _readShebangInterpreter(executable);
  if (shebang == null) {
    return CliLaunch(executable: executable, arguments: arguments);
  }

  final interpreterName = shebang.trim();
  if (interpreterName.isEmpty) {
    return CliLaunch(executable: executable, arguments: arguments);
  }

  // `#!/usr/bin/env node` or `#!/path/to/node`
  final requested = interpreterName.contains(Platform.pathSeparator)
      ? interpreterName
      : interpreterName; // env form already stripped to command name

  String? interpreterPath;
  if (requested.contains(Platform.pathSeparator)) {
    if (await _isRunnable(requested)) interpreterPath = requested;
  } else {
    interpreterPath = await resolveCliExecutable(
      requested,
      defaultCommand: requested,
    );
    if (!await _isRunnable(interpreterPath)) interpreterPath = null;
  }

  if (interpreterPath == null) {
    return CliLaunch(executable: executable, arguments: arguments);
  }

  final scriptPath = await File(executable).resolveSymbolicLinks();
  return CliLaunch(
    executable: interpreterPath,
    arguments: [scriptPath, ...arguments],
  );
}

/// Returns the interpreter token from a `#!` line, or null.
///
/// For `#!/usr/bin/env node` returns `node`.
/// For `#!/usr/bin/node` returns `/usr/bin/node`.
Future<String?> _readShebangInterpreter(String executable) async {
  try {
    final file = File(executable);
    if (!await file.exists()) return null;
    final raf = await file.open();
    try {
      final length = await raf.length();
      if (length < 2) return null;
      final header = await raf.read(length < 256 ? length : 256);
      if (header.length < 2 || header[0] != 0x23 || header[1] != 0x21) {
        return null;
      }
      final line = String.fromCharCodes(header).split('\n').first;
      final rest = line.substring(2).trim();
      if (rest.isEmpty) return null;
      final parts = rest.split(RegExp(r'\s+'));
      if (parts.isEmpty) return null;
      if (parts.first == '/usr/bin/env' || parts.first.endsWith('/env')) {
        return parts.length >= 2 ? parts[1] : null;
      }
      return parts.first;
    } finally {
      await raf.close();
    }
  } on Object {
    return null;
  }
}

/// Launches [executable] with [arguments] using the augmented CLI environment.
///
/// Node shebang scripts are started as `node <script> …` so the interpreter
/// does not depend on `/usr/bin/env` + shim lookup.
Future<Process> startProcessViaLoginShell(
  String executable,
  List<String> arguments,
) async {
  final env = await buildCliEnvironment();
  final launch = await resolveCliLaunch(executable, arguments);
  return Process.start(
    launch.executable,
    launch.arguments,
    environment: env,
  );
}
