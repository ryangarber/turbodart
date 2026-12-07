import 'dart:async';
import 'dart:io';

import 'package:collection/collection.dart';
import 'package:glob/glob.dart';
import 'package:path/path.dart' as p;
import 'package:watcher/watcher.dart';

import 'config.dart';
import 'console.dart';
import 'errors.dart';
import 'files.dart';
import 'hasher.dart';
import 'process_scope.dart';
import 'runner.dart';
import 'task_graph.dart';
import 'workspace.dart';

/// How long files must be quiet before a change is acted on, and the longest
/// to wait for that.
const _settle = Duration(milliseconds: 100);
const _maxSettles = 10;

/// Directories whose changes never matter.
const _ignoredDirs = {'.git', '.dart_tool', '.turbodart'};

/// Runs [graph], then runs affected tasks again after files change, until
/// interrupted. [reload] rereads the workspace after a pubspec changes.
Future<int> watchTasks(
  Workspace workspace,
  TaskGraph graph, {
  required (Workspace, TaskGraph) Function() reload,
  required RunOptions options,
  required Console console,
  required void Function(RunSummary) report,
}) async {
  final processes = ProcessScope();
  final previous = <TaskNode, TaskResult>{};
  final subscriptions = <StreamSubscription<Object>>[];
  var queued = graph.nodes.toSet();
  Future<void>? running;
  var changed = false;
  var stopped = false;
  var exitCode = 0;
  var wake = Completer<void>();

  void notify() {
    if (!wake.isCompleted) wake.complete();
  }

  void stop() {
    stopped = true;
    unawaited(processes.close());
    notify();
  }

  void fail(Object error) {
    console.err.writeln('${console.red('error')} $error');
    exitCode = 1;
    stop();
  }

  void startRun() {
    // Include what an earlier failure or change kept from running.
    final targets = {
      ...queued,
      for (final node in graph.nodes)
        if (previous[node]?.status == TaskStatus.skipped) node,
    };
    queued = {};
    final runner = Runner(workspace, graph, console: console, options: options);
    running = runner
        .run(targets: targets, previous: previous, processes: processes)
        .then((summary) {
          final interrupted =
              processes.closed ||
              summary.results.any((r) => processes.cancelled.contains(r.node));
          if (!interrupted && summary.results.isNotEmpty) report(summary);
        })
        .catchError(fail)
        .whenComplete(() {
          running = null;
          notify();
        });
  }

  try {
    subscriptions.add(ProcessSignal.sigint.watch().listen((_) => stop()));
    if (!Platform.isWindows) {
      subscriptions.add(ProcessSignal.sigterm.watch().listen((_) => stop()));
    }

    final root = workspace.rootDir;
    final watcher = DirectoryWatcher(root);
    subscriptions.add(
      watcher.events.listen((event) {
        final parts = p.split(p.relative(event.path, from: root));
        if (parts.any(_ignoredDirs.contains)) return;
        changed = true;
        notify();
      }, onError: fail),
    );
    await Future.any([watcher.ready, wake.future]);

    var files = _WatchFiles(workspace, graph);
    var baseline = await files.snapshot();
    console.out.writeln('Watching for changes. Press Ctrl+C to stop.');

    while (!stopped) {
      if (!changed) {
        if (running == null && queued.isNotEmpty) startRun();
        await wake.future;
        wake = Completer<void>();
        continue;
      }

      for (var i = 0; i < _maxSettles && changed; i++) {
        changed = false;
        await Future<void>.delayed(_settle);
      }
      changed = false;
      final current = await files.snapshot();
      if (stopped) break;
      final paths = _changedKeys(baseline.files, current.files);

      if (paths.any((path) => p.basename(path) == 'pubspec.yaml')) {
        try {
          final (newWorkspace, newGraph) = reload();
          console.out.writeln('Workspace changed. Reloading tasks.');
          await processes.stop(graph.nodes);
          await running;
          workspace = newWorkspace;
          graph = newGraph;
          previous.clear();
          queued = graph.nodes.toSet();
          files = _WatchFiles(workspace, graph);
          baseline = await files.snapshot();
        } on TurbodartException catch (error) {
          console.err.writeln('${console.red('error')} ${error.message}');
          baseline = current;
        }
        continue;
      }

      final affected = _affected(workspace, graph, baseline, current, paths);
      baseline = current;
      affected.removeWhere(
        (node) =>
            node.def.persistent &&
            !node.def.interruptible &&
            processes.started(node),
      );
      if (affected.isEmpty) continue;
      console.out.writeln('Files changed. Rerunning affected tasks.');
      await processes.stop(affected);
      queued.addAll(affected);
    }
    return exitCode;
  } finally {
    await processes.close();
    await running;
    await Future.wait(subscriptions.map((s) => s.cancel()));
  }
}

