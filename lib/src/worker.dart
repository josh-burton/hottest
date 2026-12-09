// ignore_for_file: implementation_imports
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:boolean_selector/boolean_selector.dart';
import 'package:test_api/scaffolding.dart' show Timeout;
// The src imports work on test_api versions whose backend.dart does not
// export Declarer, Group and Test yet.
import 'package:test_api/src/backend/declarer.dart';
import 'package:test_api/src/backend/group.dart';
import 'package:test_api/src/backend/metadata.dart';
import 'package:test_api/src/backend/operating_system.dart';
import 'package:test_api/src/backend/platform_selector.dart';
import 'package:test_api/src/backend/runtime.dart';
import 'package:test_api/src/backend/state.dart';
import 'package:test_api/src/backend/suite.dart';
import 'package:test_api/src/backend/suite_platform.dart';
import 'package:test_api/src/backend/test.dart';

// Copied next to this file into the project, which has no hottest package.
// ignore: always_use_package_imports
import 'hybrid.dart';

/// Prefix of every protocol line on stdout, so engine and app output can't
/// be confused with it.
const String protocolPrefix = '\u0001HOTTEST ';

/// Runs inside a `flutter_tester` process, started by `bin/hottest.dart`.
///
/// Declares all tests once, then runs the test indices the coordinator sends
/// on stdin, one at a time, in this warm process:
///
/// - stdin: `RUN <index>`, `REDECLARE` (after a hot reload) or `EXIT`
/// - stdout: `READY <json>` with name and declaration of each test and the
///   files that need another binding, `RESULT <json>`, with the test
///   binding when a test or the declaration before it installed one
///
/// Output a test prints is captured and only reported when the test fails.
/// The network of the worker, first thing in the entry's main, before a
/// test binding mocks HTTP.
void startNetwork() {
  // The binding replaces it with its own mock once a file installs it.
  if (!_allowNetwork) {
    HttpOverrides.global = _NoNetwork();
  }
  // flutter test's bootstrap connects to the tool with a WebSocket before
  // the test's main, which creates dart:io's one HttpClient of every
  // WebSocket.connect without a custom client. So a test's WebSocket reaches
  // the network there also with the binding's mock, which answers HTTP with
  // 400. A connect to a closed loopback port creates it the same way here,
  // with hottest's own network rule.
  WebSocket.connect('ws://127.0.0.1:1').ignore();
}

Future<void> runWorker(
  Future<void> Function() testMain,
  Future<void> Function(Future<void> Function() testMain) testExecutable,
) {
  // The binding reports a failure after the test completed, outside the
  // test's zone. Unhandled, that error would kill the flutter_tester process.
  final done = Completer<void>();
  // A main that awaits the engine before it declares, like decoding an
  // image, leaves the event loop without Dart work, and flutter_tester
  // would exit. flutter test's channel to the runner keeps it open.
  final keepAlive = RawReceivePort();
  unawaited(done.future.whenComplete(keepAlive.close));
  runZonedGuarded(() => _runWorker(testMain, testExecutable).then(done.complete), (error, stack) {
    final errors = _currentErrors;
    if (errors != null) {
      errors.add('$error\n$stack');
    } else {
      stderr.writeln('Uncaught outside a test: $error\n$stack');
    }
  });
  return done.future;
}

/// Tests for other platforms, like `@TestOn('browser')`, are left out like
/// `flutter test` does.
final _platform = SuitePlatform(Runtime.vm, os: OperatingSystem.findByIoName(Platform.operatingSystem));

/// `HOTTEST_PROFILE` keeps the output of passing tests too.
final bool _profiling = Platform.environment.containsKey('HOTTEST_PROFILE');

/// Errors of the test that runs right now.
List<String>? _currentErrors;

/// The test files the next pass over the entry's files declares. First
/// those of `HOTTEST_FILES`, one per line, all files without it. Later the
/// file a worker declares when it gets its first test of it.
Set<String>? _declaring = Platform.environment['HOTTEST_FILES']?.split('\n').where((it) => it.isNotEmpty).toSet();

/// Files whose tests need another test binding than the one an earlier file
/// installed. Their tests run in other workers.
final Set<String> _otherBinding = {};

/// The files whose main threw while this worker declared them, with the
/// error. Like those of [_otherBinding], they are left out here: the host
/// declares them alone in a fresh worker, where state another file left
/// behind can't break them, and reports them as failed when they throw
/// there too.
final Map<String, String> _undeclarable = {};

