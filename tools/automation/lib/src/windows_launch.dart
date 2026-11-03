import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'host.dart';
import 'native_tools.dart';
import 'protocol.dart';
import 'windows.dart';

final _binaryName = RegExp(
  r'^\s*set\s*\(\s*BINARY_NAME\s+"?([^"\s)]+)"?\s*\)',
  multiLine: true,
);

/// The one executable `launch` may start: this project's own build output.
/// Nothing else on the machine is searched or accepted.
String resolveProjectExecutable(String project, {String buildMode = 'debug'}) {
  if (!p.isAbsolute(project)) {
    throw AutomationError(
      'invalid_project',
      'project must be the absolute path of the workspace Flutter project',
      {'project': project},
    );
  }
  final root = p.normalize(project);
  final directory = switch (buildMode) {
    'debug' => 'Debug',
    'profile' => 'Profile',
    _ => throw AutomationError(
      'invalid_argument',
      'buildMode must be debug or profile',
    ),
  };
  final cmake = File(p.join(root, 'windows', 'CMakeLists.txt'));
  if (!cmake.existsSync()) {
    throw AutomationError(
      'invalid_project',
      'Not a Flutter project with a Windows runner',
      {'expected': cmake.path},
    );
  }
  final name = _binaryName.firstMatch(cmake.readAsStringSync())?[1];
  if (name == null ||
      name == '.' ||
      name == '..' ||
      RegExp(r'[\\/:$]').hasMatch(name)) {
    throw AutomationError(
      'invalid_project',
      'windows/CMakeLists.txt does not set a plain BINARY_NAME',
      {'path': cmake.path, 'binaryName': name},
    );
  }
  final expected = p.join(
    root,
    'build',
    'windows',
    'x64',
    'runner',
    directory,
    '$name.exe',
  );
  final file = File(expected);
  if (!file.existsSync()) {
    throw AutomationError(
      'app_not_built',
      'Build this project first: call automation_build with the same project',
      {'expected': expected, 'project': root},
    );
  }
  final realRoot = Directory(root).resolveSymbolicLinksSync();
  final real = file.resolveSymbolicLinksSync();
  if (!p.isWithin(realRoot, real)) {
    throw AutomationError(
      'project_escape',
      'The resolved executable lies outside the project',
      {'expected': expected, 'resolved': real, 'project': root},
    );
  }
  return expected;
}

final _vmServiceLine = RegExp(
  r'The Dart VM service is listening on (http://\S+)',
);

/// The launcher's result line, or null for ordinary app output.
Json? launchResultLine(String line) {
  final text = line.trim();
  if (!text.startsWith('{"windowCaptureLaunch":')) return null;
  return decodeObject(text);
}

/// The launcher's first line, written right after the process is created.
Json? launchStartedLine(String line) {
  final text = line.trim();
  if (!text.startsWith('{"windowCaptureLaunchStarted":')) return null;
  return decodeObject(text);
}

String? vmServiceUri(String line) => _vmServiceLine.firstMatch(line)?[1];

/// The session's controller for a launched app. It only attaches.
List<String> launchAttachArguments(String vmUri, String entrypoint) => [
  'attach',
  '--machine',
  '--debug-uri',
  vmUri,
  '-d',
  'windows',
  '-t',
  entrypoint,
];

/// Starts one process through the helper's `--launch`. After a failure,
/// [identity] names the instance this launch started, if any, for rollback.
class WindowsLauncher {
  WindowsLauncher(this.host, this.tools, {WindowsApi? api})
    : api = api ?? WindowsApi();
  final Host host;
  final Toolchain tools;
  final WindowsApi api;
  Json? observations;
  WindowsIdentity? identity;
  String? vmUri;

