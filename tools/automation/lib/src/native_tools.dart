import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'host.dart';
import 'protocol.dart';

/// One build step of a native tool.
class BuildStep {
  const BuildStep(this.executable, this.arguments);
  final String executable;
  final List<String> arguments;
}

/// A native tool built from `tools/<name>`. A caller either gets a tool built
/// from the current sources or a structured failure, never another approach.
class NativeTool {
  const NativeTool({
    required this.name,
    required this.variable,
    required this.explicit,
    required this.sources,
    required this.candidates,
    required this.stagedOutput,
    required this.publishedOutput,
    required this.steps,
    this.prepare,
    String? publishedExecutable,
  }) : publishedExecutable = publishedExecutable ?? publishedOutput;
  final String name, variable, sources;
  final String? explicit;
  final List<String> candidates;

  /// Where the build writes, and where a finished build is published. Staging
  /// keeps an interrupted build away from every path a later lookup accepts.
  /// Either may be a directory, such as a macOS bundle.
  final String stagedOutput, publishedOutput, publishedExecutable;
  final List<BuildStep> Function() steps;
  final Future<void> Function()? prepare;

  String get buildDirectory => p.join(sources, 'build');
  String get stagingDirectory => p.join(buildDirectory, 'staging');
  String get log => p.join(buildDirectory, '$name-build.log');
  String get lock => p.join(buildDirectory, '$name-build.lock');
}

class NativeToolStatus {
  const NativeToolStatus(this.state, this.path);

  /// `ready`, `explicit`, `explicit_missing`, `missing` or `stale`.
  final String state;
  final String? path;
  bool get usable => state == 'ready' || state == 'explicit';
  Json toJson() => {'state': state, 'path': path};
}

/// Read-only lookup: never builds, so `automation_environment` can report it.
NativeToolStatus nativeToolStatus(NativeTool tool) {
  final explicit = tool.explicit;
  if (explicit != null && explicit.isNotEmpty) {
    final file = File(explicit);
    return file.existsSync()
        ? NativeToolStatus('explicit', file.absolute.path)
        : NativeToolStatus('explicit_missing', explicit);
  }
  final newest = _newestSource(tool.sources);
  String? stale;
  for (final candidate in tool.candidates) {
    final file = File(candidate);
    if (!file.existsSync()) continue;
    if (newest == null || !file.lastModifiedSync().isBefore(newest)) {
      return NativeToolStatus('ready', file.absolute.path);
    }
    stale ??= file.absolute.path;
  }
  return NativeToolStatus(stale == null ? 'missing' : 'stale', stale);
}

DateTime? _newestSource(String directory) {
  final root = Directory(directory);
  if (!root.existsSync()) return null;
  DateTime? newest;
  for (final entry in root.listSync(followLinks: false).whereType<File>()) {
    final modified = entry.lastModifiedSync();
    if (newest == null || modified.isAfter(newest)) newest = modified;
  }
  return newest;
}

final _building = <String, Future<String>>{};

/// Returns a tool built from the current sources, building it when it is
/// missing or older than them. An explicit override is used as given.
Future<String> ensureNativeTool(
  Host host,
  NativeTool tool, {
  Cancellation? cancellation,
}) async {
  while (true) {
    cancellation?.check();
    final status = nativeToolStatus(tool);
    if (status.usable) return status.path!;
    if (status.state == 'explicit_missing') {
      throw AutomationError(
        'missing_prerequisite',
        '${tool.variable} points to a missing ${tool.name} executable',
        {'environmentVariable': tool.variable, 'path': status.path},
      );
    }
    if (_newestSource(tool.sources) == null) {
      throw AutomationError(
        'missing_prerequisite',
        '${tool.name} is missing and its sources are not in this checkout; set ${tool.variable}',
        {'environmentVariable': tool.variable, 'sources': tool.sources},
      );
    }
    final key = p.normalize(tool.sources);
    final running = _building[key];
    if (running == null) {
      final build = _buildLocked(host, tool, cancellation);
      _building[key] = build;
      try {
        return await build;
      } finally {
        _building.remove(key);
      }
    }
    try {
      final built = await (cancellation?.wait(running) ?? running);
      return built;
    } on AutomationError catch (error) {
      // Another caller's cancellation is not this caller's result.
      if (error.code != 'cancelled' || (cancellation?.cancelled ?? false)) {
        rethrow;
      }
    }
  }
}

