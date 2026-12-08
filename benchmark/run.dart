// Benchmarks `flutter test` / `dart test` against hottest on the fixtures in
// fixtures.json. See benchmark/README.md for the rules this script follows.
//
//   dart benchmark/run.dart --flutter-root=<sdk> [--fixtures=a,b] \
//     [--scenarios=warm,edit,cold,watch,cached|none] [--runs=5] \
//     [--concurrency=8|default] [--ci] [--fixtures-file=top_packages.json]
//     [--official-args=--experimental-faster-testing] [--official=flutter|very_good]
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'gold_cache.dart';
import 'sdk.dart';

final _benchmarkDir = File.fromUri(Platform.script).parent;
final _hottest = '${_benchmarkDir.parent.path}/bin/hottest';

/// Longer than the longest suite, lotti under flutter test on a 4 core runner.
const _timeout = Duration(hours: 2);

// `flutter test -r expanded` ends with `00:05 +445 ~2 -1: Some tests failed.`,
// very_good test the same after a terminal escape on the same line.
final _officialSummary = RegExp(
  r'(?:^|\x1b\[2K)\d+:\d+ \+(\d+)(?: ~(\d+))?(?: -(\d+))?: (?:All tests passed|Some tests failed)',
  multiLine: true,
);
// hottest ends with `✗ 1 failed  ✓ 444 passed  ○ 2 skipped  ⚠ 3 flaky  in 2.1s on 8 workers`
final _hottestSummary = RegExp(r'(?:✗ (\d+) failed\s+)?✓ (\d+) passed(?:\s+○ (\d+) skipped)?(?:\s+⚠ (\d+) flaky)?');
final _hottestWorkers = RegExp(r' on (\d+) workers?$', multiLine: true);

late final Map<String, String> _env;

/// The SDK of fixtures that pin no Flutter version.
late final String _defaultFlutterRoot;

/// The parallelism both runners get, null for the default of each.
late final int? _concurrency;
late final Directory _logDir;

/// Whether any run is timed. Without, `--scenarios=none`, no run waits for
/// test processes of others on the machine.
var _timed = true;
var _logIndex = 0;

/// The stand-in for Skia Gold of the fixture that runs, see gold_cache.dart.
GoldCache? _gold;

Future<void> main(List<String> arguments) async {
  try {
    await _main(arguments);
  } on _Failure catch (failure) {
    stderr.writeln(failure.message);
    exit(64);
  }
}

