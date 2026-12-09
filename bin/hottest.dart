// hottest, a test runner for Flutter.
//
// Replaces `flutter test`:
// - Compiles one entrypoint holding every test file, and only when a source
//   changed. Recompiles are incremental, initialized from the previous dill.
// - Starts N warm flutter_tester workers and hands out single tests,
//   failed last time first, then longest first (from the previous run's
//   timings), so a red result shows up fast and the work balances
//   per test instead of per file.
// - Shows a test's output only when it fails.
// - Kills a worker whose test exceeds the hard timeout and starts a new one.
// - A test that fails is replayed in a fresh worker. When it passes there,
//   it depends on what earlier tests left behind, and the runner lists the
//   candidates: static fields that differ between the two workers, and
//   variables the test file shares between its tests.
// - --check-static-state lists all static fields and shared test variables
//   that can make a test pass alone but fail after others. Prefixes of
//   fields that every test resets on purpose go in
//   test/static_state_ignore.txt, one per line.
// - --watch keeps compiler and workers alive. A file change is compiled
//   incrementally and hot reloaded into the warm workers, which then rerun
//   the selected tests.
// - Bundles the assets into build/unit_test_assets when they changed.
//
// Run from the root of the project, `hottest --help` lists the options.
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:hottest/src/analysis.dart';
import 'package:hottest/src/arguments.dart';
import 'package:hottest/src/coverage.dart';
import 'package:hottest/src/cpu_profile.dart';
import 'package:hottest/src/embedded_sources.dart';
import 'package:hottest/src/file_scheduler.dart';
import 'package:hottest/src/flutter_reset.dart';
import 'package:hottest/src/native_assets.dart';
import 'package:hottest/src/package_kernels.dart';
import 'package:hottest/src/processors.dart';
import 'package:hottest/src/progress.dart';
import 'package:hottest/src/static_state.dart';
import 'package:hottest/src/test_config.dart';
import 'package:hottest/src/test_on.dart';
import 'package:hottest/src/test_report.dart';
import 'package:vm_service/vm_service.dart' as vm;
import 'package:vm_service/vm_service_io.dart' as vm_io;

const _protocolPrefix = '\u0001HOTTEST ';
const _outDir = 'build/hottest';

/// How long after its own timeout a test that still did not end gets its
/// worker killed: it blocks the isolate, so its timeout can't fire.
const _hardTimeoutGrace = Duration(seconds: 30);

String _hungMessage(Duration limit) {
  return 'hung: still running after ${formatDuration(limit)}, so it blocks its worker, which was killed';
}

/// Waits for [result] of a test with [timeoutMs], see [_Declaration], and
/// calls [onHang] for the result when it blocks its worker past the grace.
///
/// [maxLimit] ends it sooner: in a shared worker, where a test that hangs
/// mostly hangs on state earlier files left behind, and in the fresh worker
/// that runs a failed test again, which gets more time, but not forever.
Future<_Result> _untilHung(
  Future<_Result> result,
  int? timeoutMs,
  _Result Function(Duration limit) onHang, {
  Duration? maxLimit,
}) {
  Duration? limit;
  if (timeoutMs != null) {
    limit = Duration(milliseconds: timeoutMs) + _hardTimeoutGrace;
  }
  if (maxLimit != null && (limit == null || maxLimit < limit)) {
    limit = maxLimit;
  }
  if (limit == null) {
    // Like flutter test, a test without a timeout may run forever.
    return result;
  }
  final hangsAfter = limit;
  return result.timeout(hangsAfter, onTimeout: () => onHang(hangsAfter));
}

/// How long a test with [knownMs] from an earlier run may take in a shared
/// worker: 30 seconds like the default timeout of `dart test`, or four times
/// as long as it took before.
Duration _sharedLimit(int? knownMs) {
  return Duration(milliseconds: max(30000, 4 * (knownMs ?? 0)));
}

/// How long a failed test with [knownMs] may take when it runs again in a
/// fresh worker: 2 minutes, or ten times as long as it took before. A test
/// without a timeout, like a `testWidgets`, would wait there forever on what
/// never comes, and hold up the end of the run.
Duration _rerunLimit(int? knownMs) {
  return Duration(milliseconds: max(120000, 10 * (knownMs ?? 0)));
}

const _ignoreFile = 'test/static_state_ignore.txt';

/// The package config, here or at the root of a pub workspace.
final String _packageConfigPath = _findUp('.dart_tool/package_config.json');

/// Where workers write their CPU samples, see [CpuProfiler].
final String? _profileDir = Platform.environment['HOTTEST_PROFILE'];

/// The checkout of hottest, which a snapshot or native executable runs apart
/// from, so its launcher says where it is. `dart pub global run` and `dart
/// run` start a snapshot elsewhere, their package config knows it. A native
/// executable from a release has none, see [_hottestSource].
final String? _hottestRoot =
    Platform.environment['HOTTEST_ROOT'] ??
    switch (Isolate.resolvePackageUriSync(Uri.parse('package:hottest/'))) {
      final lib? => Directory.fromUri(lib).parent.path,
      null => null,
    };

/// A source that hottest writes into a project, by its [path] in the
/// checkout: from the checkout when hottest runs from one, so a change takes
/// effect right away, else the copy compiled into hottest.
String _hottestSource(String path) {
  final root = _hottestRoot;
  if (root != null) {
    final file = File('$root/$path');
    if (file.existsSync()) {
      return file.readAsStringSync();
    }
  }
  return embeddedSources[path] ?? (throw StateError('$path is not embedded, see tool/embed_sources.dart'));
}

/// The lockfile, here or at the root of a pub workspace.
final String _lockfilePath = _findUp('pubspec.lock');

/// [path] in the current directory or the closest directory above that has
/// it, relative to the current directory. [path] when none has it.
String _findUp(String path) {
  var directory = Directory.current;
  while (true) {
    final candidate = File('${directory.path}/$path');
    if (candidate.existsSync()) {
      return directory.path == Directory.current.path ? path : candidate.path;
    }
    final parent = directory.parent;
    if (parent.path == directory.path) {
      return path;
    }
    directory = parent;
  }
}

const _usage = '''
Runs the tests of a Flutter or Dart project in warm workers.

Usage: hottest [options] [test/paths...]

Run it in the project, after pub get. Without paths it runs test/.
Options take their value as --name=<value> or --name <value>, a flag turns
off as --no-<flag>, and -- ends the options.

Select tests
  -n, --name=<text>             Only tests whose name contains the text.
  --exclude=<file>[,<file>]     Leave out these test files.
  -t, --tags=<selector>         Only tests whose tags match, repeatable.
  -x, --exclude-tags=<selector> Leave out tests whose tags match, repeatable.
  --total-shards=<n>            Split the tests into n shards,
  --shard-index=<i>             and run shard i, from 0.
  --test-randomize-ordering-seed=<n|random>
                                Shuffle the tests with this seed.

Run
  --watch                       Keep running: hot reload saved files and rerun.
  -j, --workers=<n>             Workers to start, by default 3 per 4 cores.
                                Also --concurrency, like flutter test.
  --isolate-files               A fresh worker per file, like flutter test.
  --fresh-worker-per-test       A fresh worker per test.
  --engine-per-file             Experiment: each file in a lightweight engine
                                of its own inside a warm worker.
  --engine-per-test             Experiment: each test in an engine of its own.
  --allow-network               Let tests reach the network, which they can't
                                by default. Widget tests keep Flutter's mock.
  --check-static-state          Report static state that tests leave behind.
  --dart-define=<KEY=value>     Like flutter test, repeatable.
  --dart-flags=<flags>          Flags for the Dart VM of the workers.
  --force-compile               Compile even when no source changed.

Report
  --verbose                     Print where the time went.
  --coverage                    Write coverage/lcov.info.
  --coverage-path=<path>        Write the coverage there instead.
  --file-reporter=<json|junit>:<path>
                                Also write the results to a file, repeatable.

SDK, by default the one pub get ran with
  --flutter-sdk=<folder>        --dart-sdk=<folder>
  --flutter-binary=<path>       --dart-binary=<path>
  --flutter-command=<command>   --dart-command=<command>, like "puro flutter"

  -h, --help                    Print this.
      --version                 Print the version of hottest.
''';

Future<void> main(List<String> args) async {
  if (args.contains('-h') || args.contains('--help')) {
    stdout.write(_usage);
    return;
  }
  try {
    final options = _Options.parse(args);
    if (options.help) {
      stdout.write(_usage);
      return;
    }
    if (options.version) {
      stdout.writeln('hottest $hottestVersion');
      return;
    }
    final fillAfter = options.fillPackageKernelsAfter;
    if (fillAfter != null) {
      await _fillPackageKernelsAfter(fillAfter, options);
      return;
    }
    _args = args;
    final sdk = _Sdk.locate(options.sdk);
    // Dart 3.0 and older ship only the JIT snapshot of the compiler, and
    // what hottest writes into the project needs the language of 3.3.
    final [major, minor, ...] = [...sdk.languageVersion.split('.').map(int.tryParse), null, null];
    final isTooOld = major == null || minor == null || major < 3 || (major == 3 && minor < 3);
    if (isTooOld || !File(sdk.frontendServer).existsSync()) {
      throw _UsageException(
        'hottest needs Dart 3.3 or Flutter 3.19 or newer, the SDK at ${sdk.dartSdk} is Dart ${sdk.languageVersion}.',
      );
    }
    if (options.watch) {
      await _watch(options);
      return;
    }
    exit(await _runOnce(options));
  } on _UsageException catch (error) {
    stderr.writeln(error.message);
    exit(64);
  }
}

/// The arguments hottest runs with, to start it again for the package
/// kernels.
List<String> _args = const [];

/// Makes hottest fill the package kernels once the process with that id
/// exited, see [_fillPackageKernelsInBackground].
const _fillAfterFlag = '--fill-package-kernels-after';

/// Caches the package kernels of this compile in a process of its own, that
/// waits for this one to exit. A new checkout of a project compiles them
/// again for 7s, which nobody should have to wait for after their tests, and
/// which would slow the tests down when it ran beside them.
Future<void> _fillPackageKernelsInBackground() async {
  final executable = Platform.resolvedExecutable;
  final script = Platform.script.toFilePath();
  // A native executable is its own script, the VM needs the snapshot.
  final arguments = [
    if (script != executable) ...[...Platform.executableArguments, script],
    ..._args,
    '$_fillAfterFlag=$pid',
  ];
  // A detached process keeps the stdout of this one, so `hottest | tee`
  // would wait for it. Its own goes to a log instead.
  final log = File('$_outDir/cache_packages.log').absolute.path;
  await Process.start('/bin/sh', [
    '-c',
    'exec "\$@" </dev/null >"$log" 2>&1',
    'sh',
    executable,
    ...arguments,
  ], mode: ProcessStartMode.detached);
}

