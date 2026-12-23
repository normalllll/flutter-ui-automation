import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:flutter_ui_automation/src/gateway.dart';
import 'package:flutter_ui_automation/src/host.dart';
import 'package:flutter_ui_automation/src/native_tools.dart';
import 'package:flutter_ui_automation/src/protocol.dart';
import 'package:flutter_ui_automation/src/runtime.dart';
import 'package:flutter_ui_automation/src/windows.dart';

/// Records commands; the handler stands in for cmake and the helper.
class BuildHost extends Host {
  final commands = <List<String>>[];
  HostResult Function(String, List<String>)? handle;

  @override
  Future<HostResult> run(
    String executable,
    List<String> arguments, {
    String? directory,
    Duration timeout = const Duration(seconds: 30),
    Cancellation? cancellation,
    bool check = true,
  }) async {
    commands.add([executable, ...arguments]);
    return handle!(executable, arguments);
  }

  @override
  Future<HostResult> runBuild(
    String executable,
    List<String> arguments, {
    Duration timeout = const Duration(minutes: 10),
    Cancellation? cancellation,
  }) async {
    commands.add([executable, ...arguments]);
    return handle!(executable, arguments);
  }
}

class AnyWindow extends WindowsApi {
  @override
  void requireWindow(int hwnd, int pid) {}
}

HostResult ok([String output = '']) =>
    HostResult(0, Uint8List.fromList(utf8.encode(output)), '');