/// No test reaches the network, also one without the Flutter binding,
/// whose mock answers every request with a 400. Unlike `dart test`, on
/// purpose: a test that needs a server starts one on the loopback, which
/// stays reachable.
///
/// `--allow-network` lifts it, and a test can lift it for itself with
/// `HttpOverrides.runWithHttpOverrides(body, MyHttp())`, where `MyHttp`
/// extends [HttpOverrides] without overriding anything, which also gets past
/// the Flutter binding's mock in `flutter test`.
class _NoNetwork extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return super.createHttpClient(context)
      ..connectionFactory = (uri, proxyHost, proxyPort) {
        final host = proxyHost ?? uri.host;
        final isLoopback = host == 'localhost' || (InternetAddress.tryParse(host)?.isLoopback ?? false);
        if (!isLoopback) {
          return Future.error(SocketException('hottest blocks network access in tests: $uri'));
        }
        final port = proxyPort ?? uri.port;
        if (uri.isScheme('https') && proxyHost == null) {
          return SecureSocket.startConnect(host, port, context: context);
        }
        return Socket.startConnect(host, port);
      };
  }
}

/// The type of the test binding installed so far, set by the entry of a
/// Flutter project, which reports it so files of one binding share workers.
String? Function()? bindingType;

/// The route of the Flutter engine this isolate runs in, set by the entry of
/// a Flutter project. `/` in the worker's own engine, see [_enginePerFile]
/// for the others.
String engineRoute = '/';

/// dart:ui's IsolateNameServer, which this file can't import, set by the
/// entry of a Flutter project. A spawned engine finds the port of its worker
/// through it.
void Function(String name, SendPort port)? registerPort;
SendPort? Function(String name)? lookupPort;

/// Experiment, `--engine-per-file`: the worker runs each file's tests in a
/// lightweight Flutter engine of its own, which flutter_tester's `Spawn`
/// starts inside the worker process, like `flutter test
/// --experimental-faster-testing` does. Its isolate joins the worker's
/// isolate group, so it shares the compiled code and a hot reload, and
/// starts with the statics and the binding of a fresh process.
final bool _enginePerFile = Platform.environment['HOTTEST_ENGINE_PER_FILE'] == 'true';

/// Experiment, `--engine-per-test`: an engine for every test instead of
/// every file, which runs the file's main and setUpAll before each test.
final bool _enginePerTest = Platform.environment['HOTTEST_ENGINE_PER_TEST'] == 'true';

/// The route of the engine that runs the tests of a file, followed by the
/// file.
const _fileEnginePrefix = 'hottest-file:';

/// flutter_tester's `Spawn(entrypoint, route)`, which starts an engine that
/// runs [entrypoint] with [route] as its default route name.
final void Function(Pointer<Uint8> entrypoint, Pointer<Uint8> route) _spawnEngine = DynamicLibrary.process()
    .lookupFunction<Void Function(Pointer<Uint8>, Pointer<Uint8>), void Function(Pointer<Uint8>, Pointer<Uint8>)>(
      'Spawn',
    );

/// [text] as a C string, never freed: the engine may keep it.
Pointer<Uint8> _cString(String text) {
  final bytes = utf8.encode(text);
  final pointer = _malloc(bytes.length + 1).cast<Uint8>();
  pointer.asTypedList(bytes.length + 1)
    ..setAll(0, bytes)
    ..[bytes.length] = 0;
  return pointer;
}

final Pointer<Void> Function(int size) _malloc = DynamicLibrary.process()
    .lookupFunction<Pointer<Void> Function(IntPtr), Pointer<Void> Function(int)>('malloc');

/// The engine of one file in a worker with [_enginePerFile], seen from the
/// worker.
class _FileEngine {
  _FileEngine._(this.file, this._replies, this._iterator, this._commands);

  /// Spawns the engine for [file] and waits until it declared the file.
  static Future<_FileEngine> spawn(String file) async {
    final route = '$_fileEnginePrefix$file';
    final replies = ReceivePort();
    registerPort!(route, replies.sendPort);
    _spawnEngine(_cString('main'), _cString(route));
    final iterator = StreamIterator(replies);
    if (!await iterator.moveNext()) {
      throw StateError('the engine of $file ended before it started');
    }
    final commands = (iterator.current! as List<Object?>)[1]! as SendPort;
    final engine = _FileEngine._(file, replies, iterator, commands);
    await engine._next('READY');
    return engine;
  }

