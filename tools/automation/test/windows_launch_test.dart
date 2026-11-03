import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:flutter_ui_automation/src/flutter_connection.dart';
import 'package:flutter_ui_automation/src/gateway.dart';
import 'package:flutter_ui_automation/src/host.dart';
import 'package:flutter_ui_automation/src/protocol.dart';
import 'package:flutter_ui_automation/src/sessions.dart';
import 'package:flutter_ui_automation/src/windows.dart';
import 'package:flutter_ui_automation/src/windows_launch.dart';

/// Replaces the helper with a script that prints [lines]. No window is created.
class ScriptHost extends Host {
  ScriptHost(this.script, {this.controller});
  final File script;

  /// Stands in for `flutter attach`.
  final File? controller;
  final started = <List<String>>[];
  @override
  Future<Process> start(
    String executable,
    List<String> arguments, {
    String? directory,
    Map<String, String> extraEnvironment = const {},
  }) {
    started.add([executable, ...arguments]);
    final selected = arguments.first == '--launch' ? script : controller!;
    return super.start('cmd', ['/c', selected.path]);
  }
}

/// Answers the VM calls of a connected session.
class LaunchBridge extends OfficialBridge {
  LaunchBridge(this.state) : super((_) {});
  final Json state;
  @override
  Future<Json> tool(String name, Json arguments) async {
    if (arguments['command'] != 'callMethod') return toolResult({});
    return toolResult(switch (arguments['method']) {
      'getVM' => {
        'pid': state.child('native')['pid'],
        'isolates': [
          {'name': 'main', 'id': 'isolates/1'},
        ],
      },
      'getIsolate' => {
        'extensionRPCs': ['ext.flutter.driver'],
      },
      _ => {
        'response': arguments.child('arguments')['command'] == 'request_data'
            ? {'message': jsonEncode(state)}
            : <String, Object?>{},
      },
    });
  }
}