Future<void> _fillPackageKernelsAfter(int parent, _Options options) async {
  while (Process.runSync('kill', ['-0', '$parent']).exitCode == 0) {
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  final sdk = _Sdk.locate(options.sdk);
  final sources = File('$_outDir/entry${options.dillSuffix}.dill.sources');
  if (!sources.existsSync()) {
    return;
  }
  await _PackageKernels.load(
    sdk,
    options,
  )?.fill(sdk, options, entry: File('$_outDir/entry.dart'), sources: sources.readAsLinesSync());
}

/// The Flutter root that `flutter --version --machine` reports.
String _flutterRootOfCommand(String argument, List<String> command) {
  final root = _Sdk._flutterRootOf(_runSdk(argument, command, ['--version', '--machine']));
  if (root == null) {
    throw _UsageException('$argument printed no flutterRoot for --version --machine');
  }
  return root;
}

/// The Dart SDK of the VM that [command] runs a script on.
String _dartSdkOfCommand(String argument, List<String> command) {
  final probe = File('$_outDir/sdk_probe.dart')
    ..parent.createSync(recursive: true)
    ..writeAsStringSync("import 'dart:io';\n\nvoid main() => stdout.write(Platform.resolvedExecutable);\n");
  return File(_runSdk(argument, command, [probe.path])).parent.parent.path;
}

/// The Dart SDK a Dart package runs on: the one of the VM that runs
/// hottest. A native executable is no Dart VM, its launcher says which SDK,
/// and without one, as from a release, it is the `dart` on the PATH.
String _dartSdkOfHottest() {
  final fromLauncher = Platform.environment['HOTTEST_DART_SDK'];
  if (fromLauncher != null) {
    return fromLauncher;
  }
  final vm = File(Platform.resolvedExecutable).parent.parent.path;
  if (_isDartSdk(vm)) {
    return vm;
  }
  final dart = _onPath('dart');
  if (dart == null) {
    throw _UsageException('hottest needs a dart on the PATH to run the tests of a Dart package.');
  }
  // The dart of a Dart SDK, or the one of a Flutter SDK, which is a script
  // next to its cache.
  final bin = File(dart).resolveSymbolicLinksSync();
  final candidates = [File(bin).parent.parent.path, '${File(bin).parent.path}/cache/dart-sdk'];
  for (final candidate in candidates) {
    if (_isDartSdk(candidate)) {
      return candidate;
    }
  }
  // A wrapper like puro's, which only running it resolves.
  return _dartSdkOfCommand('The dart on the PATH', [dart]);
}

bool _isDartSdk(String path) =>
    File('$path/version').existsSync() && File('$path/bin/snapshots/frontend_server_aot.dart.snapshot').existsSync();

/// The path of [executable] on the PATH, null when it is not there.
String? _onPath(String executable) {
  final separator = Platform.isWindows ? ';' : ':';
  final names = Platform.isWindows ? ['$executable.exe', '$executable.bat'] : [executable];
  for (final directory in (Platform.environment['PATH'] ?? '').split(separator)) {
    for (final name in names) {
      final file = File('$directory${Platform.pathSeparator}$name');
      if (directory.isNotEmpty && file.existsSync()) {
        return file.path;
      }
    }
  }
  return null;
}

/// The stdout of [command] with [args], or a usage error.
String _runSdk(String argument, List<String> command, List<String> args) {
  final ProcessResult result;
  try {
    result = Process.runSync(command.first, [...command.skip(1), ...args]);
  } on ProcessException catch (error) {
    throw _UsageException('$argument can not be run: ${error.message}');
  }
  if (result.exitCode != 0) {
    throw _UsageException('$argument failed:\n${result.stderr}');
  }
  return result.stdout as String;
}

/// The options that take a value, `--name=value` or `--name value`,
/// besides [_sdkFlags].
const _valueOptions = {
  'name',
  'tags',
  'tag',
  'exclude-tags',
  'exclude-tag',
  'exclude',
  'total-shards',
  'shard-index',
  'test-randomize-ordering-seed',
  'workers',
  'dart-define',
  'dart-flags',
  'coverage-path',
  'file-reporter',
  'fill-package-kernels-after',
};

/// The options without a value, `--no-<name>` turns one off.
const _switches = {
  'watch',
  'isolate-files',
  'fresh-worker-per-test',
  'engine-per-file',
  'engine-per-test',
  'allow-network',
  'check-static-state',
  'force-compile',
  'verbose',
  'coverage',
  'help',
  'version',
};

const _sdkFlags = ['flutter-sdk', 'flutter-binary', 'flutter-command', 'dart-sdk', 'dart-binary', 'dart-command'];

/// The command line, with the names and abbreviations `flutter test` and
/// `dart test` take for the same options.
const _argumentSpec = ArgumentSpec(
  options: {..._valueOptions, ..._sdkFlags},
  flags: _switches,
  repeatable: {'dart-define', 'tags', 'exclude-tags', 'file-reporter', 'exclude'},
  splitCommas: {'tags', 'exclude-tags', 'exclude'},
  aliases: {'tag': 'tags', 'exclude-tag': 'exclude-tags', 'concurrency': 'workers'},
  abbreviations: {'h': 'help', 'n': 'name', 't': 'tags', 'x': 'exclude-tags', 'j': 'workers'},
);

/// Which of [_sdkFlags], and its value.
typedef _SdkRequest = ({String flag, String value});

/// Refuses a package config that an older or newer Dart resolved than the
/// one in the Flutter SDK at [flutterRoot]. Its language versions of the
/// SDK's own packages would be stale, and the compile fails far from the
/// cause. flutter test runs pub get in that case, hottest never does.
void _checkResolvedWith(Map<dynamic, dynamic> config, String flutterRoot) {
  final resolvedWith = config['generatorVersion'] as String?;
  final versionFile = File('$flutterRoot/bin/cache/dart-sdk/version');
  if (resolvedWith == null || !versionFile.existsSync()) {
    return;
  }
  final sdkVersion = versionFile.readAsStringSync().trim();
  String minor(String version) => version.split('.').take(2).join('.');
  if (minor(resolvedWith) != minor(sdkVersion)) {
    throw _UsageException(
      'pub get ran with Dart $resolvedWith, the Flutter SDK at $flutterRoot has Dart $sdkVersion. '
      'Run flutter pub get.',
    );
  }
}

/// A wrong argument, reported to the caller without a stack trace.
class _UsageException implements Exception {
  _UsageException(this.message);

  final String message;
}

Future<int> _runOnce(_Options options) async {
  final total = Stopwatch()..start();
  // Hottest itself lives in the cache too, the kernels only after a run.
  // Before this run stores its own, see where it fills the package kernels.
  final isCachePersisted = ['kernel', 'packages'].any((it) => Directory('$_cacheRoot/$it').existsSync());
  final sdk = _Sdk.locate(options.sdk);
  final phases = <String, int>{};
  // The bundle is only read by the workers, so it builds while the build
  // hooks run and the tests compile. flutter test runs the hooks for it in
  // a configuration of its own, a single core each for a C library.
  final assetsPhase = Stopwatch()..start();
  final assetsRebuilt = _ensureTestAssets(sdk).whenComplete(assetsPhase.stop);
  // Not awaited before the hooks are built.
  unawaited(assetsRebuilt.then((_) {}, onError: (_) {}));

  final hooks = Stopwatch()..start();
  try {
    await _buildNativeAssets(sdk);
  } catch (_) {
    // The bundling puts back the project's analysis_options.yaml when done.
    await assetsRebuilt.then((_) {}, onError: (_) {});
    rethrow;
  }
  if (_nativeAssets != null) {
    phases['build hooks'] = hooks.elapsedMilliseconds;
  }

  var phase = Stopwatch()..start();
  final testFiles = _testFiles(options);
  if (testFiles.isEmpty) {
    await assetsRebuilt.then((_) {}, onError: (_) {});
    stderr.writeln('No test files to run, test files end with _test.dart.');
    return 1;
  }
  // The analyzer reads the tests while they compile.
  unawaited(_sharedSetUpsFor(sdk).read([for (final file in testFiles) file.substring('test/'.length)]));
  await _writeEntry(testFiles, sdk: sdk);
  final dill = File('$_outDir/entry${options.dillSuffix}.dill');
  final fingerprintFile = File('${dill.path}.fingerprint');
  final sourcesFile = File('${dill.path}.sources');
  final flags = _compileFlags(sdk, options).join(' ');
  final isOtherFlags = fingerprintFile.existsSync() && fingerprintFile.readAsLinesSync().firstOrNull != flags;
  if (isOtherFlags) {
    // Compiled with other defines, whose constants an incremental compile
    // from it would keep.
    for (final file in [dill, sourcesFile, fingerprintFile]) {
      if (file.existsSync()) {
        file.deleteSync();
      }
    }
  }
  final fingerprint = _fingerprint(sourcesFile, _compileFlags(sdk, options));
  final upToDate =
      !options.forceCompile &&
      dill.existsSync() &&
      fingerprint != null &&
      fingerprintFile.existsSync() &&
      fingerprintFile.readAsStringSync() == fingerprint;
  phases['scan'] = phase.elapsedMilliseconds;

  phase = Stopwatch()..start();
  var broken = const <String, String>{};
  final kernelCache = _KernelCache(sdk, options)..restoreTimings();
  var compileLabel = 'compile (cached)';
  Future<void>? cachingPackages;
  if (!upToDate) {
    compileLabel = 'compile';
    final packageKernels = _PackageKernels.load(sdk, options);
    if (!dill.existsSync()) {
      if (kernelCache.restore(dill)) {
        compileLabel = 'compile (from ~/.cache)';
      } else if (packageKernels != null) {
        final seeded = packageKernels.seed(dill);
        if (seeded > 0) {
          compileLabel = 'compile ($seeded cached packages)';
        }
      }
    }
    final compiled = await _compileTestFiles(sdk, dill, options, testFiles);
    final compiler = compiled.compiler;
    broken = compiled.broken;
    await compiler.quit();
    sourcesFile.writeAsStringSync(compiler.sourcePaths.join('\n'));
    fingerprintFile.writeAsStringSync(_fingerprint(sourcesFile, _compileFlags(sdk, options))!);
    kernelCache.store(dill);
    if (packageKernels != null && packageKernels.lacksKernels(compiler.sourcePaths)) {
      if (Platform.environment.containsKey('CI')) {
        // CI saves its cache right after the tests, a detached process might
        // not be done by then. A job that keeps no cache would compile for
        // nothing, the first one that does has a cache from this run.
        if (isCachePersisted) {
          cachingPackages = packageKernels.fill(sdk, options, entry: compiled.entry, sources: compiler.sourcePaths);
        }
      } else if (Platform.isWindows) {
        cachingPackages = packageKernels.fill(sdk, options, entry: compiled.entry, sources: compiler.sourcePaths);
      } else {
        await _fillPackageKernelsInBackground();
      }
    }
  }
  phases[compileLabel] = phase.elapsedMilliseconds;

  phase = Stopwatch()..start();
  final bundled = await assetsRebuilt;
  phases[bundled ? 'assets (parallel)' : 'assets (cached)'] = assetsPhase.elapsedMilliseconds;
  phases['wait for assets'] = phase.elapsedMilliseconds;

  phase = Stopwatch()..start();
  final pool = _Pools(sdk, dill, options, testFiles);
  final names = await pool.start();
  broken = {...broken, ...pool.undeclarable};
  phases['workers ready'] = phase.elapsedMilliseconds;

  phase = Stopwatch()..start();
  final results = await pool.runAll(names, options.name);
  phases['tests'] = phase.elapsedMilliseconds;
  if (options.checkStaticState) {
    phase = Stopwatch()..start();
    _reportStaticState(await pool.staticStateChanges(), verbose: options.verbose);
    await _reportSharedTestVariables(sdk, testFiles);
    phases['static state check'] = phase.elapsedMilliseconds;
  }
  final coveragePath = options.coveragePath;
  if (coveragePath != null) {
    phase = Stopwatch()..start();
    final package = _packageName();
    final coverage = LineCoverage();
    for (final report in await pool.coverage(package)) {
      // Like flutter test: the project's own lib, relative to the project.
      coverage.add(
        report,
        (uri) => uri.startsWith('package:$package/') ? 'lib/${uri.split('/').skip(1).join('/')}' : null,
      );
    }
    File(coveragePath)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(coverage.toLcov());
    phases['coverage'] = phase.elapsedMilliseconds;
  }
  await pool.exit();
  kernelCache.storeTimings();

  final profileDir = _profileDir;
  if (profileDir != null) {
    File('$profileDir/tests.json')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(
        jsonEncode([
          for (final MapEntry(key: index, value: result) in results.entries)
            {
              'name': names[index],
              'ms': result.ms,
              'cpuMs': result.cpuMs,
              'processCpuMs': result.processCpuMs,
              'worker': result.worker,
              'at': result.at,
              'output': result.output,
            },
        ]),
      );
  }
  if (cachingPackages != null) {
    phase = Stopwatch()..start();
    await cachingPackages;
    phases['cache packages'] = phase.elapsedMilliseconds;
  }
  _report(names, results);
  _reportBroken(broken, undeclarable: pool.undeclarable.keys.toSet());
  _writeFileReports(options, await pool.locatedDeclarations, results, broken);
  final failed = results.values.where((r) => r.outcome == TestOutcome.failed).length + broken.length;
  final flaky = results.values.where((r) => r.outcome == TestOutcome.flaky).length;
  final skipped = results.values.where((r) => r.skipped).length;
  final testMs = results.values.fold<int>(0, (sum, r) => sum + r.ms);
  final isInteractive = isInteractiveTerminal();
  stdout.writeln(
    summaryLine(
      // A broken file counts as one failed test, not as one of the results.
      passed: results.length + broken.length - failed - flaky - skipped,
      failed: failed,
      skipped: skipped,
      flaky: flaky,
      took: total.elapsed,
      workers: pool.workersUsed,
      color: isInteractive,
    ),
  );
  // Where the time went, for logs and for --verbose.
  if (!isInteractive || options.verbose) {
    for (final e in phases.entries) {
      stdout.writeln('  ${e.key.padRight(18)} ${e.value}ms');
    }
    stdout.writeln('  ${'sum of test time'.padRight(18)} ${testMs}ms');
    final cpuMs = results.values.fold<int>(0, (sum, r) => sum + (r.cpuMs ?? 0));
    if (cpuMs > 0) {
      stdout.writeln('  ${'sum of test cpu'.padRight(18)} ${cpuMs}ms');
    }
    stdout.writeln('  ${'total'.padRight(18)} ${total.elapsedMilliseconds}ms');
    // A hook that runs every time, like for a changed environment variable.
    for (final reason in _hookReruns) {
      stdout.writeln('  $reason');
    }
  }
  // With an engine per file, every file starts clean already.
  final isolatesFiles = options.isolateFiles || options.enginePerFile;
  if (flaky > 0 && !isolatesFiles) {
    stdout.writeln(
      '\n--isolate-files runs every file in a worker of its own, like flutter test. '
      '--check-static-state looks for static state that tests change.',
    );
  }
  // A flaky test passed in a fresh worker, the warning above says why.
  return failed == 0 ? 0 : 1;
}

/// Keeps compiler and workers alive and hot reloads source changes.
///
/// Watches every package the tests compile from: this project, path
/// dependencies, the pub cache and the Flutter SDK. A changed lockfile or
/// package config restarts compiler and workers.
Future<void> _watch(_Options options) async {
  final input = stdin.transform(utf8.decoder).transform(const LineSplitter()).asBroadcastStream();
  var filter = options.name;
  final dill = _watchDill();
  while (true) {
    final session = await _watchSession(options, input, filter, dill);
    filter = session.filter;
    if (!session.restart) {
      if (dill.path != '$_outDir/watch.dill') {
        for (final file in dill.parent.listSync().whereType<File>()) {
          if (file.path.startsWith(dill.path)) {
            try {
              file.deleteSync();
            } on FileSystemException {
              // A worker still maps it, the next session of this pid reuses it.
            }
          }
        }
      }
      exit(0);
    }
  }
}

/// The changes hot reloaded into the workers of this watch session, in
/// order: copies of the deltas, as the compiler writes the next one to the
/// same file. A worker that starts later, like a fresh one for a test that
/// failed, starts from the kernel of the session and reloads these first, so
/// it runs the code as it is now.
final _hotReloads = <String>[];

/// Locks this process holds while it runs, see [_watchDill].
final _heldLocks = <RandomAccessFile>[];

/// The kernel of this watch session: `watch.dill`, which a session in this
/// project starts from again, or a kernel of its own while another session
/// has that one.
///
/// Two sessions compiling to one file would load each other's kernels, and
/// on Windows the second can't write a file the first one's workers map.
File _watchDill() {
  final lock = File('$_outDir/watch.lock');
  try {
    lock.parent.createSync(recursive: true);
    // Released when this process ends, also when it is killed.
    _heldLocks.add(lock.openSync(mode: FileMode.append)..lockSync());
    return File('$_outDir/watch.dill');
  } on FileSystemException {
    return File('$_outDir/watch-$pid.dill');
  }
}

Future<({String? filter, bool restart})> _watchSession(
  _Options options,
  Stream<String> input,
  String? initialFilter,
  File dill,
) async {
  // The session compiles its kernel anew, with every change so far.
  _hotReloads.clear();
  for (final file in dill.parent.existsSync() ? dill.parent.listSync().whereType<File>() : const <File>[]) {
    if (file.path.startsWith('${dill.path}.reload-')) {
      try {
        file.deleteSync();
      } on FileSystemException {
        // Mapped by a worker that is still exiting, overwritten later.
      }
    }
  }
  final sdk = _Sdk.locate(options.sdk);
  final packages = _PackageConfig.load();

  await _buildNativeAssets(sdk);
  if (await _ensureTestAssets(sdk)) {
    stdout.writeln('bundled assets');
  }
  final assetFiles = _assetSources().map((it) => File(it).absolute.path).toSet();
  final assetDirectories = assetFiles.map((it) => File(it).parent.path).toSet();

  var phase = Stopwatch()..start();
  final testFiles = _testFiles(options);
  // Started now, it answers on the first save.
  final analysis = _analysisFor(sdk)..warmUp();
  unawaited(_sharedSetUpsFor(sdk).read([for (final file in testFiles) file.substring('test/'.length)]));
  final (:compiler, :entry, :broken) = await _compileTestFiles(sdk, dill, options, testFiles);
  stdout.writeln('compiled in ${phase.elapsedMilliseconds}ms');
  // shortcut: a broken file stays out until the watcher restarts.
  _reportBroken(broken);
  // The compiled content of the project's files, path dependencies
  // included, to see what a change does to variables hot reload keeps.
  // The pub cache and the SDK would cost too much memory.
  final project = '${Directory.current.path}${Platform.pathSeparator}';
  final compiled = {
    for (final path in compiler.sourcePaths)
      if (path.startsWith(project)) path: File(path).readAsStringSync(),
  };

  phase = Stopwatch()..start();
  final pool = _Pools(sdk, dill, options, testFiles);
  var names = await pool.start();
  _reportBroken(pool.undeclarable, undeclarable: pool.undeclarable.keys.toSet());
  stdout.writeln('${options.workers} workers ready in ${phase.elapsedMilliseconds}ms');

  var filter = initialFilter;
  Future<void> runSelected() async {
    final stopwatch = Stopwatch()..start();
    final results = await pool.runAll(names, filter);
    _report(names, results);
    final failed = results.values.where((r) => r.outcome == TestOutcome.failed).length;
    final flaky = results.values.where((r) => r.outcome == TestOutcome.flaky).length;
    final skipped = results.values.where((r) => r.skipped).length;
    final summary = summaryLine(
      passed: results.length - failed - flaky - skipped,
      failed: failed,
      skipped: skipped,
      flaky: flaky,
      took: stopwatch.elapsed,
      workers: pool.workersUsed,
      color: isInteractiveTerminal(),
    );
    stdout.writeln('$summary  (filter: ${filter ?? 'all'})');
  }

  await runSelected();

  var busy = Future<void>.value();
  void serialize(Future<void> Function() action) {
    busy = busy.then((_) => action()).catchError((Object e, StackTrace s) {
      stderr.writeln('$e\n$s');
    });
  }

  final done = Completer<bool>();
  final subscriptions = <StreamSubscription<Object?>>[];
  final watchedRoots = <String>{};
  // Import URI to the path that changed.
  final changed = <Uri, String>{};
  void restartWorkers() {
    if (!done.isCompleted) {
      done.complete(true);
    }
  }

  Timer? debounce;
  // Assigned below, after onChange, which it registers.
  late final void Function() watchNewRoots;

  void onChange(FileSystemEvent event) {
    // Workers and the asset bundle cache assets, a restart rebundles them.
    // A new file in an asset directory may be a new asset.
    final isAsset = assetFiles.contains(event.path) || assetDirectories.contains(File(event.path).parent.path);
    if (isAsset) {
      stdout.writeln('${_baseName(event.path)} changed, restarting.');
      if (!done.isCompleted) {
        done.complete(true);
      }
      return;
    }
    if (!event.path.endsWith('.dart')) {
      return;
    }
    // Only files the tests compile from matter, a new file is in an import.
    final uri = packages.importUri(event.path);
    if (!compiler.sources.contains(uri) && !compiler.sources.contains(File(event.path).absolute.uri)) {
      return;
    }
    changed[uri] = File(event.path).absolute.path;
    debounce?.cancel();
    debounce = Timer(const Duration(milliseconds: 50), () {
      final files = changed.keys.toList();
      final paths = changed.values.toList();
      changed.clear();
      serialize(() async {
        final contents = {
          for (final path in paths)
            if (File(path).existsSync()) path: File(path).readAsStringSync(),
        };
        final retained = <String>[];
        // Files the analyzer can't read, which may hide a changed initializer.
        final unread = <String>[];
        for (final MapEntry(key: path, value: content) in contents.entries) {
          final (:changed, :parses) = await analysis.changedInitializers(before: compiled[path], after: content);
          retained.addAll([for (final name in changed) '${_baseName(path)} $name']);
          if (parses != true) {
            unread.add(_baseName(path));
          }
        }
        if (retained.isNotEmpty) {
          stdout.writeln('${retained.join(', ')} changed its initializer, restarting workers.');
          restartWorkers();
          return;
        }
        final stopwatch = Stopwatch()..start();
        final delta = await compiler.recompile(entry, files);
        if (delta == null) {
          stdout.writeln('compile failed, fix the error and save again');
          return;
        }
        if (unread.isNotEmpty) {
          final by = analysis.analyzer ?? 'No analyzer';
          stdout.writeln("$by can't read ${unread.join(', ')}, restarting workers in case an initializer changed.");
          compiler.reject();
          restartWorkers();
          return;
        }
        final compileMs = stopwatch.elapsedMilliseconds;
        final reloaded = await pool.hotReload(delta);
        if (!reloaded) {
          compiler.reject();
          stdout.writeln('Restarting workers.');
          restartWorkers();
          return;
        }
        compiler.accept();
        final copy = File('${dill.path}.reload-${_hotReloads.length}.dill');
        File(delta).copySync(copy.path);
        _hotReloads.add(copy.path);
        compiled.addAll(contents);
        final redeclared = await pool.redeclare();
        if (redeclared == null) {
          stdout.writeln('A test file changed its test binding, restarting workers.');
          restartWorkers();
          return;
        }
        names = redeclared;
        watchNewRoots();
        stdout.writeln(
          '${files.map((f) => f.pathSegments.last).join(', ')}: '
          'compiled in ${compileMs}ms, reloaded in ${stopwatch.elapsedMilliseconds - compileMs}ms',
        );
        await runSelected();
      });
    });
  }

  // Package roots of all compiled sources, and the test directory, which
  // holds test files that are not part of a package.
  watchNewRoots = () {
    final roots = {'${Directory.current.path}/test', ...compiler.sourcePaths.map(packages.rootOf).nonNulls};
    for (final root in roots.difference(watchedRoots)) {
      watchedRoots.add(root);
      subscriptions.add(Directory(root).watch(recursive: true).listen(onChange));
    }
  };

  watchNewRoots();

  void onDependencies(FileSystemEvent event) {
    final name = _baseName(event.path);
    if (name == 'pubspec.lock' || name == 'package_config.json') {
      stdout.writeln('$name changed, restarting.');
      if (!done.isCompleted) {
        done.complete(true);
      }
    }
  }

  subscriptions
    ..add(File(_lockfilePath).parent.watch().listen(onDependencies))
    ..add(File(_packageConfigPath).parent.watch().listen(onDependencies))
    ..add(
      input.listen((line) {
        if (line == 'q') {
          if (!done.isCompleted) {
            done.complete(false);
          }
          return;
        }
        if (line.isNotEmpty) {
          filter = line;
        }
        serialize(runSelected);
      }),
    );
  stdout.writeln(
    'Watching ${watchedRoots.length} package roots. Enter reruns, typing text sets the name filter, q quits.',
  );

  final restart = await done.future;
  debounce?.cancel();
  for (final subscription in subscriptions) {
    await subscription.cancel();
  }
  await busy;
  await pool.exit();
  await compiler.quit();
  return (filter: filter, restart: restart);
}

/// Where the packages of this project live, from its package config.
class _PackageConfig {
  _PackageConfig(this._packages);

  factory _PackageConfig.load() {
    final file = File(_packageConfigPath);
    final json = jsonDecode(file.readAsStringSync()) as Map;
    final packages = [
      for (final package in (json['packages'] as List).cast<Map>())
        () {
          // A root URI without a trailing slash would lose its last segment
          // when resolving the library path against it.
          final root = file.absolute.uri.resolve(_withSlash(package['rootUri'] as String));
          final lib = root.resolve(package['packageUri'] as String? ?? 'lib/');
          return (
            name: package['name'] as String,
            root: _withoutSlash(root.toFilePath()),
            lib: _withSeparator(lib.toFilePath()),
          );
        }(),
    ]..sort((a, b) => b.lib.length.compareTo(a.lib.length));
    return _PackageConfig(packages);
  }

  /// Longest library path first, so a nested package wins.
  final List<({String name, String root, String lib})> _packages;

  /// The URI the compiler knows [path] by: `package:` for a library of a
  /// package, a file URI for anything else, like a test file.
  Uri importUri(String path) {
    final absolute = File(path).absolute.path;
    for (final package in _packages) {
      if (absolute.startsWith(package.lib)) {
        final path = absolute.substring(package.lib.length).replaceAll(r'\', '/');
        return Uri.parse('package:${package.name}/$path');
      }
    }
    return File(absolute).uri;
  }

  /// The root directory of the package that contains [path].
  String? rootOf(String path) {
    for (final package in _packages) {
      if (path.startsWith(package.lib)) {
        return package.root;
      }
    }
    return null;
  }
}

/// A URI, or a path of one, that ends with `/`.
String _withSlash(String path) => path.endsWith('/') ? path : '$path/';

/// A file path without the separator at its end, either one on Windows.
String _withoutSlash(String path) {
  final ends = path.endsWith('/') || (Platform.isWindows && path.endsWith(r'\'));
  return ends ? path.substring(0, path.length - 1) : path;
}

/// A file path that ends with the separator of the platform, `\` on
/// Windows, like the paths of the files a watcher reports there.
String _withSeparator(String path) {
  final separator = Platform.pathSeparator;
  return path.endsWith(separator) ? path : '${_withoutSlash(path)}$separator';
}

/// The last segment of a file path, after either separator on Windows.
String _baseName(String path) => path.split(Platform.isWindows ? RegExp(r'[/\\]') : RegExp('/')).last;

String _packageName() {
  final name = RegExp(r'^name:\s*(\S+)', multiLine: true).firstMatch(File('pubspec.yaml').readAsStringSync());
  return name!.group(1)!;
}

List<String> _ignoredStaticFields() {
  final file = File(_ignoreFile);
  final lines = file.existsSync() ? file.readAsLinesSync() : const <String>[];
  return [
    // hottest's own worker, which declares other files than a fresh one.
    '$_outDir/',
    ...lines.map((it) => it.trim()).where((it) => it.isNotEmpty && !it.startsWith('#')),
  ];
}

/// The name of [field] as the report and the ignore file show it.
///
/// Test files show relative to the project, so the ignore file is portable.
String _nameOf(StaticField field) => field.qualifiedName.replaceFirst(Directory.current.uri.toString(), '');

bool _isOwn(StaticField field) {
  final uri = field.libraryUri;
  return uri.startsWith('package:${_packageName()}/') || uri.startsWith('file:');
}

void _printChanges(Iterable<StaticChange> changes) {
  for (final change in changes) {
    final finalNote = change.field.isFinal ? ', final' : '';
    stdout.writeln('  ${change.kind.name}$finalNote  ${_nameOf(change.field)}: ${change.before} -> ${change.after}');
  }
}

void _reportStaticState(List<StaticChange> changes, {required bool verbose}) {
  final ignored = _ignoredStaticFields();
  final risks = changes.where((it) => it.isRisk && !ignored.any(_nameOf(it.field).startsWith)).toList();
  final own = risks.where((it) => _isOwn(it.field)).toList();
  final changed = own.where((it) => it.kind != StaticChangeKind.initialized).toList();
  final shared = own.where((it) => it.kind == StaticChangeKind.initialized).toList();
  final dependencies = risks.where((it) => !_isOwn(it.field)).toList();
  if (risks.isEmpty) {
    stdout.writeln('Static state: the tests changed no static field they could share.');
    return;
  }
  if (changed.isNotEmpty) {
    stdout.writeln(
      '\n⚠ The tests changed ${changed.length} static field(s) of this project. '
      'A test that relies on one can pass alone but fail after others:',
    );
    _printChanges(changed);
  }
  if (shared.isNotEmpty) {
    stdout.writeln(
      '\n${shared.length} static collection(s) of this project were created during the tests and are shared by '
      'every later test. They leak once a test changes them.',
    );
    if (verbose) {
      _printChanges(shared);
    }
  }
  if (dependencies.isNotEmpty) {
    stdout.writeln('\n${dependencies.length} static field(s) of dependencies changed.');
    if (verbose) {
      _printChanges(dependencies);
    }
  }
  if (!verbose && (shared.isNotEmpty || dependencies.isNotEmpty)) {
    stdout.writeln('--verbose lists them.');
  }
  stdout.writeln('Fields every test resets on purpose belong in $_ignoreFile, one prefix per line.');
}

/// Lists what the tests of [testFiles] share through closure variables.
Future<void> _reportSharedTestVariables(_Sdk sdk, List<String> testFiles) async {
  final analysis = _analysisFor(sdk);
  final (:found, :unread) = await analysis.sharedTestVariables(testFiles);
  final problem = analysis.problem;
  if (problem != null) {
    stderr.writeln('Skipped the shared test variable check, there is no analyzer to read the tests:\n$problem');
    return;
  }
  for (final MapEntry(key: path, value: why) in unread.entries) {
    stderr.writeln('Skipped the shared test variable check of $path: $why');
  }
  final findings = found;
  if (findings.isEmpty) {
    stdout.writeln('Shared test variables: none.');
    return;
  }
  stdout.writeln('\n⚠ ${findings.length} variable(s) are shared between the tests of a file:');
  for (final finding in findings) {
    stdout.writeln('  $finding');
  }
}

/// The analyzer of the project, see [Analysis].
Analysis _analysisFor(_Sdk sdk) {
  return _analysis ??= Analysis(
    dart: '${sdk.dartSdk}/bin/dart${Platform.isWindows ? '.exe' : ''}',
    dartVersion: File('${sdk.dartSdk}/version').readAsStringSync().trim(),
    packageConfig: _packageConfigPath,
    helperSource: _hottestSource('tool/analysis_helper.dart'),
    cacheDirectory: '$_cacheRoot/analysis',
  );
}

Analysis? _analysis;

_SharedSetUps _sharedSetUpsFor(_Sdk sdk) => _sharedSetUps ??= _SharedSetUps(_analysisFor(sdk));
_SharedSetUps? _sharedSetUps;

/// Which test files share what `main()` sets up once, see
/// [Analysis.sharedSetUps], kept by the content of each file in
/// `build/hottest`, so a run only reads the files that changed.
class _SharedSetUps {
  _SharedSetUps(this._analysis) {
    try {
      final json = jsonDecode(_file.readAsStringSync()) as Map<String, Object?>;
      if (json['analysis'] == _analysis.id) {
        for (final MapEntry(key: file, value: known) in (json['files']! as Map<String, Object?>).entries) {
          final entry = known! as Map<String, Object?>;
          final line = entry['line'] as int?;
          _known[file] = (
            hash: entry['hash']! as String,
            setUp: line == null
                ? null
                : SharedSetUp(path: 'test/$file', line: line, description: entry['description']! as String),
          );
        }
      }
    } on Object {
      // Read again.
    }
  }

  static File get _file => File('$_outDir/shared_set_ups.json');

  final Analysis _analysis;
  final _known = <String, ({String hash, SharedSetUp? setUp})>{};
  var _reading = Future<void>.value();
  var _reportedProblem = false;

  /// What [files] below `test/` share, for those that share something.
  Future<List<SharedSetUp>> of(List<String> files) async {
    await read(files);
    final problem = _analysis.problem;
    if (problem != null && !_reportedProblem) {
      _reportedProblem = true;
      stderr.writeln(
        'hottest found no analyzer to read the tests with, so it splits every file across the workers:\n$problem',
      );
    }
    return [
      for (final file in files)
        if (_known[file]?.setUp case final setUp?) setUp,
    ];
  }

  /// Reads the files of [files] that changed since they were last read, one
  /// call after the other.
  Future<void> read(List<String> files) => _reading = _reading.then((_) => _read(files));

  Future<void> _read(List<String> files) async {
    final stale = <String, String>{
      for (final file in files)
        if (_hashOfTestFile(file) case final hash? when _known[file]?.hash != hash) file: hash,
    };
    if (stale.isEmpty) {
      return;
    }
    final answers = await _analysis.sharedSetUps([for (final file in stale.keys) 'test/$file']);
    if (_analysis.problem != null) {
      // Not kept, a later run with an analyzer reads them.
      return;
    }
    for (final MapEntry(key: file, value: hash) in stale.entries) {
      _known[file] = (hash: hash, setUp: answers['test/$file']);
    }
    try {
      _file
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          jsonEncode({
            'analysis': _analysis.id,
            'files': {
              for (final MapEntry(key: file, value: known) in _known.entries)
                file: {
                  'hash': known.hash,
                  if (known.setUp case final setUp?) ...{'line': setUp.line, 'description': setUp.description},
                },
            },
          }),
        );
    } on FileSystemException {
      // Read again next time.
    }
  }
}

/// Where [file] below `test/` takes down what its tests share.
SharedSetUp _tearDownOf(String file) {
  final path = 'test/$file';
  final source = File(path);
  final lines = source.existsSync() ? source.readAsLinesSync() : const <String>[];
  // The line of a helper is not known, the file then counts from its top.
  final line = lines.indexWhere((it) => it.contains('tearDownAll(') || it.contains('addTearDown('));
  return SharedSetUp(path: path, line: line + 1, description: 'takes down after its last test what it set up');
}

/// Says which files run in one worker because of [sharedSetUps].
void _reportSharedSetUps(List<SharedSetUp> sharedSetUps, {required bool verbose}) {
  final shown = sharedSetUps.take(verbose ? sharedSetUps.length : 5).toList();
  final warning = sharedSetUpWarning(shown, more: sharedSetUps.length - shown.length, color: isInteractiveTerminal());
  stdout.writeln('\n$warning');
}

/// Says that [file] runs in one worker because [test] relies on [reliesOn],
/// or on several tests before it when that is null.
void _reportOrdered(String file, String test, String? reliesOn, {required bool isNew}) {
  final cause = reliesOn == null ? 'the tests before it' : '"$reliesOn"';
  if (!isNew) {
    stdout.writeln('\n↪ test/$file runs in one worker in order, "$test" relies on $cause. Fix it for parallel speed.');
    return;
  }
  stdout
    ..writeln('\n↪ relies on earlier tests: test/$file "$test"')
    ..writeln('  It fails without $cause and passes after, as dart test and flutter test always run them first.')
    ..writeln('  The file now runs in one worker in order, until it changes, which costs the parallel speedup.')
    ..writeln('  Let each test set up what it needs, in setUp or in the test, to run its tests in parallel again.');
}

/// What happened to a flaky test, only what the run saw: the test it ran
/// after, and that it passed alone.
String _flakyStatement(List<String> names, _Result result) {
  if (result.passedAlone) {
    return 'It failed after the earlier tests of its file, and passed alone in a fresh engine.\n'
        'It may depend on state an earlier test of its file left behind, or be flaky itself.';
  }
  final after = result.after;
  if (after == null) {
    return 'It failed as the first test of a shared worker, and passed alone in a fresh worker.\n'
        'It may be flaky.';
  }
  final more = switch (result.ranAfter - 1) {
    <= 0 => '',
    1 => ' and 1 other test',
    final n => ' and $n other tests',
  };
  return 'It failed in a shared worker after ${_testLabel(names[after])}$more, and passed alone in a fresh worker.\n'
      'It may depend on state an earlier test left behind, or be flaky itself.';
}

/// Prints the output and errors of failed and flaky tests, flaky ones as
/// they failed in the shared worker.
void _report(List<String> names, Map<int, _Result> results) {
  for (final MapEntry(key: index, value: result) in results.entries) {
    final header = switch (result.outcome) {
      TestOutcome.failed => '✗ ${_testLabel(names[index])}',
      TestOutcome.flaky =>
        '⚠ flaky: ${_testLabel(names[index])}\n'
            '${_flakyStatement(names, result).split('\n').map((line) => '  $line').join('\n')}',
      TestOutcome.passed || TestOutcome.skipped => null,
    };
    if (header == null) {
      continue;
    }
    stdout
      ..writeln('\n$header')
      ..writeln(result.output ?? '')
      ..writeln(result.errors.join('\n'));
  }
}

class _Options {
  _Options({
    required this.workers,
    this.dartDefines = const [],
    required this.dartFlags,
    required this.name,
    this.tags = const [],
    this.excludeTags = const [],
    required this.forceCompile,
    required this.watch,
    required this.excludes,
    required this.paths,
    required this.freshWorkerPerTest,
    required this.enginePerFile,
    required this.enginePerTest,
    required this.checkStaticState,
    required this.verbose,
    required this.totalShards,
    required this.shardIndex,
    required this.seed,
    required this.fileReporters,
    required this.coveragePath,
    required this.isolateFiles,
    required this.allowNetwork,
    required this.sdk,
    this.fillPackageKernelsAfter,
    this.help = false,
    this.version = false,
  });

  factory _Options.parse(List<String> arguments) {
    final Arguments args;
    try {
      args = parseArguments(arguments, _argumentSpec);
    } on ArgumentException catch (e) {
      throw _UsageException(e.message);
    }
    String? value(String name) => args[name];

    final watch = args.flag('watch');
    // A flutter_tester compiles and collects garbage on threads of its own,
    // which add about 40% to the CPU of the test thread. One worker per core
    // leaves them fighting for the cores, and suites finished 8 to 12% sooner
    // with three workers per four cores.
    final defaultWorkers = watch ? 4 : max(1, availableProcessors() * 3 ~/ 4);
    final totalShards = int.parse(value('total-shards') ?? '1');
    final shardIndex = int.parse(value('shard-index') ?? '0');
    if (shardIndex < 0 || shardIndex >= totalShards) {
      throw _UsageException('--shard-index must be between 0 and ${totalShards - 1}');
    }
    final seed = switch (value('test-randomize-ordering-seed')) {
      null || '0' => null,
      'random' => Random().nextInt(1 << 32),
      final number => int.parse(number),
    };
    final fileReporters = [
      for (final reporter in args.all('file-reporter'))
        switch (reporter.split(':')) {
          [final format, ...final path] when (format == 'json' || format == 'junit') && path.isNotEmpty => (
            format: format,
            path: path.join(':'),
          ),
          _ => throw _UsageException('--file-reporter takes json:<path> or junit:<path>, got $reporter'),
        },
    ];
    return _Options(
      workers: int.tryParse(value('workers') ?? '') ?? defaultWorkers,
      dartDefines: args.all('dart-define'),
      dartFlags: value('dart-flags'),
      name: value('name'),
      tags: args.all('tags'),
      excludeTags: args.all('exclude-tags'),
      forceCompile: args.flag('force-compile'),
      watch: watch,
      freshWorkerPerTest: args.flag('fresh-worker-per-test'),
      enginePerFile: args.flag('engine-per-file') || args.flag('engine-per-test'),
      enginePerTest: args.flag('engine-per-test'),
      allowNetwork: args.flag('allow-network'),
      checkStaticState: args.flag('check-static-state'),
      verbose: args.flag('verbose'),
      totalShards: totalShards,
      shardIndex: shardIndex,
      seed: seed,
      fileReporters: fileReporters,
      coveragePath: value('coverage-path') ?? (args.flag('coverage') ? 'coverage/lcov.info' : null),
      // Hot reload needs warm workers that outlive a file.
      isolateFiles: args.flag('isolate-files') && !watch,
      sdk: () {
        final requested = [
          for (final flag in _sdkFlags)
            if (value(flag) != null) (flag: flag, value: value(flag)!),
        ];
        if (requested.length > 1) {
          throw _UsageException('Pass only one of ${_sdkFlags.map((it) => '--$it').join(', ')}');
        }
        return requested.firstOrNull;
      }(),
      excludes: {...args.all('exclude')},
      // An option hottest left out silently, like --plain-name, would run
      // other tests than asked, so the parser refuses unknown ones.
      paths: args.rest.isEmpty ? const ['test'] : args.rest,
      fillPackageKernelsAfter: switch (value('fill-package-kernels-after')) {
        null => null,
        final pid => int.parse(pid),
      },
      help: args.flag('help'),
      version: args.flag('version'),
    );
  }

  final int workers;

  /// Internal: the pid of the run to fill the package kernels after.
  final int? fillPackageKernelsAfter;
  final bool help;
  final bool version;

  /// `--dart-define` values, `NAME=value`, like flutter test takes them.
  final List<String> dartDefines;
  final String? dartFlags;
  final String? name;

  /// `--tags` selectors, which a test's tags must all match, as in
  /// `flutter test`.
  final List<String> tags;

  /// `--exclude-tags` selectors, a test whose tags match any is left out.
  final List<String> excludeTags;
  final bool forceCompile;
  final bool watch;

  /// Test files that can't share a worker with the others, like a file that
  /// installs a different test binding.
  final Set<String> excludes;

  /// Test files and directories to run, `test` without any.
  final List<String> paths;

  /// Experiment: a new flutter_tester per test, isolated like a fresh
  /// isolate per test would be.
  final bool freshWorkerPerTest;

  /// Experiment: each file's tests in a lightweight Flutter engine of its
  /// own, which the worker spawns, see worker.dart.
  final bool enginePerFile;

  /// Experiment: an engine for every test, see worker.dart.
  final bool enginePerTest;

  final bool checkStaticState;

  final bool verbose;

  /// Splits the tests round-robin into [totalShards] parts and runs the
  /// part at [shardIndex], like `flutter test --total-shards`.
  final int totalShards;
  final int shardIndex;

  /// Runs the tests in a shuffled order instead of longest first.
  final int? seed;

  final List<({String format, String path})> fileReporters;

  /// Where lcov coverage goes, null without `--coverage`.
  final String? coveragePath;

  /// Each test file in a worker of its own, like `flutter test`, instead of
  /// warm workers that run the tests of all files. Slower, for projects
  /// whose tests rely on a fresh isolate per file.
  final bool isolateFiles;

  /// Tests may reach the network, see `_NoNetwork` in the worker.
  final bool allowNetwork;

  /// The SDK to run with instead of the one the project's packages were
  /// resolved with: a Flutter or Dart SDK directory, a `flutter` or `dart`
  /// executable, or a command like `puro flutter`.
  final _SdkRequest? sdk;

  String get dillSuffix {
    final defines = dartDefines.isEmpty ? '' : '_${dartDefines.join(',').hashCode.toRadixString(36)}';
    return defines;
  }
}

/// The SDK the tests run on: Flutter's `flutter_tester` for a project that
/// depends on `flutter_test`, the Dart VM otherwise.
class _Sdk {
  _Sdk.flutter(String root) : flutterRoot = root, dartSdk = '$root/bin/cache/dart-sdk';

  _Sdk.dart(this.dartSdk) : flutterRoot = null;

  /// For Flutter, the SDK the project's packages were resolved with, which
  /// `flutter pub get` records in the package config, whether it came from
  /// puro, fvm or the PATH. The `dart` on the PATH may belong to another
  /// SDK. A Dart package runs on the SDK that runs hottest.
  ///
  /// [requested] overrides it, see [_Options.sdk].
  factory _Sdk.locate(_SdkRequest? requested) {
    final file = File(_packageConfigPath);
    if (!file.existsSync()) {
      throw StateError('No .dart_tool/package_config.json here or above, run pub get in the project first.');
    }
    final config = jsonDecode(file.readAsStringSync()) as Map;
    final packages = (config['packages'] as List).cast<Map>();
    // Pub of Flutter 3.19 and older records no flutterRoot, the flutter
    // package then tells, it sits in packages/flutter of the SDK.
    final flutterPackage = packages.where((it) => it['name'] == 'flutter').firstOrNull;
    final flutterRoot =
        config['flutterRoot'] as String? ??
        (flutterPackage == null ? null : file.absolute.uri.resolve('${flutterPackage['rootUri']}/../../').toString());
    final graphFile = File('${file.parent.path}/package_graph.json');
    final bool isFlutterProject;
    if (graphFile.existsSync()) {
      isFlutterProject = reaches(jsonDecode(graphFile.readAsStringSync()) as Map, _packageName(), 'flutter_test');
    } else {
      isFlutterProject = packages.any((it) => it['name'] == 'flutter_test');
    }
    if (requested != null) {
      final sdk = _Sdk._resolve(requested);
      if (isFlutterProject && !sdk.isFlutter) {
        throw _UsageException('--${requested.flag}=${requested.value} is a Dart SDK, the project needs Flutter');
      }
      if (!isFlutterProject) {
        return _Sdk.dart(sdk.dartSdk);
      }
      // The packages are resolved for the SDK pub get ran with, another
      // Flutter fails to compile them with errors far from the cause.
      if (flutterRoot != null) {
        final resolvedRoot = Directory(Uri.parse(flutterRoot).toFilePath()).resolveSymbolicLinksSync();
        if (resolvedRoot != Directory(sdk.flutterRoot!).resolveSymbolicLinksSync()) {
          throw _UsageException(
            '--${requested.flag}=${requested.value} is the Flutter SDK at ${sdk.flutterRoot}, '
            'but pub get ran with $resolvedRoot. Run pub get with that SDK first.',
          );
        }
      }
      return sdk;
    }
    if (!isFlutterProject) {
      return _Sdk.dart(_dartSdkOfHottest());
    }
    if (flutterRoot != null) {
      final root = _withoutSlash(Uri.parse(flutterRoot).toFilePath());
      _checkResolvedWith(config, root);
      // A package config from another machine, or an SDK that was removed.
      if (!File('$root/bin/flutter').existsSync()) {
        throw _UsageException('pub get ran with the Flutter SDK at $root, which does not exist. Run flutter pub get.');
      }
      return _Sdk.flutter(root);
    }
    final environmentRoot = Platform.environment['FLUTTER_ROOT'];
    if (environmentRoot != null) {
      return _Sdk.flutter(environmentRoot);
    }
    throw StateError('No Flutter SDK, run flutter pub get in the project first.');
  }

  /// The SDK [requested] names: a Flutter or Dart SDK directory, a
  /// `flutter` or `dart` executable, or a command like `puro flutter`.
  static String? _flutterRootOf(String versionOutput) {
    final Object? machine;
    try {
      machine = jsonDecode(versionOutput);
    } on FormatException {
      return null;
    }
    if (machine is! Map) {
      return null;
    }
    return machine['flutterRoot'] as String?;
  }

  factory _Sdk._resolve(_SdkRequest requested) {
    final argument = '--${requested.flag}=${requested.value}';
    switch (requested.flag) {
      case 'flutter-sdk':
        return _Sdk.flutter(_withoutSlash(Directory(requested.value).absolute.path));
      case 'dart-sdk':
        return _Sdk.dart(_withoutSlash(Directory(requested.value).absolute.path));
      case 'flutter-binary':
        return _Sdk.flutter(_flutterRootOfCommand(argument, [requested.value]));
      case 'flutter-command':
        return _Sdk.flutter(_flutterRootOfCommand(argument, requested.value.split(' ')));
      case 'dart-binary':
        return _Sdk.dart(_dartSdkOfCommand(argument, [requested.value]));
      case 'dart-command':
        return _Sdk.dart(_dartSdkOfCommand(argument, requested.value.split(' ')));
    }
    throw StateError('Unknown SDK flag ${requested.flag}');
  }

  /// Null for a Dart package.
  final String? flutterRoot;
  final String dartSdk;

  bool get isFlutter => flutterRoot != null;

  /// Like `3.12`, from the SDK's version file.
  String get languageVersion {
    final version = File('$dartSdk/version').readAsStringSync().trim();
    return version.split('.').take(2).join('.');
  }

  static final _exe = Platform.isWindows ? '.exe' : '';

  /// The engine artifacts of the host, where flutter_tester lives.
  ///
  /// The darwin-x64 artifacts are universal binaries that also run on
  /// Apple silicon.
  static String get _host => switch (Abi.current()) {
    Abi.macosArm64 || Abi.macosX64 => 'darwin-x64',
    Abi.linuxX64 => 'linux-x64',
    Abi.linuxArm64 => 'linux-arm64',
    Abi.windowsX64 => 'windows-x64',
    Abi.windowsArm64 => 'windows-arm64',
    final abi => throw UnsupportedError('flutter_tester does not run on $abi'),
  };

  String get _flutter => flutterRoot ?? (throw StateError('Not a Flutter project'));

  String get flutter => '$_flutter/bin/flutter${Platform.isWindows ? '.bat' : ''}';
  String get engine => '$_flutter/bin/cache/artifacts/engine/$_host';
  String get tester => '$engine/flutter_tester$_exe';
  String get icu => '$engine/icudtl.dat';
  String get patchedSdk => '$_flutter/bin/cache/artifacts/engine/common/flutter_patched_sdk/';
  String get dart => '$dartSdk/bin/dart$_exe';
  String get aotRuntime => '$dartSdk/bin/dartaotruntime$_exe';
  String get frontendServer => '$dartSdk/bin/snapshots/frontend_server_aot.dart.snapshot';
  String get vmPlatform => '$dartSdk/lib/_internal/vm_platform_strong.dill';

  /// Tracks where widgets are created, for the inspector and error messages.
  /// Flutter 3.50 renamed it, the old name compiles some constants wrong.
  late final String trackingFlag = () {
    final help = Process.runSync(aotRuntime, [frontendServer, '--help']).stdout as String;
    return help.contains('--[no-]track-creation-locations') ? '--track-creation-locations' : '--track-widget-creation';
  }();
}

/// The project's dart_test.yaml for the workers, see testConfigJson.
final Map<String, String>? _testConfigEnvironment = () {
  final file = File('dart_test.yaml');
  if (!file.existsSync()) {
    return null;
  }
  final json = testConfigJson(file.readAsStringSync());
  return json == null ? null : {'HOTTEST_TEST_CONFIG': json};
}();

/// The test files to run, relative to the project.
List<String> _testFiles(_Options options) {
  final files = <String>{};
  for (final path in options.paths.map(_slashes)) {
    final normalized = path.endsWith('/') ? path.substring(0, path.length - 1) : path;
    if (!normalized.startsWith('test/') && normalized != 'test') {
      throw _UsageException('$path is not in test/');
    }
    if (File(normalized).existsSync()) {
      files.add(normalized);
      continue;
    }
    if (!Directory(normalized).existsSync()) {
      throw _UsageException('$path does not exist');
    }
    files.addAll(
      Directory(
        normalized,
      ).listSync(recursive: true).whereType<File>().map((f) => _slashes(f.path)).where((p) => p.endsWith('_test.dart')),
    );
  }
  return files
      .difference(options.excludes.map(_slashes).toSet())
      .where((file) => runsOnThisVm(File(file).readAsStringSync()))
      .toList()
    ..sort();
}

/// [path] with the slashes of a URI on Windows: the test files are named,
/// imported and reported by it, and a backslash in a Dart string escapes.
String _slashes(String path) => Platform.isWindows ? path.replaceAll(r'\', '/') : path;

/// Writes the entrypoint that imports [testFiles], next to the worker.
///
/// Every file becomes a group named after its path, with a golden comparator
/// relative to that file for Flutter, as `flutter test` sets up per file,
/// and `test/flutter_test_config.dart` wraps them. The worker
/// leaves out files of other workers, see `declareFile`.
Future<File> _writeEntry(List<String> testFiles, {required _Sdk sdk}) async {
  final flutter = sdk.isFlutter;
  // Both files sit in the project and would get its language version,
  // which can predate records. The SDK's own one evaluates constants the
  // way the SDK's libraries expect.
  final languageVersion = '// @dart=${sdk.languageVersion}';
  Directory(_outDir).createSync(recursive: true);
  // The worker compiles with the project's packages, so the project needs no
  // dependency on this package.
  for (final name in const ['worker.dart', 'hybrid.dart']) {
    final source = _hottestSource('lib/src/$name');
    _writeIfChanged(File('$_outDir/$name'), '$languageVersion\n$source');
  }

  // Like flutter test, each file gets the closest flutter_test_config.dart
  // in its directory or above, up to the project.
  final configs = <String, String?>{for (final file in testFiles) file: flutter ? _configOf(file) : null};
  final configAliases = {for (final (i, config) in configs.values.nonNulls.toSet().indexed) config: 'c$i'};
  final buffer = StringBuffer()
    ..writeln('// GENERATED by hottest')
    ..writeln(languageVersion)
    ..writeln("import 'worker.dart';")
    ..writeln("import 'package:test_api/scaffolding.dart' show Skip, Tags, Timeout;");
  if (flutter) {
    buffer
      ..writeln("import 'dart:io' show Directory, Platform;")
      ..writeln("import 'dart:ui' as ui;")
      ..writeln("import 'package:flutter_test/flutter_test.dart';")
      ..write(flutterResetImports);
  }
  for (final MapEntry(key: config, value: alias) in configAliases.entries) {
    buffer.writeln("import '../../$config' as $alias;");
  }
  for (var i = 0; i < testFiles.length; i++) {
    buffer.writeln("import '../../${testFiles[i]}' as t$i;");
  }
  // Per file, as flutter test runs it in its own isolate: a golden
  // comparator relative to the file, then the config, which may replace
  // the comparator, around the file's tests.
  if (flutter) {
    buffer
      ..writeln('final _projectDirectory = Directory.current.uri;')
      ..write(flutterResetSource);
  }
  buffer.writeln('Future<void> _main() async {');
  for (var i = 0; i < testFiles.length; i++) {
    final file = testFiles[i];
    final name = file.substring('test/'.length);
    final config = configs[file];
    final execute = config == null ? '(main) async => main()' : '${configAliases[config]}.testExecutable';
    // The file's declarer wraps the config too, so the config's setUp only
    // applies to this file, as in its own isolate.
    buffer.writeln("  await declareFile('$name', () async {");
    if (flutter) {
      // First in the file, so they run before its own setUpAll and setUp,
      // and after its own tearDown.
      buffer
        ..writeln('    setUpAll(_resetFlutterState);')
        ..writeln("    setUp(() => _enterFile('$name'));")
        ..writeln("    tearDown(() => _leaveFile('$name'));");
      // Relative, so the entry is the same in every checkout.
      buffer.writeln("    goldenFileComparator = LocalFileComparator(_projectDirectory.resolve('${Uri.file(file)}'));");
    }
    buffer.writeln('    await ($execute)(() async {');
    if (flutter) {
      buffer
        ..writeln('      var comparator = goldenFileComparator;')
        ..writeln('      setUpAll(() => goldenFileComparator = comparator);');
    }
    // A main may be async and declare tests after an await.
    buffer.writeln('      await Future.sync(() => t$i.main());');
    if (flutter) {
      // The file's setUpAll may replace the comparator, its tests get that
      // one even when other files' tests ran in between.
      buffer
        ..writeln('      setUpAll(() => comparator = goldenFileComparator);')
        ..writeln('      setUp(() => goldenFileComparator = comparator);');
    }
    final testOn = _testOnOf(file);
    final annotations = fileAnnotationArguments(File(file).readAsStringSync());
    buffer
      ..writeln('    });')
      ..writeln('  }${testOn == null ? '' : ', testOn: ${jsonEncode(testOn)}'}$annotations);');
  }
  buffer
    ..writeln('}')
    ..writeln('Future<void> main() {')
    ..writeln('  startNetwork();');
  if (flutter) {
    // Files that are fine with the default binding declare on it, a file
    // that wants another one fails to install it, see declareFile.
    buffer
      ..writeln('  bindingType = () => flutter_foundation.BindingBase.debugBindingType()?.toString();')
      // For the engine of each file, see --engine-per-file.
      ..writeln('  engineRoute = ui.PlatformDispatcher.instance.defaultRouteName;')
      ..writeln('  registerPort = (name, port) {')
      ..writeln('    ui.IsolateNameServer.removePortNameMapping(name);')
      ..writeln('    ui.IsolateNameServer.registerPortWithName(port, name);')
      ..writeln('  };')
      ..writeln('  lookupPort = ui.IsolateNameServer.lookupPortByName;')
      ..writeln("  if (Platform.environment['HOTTEST_DEFAULT_BINDING'] == 'true') {")
      ..writeln('    TestWidgetsFlutterBinding.ensureInitialized();')
      ..writeln('  }');
  }
  buffer
    ..writeln('  return runWorker(_main, (main) => main());')
    ..writeln('}');
  final entry = File('$_outDir/entry.dart');
  _writeIfChanged(entry, buffer.toString());
  return entry;
}

/// The platform selector of the `@TestOn` annotation of [testFile].
String? _testOnOf(String testFile) {
  final annotation = RegExp(r'''^@TestOn\(\s*(['"])(.+?)\1\s*\)''', multiLine: true);
  return annotation.firstMatch(File(testFile).readAsStringSync())?.group(2);
}

/// The closest `flutter_test_config.dart` to [testFile], in its directory
/// or above, up to the project.
String? _configOf(String testFile) {
  var directory = File(testFile).parent.path;
  while (true) {
    final config = '$directory/flutter_test_config.dart';
    if (File(config).existsSync()) {
      return config;
    }
    if (directory == '.' || !directory.contains('/')) {
      return File('flutter_test_config.dart').existsSync() ? 'flutter_test_config.dart' : null;
    }
    directory = directory.substring(0, directory.lastIndexOf('/'));
  }
}

/// Keeps the modification time of unchanged files, which the compile
/// fingerprint does not cover but the frontend server does.
void _writeIfChanged(File file, String content) {
  if (!file.existsSync() || file.readAsStringSync() != content) {
    file.writeAsStringSync(content);
  }
}

/// Sizes and modification times of every file the last compile read, or
/// null before the first compile.
///
/// Covers path dependencies, the pub cache and the Flutter SDK, as the
/// compiler lists every source it read. A new test file changes the
/// generated entrypoint, which is one of them.
String? _fingerprint(File sourcesFile, List<String> compileFlags) {
  if (!sourcesFile.existsSync()) {
    return null;
  }
  final paths = [...sourcesFile.readAsLinesSync(), _lockfilePath, _packageConfigPath, ?_nativeAssets?.path];
  final inputs = [
    // A hottest that compiles another way, or other defines.
    compileFlags.join(' '),
    for (final path in paths)
      if (path.isNotEmpty) '$path:${_stamp(File(path))}',
  ];
  return inputs.join('\n');
}

/// Where the code assets of the packages' build hooks are, see
/// [buildNativeAssets], null without build hooks.
File? _nativeAssets;

/// Why build hooks ran again in this run instead of using their cached output.
final _hookReruns = <String>[];

/// Runs the build hooks, like `dart test` and `flutter test` before they
/// compile. Rewrites the file only when the assets moved, its time is part
/// of the fingerprint of the compiled tests.
Future<void> _buildNativeAssets(_Sdk sdk) async {
  final file = File('$_outDir/native_assets.json');
  final built = File('${file.path}.new');
  final hasHooks = await buildNativeAssets(
    dartExecutable: '${sdk.dartSdk}/bin/dart',
    packageConfigPath: _packageConfigPath,
    runPackage: _packageName(),
    nativeAssetsFile: built,
    onRerun: _hookReruns.add,
  );
  if (!hasHooks) {
    _nativeAssets = null;
    return;
  }
  if (file.existsSync() && file.readAsStringSync() == built.readAsStringSync()) {
    built.deleteSync();
  } else {
    built.renameSync(file.path);
  }
  _nativeAssets = file.absolute;
}

/// Size and modification time, or `missing` for a deleted file.
String _stamp(File file) {
  final stat = file.statSync();
  if (stat.type == FileSystemEntityType.notFound) {
    return 'missing';
  }
  return '${stat.size}:${stat.modified.microsecondsSinceEpoch}';
}

const _testAssets = 'build/unit_test_assets';

/// The project files bundled into [_testAssets], from the last bundle.
///
/// A bundled file is the project file at the same path. Dependencies'
/// assets under `packages/` change with the lockfile, the fonts and shaders
/// of the SDK with the SDK.
List<String> _assetSources() {
  final bundle = Directory(_testAssets);
  if (!bundle.existsSync()) {
    return const [];
  }
  return bundle
      .listSync(recursive: true)
      .whereType<File>()
      .map((file) => _projectAsset(file.path.substring(bundle.path.length + 1)))
      .nonNulls
      .toList()
    ..sort();
}

String? _projectAsset(String bundled) {
  if (bundled.startsWith('packages/')) {
    return null;
  }
  return File(bundled).existsSync() ? bundled : null;
}

/// Stamps of everything that goes into the bundle. The directories of the
/// assets cover files added next to them.
String _assetFingerprint() {
  final assets = _assetSources();
  return [
    for (final path in ['pubspec.yaml', _lockfilePath, ...assets]) '$path:${_stamp(File(path))}',
    for (final directory in assets.map((it) => File(it).parent.path).toSet())
      '$directory/:${Directory(directory).statSync().modified.microsecondsSinceEpoch}',
  ].join('\n');
}

/// Bundles the assets into [_testAssets] when they changed since the last
/// bundle. True when it bundled.
///
/// A trivial `flutter test` run bundles them exactly like for the tests:
/// shaders for the tester, assets of dev dependencies included.
Future<bool> _ensureTestAssets(_Sdk sdk) async {
  if (!sdk.isFlutter) {
    return false;
  }
  final fingerprintFile = File('$_outDir/assets.fingerprint');
  final isUpToDate = fingerprintFile.existsSync() && fingerprintFile.readAsStringSync() == _assetFingerprint();
  if (isUpToDate) {
    return false;
  }
  // flutter test builds the bundle and the native assets before it loads the
  // test files, so a missing one skips the compile and the tester, and fails
  // only after the bundle is written.
  const missing = '$_outDir/bundle_assets_only_test.dart';
  // Every flutter command migrates analysis_options.yaml, bundling the assets
  // for hottest must not change the project's files.
  final analysisOptions = File('analysis_options.yaml');
  final options = analysisOptions.existsSync() ? analysisOptions.readAsBytesSync() : null;
  final result = await Process.run(sdk.flutter, ['test', '--no-pub', missing]);
  if (options != null) {
    final isChanged = !analysisOptions.existsSync() || !_sameBytes(analysisOptions.readAsBytesSync(), options);
    if (isChanged) {
      analysisOptions.writeAsBytesSync(options);
    }
  }
  // flutter leaves a bundle that is up to date untouched.
  final bundled = File('$_testAssets/AssetManifest.bin').existsSync();
  final output = '${result.stdout}\n${result.stderr}';
  if (!bundled || !output.contains('Does not exist')) {
    throw ProcessException(sdk.flutter, ['test', '--no-pub', missing], output, result.exitCode);
  }
  fingerprintFile.parent.createSync(recursive: true);
  fingerprintFile.writeAsStringSync(_assetFingerprint());
  return true;
}

bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) {
    return false;
  }
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) {
      return false;
    }
  }
  return true;
}