/// The tasks to run again after the change from [before] to [after], in which
/// [paths] differ: those it touches, and everything depending on them.
Set<TaskNode> _affected(
  Workspace workspace,
  TaskGraph graph,
  _Snapshot before,
  _Snapshot after,
  Set<String> paths,
) {
  const equality = MapEquality<String, String>();
  final global = !equality.equals(before.global, after.global);
  final packages = {for (final path in paths) workspace.owner(path)};
  final affected = <TaskNode>{};
  // The graph is in dependency order, so dependents come after.
  for (final node in graph.nodes) {
    final touched = workspace.config.watchUsingTaskInputs
        ? !equality.equals(before.inputs[node], after.inputs[node]) ||
              node.def.hashDependencies &&
                  paths.any(
                    (path) => _isDependencySource(workspace, node, path),
                  )
        : packages.contains(node.package) ||
              workspace
                  .transitiveDependencies(node.package)
                  .any(packages.contains);
    if (global || touched || node.dependencies.any(affected.contains)) {
      affected.add(node);
    }
  }
  return affected;
}

/// Whether [path] is part of what [node]'s package sees of a dependency.
bool _isDependencySource(Workspace workspace, TaskNode node, String path) {
  final owner = workspace.owner(path);
  if (!workspace.transitiveDependencies(node.package).contains(owner)) {
    return false;
  }
  final relative = p.split(p.relative(path, from: owner.dir)).join('/');
  return dependencyInputs.any(
    (pattern) => Glob(pattern, context: p.posix).matches(relative),
  );
}

Set<String> _changedKeys(
  Map<String, String> before,
  Map<String, String> after,
) => {
  for (final key in {...before.keys, ...after.keys})
    if (before[key] != after[key]) key,
};

class _Snapshot {
  _Snapshot(this.files, this.global, this.inputs);

  /// Hashes of the files that aren't ignored or outputs, by absolute path.
  final Map<String, String> files;

  /// Hashes of the `globalInputs`.
  final Map<String, String> global;

  /// With `watchUsingTaskInputs`, hashes of what each task reads.
  final Map<TaskNode, Map<String, String>> inputs;
}

/// Reads the state of the files watch compares. Comparing contents, rather
/// than trusting events, keeps rewrites of the same bytes from rerunning.
class _WatchFiles {
  _WatchFiles(this.workspace, this.graph);

  final Workspace workspace;
  final TaskGraph graph;

  var _inputs = <TaskNode, Map<String, String>>{};

  /// The files git doesn't ignore, or without git, all of them.
  Future<List<String>> _list() async {
    try {
      final result = await Process.run('git', [
        'ls-files',
        '-z',
        '--cached',
        '--others',
        '--exclude-standard',
      ], workingDirectory: workspace.rootDir);
      if (result.exitCode == 0) {
        return (result.stdout as String)
            .split('\x00')
            .where((path) => path.isNotEmpty)
            .toList();
      }
    } on ProcessException {
      // Git isn't installed.
    }
    return walk(workspace.rootDir, '', null).toList();
  }

  Future<_Snapshot> snapshot() async {
    final root = workspace.rootDir;
    final listed = await _list();
    // A new hasher each time: its cache trusts modification times, which
    // can miss quick successive edits.
    final hasher = TaskHasher(workspace);
    final outputs = {
      for (final node in graph.nodes)
        for (final path in matchFiles(
          node.package.dir,
          node.def.outputs,
          skipDir: (dir) => workspace.isNestedPackage(node.package, dir),
          where: '${node.id} outputs',
        ))
          p.joinAll([node.package.dir, ...path.split('/')]),
    };

    void record(Map<String, String> into, String relative) {
      final path = p.joinAll([root, ...relative.split('/')]);
      if (outputs.contains(path) || !FileSystemEntity.isFileSync(path)) return;
      try {
        into[path] = hasher.fileHash(path);
      } on FileSystemException {
        // The file can disappear during an atomic save.
      }
    }

    final files = <String, String>{};
    for (final path in listed) {
      if (!path.split('/').any(_ignoredDirs.contains)) record(files, path);
    }
    // Manifests of workspace packages count even if ignored.
    for (final package in workspace.packages) {
      record(files, p.posix.join(package.path, 'pubspec.yaml'));
    }
    final global = <String, String>{};
    for (final path in matchFiles(
      root,
      workspace.config.globalInputs,
      where: 'globalInputs',
    )) {
      record(global, path);
    }

    final inputs = <TaskNode, Map<String, String>>{};
    if (workspace.config.watchUsingTaskInputs) {
      for (final node in graph.nodes) {
        try {
          // Another task writing its outputs isn't an edit.
          inputs[node] = hasher.inputHashes(node.package, node.def)
            ..removeWhere(
              (path, _) => outputs.contains(
                p.normalize(
                  path.startsWith(rootInputPrefix)
                      ? p.join(root, path.substring(rootInputPrefix.length))
                      : p.join(node.package.dir, path),
                ),
              ),
            );
        } on FileSystemException {
          // Retry after the save that's replacing a file.
          if (_inputs[node] case final prior?) inputs[node] = prior;
        }
      }
      _inputs = inputs;
    }
    return _Snapshot(files, global, inputs);
  }
}