  Future<void> launch(
    String executable,
    List<String> arguments,
    File log,
    Cancellation cancellation, {
    Duration vmWait = const Duration(seconds: 10),
    Duration resultWait = const Duration(seconds: 75),
  }) async {
    final helper = await tools.helper(host, cancellation: cancellation);
    await log.parent.create(recursive: true);
    final sink = log.openWrite();
    final process = await host.start(helper, [
      '--launch',
      executable,
      '--',
      ...arguments,
    ], directory: p.dirname(executable));
    final result = Completer<Json>();
    final started = Completer<void>();
    final vm = Completer<String>();
    final errors = <String>[];
    void observe(String line, {bool error = false}) {
      Json? value;
      try {
        final first = launchStartedLine(line);
        if (first != null) {
          _adoptIdentity(first);
          if (!started.isCompleted) started.complete();
          return;
        }
        value = launchResultLine(line);
      } on Object {
        value = null;
      }
      if (value != null) {
        if (!result.isCompleted) result.complete(value);
        return;
      }
      sink.writeln(line);
      if (error) errors.add(line);
      final uri = vmServiceUri(line);
      if (uri != null && !vm.isCompleted) vm.complete(uri);
    }

    // The app inherits these pipes, so they stay open after the launcher exits.
    // Keep draining them for the app's whole life, or it blocks on its output.
    Stream<String> lines(Stream<List<int>> source) => source
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter());
    final drained = Future.wait([
      lines(process.stdout).forEach(observe),
      lines(process.stderr).forEach((line) => observe(line, error: true)),
    ]);
    unawaited(
      drained.catchError((Object e) => <void>[]).then((_) => sink.close()),
    );
    unawaited(
      process.exitCode.then((code) async {
        // The result line may still be in the pipe when the launcher exits.
        await Future<void>.delayed(const Duration(seconds: 2));
        if (!result.isCompleted) {
          result.completeError(
            AutomationError(
              'launch_failed',
              'window_capture --launch exited $code without a result',
              {'stderr': errors.join('\n')},
            ),
          );
        }
      }),
    );
    final Json value;
    try {
      value = await cancellation.wait(result.future.timeout(resultWait));
    } on TimeoutException {
      await host.terminate(process);
      throw AutomationError(
        'launch_failed',
        'window_capture --launch gave no result in time',
        {'log': log.path},
      );
    } on AutomationError catch (error) {
      if (error.code == 'cancelled') {
        // Its first line names the process, for rollback of exactly that one.
        try {
          await started.future.timeout(const Duration(seconds: 5));
        } on TimeoutException {
          // Not started yet, or no longer reporting: nothing is known to end.
        }
        await host.terminate(process);
      }
      rethrow;
    }
    _adopt(value);
    if (value['launched'] != true) {
      throw AutomationError(
        'launch_failed',
        'The executable could not be started',
        {'win32Error': value['win32Error']},
      );
    }
    if (value['childExited'] == true) {
      throw AutomationError(
        'launch_failed',
        'The app exited ${value['childExitCode']} before showing a window',
        {'log': log.path},
      );
    }
    if (value['timedOut'] == true) {
      throw AutomationError(
        'launch_window_timeout',
        'The app did not show a window in time',
        {'log': log.path},
      );
    }
    if (identity == null) {
      throw const AutomationError(
        'target_unavailable',
        'The launched process exited or cannot be inspected',
      );
    }
    try {
      vmUri = await cancellation.wait(vm.future.timeout(vmWait));
    } on TimeoutException {
      throw AutomationError(
        'no_vm_service',
        'The app printed no VM service address. Release builds have none; '
            'build Debug with automation_build',
        {'log': log.path},
      );
    }
  }

  void _adopt(Json value) {
    observations = value;
    if (value['launched'] == true) {
      _adoptIdentity(value);
    }
  }

  void _adoptIdentity(Json value) {
    final pid = value['pid'], created = value['created'];
    if (pid is! int || created is! int) return;
    final current = api.identity(pid);
    identity = current?.created == created ? current : null;
  }

  /// Ends only the verified instance this launch started.
  Future<void> rollback() async {
    final expected = identity;
    if (expected != null && expected.same(api.identity(expected.pid))) {
      api.terminate(expected);
      await until(
        () async => !expected.same(api.identity(expected.pid)),
        (gone) => gone,
        timeout: const Duration(seconds: 5),
        description: 'launched instance exit',
      );
    }
  }
}

/// The validation rule: a run stops further launches when the app took the
/// foreground and it was not given back, or when no user input can explain it.
bool launchRequiresStop(Json observations) =>
    observations['foregroundTaken'] == true &&
    (observations['foregroundRestored'] != true ||
        observations['userInputDuringLaunch'] == false);

/// What the launch result shows beside the session, so nobody has to look for
/// it in state. An observation, never a capture failure.
Json launchSummary(Json observations) => {
  for (final key in const [
    'lockTaken',
    'lockEverHeld',
    'foregroundTaken',
    'foregroundRestored',
    'foregroundRestoreFailed',
    'foregroundUserCaused',
    'foregroundUserCause',
    'userInputDuringLaunch',
    'userInputBeforeForegroundMs',
    'belowForeground',
    'windowFoundMs',
    'visibleWindowsAbove',
  ])
    key: observations[key],
  // Only a stated cause supports leaving this out.
  if (observations['foregroundTaken'] == true &&
      (observations['foregroundUserCaused'] != true ||
          observations['foregroundUserCause'] is! String))
    'foregroundNotice':
        'The app took the foreground during launch. Tell the user and report '
        'a bug in flutter-ui-automation with these fields, including '
        'userInputDuringLaunch and userInputBeforeForegroundMs, and the '
        'runner\'s show call. Do not relaunch or try another launch method.',
};