  final String file;
  final ReceivePort _replies;
  final StreamIterator<Object?> _iterator;
  final SendPort _commands;

  Future<Map<String, Object?>> _next(String type) async {
    if (!await _iterator.moveNext()) {
      throw StateError('the engine of $file ended');
    }
    final [got as String, payload as Map<Object?, Object?>] = _iterator.current! as List<Object?>;
    if (got != type) {
      throw StateError('the engine of $file sent $got, expected $type');
    }
    return payload.cast<String, Object?>();
  }

  /// The tests this engine ran.
  int ran = 0;

  /// Runs the test at [position] of [file] and returns its RESULT.
  Future<Map<String, Object?>> run(int index, int position) {
    ran++;
    _commands.send('RUN $index $position $file');
    return _next('RESULT');
  }

  /// Runs the file's tearDownAlls and ends the engine.
  Future<void> close() async {
    _commands.send('EXIT');
    await _next('BYE');
    _replies.close();
  }
}

/// `--tags`, which a test's tags must all match, and `--exclude-tags`, of
/// which none may match, like `flutter test`. A test they leave out is not
/// run and not reported, not skipped.
final BooleanSelector _includeTags = _selectors(
  'HOTTEST_TAGS',
).fold(BooleanSelector.all, (selector, tag) => selector.intersection(tag));
final BooleanSelector _excludeTags = _selectors(
  'HOTTEST_EXCLUDE_TAGS',
).fold(BooleanSelector.none, (selector, tag) => selector.union(tag));

List<BooleanSelector> _selectors(String variable) => [
  for (final selector in (jsonDecode(Platform.environment[variable] ?? '[]') as List).cast<String>())
    BooleanSelector.parse(selector),
];

/// `--allow-network`, see [_NoNetwork].
final bool _allowNetwork = Platform.environment['HOTTEST_ALLOW_NETWORK'] == 'true';

/// Real HTTP clients, as without an override.
class _Network extends HttpOverrides {}

/// The files that declared a test through `testWidgets`, which installs the
/// test binding. The others may run without any binding, as in `flutter
/// test`, see `HOTTEST_DEFAULT_BINDING`.
final Set<String> _widgetFiles = {};

/// Whether this worker declares the test file at [path].
bool ownsFile(String path) => _declaring?.contains(path) ?? true;

// Only the first worker of a pool reports where the tests are, the runner
// takes the declarations from it. Collecting a trace for every test makes
// up most of a worker's start.
var _locate = Platform.environment['HOTTEST_LOCATE'] != 'false';

/// The root group of every declared file.
final List<Group> _fileGroups = [];

/// The path of every declared file, by its index in the file's tag.
final List<String> _filePaths = [];

/// Marks every group and test of a file with its index. The suite copies the
/// groups when it filters them for the platform, a tag survives that. Tags
/// have to be identifiers, so they can't hold the path itself.
const _fileTag = 'hottestFile';

/// The test file of a test in [groups], the suite's root group first.
String? _fileOf(List<Group> groups) {
  final tags = groups.elementAtOrNull(1)?.metadata.tags ?? const <String>{};
  final tag = tags.where((it) => it.startsWith(_fileTag)).firstOrNull;
  if (tag == null) {
    return null;
  }
  return _filePaths[int.parse(tag.substring(_fileTag.length))];
}

/// The parts of the project's dart_test.yaml that apply to every file, from
/// `HOTTEST_TEST_CONFIG`: a timeout, a platform selector and per tag a skip
/// and a timeout.
final Metadata _config = Metadata(
  chainStackTraces: Platform.environment['HOTTEST_CHAIN_STACK_TRACES'] == 'true' ? true : null,
).merge(_projectConfig);

