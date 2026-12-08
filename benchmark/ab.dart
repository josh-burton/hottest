// A/B of two hottest configurations on the prepared fixtures, warm reruns,
// interleaved, for experiments that change how hottest runs the tests.
//
//   dart benchmark/ab.dart --flutter-root=<sdk> --fixtures=wger,zulip \
//     --a= --b=--engine-per-file [--runs=5] [--workers=8]
//
// --a and --b are hottest flags, comma separated. Like run.dart, each
// fixture runs on the Flutter version it pins, both get one discarded run
// first, and a sample counts only with exit code 0 and the same passed and
// skipped counts as the first run of A, flaky tests counting as passed.
import 'dart:convert';
import 'dart:io';

import 'run.dart' show fixturesFileOf;
import 'sdk.dart';

final _summary = RegExp(r'(?:✗ (\d+) failed\s+)?✓ (\d+) passed(?:\s+○ (\d+) skipped)?(?:\s+⚠ (\d+) flaky)?');

Future<void> main(List<String> arguments) async {
  final args = {
    for (final argument in arguments)
      if (argument.startsWith('--') && argument.contains('='))
        argument.substring(2, argument.indexOf('=')): argument.substring(argument.indexOf('=') + 1),
  };
  final benchmark = File.fromUri(Platform.script).parent;
  final hottest = '${benchmark.parent.path}/bin/hottest';
  final defaultRoot = Directory(args['flutter-root']!).absolute.path;
  final all = jsonDecode(fixturesFileOf(null).readAsStringSync()) as Map<String, dynamic>;
  final names = args['fixtures']!.split(',');
  final runs = int.parse(args['runs'] ?? '5');
  List<String> flags(String? value) => [
    for (final flag in (value ?? '').split(','))
      if (flag.isNotEmpty) flag,
  ];
  final variants = {'A': flags(args['a']), 'B': flags(args['b'])};
  final workers = args['workers'];
  final stamp = DateTime.now().toUtc().toIso8601String().replaceAll(':', '').split('.').first;
  final out = Directory('${benchmark.path}/results/ab-$stamp')..createSync(recursive: true);
  final cache = Directory('${out.path}/xdg_cache')..createSync();
  final results = <String, dynamic>{
    'variants': variants,
    'workers': workers ?? 'default',
    'cpu': (await Process.run('sysctl', ['-n', 'machdep.cpu.brand_string'])).stdout.toString().trim(),
    'hottest_commit': (await Process.run('git', [
      '-C',
      benchmark.parent.path,
      'rev-parse',
      'HEAD',
    ])).stdout.toString().trim(),
    'fixtures': <String, dynamic>{},
  };

  for (final name in names) {
    final fixture = all[name] as Map<String, dynamic>;
    final flutterRoot = await flutterRootOf(fixture, defaultRoot);
    final root = '${benchmark.path}/.fixtures/${fixture['checkout'] ?? name}/${fixture['path']}';
    final env = {
      ...Platform.environment,
      'PATH': '$flutterRoot/bin:${Platform.environment['PATH']}',
      'XDG_CACHE_HOME': cache.path,
      'NO_COLOR': '1',
    }..remove('FLUTTER_ROOT');
    final runnerArgs = [...?(fixture['args'] as List?)?.cast<String>()];

    Future<Map<String, Object?>> run(String variant) async {
      final command = [
        if (workers != null) '--workers=$workers',
        '--allow-network',
        ...runnerArgs,
        ...variants[variant]!,
      ];
      final stopwatch = Stopwatch()..start();
      final result = await Process.run(hottest, command, workingDirectory: root, environment: env);
      stopwatch.stop();
      final output = '${result.stdout}${result.stderr}';
      final match = _summary.allMatches(output).lastOrNull;
      final sample = <String, Object?>{
        'seconds': stopwatch.elapsedMicroseconds / 1e6,
        'exit': result.exitCode,
        'failed': int.tryParse(match?.group(1) ?? '0'),
        'passed': int.tryParse(match?.group(2) ?? ''),
        'skipped': int.tryParse(match?.group(3) ?? '0'),
        'flaky': int.tryParse(match?.group(4) ?? '0'),
      };
      stdout.writeln('$name $variant ${(sample['seconds']! as double).toStringAsFixed(2)}s $sample');
      if (result.exitCode != 0) {
        File('${out.path}/$name-$variant-${DateTime.now().millisecondsSinceEpoch}.log').writeAsStringSync(output);
      }
      return sample;
    }

    // Discarded: compiles, fills the caches, records the expected counts.
    final reference = await run('A');
    await run('B');
    final samples = {'A': <Map<String, Object?>>[], 'B': <Map<String, Object?>>[]};
    for (var round = 0; round < runs; round++) {
      for (final variant in round.isEven ? ['A', 'B'] : ['B', 'A']) {
        final sample = await run(variant);
        // A flaky test passed in a fresh worker, it counts as passed.
        int passing(Map<String, Object?> run) => (run['passed']! as int) + (run['flaky']! as int);
        sample['valid'] =
            sample['exit'] == 0 && passing(sample) == passing(reference) && sample['skipped'] == reference['skipped'];
        samples[variant]!.add(sample);
      }
    }
    double median(List<Map<String, Object?>> list) {
      final sorted = [for (final it in list) it['seconds']! as double]..sort();
      final middle = sorted.length ~/ 2;
      return sorted.length.isOdd ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2;
    }

    (results['fixtures'] as Map<String, dynamic>)[name] = {
      'expected': reference,
      for (final MapEntry(:key, :value) in samples.entries)
        key: {'median_s': median(value), 'all_valid': value.every((it) => it['valid'] == true), 'samples': value},
    };
    File('${out.path}/results.json').writeAsStringSync(const JsonEncoder.withIndent(' ').convert(results));
  }
  stdout.writeln('\n| fixture | A median | B median | B vs A | valid |');
  stdout.writeln('|---|---:|---:|---:|---|');
  for (final MapEntry(key: name, value: row as Map<String, dynamic>)
      in (results['fixtures'] as Map<String, dynamic>).entries) {
    final a = (row['A'] as Map<String, dynamic>)['median_s'] as double;
    final b = (row['B'] as Map<String, dynamic>)['median_s'] as double;
    final valid = (row['A'] as Map)['all_valid'] == true && (row['B'] as Map)['all_valid'] == true;
    stdout.writeln(
      '| $name | ${a.toStringAsFixed(2)} s | ${b.toStringAsFixed(2)} s | ${(a / b).toStringAsFixed(2)}× | $valid |',
    );
  }
  stdout.writeln('\nResults: ${out.path}/results.json');
}