Future<void> _main(List<String> arguments) async {
  final args = {
    for (final argument in arguments)
      if (argument.startsWith('--') && argument.contains('='))
        argument.substring(2, argument.indexOf('=')): argument.substring(argument.indexOf('=') + 1),
  };
  // CI=true for both runners, like a CI server sets it.
  final ci = arguments.contains('--ci');
  _defaultFlutterRoot = Directory(
    args['flutter-root'] ?? _fail('--flutter-root=<flutter sdk> is required'),
  ).absolute.path;
  _concurrency = switch (args['concurrency'] ?? '8') {
    'default' => null,
    final count => int.parse(count),
  };
  final runs = int.parse(args['runs'] ?? '5');
  // Flags only for flutter test or dart test, like
  // --experimental-faster-testing, comma separated.
  final officialArgs = args['official-args']?.split(',') ?? const <String>[];
  // `very_good` runs `very_good test` of Very Good CLI instead of `flutter
  // test`, which bundles all test files into one, in one isolate.
  final officialRunner = args['official'] ?? 'flutter';
  final fixturesDir = Directory(args['fixtures-dir'] ?? '${_benchmarkDir.path}/.fixtures').absolute.path;
  final fixturesFile = fixturesFileOf(args['fixtures-file']);
  final all = jsonDecode(fixturesFile.readAsStringSync()) as Map<String, dynamic>;
  final names = args['fixtures']?.split(',') ?? all.keys.toList();
  // `none` only runs the reference runs, which check that both run the same
  // tests with the same outcome.
  final scenarios = [
    for (final scenario in args['scenarios']?.split(',') ?? ['warm', 'edit', 'cold', 'watch'])
      if (scenario != 'none') scenario,
  ];
  _timed = scenarios.isNotEmpty;

  final stamp = DateTime.now().toUtc().toIso8601String().replaceAll(':', '').split('.').first;
  final outDir = Directory('${_benchmarkDir.path}/results/$stamp')..createSync(recursive: true);
  _logDir = Directory('${outDir.path}/logs')..createSync();
  // hottest's own cache starts empty and lives only in this run.
  final cacheHome = Directory('${outDir.path}/xdg_cache')..createSync();
  const ignoredEnvironment = {'CI', 'HOTTEST_PROFILE', 'HOTTEST_RELAUNCHED', 'FLUTTER_ROOT'};
  _env = {
    ...Platform.environment,
    'XDG_CACHE_HOME': cacheHome.path,
    'FLUTTER_SUPPRESS_ANALYTICS': 'true',
    'NO_COLOR': '1',
  }..removeWhere((key, _) => ignoredEnvironment.contains(key));
  if (ci) {
    _env['CI'] = 'true';
  }
  // A Mac that sleeps measures nothing. caffeinate keeps it from idle and
  // display sleep, not from sleep with the lid closed, which _sleepsDuring
  // catches.
  if (Platform.isMacOS) {
    try {
      // From /usr/bin, which a PATH might lack.
      await Process.start('/usr/bin/caffeinate', ['-dimsu', '-w', '$pid'], mode: ProcessStartMode.detached);
    } on ProcessException catch (error) {
      // The power log still catches a sleep.
      stderr.writeln('caffeinate could not keep the Mac awake: ${error.message}');
    }
  }

  final results = <String, dynamic>{
    'started_utc': DateTime.now().toUtc().toIso8601String(),
    'machine': await _machine(),
    'flutter': await _capture(['$_defaultFlutterRoot/bin/flutter', '--version', '--machine']),
    'hottest_commit': await _capture(['git', '-C', _benchmarkDir.parent.path, 'rev-parse', 'HEAD']),
    // Results of this and earlier runs are no change to hottest.
    'hottest_dirty': (await _capture([
      'git',
      '-C',
      _benchmarkDir.parent.path,
      'status',
      '--porcelain',
      '--',
      '.',
      ':!benchmark/results',
    ])).isNotEmpty,
    'fixtures_file': fixturesFile.uri.pathSegments.last,
    'concurrency': _concurrency ?? 'default',
    if (officialArgs.isNotEmpty) 'official_args': officialArgs,
    'official': officialRunner,
    // What each runner picks without a flag: test_core takes half the
    // logical CPUs, hottest 3 per 4 of those it may use. Every hottest trial
    // records the workers it ran on.
    if (_concurrency == null) 'default_official_concurrency': _max1(Platform.numberOfProcessors ~/ 2),
    'ci': ci,
    'runs': runs,
    'fixtures': <String, dynamic>{},
  };
  void save() =>
      File('${outDir.path}/results.json').writeAsStringSync(const JsonEncoder.withIndent(' ').convert(results));

  // Files a fixture's tests load on this OS, like a native library, checked
  // before the first run, not after an hour of failing tests.
  for (final name in names) {
    final requires = (all[name] as Map<String, dynamic>?)?['requires'] as Map<String, dynamic>?;
    final missing = {
      for (final MapEntry(:key, :value) in (requires?[Platform.operatingSystem] as Map<String, dynamic>? ?? {}).entries)
        if (!File(key).existsSync() && !Directory(key).existsSync()) key: value,
    };
    if (missing.isNotEmpty) {
      _fail('$name needs ${[for (final MapEntry(:key, :value) in missing.entries) '$key ($value)'].join(', ')}');
    }
  }

  for (final name in names) {
    final fixture = all[name] as Map<String, dynamic>? ?? _fail('unknown fixture $name');
    // The version the project pins, the same for both runners.
    final flutterRoot = await flutterRootOf(fixture, _defaultFlutterRoot);
    _env['PATH'] = '$flutterRoot/bin:${Platform.environment['PATH']}';
    final base = fixture['sdk'] == true ? flutterRoot : '$fixturesDir/${fixture['checkout'] ?? name}';
    final root = '$base/${fixture['path']}';
    // A pub workspace member, like the framework, finds its config in the workspace root.
    if (!File('$root/.dart_tool/package_config.json').existsSync() &&
        !File('$root/.dart_tool/pub/workspace_ref.json').existsSync()) {
      _fail('$root is not prepared, run benchmark/prepare.dart first');
    }
    final isDart = fixture['dart'] == true;
    // What the project's CI passes to flutter test, like
    // --exclude-tags=eval-live for tests that need an API key. Both get it.
    final runnerArgs = [...?(fixture['args'] as List?)?.cast<String>()];
    final officialBase = [
      if (officialRunner == 'very_good') ...[
        'very_good',
        'test',
      ] else ...[
        if (isDart) '$flutterRoot/bin/dart' else '$flutterRoot/bin/flutter',
        'test',
      ],
      ...officialArgs,
      if (_concurrency != null) '--concurrency=$_concurrency',
      // very_good test has no --reporter, its output reads like this one.
      if (officialRunner != 'very_good') '--reporter=expanded',
      ...runnerArgs,
    ];
    // `flutter test` lets tests reach the network, like Flutter's golden
    // comparator, so hottest gets it too.
    final hottestBase = [
      _hottest,
      if (_concurrency != null) '--workers=$_concurrency',
      '--allow-network',
      if (isDart) '--dart-binary=$flutterRoot/bin/dart',
      ...runnerArgs,
    ];
    // Files left out on every machine, like goldens that Skia Gold only
    // accepts from Flutter's own CI. Both runners get the same list.
    final excluded = {...?(fixture['exclude'] as List?)?.cast<String>()};
    final files = excluded.isEmpty ? const <String>[] : _testFiles(root, excluded);
    final official = [...officialBase, ...files];
    final hottest = [...hottestBase, ...files];
    // A fixture without a file to edit has no edit and watch scenarios.
    final editPath = fixture['edit'] as String?;
    final edit = editPath == null ? null : File('$root/$editPath');
    final original = edit?.readAsBytesSync();
    final out = <String, dynamic>{
      'root': root,
      if (flutterRoot != _defaultFlutterRoot)
        'flutter': await _capture(['$flutterRoot/bin/flutter', '--version', '--machine']),
      if (excluded.isNotEmpty) 'excluded': excluded.toList(),
      'commit': await _capture(['git', '-C', root, 'rev-parse', 'HEAD']),
    };
    (results['fixtures'] as Map<String, dynamic>)[name] = out;
    var editCount = 0;
    void editSource() =>
        edit!.writeAsBytesSync([...original!, ...utf8.encode('\nint benchmarkEdit${++editCount}() => $editCount;\n')]);
    void restoreSource() {
      if (edit != null) {
        edit.writeAsBytesSync(original!);
      }
    }

    GoldPatch? goldPatch;
    if (fixture['gold_cache'] == true) {
      // Kept between benchmarks, the reference runs fill what is missing.
      _gold = await GoldCache.start(Directory('$fixturesDir/gold_cache'));
      _env[GoldPatch.portVariable] = '${_gold!.port}';
      goldPatch = GoldPatch.apply(flutterRoot);
    }
    // Stopped, the SDK and the edited file are restored too.
    final interrupted = [
      for (final signal in [ProcessSignal.sigint, ProcessSignal.sigterm])
        signal.watch().listen((_) {
          goldPatch?.restore();
          restoreSource();
          exit(130);
        }),
    ];

    try {
      // Both get one discarded run first: SDK snapshots, OS file cache, the
      // answers of Skia Gold, and the counts every later run must match.
      // Their reports tell whether both ran the same tests with the same
      // outcome, not only as many.
      final officialReport = '${_logDir.path}/$name-reference-official.json';
      final hottestReport = '${_logDir.path}/$name-reference-hottest.json';
      final reference = await _run(name, 'reference', [...official, '--file-reporter=json:$officialReport'], root);
      await _run(name, 'reference', [...hottest, '--file-reporter=json:$hottestReport'], root);
      out['expected'] = reference.counts;
      final differences = _differences(root, officialReport, hottestReport);
      out['same_tests'] = differences.isEmpty;
      if (differences.isNotEmpty) {
        out['test_differences'] = differences.length;
        out['test_differences_sample'] = differences.take(20).toList();
      }
      stdout.writeln('$name: ${reference.counts}${differences.isEmpty ? '' : ', ${differences.length} tests differ'}');

      for (final scenario in scenarios) {
        Future<void> Function()? prepare;
        switch (scenario) {
          case 'warm':
            break;
          case 'edit':
            if (edit == null) {
              continue;
            }
            prepare = () async => editSource();
          case 'cold':
            prepare = () async {
              // hottest's compile caches, but not native/, the executable
              // bin/hottest compiles of itself: an installed hottest has none.
              for (final path in [
                '$root/build',
                '$root/.dart_tool/flutter_build',
                // dart test's incremental kernel.
                '$root/.dart_tool/test',
                '${cacheHome.path}/hottest/kernel',
                '${cacheHome.path}/hottest/packages',
              ]) {
                final dir = Directory(path);
                if (dir.existsSync()) {
                  dir.deleteSync(recursive: true);
                }
              }
            };
          case 'cached':
            // A CI job that restored the caches of both runners into a fresh
            // clone: every cache is kept, every other file is new.
            final checkout = fixture['sdk'] == true ? root : base;
            prepare = () async => _touchCheckout(checkout);
          case 'watch':
            final watch = fixture['watch'] as String?;
            if (watch == null || edit == null) {
              continue;
            }
            out['watch'] = await _watch(name, root, officialBase, hottestBase, watch, editSource, runs);
            save();
            continue;
          default:
            _fail('unknown scenario $scenario');
        }
        out[scenario] = await _compare(
          name,
          scenario,
          root,
          official,
          hottest,
          runs,
          prepare,
          reference.counts,
          sameTests: differences.isEmpty,
        );
        save();
      }
    } finally {
      restoreSource();
      goldPatch?.restore();
      for (final subscription in interrupted) {
        await subscription.cancel();
      }
      final gold = _gold;
      if (gold != null) {
        out['gold_cache'] = {'hits': gold.hits, 'misses': gold.misses};
        await gold.close();
        _gold = null;
      }
    }
    save();
  }
  results['finished_utc'] = DateTime.now().toUtc().toIso8601String();
  save();
  stdout.writeln('\nResults: ${outDir.path}/results.json');
  _printTable(results);
}