/// Writes the results to every `--file-reporter`.
void _writeFileReports(
  _Options options,
  List<_Declaration> declarations,
  Map<int, _Result> results,
  Map<String, String> broken,
) {
  if (options.fileReporters.isEmpty) {
    return;
  }
  final names = [for (final declaration in declarations) declaration.name];
  final report = TestReport([
    for (final MapEntry(key: index, value: result) in results.entries.toList()..sort((a, b) => a.key.compareTo(b.key)))
      () {
        final declaration = declarations[index];
        final [file, ...name] = declaration.name.split(' ');
        return TestRecord(
          file: 'test/$file',
          name: name.join(' '),
          outcome: result.outcome,
          duration: Duration(milliseconds: result.ms),
          url: declaration.url,
          line: declaration.line,
          column: declaration.column,
          errors: result.errors,
          output: result.output,
          flakyStatement: result.outcome == TestOutcome.flaky ? _flakyStatement(names, result) : null,
        );
      }(),
    for (final MapEntry(key: file, value: output) in broken.entries)
      TestRecord(
        file: file,
        name: 'loading $file',
        outcome: TestOutcome.failed,
        duration: Duration.zero,
        errors: [output],
      ),
  ]);
  for (final (:format, :path) in options.fileReporters) {
    File(path)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(format == 'json' ? report.toJsonEvents() : report.toJUnitXml());
  }
}