void main() {
  late Directory directory;
  late String sources, published, staged, cmake;
  late BuildHost host;
  late Toolchain tools;

  Toolchain toolchain(Map<String, String> extra) => Toolchain(
    directory.path,
    flutterRoot: directory.path,
    artifacts: p.join(directory.path, 'artifacts'),
    environment: {'PATH': directory.path, ...extra},
  );

  HostResult buildsTo(String _, List<String> arguments) {
    if (arguments.first == '--build') {
      File(staged)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('built');
    }
    return ok();
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('native-tools-');
    sources = p.join(directory.path, 'tools', 'window_capture');
    await Directory(sources).create(recursive: true);
    await File(p.join(sources, 'capture.cpp')).writeAsString('source');
    published = p.join(sources, 'build', 'published', 'window_capture.exe');
    staged = p.join(
      sources,
      'build',
      'staging',
      'Release',
      'window_capture.exe',
    );
    cmake = p.join(directory.path, Platform.isWindows ? 'cmake.exe' : 'cmake');
    await File(cmake).writeAsString('');
    host = BuildHost()..handle = buildsTo;
    tools = toolchain({});
  });

  tearDown(() => directory.delete(recursive: true));

  Matcher code(String value) =>
      isA<AutomationError>().having((e) => e.code, 'code', value);

  test('a missing explicit override errors out and never builds', () async {
    tools = toolchain({'WINDOW_CAPTURE': p.join(directory.path, 'none.exe')});
    // A candidate that would pass must not stand in for the user's choice.
    await File(published).create(recursive: true);
    await expectLater(
      tools.helper(host),
      throwsA(code('missing_prerequisite')),
    );
    expect(host.commands, isEmpty);
  });

  test('an explicit override is used as given, even if old', () async {
    final explicit = File(p.join(directory.path, 'explicit.exe'));
    await explicit.writeAsString('old');
    await explicit.setLastModified(DateTime(2000));
    tools = toolchain({'WINDOW_CAPTURE': explicit.path});
    expect(await tools.helper(host), explicit.absolute.path);
    expect(host.commands, isEmpty);
  });

  test('a missing helper triggers a staged build and is published', () async {
    expect(tools.helperStatus.state, 'missing');
    expect(await tools.helper(host), published);
    expect(await File(published).readAsString(), 'built');
    expect(host.commands.first, containsAll(['-S', sources, '-A', 'x64']));
    expect(host.commands.first.first, cmake);
    expect(host.commands.last, containsAll(['--build', '--config', 'Release']));
    expect(tools.helperStatus.state, 'ready');
  });

  test('a stale helper triggers a build', () async {
    await File(published).create(recursive: true);
    await File(published).writeAsString('old');
    await File(published).setLastModified(DateTime(2000));
    expect(tools.helperStatus.state, 'stale');
    expect(await tools.helper(host), published);
    expect(await File(published).readAsString(), 'built');
  });

  test('a current helper is reused without a build', () async {
    await File(published).create(recursive: true);
    expect(await tools.helper(host), p.absolute(published));
    expect(host.commands, isEmpty);
  });

  test('automation_environment reports the state and never builds', () async {
    host.handle = (_, _) => ok();
    final runtime = AutomationRuntime(host, tools, OfficialBridge((_) {}));
    final report = await runtime.call(
      'automation_environment',
      {},
      Cancellation(),
    );
    final found = report.child('structuredContent').child('prerequisites');
    expect(found['windowCaptureState'], 'missing');
    expect(host.commands.any((c) => c.contains('--build')), isFalse);
    expect(File(published).existsSync(), isFalse);
  }, skip: !Platform.isWindows);

  for (final direct in [
    ['tools', 'window_capture', 'build', 'Release', 'window_capture.exe'],
    [
      'examples',
      'capture_lab',
      'build',
      'windows',
      'x64',
      'runner',
      'Debug',
      'window_capture.exe',
    ],
  ]) {
    test('a build\'s direct output is not accepted: ${direct[3]}', () async {
      // A link interrupted here would look current by its time alone.
      await File(
        p.joinAll([directory.path, ...direct]),
      ).create(recursive: true);
      expect(tools.helperStatus.state, 'missing');
      expect(await tools.helper(host), published);
    });
  }

  test('waiting too long for the build lock is a build failure', () async {
    final previous = nativeToolLockWait;
    nativeToolLockWait = const Duration(milliseconds: 200);
    addTearDown(() => nativeToolLockWait = previous);
    final lock = await File(
      p.join(sources, 'build', 'window_capture-build.lock'),
    ).create(recursive: true);
    final held = await lock.open(mode: FileMode.append);
    await held.lock(FileLock.exclusive);
    addTearDown(held.close);
    await expectLater(
      tools.helper(host),
      throwsA(code('native_tool_build_failed')),
    );
  }, skip: !Platform.isWindows);

  test('an unusable build directory is a build failure', () async {
    // A file where the build directory must be.
    await File(p.join(sources, 'build')).writeAsString('');
    await expectLater(
      tools.helper(host),
      throwsA(code('native_tool_build_failed')),
    );
    // Without CMake the failure is found before the build, on another path.
    final nowhere = p.join(directory.path, 'nowhere');
    tools = toolchain({'PATH': nowhere, 'ProgramFiles(x86)': nowhere});
    await expectLater(
      tools.helper(host),
      throwsA(code('native_tool_build_failed')),
    );
  });

  test(
    'cancelling a build ends the processes it started',
    () async {
      Future<bool> running() async {
        final result = await Process.run('powershell', [
          '-NoProfile',
          '-Command',
          "@(Get-CimInstance Win32_Process -Filter \"Name='PING.EXE'\" | Where-Object CommandLine -like '*127.0.0.93*').Count",
        ]);
        return '${result.stdout}'.trim() != '0';
      }

      final real = Host();
      final cancellation = Cancellation();
      final build = real.runBuild('cmd', [
        '/c',
        'ping -n 40 127.0.0.93 > nul',
      ], cancellation: cancellation);
      final checked = expectLater(build, throwsA(code('cancelled')));
      await until(running, (found) => found);
      cancellation.cancel();
      await checked;
      expect(await running(), isFalse);
    },
    skip: !Platform.isWindows,
    timeout: const Timeout(Duration(minutes: 1)),
  );

  test(
    'a failed build raises its code, keeps the log and stops capture',
    () async {
      await File(published).create(recursive: true);
      await File(published).writeAsString('old');
      await File(published).setLastModified(DateTime(2000));
      host.handle = (_, arguments) {
        if (arguments.first == '--build') {
          // A half-written output from an interrupted link.
          File(staged)
            ..parent.createSync(recursive: true)
            ..writeAsStringSync('half');
          return HostResult(1, Uint8List(0), 'compile error');
        }
        return ok();
      };
      final capture = WindowsCapture(host, tools, api: AnyWindow());
      Object? failure;
      try {
        await capture.screenshot(p.join(directory.path, 'native.png'), {
          'hwnd': 1,
          'pid': 2,
        }, cancellation: Cancellation());
      } catch (error) {
        failure = error;
      }
      expect(failure, code('native_tool_build_failed'));
      final log = (failure as AutomationError).detail['log'] as String;
      expect(await File(log).readAsString(), contains('compile error'));
      expect(host.commands.any((c) => c.contains('--hwnd')), isFalse);
      // Neither the stale tool nor the partial output passes a later lookup.
      expect(tools.helperStatus.state, 'stale');
      expect(await File(published).readAsString(), 'old');
    },
  );

  test('a build leaving an output older than the sources fails', () async {
    host.handle = (_, arguments) {
      if (arguments.first == '--build') {
        File(staged)
          ..parent.createSync(recursive: true)
          ..writeAsStringSync('old')
          ..setLastModifiedSync(DateTime(2000));
      }
      return ok();
    };
    await expectLater(
      tools.helper(host),
      throwsA(code('native_tool_build_failed')),
    );
    expect(File(published).existsSync(), isFalse);
  });

  test('every build compiles from clean', () async {
    await tools.helper(host);
    expect(host.commands.last, contains('--clean-first'));
  });

  test('a build reporting success without output fails', () async {
    host.handle = (_, _) => ok();
    await expectLater(
      tools.helper(host),
      throwsA(code('native_tool_build_failed')),
    );
    expect(File(published).existsSync(), isFalse);
  });

  test('no CMake is a build failure, not another capture route', () async {
    tools = Toolchain(
      directory.path,
      flutterRoot: directory.path,
      artifacts: p.join(directory.path, 'artifacts'),
      environment: {
        'PATH': p.join(directory.path, 'nowhere'),
        'ProgramFiles(x86)': p.join(directory.path, 'nowhere'),
      },
    );
    await expectLater(
      tools.helper(host),
      throwsA(code('native_tool_build_failed')),
    );
  });

  test('concurrent callers in one process share one build', () async {
    final paths = await Future.wait([tools.helper(host), tools.helper(host)]);
    expect(paths, [published, published]);
    expect(host.commands.where((c) => c.contains('--build')), hasLength(1));
  });

  test('a build waits for another process to release the lock', () async {
    await Directory(
      p.dirname(p.dirname(staged)),
    ).parent.create(recursive: true);
    final lock = await File(
      p.join(sources, 'build', 'window_capture-build.lock'),
    ).create(recursive: true);
    final held = await lock.open(mode: FileMode.append);
    await held.lock(FileLock.exclusive);
    var done = false;
    final build = tools.helper(host).whenComplete(() => done = true);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(done, isFalse);
    expect(host.commands.where((c) => c.contains('--build')), isEmpty);
    await held.close();
    expect(await build, published);
  }, skip: !Platform.isWindows);

  group('backend', () {
    late String helper;
    setUp(() async {
      helper = p.join(directory.path, 'explicit.exe');
      await File(helper).writeAsString('');
      tools = toolchain({'WINDOW_CAPTURE': helper});
    });

    Future<Json> shot(String reported) {
      host.handle = (_, arguments) {
        final output = arguments[arguments.indexOf('--png') + 1];
        File(output).writeAsStringSync('png');
        return ok(jsonEncode({'backend': reported, 'probeMatched': false}));
      };
      return WindowsCapture(host, tools, api: AnyWindow()).screenshot(
        p.join(directory.path, 'native.png'),
        {'hwnd': 1, 'pid': 2},
        backend: 'wgc',
        cancellation: Cancellation(),
      );
    }

    test('a wgc request reaches the helper as wgc and says so', () async {
      final result = await shot('wgc');
      expect(result['backend'], 'wgc');
      final command = host.commands.single;
      expect(command[command.indexOf('--backend') + 1], 'wgc');
    });

    test('a wgc request is never served by printwindow', () async {
      await expectLater(shot('printwindow'), throwsA(code('capture_failed')));
      expect(host.commands, hasLength(1));
      expect(File(p.join(directory.path, 'native.png')).existsSync(), isFalse);
    });

    test('a failed wgc capture does not retry with printwindow', () async {
      host.handle = (_, _) => HostResult(1, Uint8List(0), 'WGC error: denied');
      await expectLater(
        WindowsCapture(host, tools, api: AnyWindow()).screenshot(
          p.join(directory.path, 'native.png'),
          {'hwnd': 1, 'pid': 2},
          cancellation: Cancellation(),
        ),
        throwsA(code('capture_failed')),
      );
      expect(host.commands, hasLength(1));
      expect(host.commands.single, contains('wgc'));
      expect(host.commands.single, isNot(contains('printwindow')));
    });
  });
}