final Metadata _projectConfig = () {
  final json = Platform.environment['HOTTEST_TEST_CONFIG'];
  if (json == null) {
    return Metadata();
  }
  final config = jsonDecode(json) as Map<String, dynamic>;
  Metadata parse(Map<String, dynamic> section) {
    final skip = section['skip'];
    final timeout = section['timeout'] as String?;
    final testOn = section['test_on'] as String?;
    return Metadata(
      timeout: timeout == null ? null : Timeout.parse(timeout),
      testOn: testOn == null ? null : PlatformSelector.parse(testOn),
      skip: skip == null ? null : skip != false,
      skipReason: skip is String ? skip : null,
    );
  }

  final tags = (config['tags'] as Map<String, dynamic>?) ?? const {};
  return parse(config).merge(
    Metadata(
      forTag: {
        for (final MapEntry(:key, :value) in tags.entries)
          BooleanSelector.parse(key): parse((value as Map<String, dynamic>?) ?? const {}),
      },
    ),
  );
}();

/// Declares the tests of the test file at [path] in a group named after it.
///
/// Every file gets a declarer of its own, as with dart test, so its main can
/// be async and declare tests after an await, and a flutter_test_config's
/// setUp only applies to the file it wraps.
///
/// A worker has one test binding, the first file that installs one decides.
/// A file that installs another one is left out and reported to the runner.
/// The worker that finds out installs the default binding first, see
/// `HOTTEST_DEFAULT_BINDING`, as a file that asks for the default one gets any
/// installed binding without complaint, so only a file that wants another one
/// can tell.
///
/// [testOn], [timeout], [skip] and [tags] come from the file's library
/// annotations, the project's dart_test.yaml applies below them.
Future<void> declareFile(
  String path,
  Future<void> Function() declare, {
  String? testOn,
  Timeout? timeout,
  Object? skip,
  List<String> tags = const [],
}) async {
  if (!ownsFile(path)) {
    return;
  }
  final declarer = Declarer(
    collectTraces: _locate,
    metadata: _config.merge(
      Metadata(
        testOn: testOn == null ? null : PlatformSelector.parse(testOn),
        timeout: timeout,
        skip: skip == null ? null : skip != false,
        skipReason: skip is String ? skip : null,
        tags: [...tags, '$_fileTag${_filePaths.length}'],
      ),
    ),
  );
  try {
    // Not the binding's mock, which may only print in a test: a
    // flutter_test_config.dart like Flutter's own creates an HttpClient.
    await HttpOverrides.runWithHttpOverrides(
      () => declarer.declare(() => runZoned(declare, zoneValues: {#test.declarer: _RecordingDeclarer(declarer, path)})),
      _allowNetwork ? _Network() : _NoNetwork(),
    );
  } on Object catch (error, stack) {
    if (!'$error'.contains('Binding is already initialized')) {
      _undeclarable[path] = '$error\n$stack';
    }
    _otherBinding.add(path);
    return;
  }
  _filePaths.add(path);
  _fileGroups.add(declarer.build());
}

/// The files that take down after their last test what they set up, with a
/// `tearDownAll` or with an `addTearDown` in a `setUpAll`. What is taken
/// down is a resource, like a database, that only one worker should start.
final _tearingDown = <String>{};

/// Passes the declarations of the file at [_file] on to [_declarer], and
/// records which files tear down, which the declarer keeps to itself.
///
/// It forwards by name, so it fits every version of test_api, whose
/// declarer gained parameters over time.
class _RecordingDeclarer implements Declarer {
  _RecordingDeclarer(this._declarer, this._file);

  final Declarer _declarer;
  final String _file;

  /// [body] with this recorder as the declarer that `test`, `group` and
  /// `addTearDown` find, around the declarer the zone has by then.
  dynamic Function() _recording(Function body, {required bool around}) {
    return () {
      final recorder = around ? _RecordingDeclarer(Declarer.current!, _file) : this;
      return runZoned(() => (body as dynamic)(), zoneValues: {#test.declarer: recorder});
    };
  }

  /// Records [_file] in [_widgetFiles] when `testWidgets` declares this
  /// test. In a worker with the default binding a file can't tell by the
  /// binding whether it installs one, its declaring stack can.
  void _recordWidgetTest() {
    if (bindingType == null || _widgetFiles.contains(_file)) {
      return;
    }
    if (StackTrace.current.toString().contains('package:flutter_test/src/widget_tester.dart')) {
      _widgetFiles.add(_file);
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final arguments = [...invocation.positionalArguments];
    final Function member;
    switch (invocation.memberName) {
      case #test:
        member = _declarer.test;
        _recordWidgetTest();
      case #group:
        member = _declarer.group;
        // The group declares into a declarer of its own.
        arguments[1] = _recording(arguments[1] as Function, around: true);
      case #setUp:
        member = _declarer.setUp;
      case #tearDown:
        member = _declarer.tearDown;
      case #setUpAll:
        member = _declarer.setUpAll;
        // An addTearDown in it goes to the current declarer.
        arguments[0] = _recording(arguments[0] as Function, around: false);
      case #tearDownAll:
        member = _declarer.tearDownAll;
        _tearingDown.add(_file);
      case #addTearDownAll:
        member = _declarer.addTearDownAll;
        _tearingDown.add(_file);
      default:
        return super.noSuchMethod(invocation);
    }
    return Function.apply(member, arguments, invocation.namedArguments);
  }
}

Future<void> _runWorker(
  Future<void> Function() testMain,
  Future<void> Function(Future<void> Function() testMain) testExecutable,
) async {
  // In the engine of one file, see _enginePerFile, which declares only that
  // file and takes its commands from the worker's isolate instead of stdin.
  final engineFile = engineRoute.startsWith(_fileEnginePrefix) ? engineRoute.substring(_fileEnginePrefix.length) : null;
  SendPort? worker;
  ReceivePort? engineCommands;
  if (engineFile != null) {
    _declaring = {engineFile};
    _locate = false;
    worker = lookupPort!(engineRoute)!;
    engineCommands = ReceivePort();
    worker.send(['PORT', engineCommands.sendPort]);
  }
  // The worker's own isolate passes each file's tests on to its engine.
  final relaying = engineFile == null && _enginePerFile && registerPort != null;
  if (relaying) {
    // An older flutter_tester has no Spawn, and the worker would hang.
    if (!DynamicLibrary.process().providesSymbol('Spawn')) {
      stderr.writeln(
        "--engine-per-file: this Flutter's flutter_tester can't spawn engines, "
        'a Flutter with flutter test --experimental-faster-testing can',
      );
      exit(1);
    }
  }
  _FileEngine? engine;
  // Files with a test that failed alone and in order, see the relay below.
  final brokenFiles = <String>{};
  Future<void> closeEngine() async {
    final current = engine;
    engine = null;
    await current?.close();
  }

  final tests = <({Test test, List<Group> groups, String name})>[];
  // The indices in tests of each file's tests, in the order it declares them.
  final testsOfFile = <String, List<int>>{};

  // Builds the suite of the files declared so far. Files declared later
  // come last, so the indices of the tests before them stay.
  // A group belongs to one parent, so each file gets a root of its own, once.
  final rootOf = <Group, Group>{};
  Suite build() {
    final suite = Suite(Group.root(const []), SuitePlatform(Runtime.vm));
    tests.clear();
    testsOfFile.clear();
    void collect(Group group, List<Group> parents) {
      final groups = [...parents, group];
      for (final entry in group.entries) {
        if (entry is Group) {
          collect(entry, groups);
          continue;
        }
        if (entry is! Test) {
          continue;
        }
        // groups[1] is the group of the file, see declareFile.
        final file = _fileOf(groups);
        if (_otherBinding.contains(file)) {
          continue;
        }
        if (!entry.metadata.testOn.evaluate(_platform)) {
          continue;
        }
        final tags = entry.metadata.tags;
        if (!_includeTags.evaluate(tags.contains) || _excludeTags.evaluate(tags.contains)) {
          continue;
        }
        // Each file declares its tests without its path, which leads the name.
        (testsOfFile[file ?? ''] ??= []).add(tests.length);
        tests.add((test: entry, groups: groups, name: '$file ${entry.name}'));
      }
    }

    for (final group in _fileGroups) {
      collect(rootOf[group] ??= Group.root([group]), const []);
    }
    return suite;
  }

  // Called again after a hot reload, so the tests run the reloaded code.
  Future<Suite> declare() async {
    if (_declaring != null) {
      // The files declared so far, and those that wanted another binding,
      // which may want this one now.
      _declaring = {..._filePaths, ..._otherBinding, ...?_declaring};
    }
    _otherBinding.clear();
    _undeclarable.clear();
    _fileGroups.clear();
    _filePaths.clear();
    rootOf.clear();
    await testExecutable(testMain);
    return build();
  }

  // A worker that started with some of the files declares another one when
  // it gets its first test of it, as flutter test declares each file in the
  // process that runs it.
  Future<Suite> declareAlso(Set<String> files) async {
    final before = _declaring;
    _declaring = files;
    try {
      await testExecutable(testMain);
    } finally {
      // A worker that declares all files keeps doing so.
      _declaring = before == null ? null : {...before, ...files};
    }
    return build();
  }

  var suite = await declare();

  final setUpAllDone = <Group>{};
  final tearDownAlls = <({Test test, List<Group> groups})>[];

  // A test that skipped itself while it ran, with markTestSkipped, which
  // flutter test reports as skipped, not passed.
  var skippedWhileRunning = false;

  Future<List<String>> runLiveTest(Test test, List<Group> groups, StringBuffer output) async {
    final liveTest = test.load(suite, groups: groups);
    final errors = <String>[];
    liveTest.onMessage.listen((message) => output.writeln(message.text));
    liveTest.onError.listen((error) => errors.add('${error.error}\n${error.stackTrace}'));
    await liveTest.run();
    await liveTest.close();
    if (liveTest.state.result.isPassing) {
      skippedWhileRunning = liveTest.state.result == Result.skipped;
      return const [];
    }
    return errors.isEmpty ? ['failed without error (${liveTest.state.result})'] : errors;
  }

  Future<List<String>> runLive(Test test, List<Group> groups, StringBuffer output) async {
    final file = _fileOf(groups);
    hybridTestFile = file;
    return runZoned(() => runLiveTest(test, groups, output), zoneValues: {#test.runner.test_channel: hybridChannel});
  }

  // What the coordinator knows about this worker's binding. A RESULT tells
  // when it changed, as a test of a worker without one can install one.
  var reportedBinding = bindingType?.call();

  void send(String type, Object payload) {
    if (worker != null) {
      worker.send([type, payload]);
      return;
    }
    stdout.writeln('$protocolPrefix$type ${jsonEncode(payload)}');
  }

  send('READY', {
    'tests': [
      for (final t in tests)
        if (_locate) _describe(t.test, t.name) else {'name': t.name, 'timeoutMs': _timeoutMs(t.test)},
    ],
    'otherBinding': _otherBinding.toList(),
    'undeclarable': _undeclarable,
    'binding': reportedBinding,
    if (bindingType != null) 'widgetFree': _widgetFree(),
  });

  final commands = engineCommands?.cast<String>() ?? stdin.transform(utf8.decoder).transform(const LineSplitter());
  await for (final line in commands) {
    if (line == 'EXIT') {
      break;
    }
    if (line == 'REDECLARE' || line.startsWith('DECLARE ')) {
      // Its declarations are of the code before the reload.
      await closeEngine();
    }
    if (line == 'REDECLARE') {
      // Any worker can be the first after a replacement.
      _locate = true;
      suite = await declare();
      setUpAllDone.clear();
      send('READY', {
        'tests': [for (final t in tests) _describe(t.test, t.name)],
        'otherBinding': _otherBinding.toList(),
        'undeclarable': _undeclarable,
      });
      continue;
    }
    if (line.startsWith('DECLARE ')) {
      // Files no other worker declared, after a hot reload.
      final files = line.substring('DECLARE '.length).split('\t').toSet().difference({..._filePaths, ..._otherBinding});
      suite = await declareAlso(files);
      send('READY', {
        'tests': [for (final t in tests) _describe(t.test, t.name)],
        'otherBinding': _otherBinding.toList(),
        'undeclarable': _undeclarable,
      });
      continue;
    }
    if (!line.startsWith('RUN ')) {
      continue;
    }
    if (relaying) {
      final parts = line.substring(4).split(' ');
      final index = int.parse(parts[0]);
      final String file;
      final int position;
      if (parts.length > 2) {
        position = int.parse(parts[1]);
        file = parts.sublist(2).join(' ');
      } else {
        file = _fileOf(tests[index].groups) ?? '';
        position = testsOfFile[file]!.indexOf(index);
      }
      if (engine?.file != file) {
        await closeEngine();
        engine = await _FileEngine.spawn(file);
      }
      // The engine's binding is its own, the worker's stays as it reported.
      final result = {...await engine!.run(index, position)}
        ..remove('binding')
        ..remove('bindingWhileDeclaring');
      final failed = (result['errors']! as List).isNotEmpty && result['skipped'] != true;
      // A test that failed after others of its file runs again alone in a
      // fresh engine, then with the tests before it in order, which tells a
      // broken test from a flaky one and from one that depends on what the
      // earlier tests left behind.
      if (failed) {
        // As the first test of its engine, also with --engine-per-test, it
        // ran alone already.
        if (engine!.ran == 1) {
          result['failedAlone'] = true;
        } else if (!brokenFiles.contains(file)) {
          // A setUpAll may hold a resource, like a server on a fixed port, so
          // each engine of the file closes, with its tearDownAll, before the
          // next one starts.
          await closeEngine();
          final alone = await _FileEngine.spawn(file);
          final failedAlone = ((await alone.run(index, position))['errors']! as List).isNotEmpty;
          await alone.close();
          // As flutter test runs it: the file's tests before it, in order. The
          // file goes on in this engine, as it would in flutter test.
          final inOrder = await _FileEngine.spawn(file);
          var passedInOrder = false;
          for (var before = 0; before <= position; before++) {
            final run = await inOrder.run(index, before);
            if (before == position) {
              passedInOrder = (run['errors']! as List).isEmpty;
            }
          }
          engine = inOrder;
          result['failedAlone'] = failedAlone;
          result[passedInOrder ? 'passedInOrder' : 'failedInOrder'] = true;
          // It fails also alone and as flutter test runs it.
          final isBroken = failedAlone && !passedInOrder;
          if (isBroken) {
            // The next failures of the file need no check.
            brokenFiles.add(file);
          }
        }
      }
      send('RESULT', result);
      if (_enginePerTest) {
        await closeEngine();
      }
      continue;
    }
    var bindingWhileDeclaring = false;

    // The binding when the file or this test installed one since the last
    // report, so a worker that started without one stops taking files that
    // need none.
    Map<String, Object?> bindingChange() {
      final binding = bindingType?.call();
      if (binding == reportedBinding) {
        return const {};
      }
      reportedBinding = binding;
      return {'binding': binding, if (bindingWhileDeclaring) 'bindingWhileDeclaring': true};
    }

    // `RUN <index>`, or `RUN <index> <position> <file>`: the test at that
    // position of the file, which the worker declares first if it has not.
    final parts = line.substring(4).split(' ');
    final index = int.parse(parts[0]);
    var local = index;
    if (parts.length > 2) {
      final position = int.parse(parts[1]);
      final file = parts.sublist(2).join(' ');
      final isNewFile = !_filePaths.contains(file) && !_otherBinding.contains(file);
      if (isNewFile) {
        suite = await declareAlso({file});
        bindingWhileDeclaring = bindingType?.call() != reportedBinding;
      }
      final ofFile = testsOfFile[file];
      if (ofFile == null || position >= ofFile.length) {
        final reason = switch (_undeclarable[file]) {
          final String error => 'its main threw: $error',
          null when _otherBinding.contains(file) => 'it needs another test binding',
          null => 'it declared fewer tests',
        };
        send('RESULT', {
          'index': index,
          'ms': 0,
          'errors': ['$file could not be declared in worker $pid: $reason'],
          ...bindingChange(),
        });
        continue;
      }
      local = ofFile[position];
    }
    final (:test, :groups, name: _) = tests[local];
    if (test.metadata.skip) {
      send('RESULT', {'index': index, 'ms': 0, 'errors': const <String>[], 'skipped': true, ...bindingChange()});
      continue;
    }
    final output = StringBuffer();
    final cpuStart = _threadCpuMicros();
    final stopwatch = Stopwatch()..start();
    final errors = _currentErrors = <String>[];
    final setUpAllWatch = Stopwatch();
    for (var i = 0; i < groups.length; i++) {
      final group = groups[i];
      if (!setUpAllDone.add(group)) {
        continue;
      }
      final setUpAll = group.setUpAll;
      if (setUpAll != null) {
        setUpAllWatch.start();
        errors.addAll(await runLive(setUpAll, groups.sublist(0, i + 1), output));
        setUpAllWatch.stop();
      }
      final tearDownAll = group.tearDownAll;
      if (tearDownAll != null) {
        tearDownAlls.add((test: tearDownAll, groups: groups.sublist(0, i + 1)));
      }
    }
    skippedWhileRunning = false;
    if (errors.isEmpty) {
      errors.addAll(await runLive(test, groups, output));
    }
    // Failures the binding reports right after the test.
    await Future<void>.delayed(Duration.zero);
    _currentErrors = null;
    send('RESULT', {
      'index': index,
      'ms': stopwatch.elapsedMilliseconds,
      if (cpuStart != null) 'cpuMs': (_threadCpuMicros()! - cpuStart) ~/ 1000,
      if (_profiling) 'processCpuMs': _processCpuMicros() ~/ 1000,
      if (_profiling) 'at': DateTime.now().millisecondsSinceEpoch,
      'setUpAllMs': setUpAllWatch.elapsedMilliseconds,
      if (_tearingDown.contains(_fileOf(groups))) 'tearsDown': true,
      'errors': errors,
      if (errors.isEmpty && skippedWhileRunning) 'skipped': true,
      if (errors.isNotEmpty || _profiling) 'output': output.toString(),
      ...bindingChange(),
    });
  }

  await closeEngine();
  for (final (:test, :groups) in tearDownAlls.reversed) {
    await runLive(test, groups, StringBuffer());
  }
  send('BYE', const {});
  if (engineCommands != null) {
    // Only this engine ends, a timer or port a test left open keeps it
    // from ending by itself.
    engineCommands.close();
    Isolate.current.kill();
    return;
  }
  exit(0);
}

/// The declared files without a `testWidgets`, see [_widgetFiles].
List<String> _widgetFree() => [
  for (final file in _filePaths)
    if (!_widgetFiles.contains(file)) file,
];

/// The [name] of [test] and where its file declares it.
///
/// The file is the first word of the name. The declaration is the first
/// frame of the declaring stack trace in that file.
Map<String, Object?> _describe(Test test, String name) {
  final file = name.split(' ').first;
  final frames = test.trace?.frames ?? const [];
  final declaration = frames.where((it) => it.uri.path.endsWith('/test/$file')).firstOrNull;
  return {
    'name': name,
    'timeoutMs': _timeoutMs(test),
    if (declaration != null) ...{
      'url': declaration.uri.toString(),
      'line': declaration.line,
      'column': declaration.column,
    },
  };
}

/// When the test's own timeout fails it, null for `Timeout.none`. A plain
/// test gets 30 seconds scaled by its timeout, like `dart test` and
/// `flutter test`, a `testWidgets` the binding's fixed one.
int? _timeoutMs(Test test) => test.metadata.timeout.apply(const Duration(seconds: 30))?.inMilliseconds;

/// Scratch memory for `clock_gettime` and `getrusage`, which write a few
/// 64 bit words.
final Pointer<Int64> _cpuTimeBuffer = DynamicLibrary.process()
    .lookupFunction<Pointer<Void> Function(IntPtr), Pointer<Void> Function(int)>('malloc')(256)
    .cast();

/// `clock_gettime`, on the systems where it has a clock for the CPU time of
/// a thread.
final int Function(int clock, Pointer<Int64> time)? _clockGettime = () {
  if (!Platform.isMacOS && !Platform.isLinux) {
    return null;
  }
  return DynamicLibrary.process()
      .lookupFunction<Int32 Function(Int32, Pointer<Int64>), int Function(int, Pointer<Int64>)>('clock_gettime');
}();

final int Function(int who, Pointer<Int64> usage) _getrusage = DynamicLibrary.process()
    .lookupFunction<Int32 Function(Int32, Pointer<Int64>), int Function(int, Pointer<Int64>)>('getrusage');

/// CPU time of the isolate's thread, which runs the tests, so a test that
/// waits in real time shows less of it than its wall time.
int? _threadCpuMicros() {
  final clockGettime = _clockGettime;
  if (clockGettime == null) {
    return null;
  }
  // CLOCK_THREAD_CPUTIME_ID, a timespec of seconds and nanoseconds.
  clockGettime(Platform.isMacOS ? 16 : 3, _cpuTimeBuffer);
  return _cpuTimeBuffer[0] * 1000000 + _cpuTimeBuffer[1] ~/ 1000;
}

/// CPU time of the whole process so far, all threads, for `HOTTEST_PROFILE`.
int _processCpuMicros() {
  // RUSAGE_SELF. User and system time come first, as timevals of 64 bit
  // seconds and microseconds that take 32 bits on macOS.
  _getrusage(0, _cpuTimeBuffer);
  final buffer = _cpuTimeBuffer;
  return buffer[0] * 1000000 + (buffer[1] & 0xFFFFFFFF) + buffer[2] * 1000000 + (buffer[3] & 0xFFFFFFFF);
}