class _CompileError implements Exception {
  _CompileError(this.output);

  final String output;

  @override
  String toString() => output;
}

/// A compiler that compiled [testFiles] without [broken], the test files
/// that don't compile, with their errors. Like `flutter test`, a broken
/// file fails on its own and the others run.
///
/// An error outside the test files, like in `lib/`, fails the compile.
Future<({_FrontendServer compiler, File entry, Map<String, String> broken})> _compileTestFiles(
  _Sdk sdk,
  File dill,
  _Options options,
  List<String> testFiles,
) async {
  final broken = <String, String>{};
  while (true) {
    final files = testFiles.where((it) => !broken.containsKey(it)).toList();
    final entry = await _writeEntry(files, sdk: sdk);
    final compiler = await _FrontendServer.start(sdk, dill, options);
    try {
      await compiler.compile(entry);
      return (compiler: compiler, entry: entry, broken: broken);
    } on _CompileError catch (error, stackTrace) {
      await compiler.quit();
      final lines = const LineSplitter().convert(error.output);
      final failing = {
        for (final file in files)
          if (lines.any((it) => it.startsWith('$file:') || it.startsWith('${File(file).absolute.path}:'))) file,
      };
      if (failing.isEmpty) {
        Error.throwWithStackTrace(error, stackTrace);
      }
      for (final file in failing) {
        broken[file] = error.output;
      }
    }
  }
}

/// Kernel of an earlier compile of the project with the same dependencies, in
/// `~/.cache/hottest/kernel`, for a build directory without one: on CI, in a
/// worktree, in a fresh clone.
///
/// The frontend server starts from it and compiles the sources whose content
/// changed, usually a few of the project's. The kernel names the files by
/// their paths, as `flutter test` does: a test that reads its own file from a
/// stack frame or `Platform.script` finds it. So each checkout has its own.
/// After a change of the dependencies the compile starts from the package
/// kernels instead, see [_PackageKernels]. Caching `~/.cache/hottest` on CI,
/// next to the pub cache, keeps both there.
class _KernelCache {
  _KernelCache(_Sdk sdk, _Options options) : _file = File(_kernelCachePath(sdk, options));

  final File _file;

  /// Copies the cached kernel to [dill], false when there is none.
  bool restore(File dill) {
    if (!_file.existsSync()) {
      return false;
    }
    try {
      dill.parent.createSync(recursive: true);
      _file.copySync(dill.path);
      return true;
    } on FileSystemException {
      return false;
    }
  }

  /// What the tests took last time, so a build directory without them still
  /// runs the longest first and splits the workers by time.
  static const _timingFiles = ['timings.json', 'set_up.json'];

  void restoreTimings() {
    for (final name in _timingFiles) {
      final cached = File('${_file.path}.$name');
      final own = File('$_outDir/$name');
      if (own.existsSync() || !cached.existsSync()) {
        continue;
      }
      try {
        own.parent.createSync(recursive: true);
        cached.copySync(own.path);
      } on FileSystemException {
        // Without them the tests run in declaration order.
      }
    }
  }

  void storeTimings() {
    for (final name in _timingFiles) {
      final own = File('$_outDir/$name');
      if (!own.existsSync()) {
        continue;
      }
      try {
        final temporary = File('${_file.path}.$name.$pid');
        temporary.parent.createSync(recursive: true);
        own.copySync(temporary.path);
        temporary.renameSync('${_file.path}.$name');
      } on FileSystemException {
        // The next cold run orders the tests by declaration instead.
      }
    }
  }

  /// Keeps [dill] for the next build directory without one.
  void store(File dill) {
    try {
      _file.parent.createSync(recursive: true);
      // Another run may read the cache meanwhile, so it only ever sees a
      // complete file.
      final temporary = File('${_file.path}.$pid');
      dill.copySync(temporary.path);
      temporary.renameSync(_file.path);
      _keepNewestKernels(_file.parent, 4);
    } on FileSystemException catch (error) {
      stderr.writeln('Could not cache the compiled tests in ${_file.parent.path}: ${error.message}');
    }
  }
}

/// The kernel of each package in `~/.cache/hottest/packages`, for a checkout
/// that has no kernel of its own yet: a worktree, a fresh clone, another
/// project on the same SDK.
///
/// The compile starts from the kernels of the packages it depends on and
/// compiles only the project, see package_kernels.dart for when a kernel can
/// be reused. The frontend server still checks every library against its
/// source, so a kernel that went stale costs time, not correctness.
class _PackageKernels {
  _PackageKernels._(this._directory, this._pinned, this._keys, this._order, this._roots, this._config);

  final Directory _directory;

  /// Packages that a version and the SDK pin, which are the same in many
  /// checkouts and projects, unlike the project's own path dependencies.
  final Set<String> _pinned;
  final Map<String, String> _keys;

  /// Every package after its dependencies, the order their kernels load in.
  final List<String> _order;
  final Set<String> _roots;
  final _PackageConfig _config;

  static _PackageKernels? load(_Sdk sdk, _Options options) {
    final graphFile = File('${File(_packageConfigPath).parent.path}/package_graph.json');
    if (!graphFile.existsSync()) {
      return null;
    }
    try {
      final json = jsonDecode(graphFile.readAsStringSync()) as Map;
      final config = _PackageConfig.load();
      final graph = packageGraph(json);
      final unpinned = {for (final name in graph.keys) name: _unpinnedFiles(sdk, config, name)};
      final nodes = {
        for (final MapEntry(key: name, value: node) in graph.entries)
          name: PackageNode(version: node.version, dependencies: node.dependencies, files: unpinned[name] ?? ''),
      };
      final compile = [sdk.frontendServer, ..._compileFlags(sdk, options)].join(' ');
      final home = Platform.environment['HOME'] ?? Directory.systemTemp.path;
      final cache = Platform.environment['XDG_CACHE_HOME'] ?? '$home/.cache';
      final roots = {...(json['roots'] as List? ?? const []).cast<String>()};
      return _PackageKernels._(
        Directory('$cache/hottest/packages'),
        {
          for (final MapEntry(key: name, value: files) in unpinned.entries)
            if (files == null) name,
        },
        packageKernelKeys(compile, nodes),
        dependencyOrder(nodes),
        roots,
        config,
      );
    } on Object catch (error, stackTrace) {
      stderr.writeln('Package kernels are off, the package graph could not be read: $error\n$stackTrace');
      return null;
    }
  }

  /// A path dependency is left to the compile: its kernel names its files
  /// by the path of the checkout it was compiled in, and starting another
  /// checkout from it made the compile take as long as without any.
  bool _isCacheable(String name) => _pinned.contains(name) && !_roots.contains(name);

  /// The cached kernels of [name], newest first. Each holds the libraries
  /// one program reached, listed next to it.
  List<File> _variantsOf(String name) {
    final key = _keys[name];
    if (!_isCacheable(name) || !_directory.existsSync()) {
      return const [];
    }
    final prefix = '${_directory.path}/$name-$key-';
    return _directory.listSync().whereType<File>().where((it) {
      return it.path.startsWith(prefix) && it.path.endsWith('.dilp');
    }).toList()..sort((a, b) => b.statSync().modified.compareTo(a.statSync().modified));
  }

  /// Writes the newest cached kernel of every package into [dill], to start
  /// the compile from, and returns how many there were.
  ///
  /// The compile adds the libraries a kernel lacks from source.
  int seed(File dill) {
    final cached = [for (final name in _order) ..._variantsOf(name).take(1)];
    if (cached.isEmpty) {
      return 0;
    }
    try {
      dill.parent.createSync(recursive: true);
      final out = dill.openSync(mode: FileMode.write);
      try {
        for (final kernel in cached) {
          out.writeFromSync(kernel.readAsBytesSync());
          // Marks it used, so pruning keeps it.
          kernel.setLastModifiedSync(DateTime.now());
        }
      } finally {
        out.closeSync();
      }
      return cached.length;
    } on FileSystemException {
      if (dill.existsSync()) {
        dill.deleteSync();
      }
      return 0;
    }
  }

  /// Marks that the program, though its sources list [libraries] of [name],
  /// does not reach them, so no kernel of them can be split off.
  File _unreachedMarker(String name, Set<String> libraries) {
    return File('${_directory.path}/$name-${_keys[name]}-${stableHash(libraries.toList()..sort())}.unreached');
  }

  /// Caches the kernels of the packages in [sources] that no cached kernel
  /// covers, from a compile of the whole program split by package.
  ///
  /// A split kernel holds the libraries of its package that its program
  /// reached, so one covers this program when it has all of those.
  /// Compiling only the packages that lack one, against the kernels of the
  /// others, crashes the frontend server of Flutter 3.47.
  ///
  /// Runs at a low priority while the tests run, it repeats the compile that
  /// just ran, which only pays off for the next checkout.
  /// Whether [fill] would cache a kernel for [sources].
  bool lacksKernels(Iterable<String> sources) => _missing(_used(sources)).isNotEmpty;

  /// The libraries of each cacheable package in [sources].
  Map<String, Set<String>> _used(Iterable<String> sources) {
    final used = <String, Set<String>>{};
    for (final uri in sources.map(_config.importUri)) {
      if (uri.isScheme('package')) {
        final name = uri.pathSegments.first;
        // The project itself compiles anyway, it changes all the time.
        if (_isCacheable(name)) {
          (used[name] ??= {}).add('$uri');
        }
      }
    }
    return used;
  }

  /// The packages of [used] that no cached kernel covers.
  Set<String> _missing(Map<String, Set<String>> used) {
    return {
      for (final MapEntry(key: name, value: libraries) in used.entries)
        if (!_variantsOf(name).any((kernel) => _librariesOf(kernel).containsAll(libraries)) &&
            !_unreachedMarker(name, libraries).existsSync())
          name,
    };
  }