/// How long a build waits for another process's build to finish.
Duration nativeToolLockWait = const Duration(minutes: 15);

Future<String> _buildLocked(
  Host host,
  NativeTool tool,
  Cancellation? cancellation,
) async {
  Never lockFailed(Object error) => throw AutomationError(
    'native_tool_build_failed',
    '${tool.name} could not take its build lock: $error',
    {'tool': tool.name, 'log': tool.log},
  );
  final RandomAccessFile lock;
  try {
    await Directory(tool.buildDirectory).create(recursive: true);
    lock = await File(tool.lock).open(mode: FileMode.append);
  } on FileSystemException catch (error) {
    lockFailed(error);
  }
  try {
    // The OS releases this lock with the process, so a crash cannot wedge it.
    try {
      await until(
        () async {
          try {
            await lock.lock(FileLock.exclusive);
            return true;
          } on FileSystemException {
            return false;
          }
        },
        (held) => held,
        timeout: nativeToolLockWait,
        cancellation: cancellation,
        description: '${tool.name} build by another process',
      );
    } on AutomationError catch (error) {
      if (error.code != 'timeout') rethrow;
      lockFailed(error);
    }
    // Another process may have finished while this one waited.
    final status = nativeToolStatus(tool);
    if (status.usable) return status.path!;
    await _build(host, tool, cancellation);
    return tool.publishedExecutable;
  } finally {
    await lock.close();
  }
}

Future<void> _build(
  Host host,
  NativeTool tool,
  Cancellation? cancellation,
) async {
  final log = StringBuffer();
  Never failed(String message) {
    File(tool.log).writeAsStringSync(log.toString());
    throw AutomationError('native_tool_build_failed', message, {
      'tool': tool.name,
      'log': tool.log,
    });
  }

  try {
    await tool.prepare?.call();
    for (final step in tool.steps()) {
      log.writeln('> ${step.executable} ${step.arguments.join(' ')}');
      final result = await host.runBuild(
        step.executable,
        step.arguments,
        cancellation: cancellation,
      );
      log
        ..writeln(result.text)
        ..writeln(result.error);
      if (result.code != 0) {
        failed('${tool.name} build failed; inspect its log');
      }
    }
  } on AutomationError catch (error) {
    if (error.code == 'cancelled' || error.code == 'native_tool_build_failed') {
      rethrow;
    }
    log.writeln('$error');
    failed('${tool.name} could not be built: ${error.message}');
  } on FileSystemException catch (error) {
    log.writeln('$error');
    failed('${tool.name} could not be built: ${error.message}');
  } on ProcessException catch (error) {
    log.writeln('$error');
    failed('${tool.name} could not be built: ${error.message}');
  }
  final staged = tool.stagedOutput;
  final isDirectory = Directory(staged).existsSync();
  final stagedExecutable = isDirectory ? null : File(staged);
  if (!isDirectory &&
      (!stagedExecutable!.existsSync() || stagedExecutable.lengthSync() == 0)) {
    log.writeln('The build reported success without writing $staged');
    failed('${tool.name} build wrote no executable');
  }
  // An up-to-date check can miss a changed source, and MSBuild's does under the
  // temporary directory. Success with an old output is not a build.
  final newest = _newestSource(tool.sources);
  if (stagedExecutable != null &&
      newest != null &&
      stagedExecutable.lastModifiedSync().isBefore(newest)) {
    log.writeln('$staged is older than its sources after the build');
    failed('${tool.name} build left an executable older than its sources');
  }
  try {
    await _publish(staged, tool.publishedOutput, isDirectory);
  } on FileSystemException catch (error) {
    log.writeln('$error');
    failed('${tool.name} could not be published: ${error.message}');
  }
  await File(tool.log).writeAsString(log.toString());
}