/// Runs both commands [runs] times, alternating which one goes first in each
/// round, so drift in machine state hits both alike.
Future<Map<String, dynamic>> _compare(
  String name,
  String scenario,
  String root,
  List<String> official,
  List<String> hottest,
  int runs,
  Future<void> Function()? prepare,
  Map<String, int>? expected, {
  required bool sameTests,
}) async {
  final rows = {'official': <_Run>[], 'hottest': <_Run>[]};
  final slept = {'official': <_Run>[], 'hottest': <_Run>[]};
  for (var round = 0; round < runs; round++) {
    final order = round.isEven ? ['official', 'hottest'] : ['hottest', 'official'];
    for (final runner in order) {
      await prepare?.call();
      var run = await _run(name, scenario, runner == 'official' ? official : hottest, root);
      // A run the machine slept through measured the sleep, it runs again.
      for (var retry = 0; run.sleeps.isNotEmpty && retry < 3; retry++) {
        stdout.writeln('$name $scenario $runner: the machine slept during the run, it runs again: ${run.sleeps.first}');
        slept[runner]!.add(run);
        await prepare?.call();
        run = await _run(name, scenario, runner == 'official' ? official : hottest, root);
      }
      // Only a green run counts: every test passed or skipped, exit code 0.
      run.valid = sameTests && run.exitCode == 0 && run.counts?['failed'] == 0 && _sameCounts(run.counts, expected);
      // A run that waited on Skia Gold measured its rate limit, see gold_cache.dart.
      if ((run.goldMisses ?? 0) > 0 || run.sleeps.isNotEmpty) {
        run.valid = false;
      }
      rows[runner]!.add(run);
    }
  }
  return {
    for (final MapEntry(:key, :value) in rows.entries)
      key: {
        'command': [
          for (final it in key == 'official' ? official : hottest)
            if (!it.endsWith('_test.dart')) it,
        ].join(' '),
        ..._stats(value.map((run) => run.seconds).toList()),
        'all_valid': value.every((run) => run.valid),
        'trials': [for (final run in value) run.toJson()],
        if (slept[key]!.isNotEmpty) 'slept_trials': [for (final run in slept[key]!) run.toJson()],
      },
  };
}