void main() {
  late Directory workspace;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('launch-workspace-');
  });
  tearDown(() => workspace.delete(recursive: true));

  Matcher code(String value) =>
      isA<AutomationError>().having((e) => e.code, 'code', value);

  Future<String> project(
    String name, {
    String binary = 'app',
    bool built = true,
    String mode = 'Debug',
  }) async {
    final root = p.join(workspace.path, name);
    await File(
      p.join(root, 'windows', 'CMakeLists.txt'),
    ).create(recursive: true);
    await File(
      p.join(root, 'windows', 'CMakeLists.txt'),
    ).writeAsString('project(x)\nset(BINARY_NAME "$binary")\n');
    if (built) {
      await File(
        p.join(root, 'build', 'windows', 'x64', 'runner', mode, '$binary.exe'),
      ).create(recursive: true);
    }
    return root;
  }

  String debugExe(String root, String name) =>
      p.join(root, 'build', 'windows', 'x64', 'runner', 'Debug', '$name.exe');

  group('resolving from project', () {
    test('uses BINARY_NAME under the project Debug output', () async {
      final root = await project('workspace_app', binary: 'real_name');
      expect(resolveProjectExecutable(root), debugExe(root, 'real_name'));
    });

    test('Profile only when asked for', () async {
      final root = await project('workspace_app', mode: 'Profile');
      expect(
        () => resolveProjectExecutable(root),
        throwsA(code('app_not_built')),
      );
      expect(
        resolveProjectExecutable(root, buildMode: 'profile'),
        p.join(root, 'build', 'windows', 'x64', 'runner', 'Profile', 'app.exe'),
      );
    });

    test('a missing build names the path and automation_build', () async {
      final root = await project('workspace_app', built: false);
      expect(
        () => resolveProjectExecutable(root),
        throwsA(
          isA<AutomationError>()
              .having((e) => e.code, 'code', 'app_not_built')
              .having((e) => e.message, 'message', contains('automation_build'))
              .having(
                (e) => e.detail['expected'],
                'expected',
                debugExe(root, 'app'),
              ),
        ),
      );
    });

    test('a built sibling project is never picked', () async {
      final root = await project('workspace_app', built: false);
      final sibling = await project('sibling');
      await File(
        p.join(root, 'build', 'windows', 'x64', 'runner', 'Debug', 'other.exe'),
      ).create(recursive: true);
      Object? failure;
      try {
        resolveProjectExecutable(root);
      } catch (error) {
        failure = error;
      }
      expect(failure, code('app_not_built'));
      expect(
        jsonEncode((failure as AutomationError).toJson()),
        isNot(contains('sibling')),
      );
      expect(File(debugExe(sibling, 'app')).existsSync(), isTrue);
    });

    test('a relative project is rejected', () {
      expect(
        () => resolveProjectExecutable('some/project'),
        throwsA(code('invalid_project')),
      );
    });

    test('a directory without a Windows runner is rejected', () {
      expect(
        () => resolveProjectExecutable(workspace.path),
        throwsA(code('invalid_project')),
      );
    });

    for (final name in ['../../outside', r'..\outside', r'${OTHER}', '..']) {
      test('BINARY_NAME $name cannot leave the output directory', () async {
        final root = await project('workspace_app', binary: name, built: false);
        expect(
          () => resolveProjectExecutable(root),
          throwsA(code('invalid_project')),
        );
      });
    }

    test('a link out of the project is rejected', () async {
      final root = await project('workspace_app', built: false);
      final outside = await project('outside', binary: 'app');
      await Directory(p.join(root, 'build')).create(recursive: true);
      await Link(
        p.join(root, 'build', 'windows'),
      ).create(p.join(outside, 'build', 'windows'));
      expect(
        () => resolveProjectExecutable(root),
        throwsA(code('project_escape')),
      );
    }, skip: !Platform.isWindows);
  });

  group('session argument validation', () {
    late Sessions sessions;
    setUp(() {
      sessions = Sessions(
        Host(),
        Toolchain(
          workspace.path,
          flutterRoot: workspace.path,
          artifacts: p.join(workspace.path, 'artifacts'),
          environment: const {},
        ),
        OfficialBridge((_) {}),
      );
    });

    Future<void> open(Json args) => sessions.open(
      {'sessionId': 'launched', 'platform': 'windows', ...args},
      Cancellation(),
      launch: true,
    );

    test('project is required: nothing defaults to the service', () async {
      await expectLater(open({}), throwsA(code('invalid_argument')));
    }, skip: !Platform.isWindows);

    test('another platform is refused', () async {
      await expectLater(
        open({'platform': 'android', 'project': workspace.path}),
        throwsA(code('unsupported_platform')),
      );
    });

    test('a missing build creates no lease and starts nothing', () async {
      final root = await project('workspace_app', built: false);
      await expectLater(
        open({'project': root}),
        throwsA(code('app_not_built')),
      );
      expect(
        Directory(p.join(workspace.path, 'artifacts', 'leases')).existsSync(),
        isFalse,
      );
    }, skip: !Platform.isWindows);

    test('a missing entrypoint starts nothing', () async {
      final root = await project('workspace_app');
      await expectLater(
        open({'project': root, 'entrypoint': 'lib/none.dart'}),
        throwsA(code('invalid_argument')),
      );
      expect(
        Directory(p.join(workspace.path, 'artifacts', 'leases')).existsSync(),
        isFalse,
      );
    }, skip: !Platform.isWindows);

    test('args must be strings', () async {
      final root = await project('workspace_app');
      await File(
        p.join(root, 'lib', 'driver_main.dart'),
      ).create(recursive: true);
      await expectLater(
        open({
          'project': root,
          'args': [1],
        }),
        throwsA(code('invalid_argument')),
      );
    }, skip: !Platform.isWindows);
  });

  test('the controller attaches to the launched app without starting one', () {
    final arguments = launchAttachArguments(
      'http://127.0.0.1:1/token=/',
      'lib/driver_main.dart',
    );
    expect(arguments.first, 'attach');
    expect(arguments, isNot(contains('run')));
    expect(
      arguments,
      containsAllInOrder(['--debug-uri', 'http://127.0.0.1:1/token=/']),
    );
    expect(arguments, containsAllInOrder(['-t', 'lib/driver_main.dart']));
  });

  test('stopping a launched session detaches its controller', () {
    Session session(Json? launch) => Session(
      id: 'launched',
      platform: TargetPlatform.windows,
      project: workspace.path,
      entrypoint: 'lib/driver_main.dart',
      directory: workspace,
      lease: workspace,
      owned: true,
      connection: FlutterConnection(
        OfficialBridge((_) {}),
        'ws://127.0.0.1:1/ws',
        HookProtocol.fixture,
      ),
      launch: launch,
    );
    expect(session({'pid': 1}).controllerStop, 'app.detach');
    expect(session(null).controllerStop, 'app.stop');
  });

  test('output parsing separates the result line from app output', () {
    expect(launchResultLine('The Dart VM service is listening on x'), isNull);
    expect(launchResultLine('{"other":1}'), isNull);
    expect(launchResultLine('{"windowCaptureLaunch":1,"pid":7}')?['pid'], 7);
    expect(
      vmServiceUri(
        'The Dart VM service is listening on http://127.0.0.1:1/token=/',
      ),
      'http://127.0.0.1:1/token=/',
    );
    expect(vmServiceUri('plain output'), isNull);
  });

  test('the result surfaces foreground observations and a bug notice', () {
    final quiet = launchSummary({
      'foregroundTaken': false,
      'lockTaken': true,
      'belowForeground': true,
      'windowFoundMs': 900,
    });
    expect(quiet['foregroundTaken'], isFalse);
    expect(quiet['windowFoundMs'], 900);
    expect(quiet.containsKey('foregroundNotice'), isFalse);
    final taken = launchSummary({'foregroundTaken': true});
    expect(taken['foregroundNotice'], contains('bug'));
  });

  test('the summary carries the input evidence', () {
    final summary = launchSummary({
      'foregroundTaken': true,
      'foregroundRestored': true,
      'foregroundRestoreFailed': false,
      'userInputDuringLaunch': true,
      'userInputBeforeForegroundMs': 40,
    });
    expect(summary['foregroundRestored'], isTrue);
    expect(summary['userInputDuringLaunch'], isTrue);
    expect(summary['userInputBeforeForegroundMs'], 40);
    expect(summary['foregroundNotice'], contains('userInputDuringLaunch'));
  });

  test('a user bringing the window forward is not a bug notice', () {
    final summary = launchSummary({
      'foregroundTaken': true,
      'foregroundUserCaused': true,
      'foregroundUserCause': 'click',
    });
    expect(summary['foregroundUserCause'], 'click');
    expect(summary.containsKey('foregroundNotice'), isFalse);
  });

  test('a user-caused claim with no stated cause keeps the notice', () {
    final summary = launchSummary({
      'foregroundTaken': true,
      'foregroundUserCaused': true,
    });
    expect(summary['foregroundNotice'], isNotNull);
  });

  test('the first line is told apart from the result line', () {
    const first = '{"windowCaptureLaunchStarted":1,"pid":7,"created":9}';
    expect(launchStartedLine(first)?['pid'], 7);
    expect(launchResultLine(first), isNull);
    expect(launchStartedLine('{"windowCaptureLaunch":1,"pid":7}'), isNull);
  });

  group('validation stop rule', () {
    Json run(bool taken, bool restored, bool input) => {
      'foregroundTaken': taken,
      'foregroundRestored': restored,
      'userInputDuringLaunch': input,
    };
    test('not taken continues', () {
      expect(launchRequiresStop(run(false, false, false)), isFalse);
    });
    test('taken, restored, with input is data', () {
      expect(launchRequiresStop(run(true, true, true)), isFalse);
    });
    test('taken and not restored stops', () {
      expect(launchRequiresStop(run(true, false, true)), isTrue);
    });
    test('taken without input stops even when restored', () {
      expect(launchRequiresStop(run(true, true, false)), isTrue);
    });
  });

  group('launched process ownership', () {
    late List<Process> processes;
    late File script;
    setUp(() {
      processes = [];
      script = File(p.join(workspace.path, 'launcher.bat'));
    });
    tearDown(() async {
      for (final process in processes) {
        process.kill(ProcessSignal.sigkill);
        await process.exitCode;
      }
    });

    Future<Process> sleeper() async {
      final process = await Process.start('ping', ['-n', '60', '127.0.0.1']);
      processes.add(process);
      process.stdout.drain<void>();
      process.stderr.drain<void>();
      return process;
    }

    Toolchain tools() {
      final helper = File(p.join(workspace.path, 'helper.exe'))
        ..writeAsStringSync('');
      return Toolchain(
        workspace.path,
        flutterRoot: workspace.path,
        artifacts: p.join(workspace.path, 'artifacts'),
        environment: {'WINDOW_CAPTURE': helper.path},
      );
    }

    Future<WindowsLauncher> launch(
      List<String> lines, {
      required bool throws,
    }) async {
      await script.writeAsString(
        '@echo off\r\n${lines.map((l) => 'echo $l').join('\r\n')}\r\n',
      );
      final launcher = WindowsLauncher(ScriptHost(script), tools());
      final run = launcher.launch(
        p.join(workspace.path, 'app.exe'),
        const ['--flag'],
        File(p.join(workspace.path, 'app.log')),
        Cancellation(),
        vmWait: const Duration(milliseconds: 300),
      );
      if (throws) {
        await expectLater(run, throwsA(isA<AutomationError>()));
      } else {
        await run;
      }
      return launcher;
    }

    String result(WindowsIdentity identity, [String extra = '']) =>
        '{"windowCaptureLaunch":1,"launched":true,"pid":${identity.pid},'
        '"created":${identity.created},"hwnd":5,"foregroundTaken":false$extra}';

    test('reads the VM address and identity from the launcher', () async {
      final target = await sleeper();
      final identity = WindowsApi().identity(target.pid)!;
      final launcher = await launch([
        'The Dart VM service is listening on http://127.0.0.1:9/t=/',
        result(identity),
      ], throws: false);
      expect(launcher.vmUri, 'http://127.0.0.1:9/t=/');
      expect(launcher.identity!.same(identity), isTrue);
      expect(launcher.observations!['hwnd'], 5);
    });

    test('a build with no VM service is a clear error; rollback stops only '
        'that instance, not another of the same image', () async {
      final target = await sleeper(), other = await sleeper();
      final identity = WindowsApi().identity(target.pid)!;
      final bystander = WindowsApi().identity(other.pid)!;
      expect(identity.image, bystander.image);
      await script.writeAsString('');
      await script.writeAsString('@echo off\r\necho ${result(identity)}\r\n');
      final launcher = WindowsLauncher(ScriptHost(script), tools());
      await expectLater(
        launcher.launch(
          p.join(workspace.path, 'app.exe'),
          const [],
          File(p.join(workspace.path, 'app.log')),
          Cancellation(),
          vmWait: const Duration(milliseconds: 300),
        ),
        throwsA(code('no_vm_service')),
      );
      await launcher.rollback();
      await target.exitCode.timeout(const Duration(seconds: 5));
      expect(WindowsApi().identity(identity.pid), isNull);
      expect(bystander.same(WindowsApi().identity(bystander.pid)), isTrue);
    });

    test(
      'a recycled PID is not adopted, so rollback touches nothing',
      () async {
        final target = await sleeper();
        final identity = WindowsApi().identity(target.pid)!;
        final launcher = await launch([
          '{"windowCaptureLaunch":1,"launched":true,"pid":${identity.pid},'
              '"created":${identity.created + 1},"hwnd":5}',
        ], throws: true);
        expect(launcher.identity, isNull);
        await launcher.rollback();
        expect(identity.same(WindowsApi().identity(identity.pid)), isTrue);
      },
    );

    test(
      'a window timeout keeps the identity for the caller to clean up',
      () async {
        final target = await sleeper();
        final identity = WindowsApi().identity(target.pid)!;
        final launcher = await launch([
          result(identity, ',"timedOut":true'),
        ], throws: true);
        expect(launcher.identity!.same(identity), isTrue);
        expect(identity.same(WindowsApi().identity(identity.pid)), isTrue);
      },
    );

    String firstLine(WindowsIdentity identity) =>
        '{"windowCaptureLaunchStarted":1,"pid":${identity.pid},'
        '"created":${identity.created}}';

    test(
      'a helper dying before its result still names the app to end',
      () async {
        final target = await sleeper();
        final identity = WindowsApi().identity(target.pid)!;
        final launcher = await launch([firstLine(identity)], throws: true);
        expect(launcher.observations, isNull);
        expect(launcher.identity!.same(identity), isTrue);
        await launcher.rollback();
        expect(WindowsApi().identity(identity.pid), isNull);
      },
    );

    test('a hung helper is bounded and the app can still be ended', () async {
      final target = await sleeper();
      final identity = WindowsApi().identity(target.pid)!;
      await script.writeAsString(
        '@echo off\r\necho ${firstLine(identity)}\r\n'
        ':hang\r\ngoto hang\r\n',
      );
      final launcher = WindowsLauncher(ScriptHost(script), tools());
      await expectLater(
        launcher.launch(
          p.join(workspace.path, 'app.exe'),
          const [],
          File(p.join(workspace.path, 'app.log')),
          Cancellation(),
          resultWait: const Duration(milliseconds: 800),
        ),
        throwsA(code('launch_failed')),
      );
      expect(launcher.identity!.same(identity), isTrue);
    });

    group('through Sessions', () {
      late String root;
      late File controller;
      late Process target, bystander;
      late WindowsIdentity identity, other;
      late Sessions sessions;

      setUp(() async {
        root = await project('workspace_app');
        await File(
          p.join(root, 'lib', 'driver_main.dart'),
        ).create(recursive: true);
        controller = File(p.join(workspace.path, 'controller.bat'));
        target = await sleeper();
        bystander = await sleeper();
        identity = WindowsApi().identity(target.pid)!;
        other = WindowsApi().identity(bystander.pid)!;
        await script.writeAsString(
          '@echo off\r\n'
          'echo ${firstLine(identity)}\r\n'
          'echo The Dart VM service is listening on http://127.0.0.1:9/t=/\r\n'
          'echo ${result(identity)}\r\n',
        );
        sessions = Sessions(
          ScriptHost(script, controller: controller),
          tools(),
          LaunchBridge({
            'native': {'pid': target.pid, 'hwnd': 0},
          }),
        );
      });

      Directory leases() =>
          Directory(p.join(workspace.path, 'artifacts', 'leases'));

      Future<Session> open() => sessions.open(
        {'sessionId': 'launched', 'platform': 'windows', 'project': root},
        Cancellation(),
        launch: true,
      );

      test('a failed attach rolls back only the launched process', () async {
        await controller.writeAsString('@echo off\r\nexit /b 1\r\n');
        await expectLater(
          open(),
          throwsA(
            isA<AutomationError>()
                .having((e) => e.code, 'code', 'launch_failed')
                .having((e) => e.detail['launch'], 'launch', isNotNull),
          ),
        );
        expect(WindowsApi().identity(identity.pid), isNull);
        expect(other.same(WindowsApi().identity(other.pid)), isTrue);
        expect(sessions.active, isEmpty);
        expect(leases().listSync(), isEmpty);
      });

      test(
        'stop ends only the launched process and releases its lease',
        () async {
          await controller.writeAsString(
            '@echo off\r\n'
            'echo [{"event":"app.start","params":{"appId":"a"}}]\r\n'
            'echo [{"event":"app.debugPort","params":{"wsUri":"ws://127.0.0.1:9/t=/ws"}}]\r\n'
            'echo [{"event":"app.started","params":{}}]\r\n',
          );
          final session = await open();
          expect(session.owned, isTrue);
          expect(session.launch?['pid'], identity.pid);
          final closed = await sessions.close('launched');
          expect(closed['appStopped'], isTrue);
          expect(WindowsApi().identity(identity.pid), isNull);
          expect(other.same(WindowsApi().identity(other.pid)), isTrue);
          expect(sessions.active, isEmpty);
          expect(leases().listSync(), isEmpty);
        },
        timeout: const Timeout(Duration(minutes: 1)),
      );
    });

    test('a launcher failing without a result reports its stderr', () async {
      await script.writeAsString(
        '@echo off\r\necho bad arguments 1>&2\r\nexit /b 1\r\n',
      );
      final launcher = WindowsLauncher(ScriptHost(script), tools());
      await expectLater(
        launcher.launch(
          p.join(workspace.path, 'app.exe'),
          const [],
          File(p.join(workspace.path, 'app.log')),
          Cancellation(),
        ),
        throwsA(
          isA<AutomationError>()
              .having((e) => e.code, 'code', 'launch_failed')
              .having(
                (e) => '${e.detail['stderr']}',
                'stderr',
                contains('bad arguments'),
              ),
        ),
      );
    });
  }, skip: !Platform.isWindows);
}