  Future<void> fill(_Sdk sdk, _Options options, {required File entry, required Iterable<String> sources}) async {
    final used = _used(sources);
    final missing = _missing(used);
    if (missing.isEmpty) {
      return;
    }
    final temporary = Directory('${_directory.path}/compiling-$pid');
    try {
      temporary.createSync(recursive: true);
      final arguments = [
        sdk.frontendServer,
        ..._compileFlags(sdk, options),
        '--split-output-by-packages',
        '--packages',
        _packageConfigPath,
        '--output-dill',
        '${temporary.path}/program.dill',
        entry.path,
      ];
      final ProcessResult result;
      if (Platform.isWindows) {
        result = await Process.run(sdk.aotRuntime, arguments);
      } else {
        result = await Process.run('nice', ['-n', '10', sdk.aotRuntime, ...arguments]);
      }
      if (result.exitCode != 0) {
        // The compile of the tests reports its own errors, these kernels are
        // only for the next checkout.
        final output = '${result.stdout}${result.stderr}'.trim().split('\n').take(5).join('\n');
        stderr.writeln('Could not cache the kernels of ${missing.length} packages:\n$output');
        return;
      }
      for (final name in missing) {
        final kernel = File('${temporary.path}/program.dill-$name.dilp');
        if (!kernel.existsSync()) {
          // The incremental compile keeps the libraries of every kernel it
          // started from, also those of a package the program no longer
          // reaches. Without the marker every compile would repeat this one.
          _unreachedMarker(name, used[name]!).createSync();
          continue;
        }
        final libraries = used[name]!.toList()..sort();
        final target = '${_directory.path}/$name-${_keys[name]}-${stableHash(libraries)}.dilp';
        // The list first, a kernel without one would count as empty.
        File('${kernel.path}.libraries').writeAsStringSync(libraries.join('\n'));
        File('${kernel.path}.libraries').renameSync('$target.libraries');
        kernel.renameSync(target);
      }
      _keepRecentPackageKernels(_directory, maxBytes: 4 << 30);
    } on Object catch (error, stackTrace) {
      stderr.writeln('Could not cache the kernels of ${missing.length} packages: $error\n$stackTrace');
    } finally {
      if (temporary.existsSync()) {
        temporary.deleteSync(recursive: true);
      }
    }
  }
}

/// What a version does not pin, the files of a path or git dependency, by
/// their content and their path in the package, so another checkout of it
/// shares the kernel. Null for a package that its version and the SDK pin.
String? _unpinnedFiles(_Sdk sdk, _PackageConfig config, String name) {
  final package = config._packages.where((it) => it.name == name).firstOrNull;
  if (package == null) {
    return null;
  }
  // shortcut: a hosted package is recognized by its pub cache folder, which
  // is how pub lays it out today.
  if (package.root.contains('${Platform.pathSeparator}hosted${Platform.pathSeparator}')) {
    return null;
  }
  // The SDK is part of every key already.
  final isInSdk = sdk.flutterRoot != null && package.root.startsWith(sdk.flutterRoot!);
  if (isInSdk) {
    return null;
  }
  final lib = Directory(package.lib);
  if (!lib.existsSync()) {
    return null;
  }
  final files = [
    for (final file in lib.listSync(recursive: true).whereType<File>())
      if (file.path.endsWith('.dart'))
        stableHash([file.path.substring(lib.path.length), String.fromCharCodes(file.readAsBytesSync())]),
  ]..sort();
  return stableHash(files);
}

/// The libraries a cached package kernel holds.
Set<String> _librariesOf(File kernel) {
  final list = File('${kernel.path}.libraries');
  return list.existsSync() ? list.readAsLinesSync().toSet() : const {};
}

/// Deletes the least recently used package kernels beyond [maxBytes].
void _keepRecentPackageKernels(Directory directory, {required int maxBytes}) {
  final kernels = directory.listSync().whereType<File>().where((it) => it.path.endsWith('.dilp')).toList()
    ..sort((a, b) => b.statSync().modified.compareTo(a.statSync().modified));
  var bytes = 0;
  for (final kernel in kernels) {
    bytes += kernel.lengthSync();
    if (bytes > maxBytes) {
      kernel.deleteSync();
      final libraries = File('${kernel.path}.libraries');
      if (libraries.existsSync()) {
        libraries.deleteSync();
      }
    }
  }
}

/// Deletes all but the [count] newest kernels in [directory], each takes a
/// few hundred megabytes, with the timings that belong to them.
void _keepNewestKernels(Directory directory, int count) {
  final kernels = directory.listSync().whereType<File>().where((it) => it.path.endsWith('.dill')).toList()
    ..sort((a, b) => b.statSync().modified.compareTo(a.statSync().modified));
  for (final old in kernels.skip(count)) {
    for (final file in directory.listSync().whereType<File>()) {
      if (file.path.startsWith(old.path)) {
        file.deleteSync();
      }
    }
  }
}

/// One kernel per SDK, compile options and lockfile.
/// Where hottest caches kernels across checkouts.
String get _cacheRoot {
  final home = Platform.environment['HOME'] ?? Directory.systemTemp.path;
  return '${Platform.environment['XDG_CACHE_HOME'] ?? '$home/.cache'}/hottest';
}

String _kernelCachePath(_Sdk sdk, _Options options) {
  final home = Platform.environment['HOME'] ?? Directory.systemTemp.path;
  final cache = Platform.environment['XDG_CACHE_HOME'] ?? '$home/.cache';
  final lockfile = File(_lockfilePath);
  final key = stableHash([
    // The kernel names the project's files by their paths.
    Directory.current.path,
    sdk.frontendServer,
    // The defines among them change constants, which a compile from the
    // kernel keeps.
    ..._compileFlags(sdk, options),
    if (lockfile.existsSync()) lockfile.readAsStringSync(),
  ]);
  return '$cache/hottest/kernel/$key.dill';
}

/// Prints why the [broken] test files don't compile, or for those of
/// [undeclarable], why their main threw.
void _reportBroken(Map<String, String> broken, {Set<String> undeclarable = const {}}) {
  for (final MapEntry(key: file, value: output) in broken.entries) {
    stdout
      ..writeln(undeclarable.contains(file) ? '\n✗ $file failed to load: its main threw' : '\n✗ $file does not compile')
      ..writeln(output.trim());
  }
}

/// The incremental frontend server, kept alive across recompiles.
/// How the tests compile, the same for the incremental compile and the
/// package kernels, which are only valid for the flags they were built with.
List<String> _compileFlags(_Sdk sdk, _Options options) {
  return [
    if (sdk.isFlutter) ...[
      '--sdk-root',
      sdk.patchedSdk,
      '--target=flutter',
      sdk.trackingFlag,
      for (final define in _flutterVersionDefines(sdk.flutterRoot!)) '-D$define',
    ] else ...[
      '--sdk-root',
      '${sdk.dartSdk}/lib/_internal/',
      // A URI, the compiler takes the drive of a Windows path for a scheme.
      '--platform=${Uri.file(sdk.vmPlatform)}',
      '--target=vm',
    ],
    '-Ddart.vm.profile=false',
    '-Ddart.vm.product=false',
    '--enable-asserts',
    for (final define in options.dartDefines) '-D$define',
  ];
}

/// The defines `flutter` compiles every program with, which `FlutterVersion`
/// reads, from the SDK's `bin/cache/flutter.version.json`. Revisions are
/// short, like flutter prints them.
List<String> _flutterVersionDefines(String flutterRoot) {
  final file = File('$flutterRoot/bin/cache/flutter.version.json');
  if (!file.existsSync()) {
    return const [];
  }
  final version = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
  String short(Object? revision) {
    final text = '${revision ?? ''}';
    return text.length > 10 ? text.substring(0, 10) : text;
  }

  return [
    'FLUTTER_VERSION=${version['frameworkVersion'] ?? ''}',
    'FLUTTER_CHANNEL=${version['channel'] ?? ''}',
    'FLUTTER_GIT_URL=${version['repositoryUrl'] ?? ''}',
    'FLUTTER_FRAMEWORK_REVISION=${short(version['frameworkRevision'])}',
    'FLUTTER_ENGINE_REVISION=${short(version['engineRevision'])}',
    'FLUTTER_DART_VERSION=${version['dartSdkVersion'] ?? ''}',
  ];
}

class _FrontendServer {
  _FrontendServer._(this._process) {
    _process.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(_onLine);
    _process.stderr.transform(utf8.decoder).listen(_output.write);
    // Without this, a compiler that crashed left the compile waiting with
    // nothing else to do, and the Dart VM ended the run with exit code 0.
    _process.exitCode.then((code) {
      final result = _result;
      if (result != null && !result.isCompleted) {
        _output.writeln('The frontend server exited with $code.');
        result.complete(null);
      }
    });
  }

  static Future<_FrontendServer> start(_Sdk sdk, File dill, _Options options) async {
    final nativeAssets = _nativeAssets;
    final process = await Process.start(sdk.aotRuntime, [
      sdk.frontendServer,
      ..._compileFlags(sdk, options),
      '--incremental',
      // Lists every source it reads, so the runner can watch them.
      '--print-incremental-dependencies',
      if (nativeAssets != null) ...['--native-assets', nativeAssets.uri.toString()],
      '--packages',
      _packageConfigPath,
      '--output-dill',
      dill.path,
      if (dill.existsSync()) ...['--initialize-from-dill', dill.path],
    ]);
    return _FrontendServer._(process);
  }

  /// Null when the compiler knows the files by their real paths.

  final Process _process;
  final _output = StringBuffer();
  String? _boundary;
  Completer<String?>? _result;

  /// Every source the program compiles from, as the compiler knows them.
  final Set<Uri> sources = {};

  /// [sources] that are files, without the SDK the compiler ships.
  List<String> get sourcePaths {
    return [
      for (final uri in sources)
        if (uri.scheme == 'file') uri.toFilePath(),
    ]..sort();
  }

  void _onLine(String line) {
    if (_boundary == null && line.startsWith('result ')) {
      _boundary = line.substring('result '.length);
      return;
    }
    final boundary = _boundary;
    if (boundary != null) {
      // Between "result <boundary>" and the boundary line, "+<uri>" and
      // "-<uri>" list sources the compile added and removed.
      if (line.startsWith('+')) {
        sources.add(Uri.parse(line.substring(1)));
        return;
      }
      if (line.startsWith('-')) {
        sources.remove(Uri.parse(line.substring(1)));
        return;
      }
    }
    if (boundary != null && line.startsWith('$boundary ')) {
      // "<boundary> <output dill> <error count>"
      final parts = line.split(' ');
      final errors = int.tryParse(parts.last) ?? 1;
      _boundary = null;
      _result?.complete(errors == 0 ? parts[1] : null);
      return;
    }
    _output.writeln(line);
  }

  /// Full compile, returns the written dill.
  Future<String> compile(File entry) async {
    _output.clear();
    final result = _result = Completer();
    _process.stdin.writeln('compile ${entry.path}');
    final dill = await result.future;
    if (dill == null) {
      throw _CompileError(_output.toString());
    }
    accept();
    return dill;
  }

  /// Compiles only [invalidated], returns the delta dill or null on errors.
  Future<String?> recompile(File entry, List<Uri> invalidated) async {
    _output.clear();
    final result = _result = Completer();
    const key = 'hottest-recompile';
    _process.stdin
      ..writeln('recompile ${entry.absolute.uri} $key')
      ..writeAll(invalidated.map((u) => '$u\n'))
      ..writeln(key);
    final dill = await result.future;
    if (dill == null) {
      stdout.writeln(_output);
      reject();
    }
    return dill;
  }

  void accept() => _process.stdin.writeln('accept');

  void reject() => _process.stdin.writeln('reject');

  Future<void> quit() async {
    _process.stdin.writeln('quit');
    await _process.exitCode;
  }
}

/// The file and the rest of a test's name, which starts with the file.
/// A test as hottest prints it, its name quoted to tell it from the text
/// around it: `test/a_test.dart "group test"`.
String _testLabel(String fullName) {
  final (file, name) = _split(fullName);
  return 'test/$file "$name"';
}

(String, String) _split(String name) {
  final space = name.indexOf(' ');
  return space < 0 ? (name, '') : (name.substring(0, space), name.substring(space + 1));
}

/// Runs [tasks], at most [count] at a time.
Future<void> _limited(int count, List<Future<void> Function()> tasks) async {
  var next = 0;
  Future<void> lane() async {
    while (next < tasks.length) {
      await tasks[next++]();
    }
  }

  await Future.wait([for (var i = 0; i < min(max(1, count), tasks.length); i++) lane()]);
}

/// A test and where its file declares it, when known.
///
/// [timeoutMs] is when the test's own timeout fails it, null without one.
typedef _Declaration = ({String name, String? url, int? line, int? column, int? timeoutMs});

/// The tests a worker declared, and the files it left out for their binding.
///
/// [binding] is the type of the test binding the worker has after declaring,
/// null without one or outside Flutter.
/// [undeclarable] are the files of [otherBinding] whose main threw, with the
/// error, see worker.dart.
/// [widgetFree] are the declared files without a `testWidgets`, which may
/// run without a binding, empty outside Flutter.
typedef _Declared = ({
  List<_Declaration> tests,
  List<String> otherBinding,
  Map<String, String> undeclarable,
  String? binding,
  List<String> widgetFree,
});

/// Counts the results of all workers, see [_Result.seq].
var _resultSeq = 0;

class _Result {
  _Result(
    this.ms,
    this.errors,
    this.output, {
    this.isolationDependent = false,
    this.after,
    this.ranAfter = 0,
    this.skipped = false,
    this.setUpAllMs = 0,
    this.tearsDown = false,
    this.reliesOnEarlierTests = false,
    this.failedAlone = false,
    this.passedAlone = false,
    this.ranInOrder = false,
    this.cpuMs,
    this.processCpuMs,
    this.worker,
    this.at,
    this.seq,
  });

  /// For `HOTTEST_PROFILE`: when the test ended, in milliseconds since epoch.
  final int? at;

  /// The order results arrived in, over all workers, which tells what ran
  /// before this test in its [worker].
  final int? seq;

  final int ms;

  /// Its file takes down after the last test what it set up.
  final bool tearsDown;

  /// For `HOTTEST_PROFILE`: CPU of the worker process so far, and which one.
  final int? processCpuMs;
  final int? worker;

  /// CPU time of the thread that ran the test, null where it can't be read.
  final int? cpuMs;

  /// The part of [ms] its file's setUpAll took, when this test ran first.
  final int setUpAllMs;
  final List<String> errors;
  final String? output;
  final bool skipped;

  /// Failed in a shared worker, passed alone in a fresh one.
  final bool isolationDependent;

  /// The test that ran right before it in the shared worker it failed in,
  /// null when it ran first there, and how many tests ran there before it.
  final int? after;
  final int ranAfter;

  /// Failed without the tests its file declares before it, passed after
  /// them, which `dart test` and `flutter test` always run first.
  final bool reliesOnEarlierTests;

  /// With --engine-per-file: it failed alone in an engine, as the first
  /// test of its engine or when the worker ran it again after all tests,
  /// so a replay alone in a fresh worker would tell nothing new.
  final bool failedAlone;

  /// With --engine-per-file: it failed after earlier tests of its file and
  /// passed when the worker ran it again alone in a fresh engine.
  final bool passedAlone;

  /// With --engine-per-file: its engine ran its file's tests from the first
  /// one in order, as flutter test does.
  final bool ranInOrder;

  /// Failed alone and as flutter test runs it, no replay tells more.
  bool get isConfirmedFailure => failedAlone && ranInOrder;

  bool get passed => errors.isEmpty;

  /// A failure the run has not yet told from a flaky test, which a fresh
  /// worker replays.
  bool get needsReplay => !passed && !isolationDependent && !isConfirmedFailure;

  TestOutcome get outcome {
    if (skipped) {
      return TestOutcome.skipped;
    }
    if (reliesOnEarlierTests) {
      return TestOutcome.passed;
    }
    if (isolationDependent) {
      return TestOutcome.flaky;
    }
    return passed ? TestOutcome.passed : TestOutcome.failed;
  }
}

/// The content of test file [file], relative to test/, as a short hash.
String? _hashOfTestFile(String file) {
  final source = File('test/$file');
  return source.existsSync() ? source.readAsStringSync().hashCode.toRadixString(16) : null;
}

/// Timings and failures of earlier runs, which order the queue.
class _History {
  _History() {
    if (_timingsFile.existsSync()) {
      timings = (jsonDecode(_timingsFile.readAsStringSync()) as Map).cast<String, int>();
    }
    if (_failedFile.existsSync()) {
      failed = (jsonDecode(_failedFile.readAsStringSync()) as List).cast<String>().toSet();
    }
    if (_tearingDownFile.existsSync()) {
      tearingDown = (jsonDecode(_tearingDownFile.readAsStringSync()) as List).cast<String>().toSet();
    }
    if (_setUpFile.existsSync()) {
      setUpMs = (jsonDecode(_setUpFile.readAsStringSync()) as Map).cast<String, int>();
    }
    ownWorkerHashes = _unchanged(_ownWorkerFile);
    otherBindingHashes = _unchanged(_otherBindingFile);
    declaresBindingHashes = _unchanged(_declaresBindingFile);
    if (_orderedFile.existsSync()) {
      final all = (jsonDecode(_orderedFile.readAsStringSync()) as Map).cast<String, Map<String, dynamic>>();
      // A changed file may no longer rely on its order, it runs in parallel
      // again and shows whether it does.
      ordered = {
        for (final MapEntry(key: file, value: entry) in all.entries)
          if (entry['hash'] == _hashOfTestFile(file)) file: entry,
      };
    }
  }

  /// The test files in [json], a map of file to the hash of its content,
  /// that did not change since.
  static Map<String, String?> _unchanged(File json) {
    if (!json.existsSync()) {
      return {};
    }
    final all = (jsonDecode(json.readAsStringSync()) as Map).cast<String, String?>();
    return {
      for (final MapEntry(key: file, value: hash) in all.entries)
        if (hash == _hashOfTestFile(file)) file: hash,
    };
  }

  Map<String, int> timings = {};
  static File get _timingsFile => File('$_outDir/timings.json');

  /// Tests that failed when they last ran, in this or an earlier run.
  Set<String> failed = {};
  static File get _failedFile => File('$_outDir/failed.json');

  /// What sharing a file with another worker cost, by file.
  Map<String, int> setUpMs = {};
  static File get _setUpFile => File('$_outDir/set_up.json');

  /// Files that took down after their last test what they set up, which a
  /// worker only knows once it ran their setUpAll. Kept in one worker from
  /// the start of the next run.
  Set<String> tearingDown = {};
  static File get _tearingDownFile => File('$_outDir/tearing_down.json');

  /// Files whose tests rely on the tests before them, so they run in one
  /// worker in order, with the test that showed it and the one it relies on.
  Map<String, Map<String, dynamic>> ordered = {};
  static File get _orderedFile => File('$_outDir/ordered.json');

  /// Files that only pass in a fresh worker of their own, like `flutter
  /// test` runs every file: they install a test binding while they run, or
  /// rely on what a fresh isolate has, like no binding at all. By file, with
  /// the hash of its content, so a changed file shares workers again.
  Map<String, String?> ownWorkerHashes = {};
  Set<String> get ownWorker => ownWorkerHashes.keys.toSet();

  void markOwnWorker(String file) => ownWorkerHashes[file] = _hashOfTestFile(file);
  static File get _ownWorkerFile => File('$_outDir/own_worker.json');

  /// Files that wanted another test binding than the default one, by file,
  /// with the hash of its content.
  Map<String, String?> otherBindingHashes = {};
  Set<String> get otherBinding => otherBindingHashes.keys.toSet();

  void markOtherBinding(Iterable<String> files) {
    otherBindingHashes = {for (final file in files) file: _hashOfTestFile(file)};
  }

  static File get _otherBindingFile => File('$_outDir/other_binding.json');

  /// Files without a `testWidgets` that install a test binding while they
  /// declare their tests, like with `TestWidgetsFlutterBinding
  /// .ensureInitialized()` in their main, by file, with the hash of its
  /// content. Their tests always see a binding, so they run in the workers
  /// with the default one, not in those without, see
  /// `_WorkerPool.bindingFree`.
  Map<String, String?> declaresBindingHashes = {};
  Set<String> get declaresBinding => declaresBindingHashes.keys.toSet();

  void markDeclaresBinding(String file) => declaresBindingHashes[file] = _hashOfTestFile(file);
  static File get _declaresBindingFile => File('$_outDir/declares_binding.json');

  void markOrdered(String file, {required String test, required String? reliesOn}) {
    ordered[file] = {'hash': _hashOfTestFile(file), 'test': test, 'reliesOn': reliesOn};
  }

  void save() {
    _timingsFile.writeAsStringSync(jsonEncode(timings));
    _failedFile.writeAsStringSync(jsonEncode(failed.toList()..sort()));
    _orderedFile.writeAsStringSync(jsonEncode(ordered));
    _setUpFile.writeAsStringSync(jsonEncode(setUpMs));
    _tearingDownFile.writeAsStringSync(jsonEncode(tearingDown.toList()..sort()));
    _ownWorkerFile.writeAsStringSync(jsonEncode(ownWorkerHashes));
    _otherBindingFile.writeAsStringSync(jsonEncode(otherBindingHashes));
    _declaresBindingFile.writeAsStringSync(jsonEncode(declaresBindingHashes));
  }
}

/// Worker slots a pool of one binding is done with, for the pools of other
/// bindings that still have tests.
class _FreeSlots {
  int _free = 0;
  final List<void Function()> _listeners = [];

  void addListener(void Function() listener) => _listeners.add(listener);

  void removeListener(void Function() listener) => _listeners.remove(listener);

  void release() {
    _free++;
    for (final listener in List.of(_listeners)) {
      listener();
    }
  }

  bool take() {
    if (_free == 0) {
      return false;
    }
    _free--;
    return true;
  }

  final List<bool Function(_Worker worker)> _takers = [];

  void addTaker(bool Function(_Worker worker) taker) => _takers.add(taker);

  void removeTaker(bool Function(_Worker worker) taker) => _takers.remove(taker);

  /// Hands [worker] with its slot to a pool of its binding that still has
  /// tests, so a worker of a pool without a binding that got one while it ran
  /// a test keeps running tests, with the files of that binding. False when
  /// no pool takes it.
  bool donate(_Worker worker) => List.of(_takers).any((take) => take(worker));
}