/// Time from saving a source file to the test result: `flutter test <file>`
/// after the save, against a running `hottest --watch <file>`.
Future<Map<String, dynamic>> _watch(
  String name,
  String root,
  List<String> official,
  List<String> hottest,
  String file,
  void Function() editSource,
  int runs,
) async {
  final officialRuns = <_Run>[];
  for (var i = 0; i < runs; i++) {
    editSource();
    officialRuns.add(await _run(name, 'watch', [...official, file], root));
  }

  final seconds = <double>[];
  final log = File('${_logDir.path}/${(++_logIndex).toString().padLeft(3, '0')}-$name-watch-hottest.log').openWrite();
  await _waitIdle();
  final process = await Process.start(
    hottest.first,
    [...hottest.skip(1), '--watch', file],
    workingDirectory: root,
    environment: _env,
    includeParentEnvironment: false,
  );
  final summaries = StreamController<int>();
  for (final stream in [process.stdout, process.stderr]) {
    stream.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
      log.writeln(line);
      final match = _hottestSummary.firstMatch(line);
      if (match != null) {
        summaries.add(int.parse(match.group(2)!));
      }
    });
  }
  final queue = StreamIterator(summaries.stream);
  int? passed;
  try {
    if (!await queue.moveNext().timeout(_timeout)) {
      throw StateError('hottest --watch ended before its first run');
    }
    passed = queue.current;
    for (var i = 0; i < runs; i++) {
      // Let the file watcher settle between saves.
      await Future<void>.delayed(const Duration(seconds: 2));
      final stopwatch = Stopwatch()..start();
      editSource();
      if (!await queue.moveNext().timeout(_timeout)) {
        throw StateError('hottest --watch ended');
      }
      seconds.add(stopwatch.elapsedMicroseconds / 1e6);
      if (queue.current != passed) {
        throw StateError('watch rerun passed ${queue.current}, first run $passed');
      }
      stdout.writeln('$name watch hottest ${seconds.last.toStringAsFixed(3)}s');
    }
  } finally {
    process.kill();
    await process.exitCode;
    await log.close();
  }
  return {
    'file': file,
    'official': {
      ..._stats(officialRuns.map((run) => run.seconds).toList()),
      'trials': [for (final run in officialRuns) run.toJson()],
    },
    'hottest': {..._stats(seconds), 'passed': passed},
  };
}

