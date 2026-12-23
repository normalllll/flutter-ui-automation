import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:flutter_ui_automation/src/build_status.dart';

void main() {
  late Directory root;
  late File library;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('build-status-');
    final package = p.join(root.path, 'tools', 'automation');
    library = File(p.join(package, 'lib', 'src', 'a.dart'));
    for (final (file, text) in [
      (File(p.join(package, 'pubspec.yaml')), 'name: a\n'),
      (File(p.join(package, 'bin', 'automation.dart')), 'void main() {}\n'),
      (library, 'const a = 1;\nconst b = 2;\n'),
    ]) {
      await file.parent.create(recursive: true);
      await file.writeAsString(text);
    }
  });
  tearDown(() => root.delete(recursive: true));

  test('changed, added and renamed sources make a build stale', () async {
    final built = sourceFingerprint(root.path)!;
    String state() =>
        buildStatus(root.path, embedded: built)['state']! as String;
    expect(state(), 'current');

    final original = await library.readAsString();
    await library.writeAsString('const a = 2;\nconst b = 2;\n');
    expect(state(), 'stale');
    await library.writeAsString(original);
    expect(state(), 'current');

    final added = File(p.join(library.parent.path, 'b.dart'));
    await added.writeAsString('');
    expect(state(), 'stale');
    await added.delete();

    await library.rename(p.join(library.parent.path, 'c.dart'));
    expect(state(), 'stale');
  });

  test('line endings, times and local files do not', () async {
    final built = sourceFingerprint(root.path)!;
    await library.writeAsString('const a = 1;\r\nconst b = 2;\r\n');
    await library.setLastModified(DateTime(2100));
    final package = p.join(root.path, 'tools', 'automation');
    await File(p.join(package, 'pubspec.lock')).writeAsString('local');
    expect(buildStatus(root.path, embedded: built), {'state': 'current'});
  });

  test('a stale build names the script; missing sources are unknown', () async {
    expect(
      buildStatus(root.path, embedded: 'old')['message'],
      contains(Platform.isWindows ? 'build.ps1' : 'build.sh'),
    );
    await library.parent.parent.delete(recursive: true);
    expect(buildStatus(root.path, embedded: 'old')['state'], 'unknown');
  });
}