/// One [_WorkerPool] per test binding, as tests of different bindings can't
/// share an isolate and Flutter only runs a binding on the root isolate.
///
/// Test indices count through the pools in order.
class _Pools {
  _Pools(this._sdk, this._dill, this._options, List<String> testFiles)
    : _testFiles = [for (final file in testFiles) file.substring('test/'.length)];

  final _Sdk _sdk;

  /// The test files, relative to `test/`, in the order the entry declares
  /// them.
  final List<String> _testFiles;
  final File _dill;
  final _Options _options;
  final _History _history = _History();
  final List<_WorkerPool> _pools = [];
  final _FreeSlots _freeSlots = _FreeSlots();

  /// The test files, like `test/a_test.dart`, whose main threw also alone in
  /// a fresh worker, with the error. Like `flutter test`, each counts as a
  /// failed test.
  final Map<String, String> undeclarable = {};

  /// The tests of all pools, in declaration order per pool.
  List<_Declaration> get declarations => [for (final pool in _pools) ...pool.declarations];

  Future<List<_Declaration>> get locatedDeclarations async => [
    for (final pool in _pools) ...await pool.locatedDeclarations,
  ];

  List<String> get _names => [for (final it in declarations) it.name];

  /// The workers that ran tests, fewer than --workers when the ramp up was
  /// faster than the suite.
  /// The workers that ran tests at the same time, at most --workers. More
  /// worker processes start over a run, as a pool that runs out of tests
  /// hands its slot to another one.
  int get workersUsed {
    final started = _pools.fold(0, (sum, it) => sum + (_options.isolateFiles ? it.slots : it.workerCount));
    return min(_options.workers, started);
  }

  /// Starts a worker that declares all files. The files it leaves out for
  /// their binding go to a next pool, until every file has one. Then the
  /// workers are split by the number of tests.
  Future<List<String>> start() async {
    // The files that wanted another binding last time stay out of the
    // shards, so no shard worker starts again without them and declares its
    // files a second time.
    final knownOther = _history.otherBinding;
    final first = _WorkerPool(
      _sdk,
      _dill,
      _options,
      _history,
      _freeSlots,
      files: null,
      firstId: 0,
      findsBindings: _sdk.isFlutter,
      allFiles: [
        for (final file in _testFiles)
          if (!knownOther.contains(file)) file,
      ],
    );
    // Its worker starts while the first pool declares, it declares its
    // files when it gets their tests.
    final bindingFree = _runsWithoutBinding ? _bindingFreePool() : null;
    final startingBindingFree = bindingFree?.startEmpty();
    final otherBinding = {
      ...await first.start(),
      for (final file in _testFiles)
        if (knownOther.contains(file)) file,
    };
    _history.markOtherBinding(otherBinding);
    if (bindingFree != null) {
      await startingBindingFree;
      final candidates = _bindingFreeFiles(first);
      final viaConfig = await _filesOfBindingConfigs(candidates);
      final moved = first.moveTo(bindingFree, candidates.difference(viaConfig));
      if (first.declarations.isEmpty) {
        await first.exit();
      }
      if (!moved) {
        await bindingFree.exit();
      }
    }
    _pools.addAll([first, ?bindingFree].where((it) => it.declarations.isNotEmpty));
    if (otherBinding.isNotEmpty) {
      await _groupByBinding(otherBinding, host: _pools.firstOrNull);
    }
    // By the time the tests took last time, as tests of one binding can take
    // far longer than those of another. Tests without a time count as the
    // average one.
    final known = [for (final declaration in declarations) ?_history.timings[declaration.name]];
    final averageMs = known.isEmpty ? 1 : max(1, known.fold(0, (sum, ms) => sum + ms) ~/ known.length);
    int weight(_WorkerPool pool) {
      var sum = 0;
      for (final declaration in pool.declarations) {
        sum += _history.timings[declaration.name] ?? averageMs;
      }
      return sum;
    }

    final counts = shareWorkers(_options.workers, [for (final pool in _pools) weight(pool)]);
    await Future.wait([for (final (i, pool) in _pools.indexed) pool.grow(counts[i])]);
    if (_pools.length > 1) {
      String describe(_WorkerPool pool) {
        return '${pool.declarations.length} tests in ${pool.workerCount} workers${pool.bindingFree ? ' without one' : ''}';
      }

      stdout.writeln('${_pools.length} test bindings: ${_pools.map(describe).join(', ')}');
    }
    return _names;
  }

  /// Whether files that declare no `testWidgets` run in workers without a
  /// test binding, like in `flutter test`, where a file only sees a binding
  /// when it installs one. In a worker with the default binding a
  /// `ChangeNotifier` reports errors through the binding, for example, and a
  /// test that expects it to throw passes there but fails in `flutter test`.
  ///
  /// Only when the workers know the type of their binding, which only
  /// asserts record, see [_bindingFreeFiles]. Isolated files run without a
  /// binding anyway.
  bool get _runsWithoutBinding => _sdk.isFlutter && !_options.isolateFiles;

  _WorkerPool _bindingFreePool() {
    return _WorkerPool(
      _sdk,
      _dill,
      _options,
      _history,
      _freeSlots,
      files: const {},
      firstId: 500000,
      bindingFree: true,
      allFiles: _testFiles,
    );
  }

  /// The files of [first], which declared them on the default binding,
  /// that run without one: no `testWidgets` declares a test of theirs, and
  /// they did not install a binding while they declared in an earlier run.
  ///
  /// None when [first] does not know its binding: then no worker can tell
  /// that a file or a test installed one, and these files share the workers
  /// with the default binding, as before.
  Set<String> _bindingFreeFiles(_WorkerPool first) {
    if (first.binding == null) {
      return const {};
    }
    return {...first.widgetFree}.difference(_history.declaresBinding);
  }

  /// Of [files], the ones whose `flutter_test_config.dart` installs a test
  /// binding before their tests declare, like lotti's does for all its files:
  /// they get a binding while they declare, like with the default one, and
  /// in a worker without one each would cost a fresh worker.
  ///
  /// A first run knows none of them. It declares up to two files of each
  /// config alone in a fresh worker without a binding, and when both get
  /// one, the config installs it. What it found is kept by the content of
  /// the config, so the next runs don't ask again.
  Future<Set<String>> _filesOfBindingConfigs(Set<String> files) async {
    final byConfig = <String, List<String>>{};
    for (final file in files) {
      final config = _configOf('test/$file');
      if (config != null) {
        (byConfig[config] ??= []).add(file);
      }
    }
    if (byConfig.isEmpty) {
      return const {};
    }
    final cacheFile = File('$_outDir/binding_configs.json');
    Map<String, Object?> cache;
    try {
      cache = (jsonDecode(cacheFile.readAsStringSync()) as Map).cast<String, Object?>();
    } on Object {
      cache = {};
    }
    String hashOf(String config) => File(config).readAsStringSync().hashCode.toRadixString(16);
    final installs = <String>{};
    await _limited(_options.workers, [
      for (final MapEntry(key: config, value: configFiles) in byConfig.entries)
        () async {
          final hash = hashOf(config);
          final known = cache[config];
          if (known is Map && known['hash'] == hash) {
            if (known['installs'] == true) {
              installs.add(config);
            }
            return;
          }
          var probed = 0;
          var withBinding = 0;
          for (final file in configFiles.take(2)) {
            final worker = await _Worker.start(_nextGroupId++, _sdk, _dill, _options, {file});
            try {
              final declared = await worker.ready;
              probed++;
              if (declared.binding != null) {
                withBinding++;
                _history.markDeclaresBinding(file);
              }
            } on Object {
              // A file that does not declare tells nothing about its config.
            } finally {
              await worker.exit();
            }
          }
          final doesInstall = probed > 0 && withBinding == probed;
          if (doesInstall) {
            installs.add(config);
          }
          cache[config] = {'hash': hash, 'installs': doesInstall};
        },
    ]);
    try {
      cacheFile.writeAsStringSync(jsonEncode(cache));
    } on FileSystemException {
      // Asks again next time.
    }
    return {for (final config in installs) ...byConfig[config]!};
  }

  /// Declares each of [files], which want another binding than the default
  /// one, alone in a fresh worker, which tells its binding. Files of one
  /// binding share a pool. A file whose binding no other file shares runs
  /// in a fresh worker of its own in [host], when there is one, as a pool
  /// per file would hold a worker each.
  Future<void> _groupByBinding(Set<String> files, {required _WorkerPool? host}) async {
    final alone = <String, _Declared>{};
    await _limited(_options.workers, [
      for (final file in files)
        () async {
          final worker = await _Worker.start(_nextGroupId++, _sdk, _dill, _options, {file});
          try {
            alone[file] = await worker.ready;
          } finally {
            await worker.exit();
          }
        },
    ]);
    final byBinding = <String, Set<String>>{};
    for (final MapEntry(key: file, value: declared) in alone.entries) {
      final error = declared.undeclarable[file];
      if (error != null) {
        undeclarable['test/$file'] = error;
        continue;
      }
      if (declared.tests.isEmpty) {
        continue;
      }
      // Without a binding after declaring, it installs one while it runs.
      (byBinding[declared.binding ?? 'own $file'] ??= {}).add(file);
    }
    // A pool holds at least one worker for the whole run, worth it for a
    // group with at least a worker's share of the tests. The files of a
    // smaller group run in fresh workers in the host's slots.
    final known = [for (final it in alone.values) ...it.tests];
    final hostTests = host?.declarations.length ?? 0;
    final perWorker = (hostTests + known.length) / _options.workers;
    var nextId = 1000;
    final groups = Queue.of(byBinding.values);
    while (groups.isNotEmpty) {
      final group = groups.removeFirst();
      final tests = group.fold(0, (sum, file) => sum + alone[file]!.tests.length);
      final isSmall = group.length == 1 || tests < perWorker;
      if (isSmall && host != null) {
        for (final file in group) {
          host.addOwnWorker(file, alone[file]!.tests);
        }
        continue;
      }
      if (group.length == 1 && host != null) {
        host.addOwnWorker(group.single, alone[group.single]!.tests);
        continue;
      }
      final pool = _WorkerPool(
        _sdk,
        _dill,
        _options,
        _history,
        _freeSlots,
        files: group,
        firstId: nextId,
        allFiles: _testFiles,
      );
      nextId += 1000;
      // A binding of the same type can still refuse another file, like one
      // that checks that no other binding came first. Those run alone.
      final left = await pool.start();
      if (pool.declarations.isNotEmpty) {
        _pools.add(pool);
      }
      groups.addAll([
        for (final file in left) {file},
      ]);
    }
  }

  int _nextGroupId = 100000;

  Future<Map<int, _Result>> runAll(List<String> names, String? filter) async {
    final seed = _options.seed;
    if (seed != null) {
      stdout.writeln('Shuffling test order with --test-randomize-ordering-seed=$seed');
    }
    final results = <int, _Result>{};
    var offset = 0;
    final runs = <Future<void>>[];
    final progress = createProgress(workers: _pools.fold(0, (sum, it) => sum + it.slots));
    // Reports that would break the live view wait until it ends.
    final reports = <void Function()>[];
    for (final pool in _pools) {
      final start = offset;
      final count = pool.declarations.length;
      runs.add(
        pool.runAll(names.sublist(start, start + count), filter, progress, reports).then((local) {
          results.addAll({for (final e in local.entries) start + e.key: e.value});
        }),
      );
      offset += count;
    }
    try {
      await Future.wait(runs);
    } finally {
      progress.done();
    }
    for (final report in reports) {
      report();
    }
    _history.save();
    return results;
  }

  /// Reloads [delta] into every worker. False when a worker rejected it.
  Future<bool> hotReload(String delta) async {
    final reports = await Future.wait(_pools.map((it) => it.hotReload(delta)));
    return reports.every((ok) => ok);
  }

  /// The names after the reload, or null when a file changed its binding
  /// and needs another pool.
  Future<List<String>?> redeclare() async {
    final otherBindings = await Future.wait(_pools.map((it) => it.redeclare()));
    for (var i = 0; i < _pools.length; i++) {
      // A pool that declares every file leaves out exactly what the next
      // pool declares. One that declares only its own files, as a pool does
      // once it found another binding, leaves out none.
      final declaresAll = _pools[i].files == null;
      final expected = declaresAll && i + 1 < _pools.length ? _pools[i + 1].files! : const <String>{};
      final leftOut = otherBindings[i].toSet();
      if (leftOut.length != expected.length || !expected.containsAll(leftOut)) {
        return null;
      }
    }
    return _names;
  }

  Future<List<vm.SourceReport>> coverage(String package) async {
    return [for (final reports in await Future.wait(_pools.map((it) => it.coverage(package)))) ...reports];
  }

  Future<List<StaticChange>> staticStateChanges() async {
    return [for (final changes in await Future.wait(_pools.map((it) => it.staticStateChanges()))) ...changes];
  }

  Future<void> exit() => Future.wait(_pools.map((it) => it.exit()));
}

/// Warm workers that pull tests from a shared queue.
class _WorkerPool {
  _WorkerPool(
    this._sdk,
    this._dill,
    this._options,
    this._history,
    this._freeSlots, {
    required this.files,
    required int firstId,
    this.findsBindings = false,
    this.bindingFree = false,
    this.allFiles = const [],
  }) : _nextId = firstId,
       _firstId = firstId;

  /// Every test file of the program, relative to `test/`, in the order the
  /// entry declares them.
  final List<String> allFiles;

  /// Files that install a test binding no other file shares, which run in a
  /// fresh worker each, see [_History.ownWorker].
  final Set<String> ownWorker = {};

  /// The tests of the own worker files, declared once in a worker of their
  /// own.
  final List<_Declaration> _ownWorkerTests = [];

  void addOwnWorker(String file, List<_Declaration> tests) {
    ownWorker.add(file);
    _ownWorkerTests.addAll(tests);
    declarations = [...declarations, ...tests];
    _indexFiles();
  }

  /// The files each worker declared when it started, by its slot. A worker
  /// declares any other file when it gets its first test of it.
  final List<Set<String>> _shards = [];

  /// Whether this pool's first worker installs the default test binding
  /// before it declares the files, so the files that want another binding
  /// fail to install theirs and go to another pool.
  final bool findsBindings;

  /// Whether this pool's workers start without a test binding and run the
  /// files that install none, see `_Pools._runsWithoutBinding`. A worker
  /// that got a binding from a file or a test runs the rest of that file,
  /// as the file's later tests see it in `flutter test` too, then goes to
  /// the pool of that binding, see [_FreeSlots.donate].
  final bool bindingFree;

  /// The type of the binding of the pool's workers, from its first one.
  String? binding;

  /// The declared files of this pool that declare no `testWidgets`, see
  /// [_Declared.widgetFree].
  final Set<String> widgetFree = {};

  /// Slots other pools no longer need, which this one takes while it has
  /// tests left.
  final _FreeSlots _freeSlots;

  /// Identifies the pool, its workers count up from it.
  final int _firstId;

  final _Sdk _sdk;
  final File _dill;
  final _Options _options;
  final _History _history;
  final List<_Worker> _workers = [];
  int _nextId;

  /// The test files, relative to `test/`, this pool's workers declare. All
  /// files the other pools don't take when null.
  Set<String>? files;

  int get workerCount => _workers.length;

  /// The tests of the program, in declaration order.
  List<_Declaration> declarations = const [];

  /// The tests by name with where they are declared, see [_locate].
  Future<Map<String, _Declaration>>? _located;

  /// [declarations] with where each test is declared, when a file report
  /// asked for it. The tests of own worker files join after the pool
  /// located its tests, they stay as they are.
  Future<List<_Declaration>> get locatedDeclarations async {
    final located = await _located?.catchError((Object _) => <String, _Declaration>{});
    if (located == null) {
      return declarations;
    }
    return [for (final declaration in declarations) located[declaration.name] ?? declaration];
  }

  /// Starts the workers and returns the files they left out for their
  /// binding.
  ///
  /// The first pool starts a worker per slot, each declares a share of the
  /// files, as declaring runs every file's main and flutter_test_config,
  /// which can take a while, like Flutter's own that asks Skia Gold. The
  /// pools after it start one worker that declares their files.
  Future<List<String>> start() async {
    if (files == null && allFiles.length > 1) {
      return _startSharded();
    }
    var worker = await _Worker.start(_nextId++, _sdk, _dill, _options, files, defaultBinding: findsBindings);
    final declared = await worker.ready;
    declarations = declared.tests;
    _recordBindings([declared]);
    if (declarations.isEmpty) {
      await worker.exit();
      return declared.otherBinding;
    }
    if (declared.otherBinding.isNotEmpty) {
      // Declaring a file runs its main and config, also of the files it
      // left out, which may set up their binding on this one. The pool's
      // workers declare only its own files from now on.
      final own = files = {for (final declaration in declarations) _split(declaration.name).$1};
      await worker.exit();
      worker = await _spawn(shard: own);
      await worker.ready;
    }
    _workers.add(worker);
    _shards.add(files ?? allFiles.toSet());
    _indexFiles();
    if (_options.fileReporters.isNotEmpty) {
      _located = _locate();
    }
    return declared.otherBinding;
  }

  Future<List<String>> _startSharded() async {
    final shards = _shard(allFiles, min(_options.workers, allFiles.length));
    var workers = await Future.wait([
      for (final shard in shards) _Worker.start(_nextId++, _sdk, _dill, _options, shard, defaultBinding: findsBindings),
    ]);
    final declared = await Future.wait(workers.map((it) => it.ready));
    final otherBinding = {for (final it in declared) ...it.otherBinding};
    declarations = _merge(declared);
    _recordBindings(declared);
    if (declarations.isEmpty) {
      await Future.wait(workers.map((it) => it.exit()));
      return otherBinding.toList();
    }
    if (otherBinding.isNotEmpty) {
      // Declaring a file runs its main and config, also of the files it
      // left out, which may set up their binding on this one. The pool's
      // workers declare only its own files from now on.
      files = {for (final declaration in declarations) _split(declaration.name).$1};
      workers = await Future.wait([
        for (var i = 0; i < workers.length; i++)
          if (declared[i].otherBinding.isEmpty)
            Future.value(workers[i])
          else
            workers[i].exit().then((_) => _spawn(shard: shards[i].difference(otherBinding))),
      ]);
      await Future.wait(workers.map((it) => it.ready));
      for (var i = 0; i < shards.length; i++) {
        shards[i] = shards[i].difference(otherBinding);
      }
    }
    _workers.addAll(workers);
    _shards.addAll(shards);
    _indexFiles();
    if (_options.fileReporters.isNotEmpty) {
      _located = _locate();
    }
    return otherBinding.toList();
  }

  /// The binding of the pool's workers and the files of [declared] without
  /// a `testWidgets`.
  void _recordBindings(List<_Declared> declared) {
    binding = declared.first.binding;
    final tested = {for (final declaration in declarations) _split(declaration.name).$1};
    widgetFree.addAll([
      for (final it in declared)
        for (final file in it.widgetFree)
          if (tested.contains(file)) file,
    ]);
  }

  /// Starts a worker that declares no file yet, for a pool without a test
  /// binding, before [moveTo] tells its files.
  Future<void> startEmpty() async {
    final worker = await _spawn();
    _workers.add(worker);
    _shards.add(const {});
    await worker.ready;
  }

  /// Moves [moving] of this pool's files with their tests to [other], which
  /// already started its workers. Their tests in this pool's workers, which
  /// declared them already, never run. False when none of them is here.
  bool moveTo(_WorkerPool other, Set<String> moving) {
    bool isMoving(_Declaration declaration) => moving.contains(_split(declaration.name).$1);
    final moved = declarations.where(isMoving).toList();
    if (moved.isEmpty) {
      return false;
    }
    declarations = [
      for (final declaration in declarations)
        if (!isMoving(declaration)) declaration,
    ];
    files = {for (final declaration in declarations) _split(declaration.name).$1};
    _indexFiles();
    other
      ..files = {for (final declaration in moved) _split(declaration.name).$1}
      ..declarations = moved
      .._indexFiles();
    // This pool locates them already.
    other._located = _located;
    return true;
  }

  /// [files] in [count] shards that take about as long to declare and run,
  /// by the time their tests took last time, the longest first.
  List<Set<String>> _shard(List<String> files, int count) {
    final msOf = <String, int>{};
    for (final MapEntry(key: name, value: ms) in _history.timings.entries) {
      msOf.update(_split(name).$1, (sum) => sum + ms, ifAbsent: () => ms);
    }
    // Declaring a file takes time too, also when its tests are quick.
    int weight(String file) => (msOf[file] ?? 0) + 100;
    final shards = List.generate(count, (_) => <String>{});
    final sizes = List.filled(count, 0);
    for (final file in [...files]..sort((a, b) => weight(b).compareTo(weight(a)))) {
      final smallest = sizes.indexOf(sizes.reduce(min));
      shards[smallest].add(file);
      sizes[smallest] += weight(file);
    }
    return shards;
  }

  /// The tests of [declared], file by file in the order of the entry, so the
  /// tests of a file follow each other. A file several workers declared
  /// counts once.
  List<_Declaration> _merge(List<_Declared> declared) {
    final byFile = <String, List<_Declaration>>{};
    final own = files;
    for (final it in declared) {
      final ofWorker = <String, List<_Declaration>>{};
      for (final declaration in it.tests) {
        final file = _split(declaration.name).$1;
        // Workers that started with every file still declare those another
        // pool took over, see [moveTo].
        if (own == null || own.contains(file)) {
          (ofWorker[file] ??= []).add(declaration);
        }
      }
      for (final MapEntry(:key, :value) in ofWorker.entries) {
        byFile.putIfAbsent(key, () => value);
      }
    }
    return [
      for (final file in allFiles) ...?byFile.remove(file),
      // Files the entry does not know, which can't happen.
      for (final tests in byFile.values) ...tests,
    ];
  }