Future<_Run> _run(String name, String scenario, List<String> command, String root) async {
  await _waitIdle();
  final runner = command.first == _hottest ? 'hottest' : 'official';
  final logFile = File('${_logDir.path}/${(++_logIndex).toString().padLeft(3, '0')}-$name-$scenario-$runner.log');
  final goldMisses = _gold?.misses;
  final started = DateTime.now();
  final stopwatch = Stopwatch()..start();
  final process = await Process.start(
    command.first,
    command.sublist(1),
    workingDirectory: root,
    environment: _env,
    includeParentEnvironment: false,
  );
  // A hung run is killed, so it fails instead of blocking the benchmark.
  final killer = Timer(_timeout, process.kill);
  final output = StringBuffer();
  Future<void> collect(Stream<List<int>> stream) async {
    await for (final text in stream.transform(utf8.decoder)) {
      output.write(text);
    }
  }

  await Future.wait([collect(process.stdout), collect(process.stderr), process.stdin.close()]);
  final exitCode = await process.exitCode;
  stopwatch.stop();
  killer.cancel();
  logFile.writeAsStringSync('\$ ${command.join(' ')}\n$output');
  final run =
      _Run(command, stopwatch.elapsedMicroseconds / 1e6, exitCode, _counts(runner, output.toString()), logFile.path)
        ..goldMisses = goldMisses == null ? null : _gold!.misses - goldMisses
        ..sleeps = await _sleepsDuring(started, DateTime.now());
  stdout.writeln('$name $scenario $runner ${run.seconds.toStringAsFixed(3)}s exit=$exitCode ${run.counts}');
  return run;
}

var _warnedNoPowerLog = false;

/// The sleep and wake events of the Mac from [start] to [end], from its power
/// log, like `10:22:37 Sleep Entering Sleep state due to 'Dark Wake Thermal
/// Emergency'`.
///
/// A Mac with its lid closed sleeps despite caffeinate and runs only in short
/// wakes, and the time of a run then includes the sleep. The Stopwatch keeps
/// counting through it, so only the log tells.
Future<List<String>> _sleepsDuring(DateTime start, DateTime end) async {
  if (!Platform.isMacOS) {
    return const [];
  }
  final ProcessResult result;
  try {
    result = await Process.run('/usr/bin/pmset', ['-g', 'log']);
  } on ProcessException catch (error) {
    if (!_warnedNoPowerLog) {
      _warnedNoPowerLog = true;
      stderr.writeln('pmset could not read the power log, a sleep during a sample goes unnoticed: ${error.message}');
    }
    return const [];
  }
  final event = RegExp(r'^(\d{4}-\d\d-\d\d) (\d\d:\d\d:\d\d) ([+-]\d{4}) +(Sleep|DarkWake|Wake)\s+(.*)$');
  // The log has whole seconds.
  final from = start.subtract(const Duration(seconds: 1));
  return [
    for (final line in const LineSplitter().convert(result.stdout as String))
      if (event.firstMatch(line) case final match?)
        if (DateTime.parse('${match[1]}T${match[2]}${match[3]}') case final time
            when time.isAfter(from) && !time.isAfter(end))
          '${match[2]} ${match[4]} ${match[5]!.trim()}',
  ];
}

