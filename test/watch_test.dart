import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:turbodart/turbodart.dart';

import 'fixture.dart';

/// Why the tests that stop a running watch are skipped on Windows.
final Object _skip = Platform.isWindows
    ? 'Dart can\'t send SIGINT on Windows.'
    : false;

void main() {
  test('lists tasks when none is given, and has its own options', () async {
    final fixture = standardWorkspace(tasks: '    build: echo building\n');
    final (code, out) = await fixture.run(['watch']);
    expect(code, 0, reason: out);
    expect(out, contains('build'));
    final (helpCode, help) = await fixture.run(['watch', '--help']);
    expect(helpCode, 0);
    expect(help, contains('--experimental-write-cache'));
  });

  test('rejects git ranges in filters', () async {
    final fixture = standardWorkspace(tasks: '    build: echo building\n');
    final (code, out) = await fixture.run(['watch', 'build', '-F', '[main]']);
    expect(code, 64);
    expect(out, contains('git ranges'));
  });

  test('nothing can depend on a persistent task', () {
    final ws = standardWorkspace(
      tasks: '''
    serve:
      run: echo serve
      persistent: true
    e2e:
      run: echo e2e
      dependsOn: [serve]
''',
    ).load();
    expect(
      () => TaskGraph.build(ws, packages: ws.packages, tasks: ['e2e']),
      throwsA(isA<ConfigException>()),
    );
  });

  test('persistent tasks aren\'t cached or limited by concurrency', () async {
    final fixture = standardWorkspace(
      tasks: '''
    dev:
      run: echo serving
      persistent: true
      cache: true
''',
    );
    expect(fixture.load().taskFor(fixture.load().root, 'dev')!.cache, isFalse);
    final (code, out) = await fixture.run(['dev', '--concurrency=1']);
    expect(code, 0, reason: out);
    expect('serving'.allMatches(out), hasLength(5));
  });

  test('reruns what a change affects, in dependency order', () async {
    final fixture = standardWorkspace(
      tasks: '''
    build:
      run: echo built
      dependsOn: [^build]
    "//#build": false
''',
    );
    final watch = await _Watch.start(fixture, [
      'build',
      '-F',
      'app',
      '-F',
      'tool',
    ]);
    await watch.until('app:build: built');
    await watch.until('tool:build: built');
    await watch.until('Tasks:');

    var offset = watch.output.length;
    fixture.write('packages/app/CHANGELOG.md', 'new package file');
    await watch.until('Tasks:', from: offset);
    expect(watch.built(from: offset), ['app']);

    offset = watch.output.length;
    fixture.delete('packages/util/lib/util.dart');
    await watch.until('Tasks:', from: offset);
    final built = watch.built(from: offset);
    expect(built.take(2), ['util', 'core']);
    expect(built.skip(2), unorderedEquals(['app', 'tool']));
    expect(await watch.stop(), 0);
  }, skip: _skip);

  test('runs skipped dependents once a failure is fixed', () async {
    final fixture = standardWorkspace(
      tasks: '''
    build:
      dependsOn: [^build]
      run: 'echo built; test ! -f lib/broken'
''',
    );
    final watch = await _Watch.start(fixture, ['app#build']);
    await watch.until('app:build: built');

    var offset = watch.output.length;
    fixture.write('packages/util/lib/broken', 'broken');
    await watch.until('Failed:', from: offset);
    expect(watch.built(from: offset), ['util']);

    offset = watch.output.length;
    fixture.delete('packages/util/lib/broken');
    await watch.until('app:build: built', from: offset);
    expect(watch.built(from: offset), ['util', 'core', 'app']);
  }, skip: _skip);

  test('restarts a task that\'s still running when its files change', () async {
    final fixture = Fixture.create({
      'pubspec.yaml': pubspec(
        'root',
        member: false,
        turbodart: '''
  tasks:
    slow: 'echo started-\$(cat lib/value); sleep 5; echo finished-\$(cat lib/value)'
''',
      ),
      'lib/value': '1',
    });
    final watch = await _Watch.start(fixture, ['slow']);
    await watch.until('started-1');
    fixture.write('lib/value', '2');
    await watch.until('finished-2');
    expect(watch.output, contains('started-2'));
    expect(watch.output, isNot(contains('finished-1')));
    expect(watch.output, isNot(contains('exited')));
  }, skip: _skip);

  test('restarts interruptible persistent tasks, and stops them all', () async {
    final fixture = Fixture.create({
      'pubspec.yaml': pubspec(
        'root',
        member: false,
        turbodart: '''
  tasks:
    server:
      persistent: true
      run: 'sleep 120 & echo SERVER-\$!; wait'
    dev:
      persistent: true
      interruptible: true
      run: 'sleep 120 & echo DEV-\$!; wait'
''',
      ),
      'lib/main.dart': 'initial',
    });
    final watch = await _Watch.start(fixture, ['server', 'dev']);
    await watch.until('SERVER-');
    await watch.until('DEV-');
    final offset = watch.output.length;
    fixture.write('lib/main.dart', 'updated');
    await watch.until('DEV-', from: offset);
    expect(await watch.stop(), 0);

    final pids = RegExp(r'(?:SERVER|DEV)-(\d+)').allMatches(watch.output);
    expect(pids, hasLength(3), reason: watch.output);
    for (final match in pids) {
      final result = await Process.run('ps', ['-p', match[1]!, '-o', 'stat=']);
      final state = (result.stdout as String).trim();
      expect(
        state.isEmpty || state.startsWith('Z'),
        isTrue,
        reason: 'PID ${match[1]} is still running',
      );
    }
  }, skip: _skip);

  test('ignores outputs, and reloads when a pubspec changes', () async {
    String root(String command) => pubspec(
      'root',
      member: false,
      turbodart:
          '''
  tasks:
    gen:
      run: '$command; date +%s%N > lib/out.g'
      outputs: [lib/out.g]
''',
    );
    final fixture = Fixture.create({
      'pubspec.yaml': root('echo first'),
      'lib/main.dart': 'initial',
    });
    final watch = await _Watch.start(fixture, ['gen']);
    await watch.until('Tasks:');
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(watch.output, isNot(contains('Files changed')));

    fixture.write('pubspec.yaml', root('echo second'));
    await watch.until('root:gen: second');
    expect(watch.output, contains('Workspace changed'));
  }, skip: _skip);

  test('only uses the cache with --experimental-write-cache', () async {
    final fixture = standardWorkspace(tasks: '    build: echo built\n');
    final cache = Directory(fixture.path('packages/app/.turbodart/cache'));

    var watch = await _Watch.start(fixture, ['app#build']);
    await watch.until('Tasks:');
    expect(await watch.stop(), 0);
    expect(cache.existsSync(), isFalse);

    for (final status in ['cache miss', 'cache hit']) {
      watch = await _Watch.start(fixture, [
        'app#build',
        '--experimental-write-cache',
      ]);
      await watch.until('Tasks:');
      expect(watch.output, contains(status));
      expect(await watch.stop(), 0);
    }
    expect(cache.existsSync(), isTrue);
  }, skip: _skip);

  test('watchUsingTaskInputs follows each task\'s inputs', () async {
    final fixture = standardWorkspace(
      tasks: '''
    docs:
      run: echo built
      inputs: [README.md]
      hashDependencies: false
    code:
      run: echo built
      inputs: [lib/**]
''',
    );
    fixture.write(
      'pubspec.yaml',
      '${fixture.read('pubspec.yaml')}'
          '  futureFlags:\n    watchUsingTaskInputs: true\n',
    );
    final watch = await _Watch.start(fixture, ['app#docs', 'app#code']);
    await watch.until('Tasks:');

    var offset = watch.output.length;
    fixture.write('packages/app/README.md', 'docs');
    await watch.until('Tasks:', from: offset);
    expect(watch.output.substring(offset), contains('app:docs: built'));
    expect(watch.output.substring(offset), isNot(contains('app:code:')));

    // A dependency's sources are inputs with hashDependencies.
    offset = watch.output.length;
    fixture.write('packages/util/lib/util.dart', 'const util = 2;\n');
    await watch.until('Tasks:', from: offset);
    expect(watch.output.substring(offset), contains('app:code: built'));
    expect(watch.output.substring(offset), isNot(contains('app:docs:')));
  }, skip: _skip);
}