  /// The index of each file's first test in [declarations].
  final Map<String, int> _firstOfFile = {};

  void _indexFiles() {
    _firstOfFile.clear();
    for (final (i, declaration) in declarations.indexed) {
      _firstOfFile.putIfAbsent(_split(declaration.name).$1, () => i);
    }
  }

  /// How a worker finds the test at [index]: by its file and its position
  /// there, so a worker that has not declared the file yet can.
  String _address(int index) {
    final file = _split(declarations[index].name).$1;
    return '$index ${index - _firstOfFile[file]!} $file';
  }

  /// Only file reports list where tests are. That takes a stack trace per
  /// test, slow for thousands, so workers of their own find out, split by
  /// file, while the tests run.
  Future<Map<String, _Declaration>> _locate() async {
    final testsPerFile = <String, int>{};
    for (final declaration in declarations) {
      testsPerFile.update(_split(declaration.name).$1, (count) => count + 1, ifAbsent: () => 1);
    }
    final chunks = List.generate(min(testsPerFile.length, max(1, availableProcessors() ~/ 2)), (_) => <String>{});
    final sizes = List.filled(chunks.length, 0);
    for (final MapEntry(key: file, value: count)
        in testsPerFile.entries.toList()..sort((a, b) => b.value.compareTo(a.value))) {
      final smallest = sizes.indexOf(sizes.reduce(min));
      chunks[smallest].add(file);
      sizes[smallest] += count;
    }
    final located = await Future.wait([
      for (final chunk in chunks)
        _Worker.start(_nextId++, _sdk, _dill, _options, chunk, locate: true).then((locating) async {
          try {
            return (await locating.ready).tests;
          } finally {
            await locating.exit();
          }
        }),
    ]);
    return {
      for (final tests in located)
        for (final test in tests) test.name: test,
    };
  }

  /// How many tests or files run at the same time.
  int slots = 1;

  /// Starts more workers until there are [count]. With isolated files, a
  /// worker starts per file instead.
  Future<void> grow(int count) async {
    slots = count;
    // More workers declared a share of the files than this pool gets.
    if (_workers.length > max(1, count)) {
      final extra = _workers.sublist(max(1, count));
      _workers.removeRange(max(1, count), _workers.length);
      _shards.removeRange(max(1, count), _shards.length);
      await Future.wait(extra.map((it) => it.exit()));
    }
    if (_options.isolateFiles) {
      return;
    }
    // Without the static state check, runAll ramps the workers up one by one.
    if (_options.checkStaticState) {
      final added = await Future.wait([for (var i = _workers.length; i < count; i++) _spawn()]);
      _workers.addAll(added);
      _shards.addAll([for (final _ in added) const <String>{}]);
      await Future.wait(added.map((w) => w.ready));
      final index = await _staticFields(_workers.first);
      final snapshots = await Future.wait(_workers.map((w) => w.captureStaticState(index)));
      _baselines.addAll({for (var i = 0; i < _workers.length; i++) _workers[i]: snapshots[i]});
    }
  }

  /// Only a worker that [locate]s reports where its tests are declared,
  /// which takes most of its start.
  /// A worker starts with [shard] declared, by default with none, and
  /// declares a file when it gets its first test of it.
  ///
  /// Every worker of the pool with the default binding installs it first,
  /// like the ones that found out which files need another one. Otherwise
  /// the first file a worker declares could leave another binding behind.
  Future<_Worker> _spawn({bool locate = false, Set<String> shard = const {}}) {
    return _Worker.start(_nextId++, _sdk, _dill, _options, shard, locate: locate, defaultBinding: findsBindings);
  }

  /// A fresh worker that declares only [file], like the isolate `dart test`
  /// runs it in, as declaring other files can change state too, and runs
  /// tests by their index in [names].
  Future<({_Worker worker, Future<_Result> Function(int index) run})> _spawnFor(String file, List<String> names) async {
    final worker = await _Worker.start(_nextId++, _sdk, _dill, _options, {file});
    await worker.ready;
    // By position in the file, as a file can declare two tests of one name.
    Future<_Result> run(int index) {
      final running = worker.runBatch([index], addresses: [_address(index)]).single;
      return _untilHung(
        running,
        declarations[index].timeoutMs,
        (limit) => _Result(limit.inMilliseconds, [_hungMessage(limit)], worker.log),
        maxLimit: _rerunLimit(_history.timings[names[index]]),
      );
    }

    return (worker: worker, run: run);
  }

  Future<Map<int, _Result>> runAll(
    List<String> names,
    String? filter,
    Progress progress,
    List<void Function()> reports,
  ) async {
    final selected = [
      for (var i = 0; i < names.length; i++)
        if (filter == null || names[i].contains(filter)) i,
    ];
    final queue = [for (var i = _options.shardIndex; i < selected.length; i += _options.totalShards) selected[i]];
    final seed = _options.seed;
    // Files run in a worker of their own, in the order of their tests, like
    // dart test, so setUpAll runs once and tests that build on each other
    // pass. Files with tests that failed last time first, so a red result
    // shows up fast, then the longest, so the workers finish together.
    final byFile = <String, List<int>>{};
    for (final index in [...queue]..sort()) {
      (byFile[_split(names[index]).$1] ??= []).add(index);
    }
    // A test costs about a millisecond more than it runs, sending it to a
    // worker and its result back.
    int? expectedMs(int index) => switch (_history.timings[names[index]]) {
      final ms? => ms + 1,
      null => null,
    };
    final files = byFile.keys.toList();
    if (seed != null) {
      final random = Random(seed);
      files.shuffle(random);
      for (final tests in byFile.values) {
        tests.shuffle(random);
      }
    } else {
      int rank(String file) => byFile[file]!.any((index) => _history.failed.contains(names[index])) ? 0 : 1;
      int duration(String file) => byFile[file]!.fold(0, (sum, index) => sum + (expectedMs(index) ?? 100));
      files.sort((a, b) {
        final byFailure = rank(a).compareTo(rank(b));
        return byFailure != 0 ? byFailure : duration(b).compareTo(duration(a));
      });
    }
    queue
      ..clear()
      ..addAll(files.expand((file) => byFile[file]!));
    Duration expected(int index) => Duration(milliseconds: _history.timings[names[index]] ?? 0);
    progress.queued(_firstId, queue.length, queue.fold(Duration.zero, (sum, index) => sum + expected(index)), slots);
    if (_options.isolateFiles) {
      final results = await _runIsolatedFiles(names, queue, progress, expected);
      _remember(names, results);
      return results;
    }
    final results = <int, _Result>{};
    // Per worker the test that ran last and how many ran, to name what a
    // test failed after.
    final lastIn = <int, int>{};
    final countIn = <int, int>{};
    final ranAfter = <int, ({int? test, int count})>{};
    // Files a worker reported to take down after their last test, in this
    // run or the one before.
    final tearingDown = {
      for (final file in _history.tearingDown)
        if (byFile.containsKey(file)) file,
    };
    final ranWithoutTearDown = <String>{};
    // With --engine-per-file every file starts with the statics and the
    // binding of a fresh process anyway, only a file the worker could not
    // declare needs a worker of its own.
    final ownWorkerFiles = {
      for (final file in {if (!_options.enginePerFile) ..._history.ownWorker, ...ownWorker})
        if (byFile.containsKey(file)) file,
    };
    // The fresh worker each slot runs an own worker file in, see
    // ownWorkerFiles.
    final ownWorkers = <int, ({String file, _Worker worker})>{};
    Future<void> closeOwnWorker(int slot) async {
      final own = ownWorkers.remove(slot);
      if (own != null) {
        await (own.worker.isIdle ? own.worker.exit() : Future.sync(own.worker.kill));
      }
    }

    Future<_Worker> ownWorkerFor(int slot, String file) async {
      final own = ownWorkers[slot];
      if (own != null && own.file == file && !own.worker.hasExited) {
        return own.worker;
      }
      await closeOwnWorker(slot);
      // Without the default binding, like flutter test runs the file.
      final worker = await _Worker.start(_nextId++, _sdk, _dill, _options, {file});
      ownWorkers[slot] = (file: file, worker: worker);
      await worker.ready;
      return worker;
    }

    final sharedSetUps = await _sharedSetUpsFor(_sdk).of([
      for (final file in files)
        if (byFile[file]!.length > 1) file,
    ]);
    final scheduler = FileScheduler(
      {for (final file in files) file: byFile[file]!},
      expectedMs: expectedMs,
      ordered: {
        ...ownWorkerFiles,
        ..._history.ordered.keys,
        ...tearingDown,
        for (final setUp in sharedSetUps) setUp.path.substring('test/'.length),
      },
      workers: slots,
      setUpMs: _history.setUpMs,
      declared: {for (final (slot, shard) in _shards.indexed) slot: shard},
    );
    // Only where it cost time: a worker had nothing to do while the file
    // still had tests.
    reports.add(() {
      final heldBack = [
        for (final setUp in [...sharedSetUps, ...tearingDown.map(_tearDownOf)])
          if (scheduler.heldBack.contains(setUp.path.substring('test/'.length))) setUp,
      ];
      if (heldBack.isNotEmpty) {
        _reportSharedSetUps(heldBack, verbose: _options.verbose);
      }
    });
    for (final MapEntry(key: file, value: entry) in _history.ordered.entries) {
      if (byFile.containsKey(file)) {
        reports.add(() => _reportOrdered(file, entry['test'] as String, entry['reliesOn'] as String?, isNew: false));
      }
    }
    final drives = <Future<void>>[];
    late Future<void> Function(int slot) drive;
    late Future<void> Function(int slot) driveSlot;
    // Each worker starts one more worker on its first and second test, so
    // the workers grow 1, 3, 7, 15 while tests are left, and a small suite
    // never boots workers it has no tests for.
    // Counted when they start, so ramping up never passes the slots.
    var spawned = _workers.length;
    // Workers that went to a pool of their binding with their slot, see
    // leaveForBinding. They no longer run tests here, so a slot this pool
    // gets back needs a worker of its own again.
    var left = 0;
    int live() => spawned - left;
    void rampUp() {
      if (live() >= slots || scheduler.isDrained) {
        return;
      }
      spawned++;
      drives.add(
        _spawn().then((worker) {
          _workers.add(worker);
          _shards.add(const {});
          return drive(_workers.length - 1);
        }),
      );
    }

    // A slot another pool gave up, while tests are left to share.
    void takeFreeSlot() {
      // A new worker starts and warms up for a second or two, worth it
      // only for a few seconds of tests.
      bool worthAnotherWorker() => scheduler.remainingMs ~/ (slots + 1) > 3000;
      while (!scheduler.isDrained && live() >= slots && worthAnotherWorker() && _freeSlots.take()) {
        slots++;
        scheduler.workers = slots;
        rampUp();
      }
    }

    // Watch mode and the static state check keep their workers.
    final keepsWorkers = _options.watch || _options.checkStaticState;

    // A warm worker of a pool without a binding that got this pool's one,
    // with its slot, see [_FreeSlots.donate].
    bool takeWorker(_Worker worker) {
      if (keepsWorkers || worker.binding != binding || !worker.isIdle || scheduler.isDrained) {
        return false;
      }
      slots++;
      spawned++;
      scheduler.workers = slots;
      _workers.add(worker);
      _shards.add(const {});
      drives.add(drive(_workers.length - 1));
      return true;
    }

    // The slots whose worker went to another pool, which took the slot too.
    final donatedSlots = <int>{};
    var endedDrives = 0;

    // The worker of [slot] in this pool without a binding got one while it
    // ran a test of [file], or declared it. It finishes the file, which
    // sees the binding from then on as in flutter test, then takes no other
    // file. Returns whether it left the slot. The file gets a fresh worker
    // of its own in the next run, or one with the default binding when it
    // installed one while it declared.
    Future<bool> leaveForBinding(int slot, _Worker worker, String file) async {
      // Its failed tests are of this pool, wherever it goes.
      await _collectChecks(worker);
      if (worker.bindingWhileDeclaring) {
        _history.markDeclaresBinding(file);
      } else {
        _history.markOwnWorker(file);
      }
      scheduler.keepTogether(file);
      if (scheduler.claimedBy(slot) == file) {
        return false;
      }
      // Its tests that are left need a worker without a binding. The last
      // one stays, and so does one that no pool of its binding takes, as
      // when that pool is done: a fresh worker without a binding takes its
      // place, and the slot keeps running this pool's tests.
      final isLast = spawned - endedDrives == 1 && !scheduler.isDrained;
      if (keepsWorkers || isLast || !_freeSlots.donate(worker)) {
        await _retire(worker);
        final replacement = _workers[slot] = await _spawn();
        await replacement.ready;
        return false;
      }
      scheduler.leave(slot);
      slots--;
      left++;
      scheduler.workers = max(1, slots);
      donatedSlots.add(slot);
      return true;
    }

    _freeSlots
      ..addListener(takeFreeSlot)
      ..addTaker(takeWorker);
    drive = (int slot) async {
      try {
        await driveSlot(slot);
      } finally {
        endedDrives++;
        if (!donatedSlots.contains(slot)) {
          _freeSlots.release();
        }
      }
      // Out of work: another pool may start a worker in its slot, this one
      // would only hold memory.
      if (!keepsWorkers && !donatedSlots.contains(slot) && _workers[slot].isIdle) {
        await _retire(_workers[slot]);
      }
    };
    driveSlot = (int slot) async {
      final starting = _workers[slot];
      if (!starting.isReady) {
        try {
          await Future.any([starting.ready, scheduler.drained]);
        } on Object catch (error) {
          stderr.writeln('Worker ${starting.id} did not start, its tests run on the others: $error');
          return;
        }
      }
      var rampUps = 2;
      while (!scheduler.isDrained) {
        final batch = scheduler.nextBatch(slot, maxCount: _options.freshWorkerPerTest ? 1 : 100);
        if (batch.isEmpty) {
          // Every file is claimed and none is worth sharing yet.
          await scheduler.changed;
          continue;
        }
        final isOwn = ownWorkerFiles.contains(_split(names[batch.first]).$1);
        final _Worker worker;
        if (isOwn) {
          try {
            worker = await ownWorkerFor(slot, _split(names[batch.first]).$1);
          } on Object catch (error, stack) {
            for (final index in batch) {
              results[index] = _Result(0, ['its own worker did not start: $error\n$stack'], null);
              scheduler.finished(index, ms: 0);
            }
            await closeOwnWorker(slot);
            continue;
          }
        } else {
          await closeOwnWorker(slot);
          worker = _workers[slot];
        }
        if (rampUps > 0) {
          rampUps--;
          rampUp();
        }
        final pending = worker.runBatch(batch, addresses: batch.map(_address).toList());
        var hung = false;
        for (var i = 0; i < batch.length; i++) {
          final index = batch[i];
          final (file, name) = _split(names[index]);
          progress.started(worker.id, file, name);
          final roundTrip = Stopwatch()..start();
          final result = await _untilHung(pending[i], declarations[index].timeoutMs, (limit) {
            hung = true;
            return _Result(limit.inMilliseconds, [_hungMessage(limit)], worker.log);
          }, maxLimit: isOwn ? null : _sharedLimit(_history.timings[names[index]]));
          results[index] = result;
          ranAfter[index] = (test: lastIn[worker.id], count: countIn[worker.id] ?? 0);
          if (!result.skipped) {
            lastIn[worker.id] = index;
            countIn[worker.id] = (countIn[worker.id] ?? 0) + 1;
          }
          // The round trip, as thousands of tiny tests take mostly that.
          // Known with the first test of the file, before it is shared.
          if (result.tearsDown) {
            tearingDown.add(file);
            scheduler.keepTogether(file);
          } else {
            ranWithoutTearDown.add(file);
          }
          scheduler.finished(index, ms: roundTrip.elapsedMilliseconds, setUpAllMs: result.setUpAllMs);
          progress.finished(
            worker.id,
            file,
            name,
            result.outcome,
            Duration(milliseconds: result.ms),
            pool: _firstId,
            expected: expected(index),
          );
          if (hung || worker.hasExited) {
            // The rest of the batch never ran in it.
            scheduler.giveBack(batch.sublist(i + 1));
            break;
          }
        }
        if (isOwn) {
          if (hung || worker.hasExited) {
            await closeOwnWorker(slot);
          }
          continue;
        }
        final gotBinding = bindingFree && worker.binding != null && !hung && !worker.hasExited;
        if (gotBinding && !_options.freshWorkerPerTest) {
          if (await leaveForBinding(slot, worker, _split(names[batch.first]).$1)) {
            return;
          }
          continue;
        }
        if (hung || worker.hasExited || _options.freshWorkerPerTest) {
          // Hung or crashed: replace the worker. The test already failed.
          // An idle one exits, so its tearDownAll cleans up.
          await (worker.isIdle ? worker.exit() : Future.sync(worker.kill));
          final replacement = _workers[slot] = await _spawn(shard: _shards[slot]);
          await replacement.ready;
        }
      }
    };

    drives.addAll([for (var slot = 0; slot < _workers.length; slot++) drive(slot)]);
    // Known times tell how many workers the tests keep busy, those start
    // right away instead of one test at a time.
    final busy = min(slots, scheduler.remainingMs ~/ 1500);
    while (spawned < busy) {
      rampUp();
    }
    // Ramping up adds drives while they run.
    for (var i = 0; i < drives.length; i++) {
      await drives[i];
    }
    _freeSlots
      ..removeListener(takeFreeSlot)
      ..removeTaker(takeWorker);
    await Future.wait([
      for (final slot in [...ownWorkers.keys]) closeOwnWorker(slot),
    ]);

    // A test that installs a binding of its own while it runs fails on the
    // one the worker has, the same way every time. Like flutter test, its
    // file runs again in a fresh worker without one, which counts, and in
    // a worker of its own from now on.
    bool isBindingClash(_Result result) {
      return result.errors.any(
        (it) => it.contains('Binding is already initialized') || it.contains("'_debugInitializedType == null'"),
      );
    }

    final clashing = {
      for (final MapEntry(key: index, value: result) in results.entries)
        if (!result.passed && isBindingClash(result)) _split(names[index]).$1,
    }.difference(ownWorkerFiles);
    await _limited(_options.workers, [
      for (final file in clashing)
        () async {
          final (worker: fresh, :run) = await _spawnFor(file, names);
          progress.busy(fresh.id, file, 'rerun in a worker of its own, for its test binding');
          try {
            for (final index in [...byFile[file]!]..sort()) {
              if (!fresh.isIdle) {
                break;
              }
              results[index] = await run(index);
            }
          } finally {
            progress.stopped(fresh.id);
            await (fresh.isIdle ? fresh.exit() : Future.sync(fresh.kill));
          }
          _history.markOwnWorker(file);
        },
    ]);
    if (_options.watch) {
      // Reloads and reruns go to every worker.
      await Future.wait(_workers.map((w) => w.ready));
    }

    // Workers share an isolate across files, and idle workers take tests
    // from the end of long files. A test that only passes in a fresh worker
    // depends on state another file left behind, or on the order of its file.
    // With --engine-per-file each worker runs the tests that failed after
    // others of their file once more, alone in a fresh engine. One that
    // passes there is flaky, and needs no replay.
    // The workers that are still there, as under --watch.
    await Future.wait([for (final worker in _workers) _collectChecks(worker)]);
    for (final MapEntry(key: index, value: failedAlone) in _checkedAlone.entries) {
      final result = results[index];
      if (result == null) {
        continue;
      }
      results[index] = _Result(
        result.ms,
        result.errors,
        result.output,
        isolationDependent: !failedAlone,
        failedAlone: failedAlone,
        passedAlone: !failedAlone,
        ranInOrder: result.ranInOrder,
        worker: result.worker,
        at: result.at,
        seq: result.seq,
      );
    }
    // Under --watch the next run checks its own failures.
    _checkedAlone.clear();
    final failed = [
      for (final e in results.entries)
        if (e.value.needsReplay) e.key,
    ];
    final failedByFile = <String, Set<int>>{};
    for (final index in failed) {
      (failedByFile[_split(names[index]).$1] ??= {}).add(index);
    }
    // Every file replays, at most as many at once as there are workers: a
    // broken build then costs what flutter test takes for those files.
    if (failedByFile.isNotEmpty) {
      // Runs [tests] in a fresh worker and marks the failed ones that pass
      // in it. Returns the failed ones that did not pass.
      // Files whose replay hung, so they replay no more.
      final hung = <String>{};
      Future<Set<int>> replay(
        String file,
        Iterable<int> tests,
        Set<int> failedInFile,
        String label, {
        bool inOrder = false,
      }) async {
        final (worker: fresh, :run) = await _spawnFor(file, names);
        progress.busy(fresh.id, file, label);
        final stillFailing = {...failedInFile};
        for (final i in tests) {
          final retry = await run(i);
          if (!fresh.isIdle) {
            // It hung, and would hang again in the replay in order.
            hung.add(file);
            break;
          }
          if (!failedInFile.contains(i)) {
            continue;
          }
          // It fails here too. The tests after it would replay after a
          // failure, not in a cleaner state than before.
          if (!retry.passed) {
            break;
          }
          stillFailing.remove(i);
          final shared = results[i]!;
          if (inOrder) {
            results[i] = _Result(
              shared.ms,
              const [],
              shared.output,
              reliesOnEarlierTests: true,
              worker: shared.worker,
              at: shared.at,
              seq: shared.seq,
            );
          } else {
            results[i] = _Result(
              shared.ms,
              shared.errors,
              shared.output,
              isolationDependent: true,
              after: ranAfter[i]?.test,
              ranAfter: ranAfter[i]?.count ?? 0,
              worker: shared.worker,
              at: shared.at,
              seq: shared.seq,
            );
            _history.markOwnWorker(file);
          }
        }
        progress.stopped(fresh.id);
        await (fresh.isIdle ? fresh.exit() : Future.sync(fresh.kill));
        return stillFailing;
      }

      // At most as many fresh workers at once as the run may use.
      await _limited(_options.workers, [
        for (final MapEntry(key: file, value: failedInFile) in failedByFile.entries)
          () async {
            // Most tests that fail after other files pass on their own, which
            // is quick to check, also in long files.
            // Those that failed alone in an engine already need no such check.
            final ordered = [
              for (final i in failedInFile)
                if (!results[i]!.failedAlone) i,
            ]..sort();
            var stillFailing = {...failedInFile};
            if (ordered.isNotEmpty) {
              stillFailing = await replay(file, ordered, failedInFile, 'replay alone in a fresh worker');
            }
            if (stillFailing.isEmpty || hung.contains(file)) {
              return;
            }
            // Like flutter test: a fresh isolate that runs the file's tests in
            // declaration order, up to its last failed one.
            final last = stillFailing.reduce(max);
            final upToLast = [
              for (var i = 0; i <= last; i++)
                if (_split(names[i]).$1 == file) i,
            ];
            final failingInOrder = await replay(
              file,
              upToLast,
              stillFailing,
              'replay in a fresh worker',
              inOrder: true,
            );
            final reliant = stillFailing.difference(failingInOrder).toList()..sort();
            if (reliant.isEmpty) {
              return;
            }
            // dart test runs the file in order, so it passes there too. The
            // file stays on one worker from now on.
            final name = _split(names[reliant.first]).$2;
            _history.markOrdered(file, test: name, reliesOn: null);
            reports.add(() => _reportOrdered(file, name, null, isNew: true));
          },
      ]);
    }
    _history.setUpMs = scheduler.setUpMs;
    // A file whose tests all ran without a tear down has none any more.
    final reported = {
      for (final index in results.keys)
        if (results[index]!.tearsDown) _split(names[index]).$1,
    };
    _history.tearingDown = {..._history.tearingDown.difference(ranWithoutTearDown), ...reported};
    _remember(names, results);
    return results;
  }