Map<String, int>? _counts(String runner, String output) {
  if (runner == 'official') {
    final match = _officialSummary.allMatches(output).lastOrNull;
    if (match == null) {
      return null;
    }
    return {
      'passed': int.parse(match.group(1)!),
      'skipped': int.parse(match.group(2) ?? '0'),
      'failed': int.parse(match.group(3) ?? '0'),
    };
  }
  final match = _hottestSummary.allMatches(output).lastOrNull;
  if (match == null) {
    return null;
  }
  return {
    // A flaky test passed in a fresh worker, so it passed.
    'passed': int.parse(match.group(2)!) + int.parse(match.group(4) ?? '0'),
    'skipped': int.parse(match.group(3) ?? '0'),
    'failed': int.parse(match.group(1) ?? '0'),
    // Recorded, not compared: a flaky test cost hottest a second run.
    'flaky': int.parse(match.group(4) ?? '0'),
    if (_hottestWorkers.allMatches(output).lastOrNull case final workers?) 'workers': int.parse(workers.group(1)!),
  };
}

bool _sameCounts(Map<String, int>? a, Map<String, int>? b) {
  if (a == null || b == null) {
    return false;
  }
  return a['passed'] == b['passed'] && a['skipped'] == b['skipped'] && a['failed'] == b['failed'];
}

