import 'dart:async';
import 'dart:io';

import 'task_graph.dart';

/// Owns the processes started by a watch session across successive runs.
class ProcessScope {
  final _tasks = <TaskNode, TaskProcess>{};
  bool closed = false;

  /// Tasks stopped since the current run began, which it mustn't start.
  final cancelled = <TaskNode>{};

  /// Whether [node] is running.
  bool started(TaskNode node) => _tasks.containsKey(node);

  TaskProcess start(TaskNode node) => _tasks[node] = TaskProcess();

  void finished(TaskNode node, TaskProcess task) {
    if (identical(_tasks[node], task)) _tasks.remove(node);
  }

  Future<void> stop(Iterable<TaskNode> nodes) async {
    final stopping = nodes.toList();
    cancelled.addAll(stopping);
    await Future.wait([
      for (final node in stopping)
        if (_tasks.remove(node) case final task?) task.stop(),
    ]);
  }

  Future<void> close() {
    closed = true;
    return stop(_tasks.keys);
  }
}

/// Cancels all commands in a task, including one still being spawned.
class TaskProcess {
  Process? process;
  late Future<void> done;
  bool stopped = false;
  Future<void>? _termination;

  Future<void> attach(Process child) async {
    process = child;
    if (stopped) await _terminate();
  }

  void detach() {
    process = null;
    _termination = null;
  }

  Future<void> stop() async {
    stopped = true;
    await _terminate();
    await done;
  }

  Future<void> _terminate() async {
    if (process case final child?) {
      await (_termination ??= _killTree(child));
    }
  }
}

Future<void> _killTree(Process process) async {
  if (Platform.isWindows) {
    try {
      await Process.run('taskkill.exe', ['/pid', '${process.pid}', '/t', '/f']);
    } on ProcessException {
      // Fall back to killing the shell directly.
    }
    process.kill();
    return;
  }

  // Shell commands can have descendants holding the output pipes open.
  // Collect their PIDs before terminating the shell.
  final children = <int, List<int>>{};
  try {
    final result = await Process.run('ps', ['-axo', 'pid=,ppid=']);
    for (final line in (result.stdout as String).split('\n')) {
      final fields = line.trim().split(RegExp(r'\s+'));
      if (fields.length != 2) continue;
      final pid = int.tryParse(fields.first);
      final parent = int.tryParse(fields.last);
      if (pid != null && parent != null) {
        (children[parent] ??= []).add(pid);
      }
    }
  } on ProcessException {
    // The shell can still be terminated if ps is unavailable.
  }
  final descendants = <int>[];
  void collect(int pid) {
    for (final child in children[pid] ?? const <int>[]) {
      descendants.add(child);
      collect(child);
    }
  }

  collect(process.pid);
  process.kill(ProcessSignal.sigstop);
  for (final pid in descendants) {
    Process.killPid(pid, ProcessSignal.sigstop);
  }
  for (final pid in descendants.reversed) {
    Process.killPid(pid, ProcessSignal.sigkill);
  }
  process.kill(ProcessSignal.sigkill);
}