/// A `turbodart watch` process.
class _Watch {
  _Watch._(this._process) {
    _done = Future.wait([
      for (final stream in [_process.stdout, _process.stderr])
        stream.transform(utf8.decoder).forEach(_output.write),
    ]);
  }

  final Process _process;
  final _output = StringBuffer();
  late final Future<void> _done;
  Future<int>? _exit;

  String get output => _output.toString();

  static Future<_Watch> start(Fixture fixture, List<String> args) async {
    final watch = _Watch._(
      await Process.start(Platform.resolvedExecutable, [
        '--packages=${p.absolute('.dart_tool', 'package_config.json')}',
        p.absolute('bin', 'turbodart.dart'),
        '--cwd',
        fixture.dir,
        '--no-color',
        'watch',
        ...args,
      ]),
    );
    addTearDown(watch.stop);
    return watch;
  }

  /// The packages whose `build` printed `built` since [from], in order.
  List<String> built({int from = 0}) => [
    for (final match in RegExp(
      r'^(\w+):build: built$',
      multiLine: true,
    ).allMatches(output.substring(from)))
      match[1]!,
  ];

  Future<void> until(String text, {int from = 0}) async {
    final elapsed = Stopwatch()..start();
    while (!output.substring(from).contains(text) &&
        elapsed.elapsed.inSeconds < 20) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(output.substring(from), contains(text));
  }

  Future<int> stop() => _exit ??= () async {
    _process.kill(ProcessSignal.sigint);
    try {
      final code = await _process.exitCode.timeout(const Duration(seconds: 10));
      await _done.timeout(const Duration(seconds: 10));
      return code;
    } on TimeoutException {
      _process.kill(ProcessSignal.sigkill);
      fail('watch didn\'t stop on SIGINT.\n$output');
    }
  }();
}
