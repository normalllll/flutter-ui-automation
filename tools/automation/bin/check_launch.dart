import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:dart_mcp/stdio.dart';
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;
import 'package:flutter_ui_automation/src/client.dart';
import 'package:flutter_ui_automation/src/host.dart';
import 'package:flutter_ui_automation/src/protocol.dart';
import 'package:flutter_ui_automation/src/windows.dart';
import 'package:flutter_ui_automation/src/windows_launch.dart';

/// Development validation for changes to the Windows launcher. Run by hand or
/// by CI, never as a step before using the tool: it creates a project, builds it
/// and starts real windows on the desktop.
///
///   dart run bin/check_launch.dart [--automation EXE] [--root DIR]
///       [--targets stock,no-hooks,fixture,maximized]
///
/// A `flutter create` project is the stock-runner target. Its runner stays
/// unmodified; only its Dart test entrypoint is added. The `maximized` target
/// edits that generated runner to show `SW_SHOWMAXIMIZED`. Evidence stays under
/// the ignored `artifacts/` directory. Repeat a target to measure it again, as in
/// `stock,stock`; its first run exercises captures, and each stock run exercises hot
/// reload and restart while sampling the foreground. A launch
/// that [launchRequiresStop] ends the run.
Future<void> main(List<String> arguments) async {
  String? option(String name) {
    final index = arguments.indexOf(name);
    return index < 0 || index + 1 >= arguments.length
        ? null
        : arguments[index + 1];
  }

  final repository = p.normalize(Directory('../..').absolute.path);
  final root = option('--root') ?? repository;
  final targets = (option('--targets') ?? 'stock,no-hooks,fixture,maximized')
      .split(',');
  final tools = Toolchain(repository);
  final artifacts = await Directory(
    p.join(repository, 'artifacts'),
  ).create(recursive: true);
  final output = await artifacts.createTemp('launch-check-');
  final temporary = await Directory.systemTemp.createTemp('launch-check-');
  final project = p.join(temporary.path, 'launch_probe');
  final server = await Process.start(
    option('--automation') ?? p.absolute('build', 'automation.exe'),
    [
      '--root',
      root,
      '--flutter-root',
      tools.flutterRoot,
      '--artifacts',
      p.join(output.path, 'service'),
    ],
  );
  final errors = server.stderr.pipe(
    File(p.join(output.path, 'server.log')).openWrite(),
  );
  final client = WireClient(
    stdioChannel(input: server.stdout, output: server.stdin),
    root: temporary.uri.toString(),
  );

  Future<Json> call(String name, Json args) async {
    var result = await client.tool(name, args);
    var data = result['structuredContent'] is Json
        ? result.child('structuredContent')
        : <String, Object?>{};
    if (data['jobId'] != null) {
      while (const [
        'queued',
        'running',
        'cancelling',
      ].contains(data['state'])) {
        result = await client.tool('automation_jobs', {
          'action': 'wait',
          'jobId': data['jobId'],
          'waitSeconds': 30,
        });
        data = result.child('structuredContent');
      }
      result = data.child('result');
      data = result.child('structuredContent');
    }
    return {...data, if (result['isError'] == true) 'isError': true};
  }

  Future<void> flutter(List<String> args) async {
    final result = await Process.run(
      tools.dart,
      tools.flutter(args),
      workingDirectory: Directory(project).existsSync()
          ? project
          : temporary.path,
    );
    if (result.exitCode != 0) {
      throw StateError(
        'flutter ${args.first}: ${result.stdout}${result.stderr}',
      );
    }
  }

  var generated = false;
  Future<void> generate() async {
    if (generated) return;
    generated = true;
    await flutter([
      'create',
      '--platforms=windows',
      '--project-name=launch_probe',
      project,
    ]);
    await flutter(['pub', 'add', 'ffi']);
    await flutter(['pub', 'add', 'flutter_driver', '--sdk=flutter']);
    await File(
      p.join(project, 'lib', 'driver_main.dart'),
    ).writeAsString(_entrypoint);
  }

  final entrypoint = File(p.join(project, 'lib', 'driver_main.dart'));
  Future<void> build(String target) async {
    final built = await call('automation_build', {
      'platform': 'windows',
      'project': project,
      'entrypoint': target,
    });
    if (built['isError'] == true) throw StateError('build: $built');
  }

  // Native backends and the app channel of one launched session, then stop.
  Future<Json> exercise(
    String id, {
    required bool hooks,
    bool reload = false,
  }) async {
    final results = <String, Object?>{};
    for (final backend in ['wgc', 'printwindow']) {
      final capture = await call('automation_capture', {
        'sessionId': id,
        'label': backend,
        'channels': ['native'],
        'backend': backend,
        'presentation': hooks,
        'compare': false,
      });
      results[backend] = capture['items'];
    }
    final app = await call('automation_capture', {
      'sessionId': id,
      'label': 'app',
      'channels': ['app'],
      'compare': false,
    });
    results['app'] = app['items'];
    return results;
  }

  final report = <Json>[];
  final seen = <String>{};
  String? built;
  var stopped = false;
  try {
    await client.initialize();
    for (final target in targets) {
      if (stopped) {
        report.add({
          'target': target,
          'skipped': 'foregroundTaken in an earlier run',
        });
        continue;
      }
      final String launchProject;
      switch (target) {
        case 'stock':
          await generate();
          if (built != 'lib/driver_main.dart') {
            await build('lib/driver_main.dart');
          }
          built = 'lib/driver_main.dart';
          launchProject = project;
        case 'no-hooks':
          await generate();
          if (built != 'lib/main.dart') {
            await build('lib/main.dart');
          }
          built = 'lib/main.dart';
          launchProject = project;
        case 'maximized':
          await generate();
          final runner = File(
            p.join(project, 'windows', 'runner', 'win32_window.cpp'),
          );
          final source = await runner.readAsString();
          if (source.contains('SW_SHOWNORMAL')) {
            await runner.writeAsString(
              source.replaceAll('SW_SHOWNORMAL', 'SW_SHOWMAXIMIZED'),
            );
            built = null;
          } else if (!source.contains('SW_SHOWMAXIMIZED')) {
            throw StateError('Generated runner has no show call to change');
          }
          if (built != 'maximized') {
            await build('lib/driver_main.dart');
          }
          built = 'maximized';
          launchProject = project;
        case 'fixture':
          // Its own nonactivating runner; it does not prove the stock case.
          // Expects `build.ps1 -Fixture windows` to have built it.
          launchProject = p.join(repository, 'examples', 'capture_lab');
        default:
          throw StateError('Unknown target $target');
      }
      final first = seen.add(target);
      final id = '${target.replaceAll('-', '_')}_${report.length}';
      // Covers what the launcher cannot: attaching, reloading and restarting.
      final foregroundOwners = <int>{};
      final sampling = Timer.periodic(
        const Duration(milliseconds: 50),
        (_) => foregroundOwners.add(_foregroundProcess()),
      );
      final launched = await call('automation_session', {
        'action': 'launch',
        'sessionId': id,
        'project': launchProject,
        if (target == 'no-hooks') 'entrypoint': 'lib/main.dart',
      });
      final observations = launched['launch'] is Json
          ? launched.child('launch')
          : <String, Object?>{};
      final entry = <String, Object?>{
        'target': target,
        'launch': observations,
        if (launched['isError'] == true) 'error': launched,
      };
      report.add(entry);
      if (launchRequiresStop(observations)) stopped = true;
      if (launched['isError'] == true) {
        sampling.cancel();
        // A failed launch must leave neither its process nor a session behind.
        final launchedPid = observations['pid'];
        if (launchedPid is int) {
          final current = WindowsApi().identity(launchedPid);
          entry['processGone'] =
              current == null || current.created != observations['created'];
        }
        entry['sessionsLeft'] = (await call('automation_session', {
          'action': 'list',
        }))['sessions'];
        continue;
      }
      if (!stopped) {
        if (first) {
          entry['captures'] = await exercise(id, hooks: target == 'fixture');
        }
        if (target == 'stock') {
          // A source edit must reach the running app through this connection.
          final original = await entrypoint.readAsString();
          try {
            await entrypoint.writeAsString(
              original.replaceAll("'source-original'", "'source-reloaded'"),
            );
            entry['hotReloadResult'] = await call('automation_session', {
              'action': 'hotReload',
              'sessionId': id,
            });
            entry['hotReloadMarker'] = (await call('automation_session', {
              'action': 'state',
              'sessionId': id,
            }))['marker'];
            await entrypoint.writeAsString(
              original.replaceAll("'source-original'", "'source-restarted'"),
            );
            entry['hotRestartResult'] = await call('automation_session', {
              'action': 'hotRestart',
              'sessionId': id,
            });
            entry['hotRestartMarker'] = (await call('automation_session', {
              'action': 'state',
              'sessionId': id,
            }))['marker'];
          } finally {
            await entrypoint.writeAsString(original);
          }
        }
      }
      sampling.cancel();
      entry['foregroundDuringSession'] = foregroundOwners.contains(
        observations['pid'],
      );
      if (entry['foregroundDuringSession'] == true) stopped = true;
      entry['stop'] = await call('automation_session', {
        'action': 'stop',
        'sessionId': id,
      });
      final launchedPid = observations['pid'];
      if (launchedPid is int) {
        final current = WindowsApi().identity(launchedPid);
        entry['processGone'] =
            current == null || current.created != observations['created'];
      }
    }
  } catch (error, stack) {
    report.add({'error': '$error', 'stack': '$stack'});
  } finally {
    await client.close();
    try {
      await server.exitCode.timeout(const Duration(seconds: 30));
    } on TimeoutException {
      server.kill(ProcessSignal.sigkill);
      await server.exitCode;
    }
    await errors;
    await writeJson(File(p.join(output.path, 'checks.json')), {
      'stoppedOnForeground': stopped,
      'targets': report,
    });
    stdout.writeln(
      jsonEncode({'stoppedOnForeground': stopped, 'evidence': output.path}),
    );
    try {
      await temporary.delete(recursive: true);
    } on FileSystemException catch (error) {
      stderr.writeln('Temporary project retained: $error');
    }
  }
}