  /// Runs every test file in a worker of its own that only declares that
  /// file, like `flutter test` runs each file in its own isolate. The worker
  /// for the next file starts while one runs.
  Future<Map<int, _Result>> _runIsolatedFiles(
    List<String> names,
    List<int> queue,
    Progress progress,
    Duration Function(int index) expected,
  ) async {
    // Files in the order of their first queued test, their tests in the
    // order the file declares them.
    final byFile = <String, List<int>>{};
    for (final index in queue) {
      byFile.putIfAbsent(_split(names[index]).$1, () => []).add(index);
    }
    for (final tests in byFile.values) {
      tests.sort();
    }
    final files = byFile.keys.toList();
    final results = <int, _Result>{};
    final exits = <Future<void>>[];
    var next = 0;
    Future<_Worker> startFor(String file) => _Worker.start(_nextId++, _sdk, _dill, _options, {file});

    Future<void> drive() async {
      String? upcomingFile;
      Future<_Worker>? upcoming;
      while (true) {
        final String file;
        final Future<_Worker> starting;
        if (upcoming != null) {
          file = upcomingFile!;
          starting = upcoming;
          upcoming = null;
        } else if (next < files.length) {
          file = files[next++];
          starting = startFor(file);
        } else {
          return;
        }
        if (next < files.length) {
          upcomingFile = files[next++];
          upcoming = startFor(upcomingFile);
        }
        final worker = await starting;
        try {
          await worker.ready;
        } catch (error) {
          for (final index in byFile[file]!) {
            results[index] = _Result(0, ['$file failed to load: $error'], worker.log);
          }
          continue;
        }
        for (final index in byFile[file]!) {
          final (testFile, name) = _split(names[index]);
          progress.started(worker.id, testFile, name);
          final _Result result;
          if (!worker.isIdle) {
            result = _Result(0, ['the worker of $file exited'], worker.log);
          } else {
            // By position in the file, as a file can declare two tests of one
            // name.
            final running = worker.runBatch([index], addresses: [_address(index)]).single;
            result = await _untilHung(running, declarations[index].timeoutMs, (limit) {
              return _Result(limit.inMilliseconds, [_hungMessage(limit)], worker.log);
            });
          }
          results[index] = result;
          progress.finished(
            worker.id,
            testFile,
            name,
            result.outcome,
            Duration(milliseconds: result.ms),
            pool: _firstId,
            expected: expected(index),
          );
        }
        if (_options.coveragePath != null && worker.isIdle) {
          _finishedCoverage.add(await worker.coverage(_packageName()));
        }
        // tearDownAll runs on exit, while the next file already runs.
        exits.add(worker.isIdle ? worker.exit() : Future.sync(worker.kill));
      }
    }

    await Future.wait([for (var slot = 0; slot < slots; slot++) drive()]);
    await Future.wait(exits);
    return results;
  }

  /// Coverage of workers that already exited.
  final List<vm.SourceReport> _finishedCoverage = [];

  /// Exits [worker] after its coverage was collected.
  /// With --engine-per-file: by test index, whether a test that failed
  /// after others of its file failed again alone in a fresh engine, from
  /// workers of this pool before they exit or leave it.
  final Map<int, bool> _checkedAlone = {};

  /// Runs [worker]'s checks of the tests that failed after others of their
  /// file, see [_Worker.check], while the tests are this pool's.
  Future<void> _collectChecks(_Worker worker) async {
    if (!_options.enginePerFile || !worker.isIdle) {
      return;
    }
    await worker.check();
    _checkedAlone.addAll(worker.checkedAlone);
  }

  Future<void> _retire(_Worker worker) async {
    if (!worker.isIdle) {
      worker.kill();
      return;
    }
    await _collectChecks(worker);
    if (_options.coveragePath != null) {
      _finishedCoverage.add(await worker.coverage(_packageName()));
    }
    await worker.exit();
  }

  void _remember(List<String> names, Map<int, _Result> results) {
    // Without setUpAll, which runs once per file and worker, so the rest of
    // a file with an expensive setUpAll does not look worth sharing.
    _history.timings = {
      ..._history.timings,
      for (final e in results.entries) names[e.key]: e.value.ms - e.value.setUpAllMs,
    };
    // Not a test that only passed in a fresh worker: first in the queue, no
    // earlier test could leave state behind, and it would pass unnoticed.
    final failedNow = {
      for (final e in results.entries)
        if (e.value.outcome == TestOutcome.failed) names[e.key],
    };
    _history.failed = {
      ..._history.failed.difference({for (final index in results.keys) names[index]}),
      ...failedNow,
    };
  }

  /// Reloads [delta] into every worker. False when a worker rejected it.
  Future<bool> hotReload(String delta) async {
    final reports = await Future.wait(_workers.map((w) => w.reload(delta)));
    return reports.every((ok) => ok);
  }

  /// Declares the tests again and returns the files left out for their
  /// binding.
  Future<List<String>> redeclare() async {
    final all = await Future.wait(_workers.map((w) => w.redeclare()));
    final known = {for (final declaration in declarations) _split(declaration.name).$1}.difference(ownWorker);
    final declared = {
      for (final it in all)
        for (final declaration in it.tests) _split(declaration.name).$1,
    };
    // Files only workers that are gone had declared.
    final missing = known.difference(declared);
    if (missing.isNotEmpty) {
      all.add(await _workers.first.declare(missing));
    }
    declarations = [..._merge(all), ..._ownWorkerTests];
    _indexFiles();
    return {for (final it in all) ...it.otherBinding}.difference(ownWorker).toList();
  }

  /// Line coverage of the libraries of [package] in every worker.
  ///
  /// shortcut: misses tests that ran in workers replaced after a crash or
  /// hang, upgrade by collecting before killing a worker.
  Future<List<vm.SourceReport>> coverage(String package) async {
    final ran = _workers.where((w) => w.isReady && !w.hasExited);
    return [..._finishedCoverage, ...await Future.wait(ran.map((w) => w.coverage(package)))];
  }

  final LibraryScope _scope = LibraryScope.project();
  Future<StaticFieldIndex>? _staticFieldIndex;
  final Map<_Worker, StaticStateSnapshot> _baselines = {};

  /// Built once from any worker, because field ids only depend on the program.
  Future<StaticFieldIndex> _staticFields(_Worker worker) {
    return _staticFieldIndex ??= worker.indexStaticFields(_scope);
  }

  /// Static fields that changed in any worker since it became ready.
  ///
  /// Workers that replaced a crashed one have no baseline and are skipped.
  Future<List<StaticChange>> staticStateChanges() async {
    final byField = <StaticField, StaticChange>{};
    for (final worker in _workers) {
      final baseline = _baselines[worker];
      if (baseline == null) {
        continue;
      }
      final now = await worker.captureStaticState(await _staticFields(worker));
      for (final change in now.diff(baseline)) {
        byField.putIfAbsent(change.field, () => change);
      }
    }
    return byField.values.toList()..sort((a, b) => a.field.qualifiedName.compareTo(b.field.qualifiedName));
  }

  /// Kills the workers that never got ready, they ran nothing.
  Future<void> exit() => Future.wait(_workers.map((w) => w.isReady ? w.exit() : Future.sync(w.kill)));
}

class _Worker {
  _Worker._(this.id, this._process) {
    // A worker that exits on its own before its exit code arrives closes the
    // pipe under the next command, like EXIT at the end of a run. Its exit
    // code tells, the write error would crash hottest after all tests passed.
    _process.stdin.done.ignore();
    _process.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(_onLine);
    _process.stderr.transform(utf8.decoder).listen(_log.write);
    _process.exitCode.then((code) {
      _exited = true;
      // The tests it checked so far count, the others replay.
      _checked?.complete();
      _checked = null;
      if (!_ready.isCompleted) {
        _ready.completeError(StateError('worker $id exited with $code before ready:\n$_log'));
      }
      while (_pending.isNotEmpty) {
        _pending.removeFirst().complete(_Result(0, ['worker $id exited with $code'], _log.toString()));
      }
      if (!_bye.isCompleted) {
        _bye.complete();
      }
    });
  }

  static Future<_Worker> start(
    int id,
    _Sdk sdk,
    File dill,
    _Options options,
    Set<String>? files, {
    bool locate = false,
    bool defaultBinding = false,
  }) async {
    if (!sdk.isFlutter) {
      final process = await Process.start(
        sdk.dart,
        [
          '--enable-vm-service=0',
          '--disable-service-auth-codes',
          '--enable-asserts',
          ...?options.dartFlags?.split(' ').where((it) => it.isNotEmpty),
          '--packages=$_packageConfigPath',
          dill.path,
        ],
        environment: {
          ...?_testConfigEnvironment,
          if (files != null) 'HOTTEST_FILES': files.join('\n'),
          if (!locate) 'HOTTEST_LOCATE': 'false',
          if (options.allowNetwork) 'HOTTEST_ALLOW_NETWORK': 'true',
        },
      );
      return _Worker._(id, process);
    }
    final process = await Process.start(
      sdk.tester,
      [
        // Hot reload and the static state reads need it, and it costs no
        // measurable time.
        '--vm-service-port=0',
        '--disable-service-auth-codes',
        '--icu-data-file-path=${sdk.icu}',
        '--enable-checked-mode',
        '--verify-entry-points',
        '--enable-software-rendering',
        '--skia-deterministic-rendering',
        '--non-interactive',
        '--use-test-fonts',
        '--disable-asset-fonts',
        if (_profileDir != null) '--enable-dart-profiling',
        if (options.dartFlags != null) '--dart-flags=${options.dartFlags}',
        '--packages=$_packageConfigPath',
        '--flutter-assets-dir=$_testAssets',
        dill.path,
      ],
      environment: {
        'FLUTTER_TEST': 'true',
        // flutter test always runs its tests with --chain-stack-traces.
        'HOTTEST_CHAIN_STACK_TRACES': 'true',
        if (options.allowNetwork) 'HOTTEST_ALLOW_NETWORK': 'true',
        // The flutter script sets it, and flutter_tester inherits it there.
        if (sdk.flutterRoot != null) 'FLUTTER_ROOT': sdk.flutterRoot!,
        ...?_testConfigEnvironment,
        'APP_NAME': _packageName(),
        'UNIT_TEST_ASSETS': _testAssets,
        if (files != null) 'HOTTEST_FILES': files.join('\n'),
        if (!locate) 'HOTTEST_LOCATE': 'false',
        if (defaultBinding) 'HOTTEST_DEFAULT_BINDING': 'true',
        if (options.enginePerFile) 'HOTTEST_ENGINE_PER_FILE': 'true',
        if (options.enginePerTest) 'HOTTEST_ENGINE_PER_TEST': 'true',
        if (options.tags.isNotEmpty) 'HOTTEST_TAGS': jsonEncode(options.tags),
        if (options.excludeTags.isNotEmpty) 'HOTTEST_EXCLUDE_TAGS': jsonEncode(options.excludeTags),
      },
    );
    return _Worker._(id, process);
  }

  final int id;
  final Process _process;
  final _ready = Completer<_Declared>();
  Completer<_Declared>? _redeclared;

  /// Results of the tests sent to the worker, in the order it runs them.
  final Queue<Completer<_Result>> _pending = Queue();
  final _bye = Completer<void>();

  /// With --engine-per-file: by test index, whether a test that failed
  /// after others of its file failed again alone in a fresh engine.
  final Map<int, bool> checkedAlone = {};
  Completer<void>? _checked;

  /// Asks the worker to run the tests that failed after others of their
  /// file once more, alone in a fresh engine each, see [checkedAlone].
  Future<void> check() {
    if (_exited) {
      return Future.value();
    }
    // Under --watch a worker checks after every run.
    checkedAlone.clear();
    final checked = _checked = Completer<void>();
    _process.stdin.writeln('CHECK');
    return checked.future;
  }

  final _log = StringBuffer();
  final _vmServiceUri = Completer<Uri>();
  vm.VmService? _service;
  Future<CpuProfiler>? _profiler;
  bool _exited = false;

  Future<_Declared> get ready => _ready.future;

  bool _isReady = false;

  /// Declared its tests, so it can run them.
  bool get isReady => _isReady;

  bool get isIdle => _pending.isEmpty && !_exited;

  /// The type of the test binding the worker has, null without one or
  /// outside Flutter. One that started without a binding gets one when a
  /// file it declares or a test installs it.
  String? binding;

  /// Whether a file installed [binding] while the worker declared it, before
  /// any of its tests ran.
  bool bindingWhileDeclaring = false;

  bool get hasExited => _exited;

  String get log => _log.toString();

  void _onLine(String line) {
    final start = line.indexOf(_protocolPrefix);
    if (start < 0) {
      const marker = 'The Dart VM service is listening on ';
      final at = line.indexOf(marker);
      if (at >= 0 && !_vmServiceUri.isCompleted) {
        final http = Uri.parse(line.substring(at + marker.length).trim());
        _vmServiceUri.complete(http.replace(scheme: 'ws', path: '${http.path}ws'));
      }
      if (_log.length < 200000) {
        _log.writeln(line);
      }
      return;
    }
    final message = line.substring(start + _protocolPrefix.length);
    final space = message.indexOf(' ');
    final type = message.substring(0, space);
    final dynamic payload;
    try {
      payload = jsonDecode(message.substring(space + 1));
    } on FormatException {
      // The worker was stopped while it wrote the line, like a worker that
      // still declared its tests when the others had run them all.
      _log.writeln('Cut off: ${line.length > 200 ? line.substring(0, 200) : line}');
      return;
    }
    switch (type) {
      case 'READY':
        final map = payload as Map;
        final declarations = [
          for (final test in (map['tests'] as List).cast<Map>())
            (
              name: test['name'] as String,
              url: test['url'] as String?,
              line: test['line'] as int?,
              column: test['column'] as int?,
              timeoutMs: test['timeoutMs'] as int?,
            ),
        ];
        final declared = (
          tests: declarations,
          otherBinding: (map['otherBinding'] as List).cast<String>(),
          undeclarable: ((map['undeclarable'] as Map?) ?? const {}).cast<String, String>(),
          binding: map['binding'] as String?,
          widgetFree: ((map['widgetFree'] as List?) ?? const []).cast<String>(),
        );
        final redeclared = _redeclared;
        if (redeclared != null) {
          _redeclared = null;
          redeclared.complete(declared);
        } else if (!_ready.isCompleted && _hotReloads.isNotEmpty && !_reloading) {
          _reloading = true;
          unawaited(_catchUp(List.of(_hotReloads)));
        } else if (!_ready.isCompleted) {
          _isReady = true;
          binding = declared.binding;
          _ready.complete(declared);
          if (_profileDir != null) {
            _profiler = _connect().then((service) async => CpuProfiler.start(service, await _isolateId()));
          }
        }
      case 'RESULT':
        final map = payload as Map;
        if (map.containsKey('binding')) {
          binding = map['binding'] as String?;
          bindingWhileDeclaring = map['bindingWhileDeclaring'] == true;
        }
        if (_pending.isEmpty) {
          break;
        }
        _pending.removeFirst().complete(
          _Result(
            map['ms'] as int,
            (map['errors'] as List).cast<String>(),
            map['output'] as String?,
            skipped: map['skipped'] == true,
            failedAlone: map['failedAlone'] == true,
            ranInOrder: map['ranInOrder'] == true,
            setUpAllMs: map['setUpAllMs'] as int? ?? 0,
            tearsDown: map['tearsDown'] == true,
            cpuMs: map['cpuMs'] as int?,
            processCpuMs: map['processCpuMs'] as int?,
            worker: id,
            at: map['at'] as int?,
            seq: _resultSeq++,
          ),
        );
      case 'CHECKED':
        final map = payload as Map;
        checkedAlone[map['index'] as int] = map['failedAlone'] == true;
      case 'CHECKED_ALL':
        _checked?.complete();
        _checked = null;
      case 'BYE':
        if (!_bye.isCompleted) {
          _bye.complete();
        }
    }
  }

  /// Sends [indices] at once, which the worker runs one after another, so
  /// tiny tests do not wait for a round trip each.
  ///
  /// [addresses] name each test by its file and position there instead of
  /// its index in the worker, see `_WorkerPool._address`.
  List<Future<_Result>> runBatch(List<int> indices, {List<String>? addresses}) {
    _log.clear();
    final completers = [for (final _ in indices) Completer<_Result>()];
    _pending.addAll(completers);
    _process.stdin.write((addresses ?? indices).map((it) => 'RUN $it\n').join());
    return [for (final completer in completers) completer.future];
  }

  Future<vm.VmService> _connect() async {
    final uri = await _vmServiceUri.future;
    return _service ??= await vm_io.vmServiceConnectUri(uri.toString());
  }

  Future<String> _isolateId() async {
    final isolates = (await (await _connect()).getVM()).isolates!;
    return isolates.first.id!;
  }

  Future<StaticFieldIndex> indexStaticFields(LibraryScope scope) async {
    final service = await _connect();
    return await StaticFieldIndex.build(service, await _isolateId(), scope: scope);
  }

  Future<StaticStateSnapshot> captureStaticState(StaticFieldIndex index) async {
    final service = await _connect();
    return await StaticStateSnapshot.read(service, await _isolateId(), index);
  }

  Future<bool> reload(String delta) async {
    final service = await _connect();
    final isolates = (await service.getVM()).isolates ?? [];
    for (final isolate in isolates) {
      final report = await service.reloadSources(isolate.id!, rootLibUri: File(delta).absolute.uri.toString());
      if (report.success != true) {
        final notices = (report.json?['notices'] as List?)?.cast<Map>() ?? const [];
        final reasons = notices.map((it) => it['message'] ?? it['kind']).nonNulls;
        stdout.writeln('Hot reload rejected the change: ${reasons.isEmpty ? report.json : reasons.join(', ')}');
        return false;
      }
    }
    return true;
  }

  Future<vm.SourceReport> coverage(String package) async {
    final service = await _connect();
    return await service.getSourceReport(
      await _isolateId(),
      [vm.SourceReportKind.kCoverage],
      reportLines: true,
      forceCompile: true,
      libraryFilters: ['package:$package/'],
    );
  }

  /// Whether the worker reloads the changes of the watch session before it
  /// is ready, see [_hotReloads].
  bool _reloading = false;

  /// Reloads [reloads] and declares the tests again, which then make it
  /// ready.
  Future<void> _catchUp(List<String> reloads) async {
    try {
      for (final delta in reloads) {
        if (!await reload(delta)) {
          throw StateError('worker $id could not reload $delta');
        }
      }
      _process.stdin.writeln('REDECLARE');
    } on Object catch (error, stack) {
      if (!_ready.isCompleted) {
        _ready.completeError(error, stack);
      }
    }
  }

  Future<_Declared> redeclare() {
    final completer = _redeclared = Completer<_Declared>();
    _process.stdin.writeln('REDECLARE');
    return completer.future;
  }

  /// Declares [files] too, and returns all tests the worker declared.
  Future<_Declared> declare(Set<String> files) {
    final completer = _redeclared = Completer<_Declared>();
    _process.stdin.writeln('DECLARE ${files.join('\t')}');
    return completer.future;
  }

  void kill() => _process.kill(ProcessSignal.sigkill);

  // A pool exits idle workers early and all of them again at the end, by
  // then the first EXIT may have closed the worker's stdin.
  Future<void>? _exiting;
  Future<void> exit() => _exiting ??= _exit();

  Future<void> _exit() async {
    if (_exited) {
      return;
    }
    await (await _profiler)?.stop('$_profileDir/worker_$id.json');
    _process.stdin.writeln('EXIT');
    await _bye.future.timeout(const Duration(seconds: 10), onTimeout: kill);
    await _service?.dispose();
  }
}