/// Publication is one rename. A running executable cannot be replaced on
/// Windows, but it can be renamed aside; its old file is removed when free.
Future<void> _publish(String staged, String target, bool isDirectory) async {
  await File(target).parent.create(recursive: true);
  final unique = '$pid.${DateTime.now().microsecondsSinceEpoch}';
  final retired = '$target.retired-$unique';
  if (isDirectory) {
    if (await Directory(target).exists()) {
      await Directory(target).rename(retired);
    }
    await Directory(staged).rename(target);
    if (await Directory(retired).exists()) {
      await Directory(retired).delete(recursive: true);
    }
    return;
  }
  final partial = '$target.partial-$unique';
  await File(staged).copy(partial);
  try {
    if (await File(target).exists()) await File(target).rename(retired);
    await File(partial).rename(target);
  } finally {
    if (await File(partial).exists()) await File(partial).delete();
  }
  final parent = Directory(p.dirname(target));
  await for (final entry in parent.list()) {
    if (entry is File && entry.path.startsWith('$target.retired-')) {
      try {
        await entry.delete();
      } on FileSystemException {
        // Still running; a later publish removes it.
      }
    }
  }
}

/// CMake from PATH or the `CMAKE` override, then the Visual Studio-bundled one.
Future<String> findCmake(
  Host host,
  Toolchain tools, {
  Cancellation? cancellation,
}) async {
  AutomationError? missing;
  try {
    return tools.program('cmake', variable: 'CMAKE');
  } on AutomationError catch (error) {
    if (tools.environment['CMAKE']?.isNotEmpty ?? false) rethrow;
    missing = error;
  }
  if (!Platform.isWindows) throw missing;
  final vswhere = p.join(
    tools.environment['ProgramFiles(x86)'] ?? r'C:\Program Files (x86)',
    'Microsoft Visual Studio',
    'Installer',
    'vswhere.exe',
  );
  if (!File(vswhere).existsSync()) throw missing;
  final result = await host.run(
    vswhere,
    [
      '-latest',
      '-products',
      '*',
      '-find',
      r'Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe',
    ],
    cancellation: cancellation,
    check: false,
  );
  final found = result.text
      .split(RegExp(r'[\r\n]+'))
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty)
      .firstOrNull;
  if (result.code != 0 || found == null || !File(found).existsSync()) {
    throw missing;
  }
  return found;
}

/// The Windows capture and launch helper.
extension WindowCaptureTool on Toolchain {
  NativeTool windowCaptureTool(String Function() cmake) {
    final sources = p.join(root, 'tools', 'window_capture');
    // No build writes here directly, so an interrupted link cannot pass for a
    // finished one; only a complete build's publication does.
    final published = p.join(
      sources,
      'build',
      'published',
      'window_capture.exe',
    );
    final staging = p.join(sources, 'build', 'staging');
    return NativeTool(
      name: 'window_capture',
      variable: 'WINDOW_CAPTURE',
      explicit: environment['WINDOW_CAPTURE'],
      sources: sources,
      candidates: [published, p.join(root, 'bin', 'window_capture.exe')],
      stagedOutput: p.join(staging, 'Release', 'window_capture.exe'),
      publishedOutput: published,
      steps: () => [
        BuildStep(cmake(), ['-S', sources, '-B', staging, '-A', 'x64']),
        BuildStep(cmake(), [
          '--build',
          staging,
          '--config',
          'Release',
          '--clean-first',
          // A build node left running could write after a cancelled build ends.
          '--',
          '-nr:false',
        ]),
      ],
    );
  }

  /// Read-only state for `automation_environment`.
  NativeToolStatus get helperStatus =>
      nativeToolStatus(windowCaptureTool(() => ''));

  /// The helper built from the current sources; builds it when necessary.
  Future<String> helper(Host host, {Cancellation? cancellation}) async {
    var tool = windowCaptureTool(() => '');
    if (nativeToolStatus(tool).usable ||
        nativeToolStatus(tool).state == 'explicit_missing' ||
        _newestSource(tool.sources) == null) {
      return ensureNativeTool(host, tool, cancellation: cancellation);
    }
    String cmake;
    try {
      cmake = await findCmake(host, this, cancellation: cancellation);
    } on AutomationError catch (error) {
      if (error.code != 'missing_prerequisite') rethrow;
      try {
        await Directory(tool.buildDirectory).create(recursive: true);
        await File(tool.log).writeAsString('$error\n');
      } on FileSystemException {
        // An unwritable log must not replace the failure being reported.
      }
      throw AutomationError(
        'native_tool_build_failed',
        'window_capture must be compiled, but CMake was not found on PATH or in Visual Studio',
        {'tool': tool.name, 'log': tool.log},
      );
    }
    tool = windowCaptureTool(() => cmake);
    return ensureNativeTool(host, tool, cancellation: cancellation);
  }
}