int _foregroundProcess() {
  final user32 = DynamicLibrary.open('user32.dll');
  final foreground = user32.lookupFunction<IntPtr Function(), int Function()>(
    'GetForegroundWindow',
  );
  final owner = user32
      .lookupFunction<
        Uint32 Function(IntPtr, Pointer<Uint32>),
        int Function(int, Pointer<Uint32>)
      >('GetWindowThreadProcessId');
  final process = calloc<Uint32>();
  try {
    owner(foreground(), process);
    return process.value;
  } finally {
    calloc.free(process);
  }
}

const _entrypoint = r"""
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:ffi/ffi.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_driver/driver_extension.dart';

String marker() => 'source-original';
final boundary = GlobalKey();

int window() {
  final user32 = DynamicLibrary.open('user32.dll');
  final find = user32.lookupFunction<
    IntPtr Function(IntPtr, IntPtr, Pointer<Utf16>, Pointer<Utf16>),
    int Function(int, int, Pointer<Utf16>, Pointer<Utf16>)
  >('FindWindowExW');
  final owner = user32.lookupFunction<
    Uint32 Function(IntPtr, Pointer<Uint32>),
    int Function(int, Pointer<Uint32>)
  >('GetWindowThreadProcessId');
  final name = 'FLUTTER_RUNNER_WIN32_WINDOW'.toNativeUtf16();
  final process = calloc<Uint32>();
  var hwnd = 0;
  do {
    hwnd = find(0, hwnd, name, nullptr);
    if (hwnd != 0) owner(hwnd, process);
  } while (hwnd != 0 && process.value != pid);
  calloc.free(name);
  calloc.free(process);
  return hwnd;
}

Future<String> handle(String? message) async {
  final request = jsonDecode(message ?? '{}') as Map<String, Object?>;
  switch (request['command']) {
    case 'state':
      return jsonEncode({
        'marker': marker(),
        'native': {'pid': pid, 'hwnd': window()},
      });
    case 'appScreenshot':
      WidgetsBinding.instance.scheduleForcedFrame();
      await WidgetsBinding.instance.endOfFrame;
      final render =
          boundary.currentContext!.findRenderObject() as RenderRepaintBoundary;
      final ratio = ui.PlatformDispatcher.instance.views.first.devicePixelRatio;
      final image = await render.toImage(pixelRatio: ratio);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      return jsonEncode({
        'png': base64Encode(bytes!.buffer.asUint8List()),
        'width': image.width,
        'height': image.height,
      });
    default:
      return '{}';
  }
}

void main() {
  enableFlutterDriverExtension(handler: handle);
  runApp(
    RepaintBoundary(
      key: boundary,
      child: const MaterialApp(
        home: Scaffold(
          body: Center(
            child: Text('launch probe', style: TextStyle(fontSize: 48)),
          ),
        ),
      ),
    ),
  );
}
""";