/// Waits until no test process of either runner is left, like the package
/// kernels hottest compiles after it exited, so no run pays for another.
Future<void> _waitIdle() async {
  if (!_timed) {
    return;
  }
  final deadline = DateTime.now().add(const Duration(minutes: 10));
  while (DateTime.now().isBefore(deadline)) {
    final result = await Process.run('pgrep', [
      '-f',
      // The hottest executable is `<cache>/native/hottest-<cksum>`, not a
      // checkout named like `hottest-0470542`.
      'flutter_tester|frontend_server|/native/hottest-[0-9]+( |\$)|flutter_tools.snapshot',
    ]);
    if ((result.stdout as String).trim().isEmpty) {
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  _fail('test processes are still running after 10 minutes');
}

/// Gives every file of [checkout] a new modification time, as a fresh clone
/// and `pub get` would, except the caches in `build/` and `.dart_tool/`.
void _touchCheckout(String checkout) {
  final now = DateTime.now();
  void visit(Directory dir) {
    for (final entity in dir.listSync(followLinks: false)) {
      final name = entity.uri.pathSegments.lastWhere((it) => it.isNotEmpty);
      if (entity is Directory) {
        if (!const {'.git', 'build', '.dart_tool'}.contains(name)) {
          visit(entity);
        }
      } else if (entity is File) {
        entity.setLastModifiedSync(now);
      }
    }
  }

  visit(Directory(checkout));
  for (final config in Directory(checkout).listSync(recursive: true, followLinks: false)) {
    if (config is File && config.path.endsWith('/.dart_tool/package_config.json')) {
      config.setLastModifiedSync(now);
    }
  }
}

/// The tests whose outcome differs between two `--file-reporter=json`
/// reports, as `file: name official=… hottest=…`.
List<String> _differences(String root, String officialReport, String hottestReport) {
  final official = _outcomes(root, officialReport);
  final hottest = _outcomes(root, hottestReport);
  if (official == null || hottest == null) {
    return ['no report: ${official == null ? officialReport : hottestReport}'];
  }
  // A file dart test skips as a whole, as one `(suite)`, the other runner may
  // report as its tests, all skipped.
  String fileOf(String key) => key.substring(0, key.indexOf(': '));
  bool allSkipped(Map<String, List<String>> outcomes, String file) => outcomes.entries
      .where((it) => fileOf(it.key) == file)
      .every((it) => it.value.every((outcome) => outcome == 'skipped'));
  for (final report in [official, hottest]) {
    for (final key in [...report.keys]) {
      if (key.endsWith(': (suite)') && report[key]!.every((it) => it == 'skipped')) {
        final file = fileOf(key);
        if (allSkipped(official, file) && allSkipped(hottest, file)) {
          official.removeWhere((key, _) => fileOf(key) == file);
          hottest.removeWhere((key, _) => fileOf(key) == file);
        }
      }
    }
  }
  // A name with a number the file picks at random while declaring, like a
  // user id, differs in every process, flutter test's too. A name only one
  // report has counts as the same test as one only the other has when both
  // read the same with their digits left out, by outcome.
  final onlyOne = {
    for (final key in {...official.keys, ...hottest.keys})
      if (!official.containsKey(key) || !hottest.containsKey(key)) key,
  };
  String withoutDigits(String key) => key.replaceAll(RegExp(r'\d+'), '#');
  Map<String, List<String>> byShape(Map<String, List<String>> outcomes) {
    final shapes = <String, List<String>>{};
    for (final key in onlyOne) {
      if (outcomes[key] case final value?) {
        (shapes[withoutDigits(key)] ??= []).addAll(value);
      }
    }
    return {for (final MapEntry(:key, :value) in shapes.entries) key: value..sort()};
  }

  final officialShapes = byShape(official);
  final hottestShapes = byShape(hottest);
  bool sameShape(String key) {
    final shape = withoutDigits(key);
    return officialShapes[shape]?.join(',') == hottestShapes[shape]?.join(',');
  }

  return [
    for (final key in {...official.keys, ...hottest.keys}.toList()..sort())
      if ((official[key]?.join(',') ?? '') != (hottest[key]?.join(',') ?? '') &&
          !(onlyOne.contains(key) && sameShape(key)))
        '$key official=${official[key]?.join(',')} hottest=${hottest[key]?.join(',')}',
  ];
}

/// `file: test name` to the sorted outcomes of the tests of that name.
Map<String, List<String>>? _outcomes(String root, String report) {
  final file = File(report);
  if (!file.existsSync()) {
    return null;
  }
  // A fixture at the root of its checkout has the path `.`. flutter test
  // reports the real path of a fixture behind a symlink, like the fixtures of
  // a worktree, hottest the given one.
  final prefixes = {
    Uri.file('$root/').normalizePath().toFilePath(),
    Uri.file('${Directory(root).resolveSymbolicLinksSync()}/').normalizePath().toFilePath(),
  };
  final suites = <int, String>{};
  final tests = <int, String>{};
  final outcomes = <String, List<String>>{};
  for (final line in file.readAsLinesSync()) {
    final Object? event;
    try {
      event = jsonDecode(line);
    } on FormatException {
      continue;
    }
    if (event is! Map<String, dynamic>) {
      continue;
    }
    switch (event['type']) {
      case 'suite':
        final suite = event['suite'] as Map<String, dynamic>;
        var path = suite['path'] as String? ?? '';
        for (final prefix in prefixes) {
          if (path.startsWith(prefix)) {
            path = path.substring(prefix.length);
            break;
          }
        }
        suites[suite['id'] as int] = path.startsWith('test/') ? path.substring(5) : path;
      case 'testStart':
        final test = event['test'] as Map<String, dynamic>;
        final name = test['name'] as String;
        // The loading pseudo tests of a runner, and seeds that change every
        // run. `(suite)` stays: dart test skips a file of `@Skip` with it.
        if (name.startsWith('loading ') || name == '(setUpAll)' || name == '(tearDownAll)') {
          continue;
        }
        final normalized = name.replaceAll(RegExp(r'\[Random Seed: -?\d+\] ?|seed:[0-9a-f]+'), '');
        final suite = suites[test['suiteID']];
        // very_good test runs all files as one suite, each in a group named
        // after the file.
        if (suite != null && suite.endsWith('.test_optimizer.dart') && normalized.contains(' ')) {
          final space = normalized.indexOf(' ');
          tests[test['id'] as int] = '${normalized.substring(0, space)}: ${normalized.substring(space + 1)}';
          continue;
        }
        tests[test['id'] as int] = '$suite: $normalized';
      case 'testDone' when event['hidden'] != true:
        final key = tests[event['testID']];
        if (key != null) {
          final outcome = event['skipped'] == true ? 'skipped' : (event['result'] == 'success' ? 'passed' : 'failed');
          (outcomes[key] ??= []).add(outcome);
        }
    }
  }
  return {for (final MapEntry(:key, :value) in outcomes.entries) key: value..sort()};
}

/// The test files below `test/` of [root], relative to it, without [excluded].
List<String> _testFiles(String root, Set<String> excluded) {
  final files = [
    for (final entity in Directory('$root/test').listSync(recursive: true, followLinks: false))
      if (entity is File && entity.path.endsWith('_test.dart')) entity.path.substring(root.length + 1),
  ]..sort();
  final unknown = excluded.difference(files.toSet());
  if (unknown.isNotEmpty) {
    _fail('excluded files do not exist: ${unknown.join(', ')}');
  }
  return [
    for (final file in files)
      if (!excluded.contains(file)) file,
  ];
}

int _max1(int value) => value < 1 ? 1 : value;

Map<String, dynamic> _stats(List<double> values) {
  final sorted = [...values]..sort();
  final middle = sorted.length ~/ 2;
  double? median;
  if (sorted.isNotEmpty) {
    median = sorted.length.isOdd ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2;
  }
  return {'median_s': median, 'min_s': sorted.firstOrNull, 'max_s': sorted.lastOrNull, 'samples_s': values};
}

void _printTable(Map<String, dynamic> results) {
  stdout.writeln('\n| fixture | scenario | official median | hottest median | speedup | valid |');
  stdout.writeln('|---|---|---:|---:|---:|---|');
  for (final MapEntry(key: name, value: fixture as Map<String, dynamic>)
      in (results['fixtures'] as Map<String, dynamic>).entries) {
    for (final scenario in ['warm', 'edit', 'cold', 'cached', 'watch']) {
      final row = fixture[scenario] as Map<String, dynamic>?;
      if (row == null) {
        continue;
      }
      final official = (row['official'] as Map<String, dynamic>)['median_s'] as double;
      final hottest = (row['hottest'] as Map<String, dynamic>)['median_s'] as double;
      // A speedup of runs with other results than flutter test means nothing.
      final valid = [row['official'], row['hottest']].every((it) => (it as Map<String, dynamic>)['all_valid'] == true);
      stdout.writeln(
        '| $name | $scenario | ${official.toStringAsFixed(2)} s | ${hottest.toStringAsFixed(2)} s | ${(official / hottest).toStringAsFixed(1)}× | ${valid ? 'yes' : 'no, see results.json'} |',
      );
    }
  }
}

/// fixtures.json, or another fixtures file, as a path or a name in benchmark/.
File fixturesFileOf(String? argument) {
  if (argument == null) {
    return File('${_benchmarkDir.path}/fixtures.json');
  }
  final file = File(argument);
  return file.existsSync() ? file.absolute : File('${_benchmarkDir.path}/$argument');
}

Future<Map<String, dynamic>> _machine() async {
  if (Platform.isLinux) {
    String first(String path, String prefix) {
      try {
        return File(path).readAsLinesSync().firstWhere((it) => it.startsWith(prefix)).split(':').last.trim();
      } on Object {
        return '';
      }
    }

    return {
      'os': Platform.operatingSystemVersion,
      'cpu': first('/proc/cpuinfo', 'model name'),
      'logical_cpus': Platform.numberOfProcessors,
      // The CPUs this process may use, which a container can limit.
      'usable_cpus': await _capture(['nproc']),
      'memory': first('/proc/meminfo', 'MemTotal'),
      'load_average': File('/proc/loadavg').readAsStringSync().trim(),
      // GitHub Actions and Blacksmith runners name their machine type here.
      'runner': [Platform.environment['RUNNER_NAME'], Platform.environment['BENCHMARK_RUNNER']].nonNulls.join(' '),
    };
  }
  return {
    'os': Platform.operatingSystemVersion,
    'cpu': await _capture(['sysctl', '-n', 'machdep.cpu.brand_string']),
    'logical_cpus': Platform.numberOfProcessors,
    'memory_bytes': await _capture(['sysctl', '-n', 'hw.memsize']),
    'load_average': await _capture(['sysctl', '-n', 'vm.loadavg']),
  };
}

Future<String> _capture(List<String> command) async {
  try {
    final result = await Process.run(command.first, command.sublist(1));
    return (result.stdout as String).trim();
  } on ProcessException {
    return '';
  }
}

/// Thrown, so the `finally` of a fixture restores the SDK and the edited file.
Never _fail(String message) => throw _Failure(message);

class _Failure implements Exception {
  _Failure(this.message);

  final String message;
}

class _Run {
  _Run(this.command, this.seconds, this.exitCode, this.counts, this.log);

  final List<String> command;
  final double seconds;
  final int exitCode;
  final Map<String, int>? counts;
  final String log;
  bool valid = true;

  /// Sleep and wake events of the machine during the run, see
  /// [_sleepsDuring].
  List<String> sleeps = const [];

  /// Requests the Skia Gold stand-in did not know and sent to Gold, which
  /// waited on its rate limit.
  int? goldMisses;

  Map<String, dynamic> toJson() => {
    'seconds': seconds,
    'exit_code': exitCode,
    'counts': counts,
    'valid': valid,
    'gold_cache_misses': ?goldMisses,
    if (sleeps.isNotEmpty) 'sleeps': sleeps,
    'log': log,
  };
}
