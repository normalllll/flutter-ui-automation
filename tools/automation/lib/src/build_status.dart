import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'protocol.dart';

/// Set by the build scripts. Modification times cannot stand in for it: a
/// checkout or pull does not order them against an existing executable.
const _embedded = String.fromEnvironment('SOURCE_FINGERPRINT');

/// Identifies the sources the service is compiled from, or null when this
/// checkout does not contain them. Line endings do not count, because Git may
/// convert them. The lock file does not either: it is local and regenerated.
String? sourceFingerprint(String root) {
  final package = p.join(root, 'tools', 'automation');
  final library = Directory(p.join(package, 'lib'));
  final files = [
    File(p.join(package, 'pubspec.yaml')),
    File(p.join(package, 'bin', 'automation.dart')),
  ];
  if (!library.existsSync() || files.any((file) => !file.existsSync())) {
    return null;
  }
  files.addAll(
    library
        .listSync(recursive: true, followLinks: false)
        .whereType<File>()
        .where((file) => p.extension(file.path) == '.dart'),
  );
  final contents = {
    for (final file in files)
      p.posix.joinAll(p.split(p.relative(file.path, from: package))): file
          .readAsStringSync()
          .replaceAll('\r\n', '\n'),
  };
  final ordered = [
    for (final path in contents.keys.toList()..sort()) [path, contents[path]],
  ];
  return sha256.convert(utf8.encode(jsonEncode(ordered))).toString();
}

/// Whether the running service matches the sources under [root]. It only
/// reports: replacing a running executable would interrupt its other clients.
Json buildStatus(String root, {String embedded = _embedded}) {
  if (embedded.isEmpty &&
      p.basename(Platform.resolvedExecutable).startsWith('dart')) {
    return {'state': 'source'};
  }
  final String? current;
  try {
    current = sourceFingerprint(root);
  } on FileSystemException catch (error) {
    return {'state': 'unknown', 'message': '$error'};
  }
  if (current == null) {
    return {
      'state': 'unknown',
      'message': 'The service sources are not under $root',
    };
  }
  if (embedded == current) return {'state': 'current'};
  final script = Platform.isWindows ? 'build.ps1' : 'build.sh';
  return {
    'state': embedded.isEmpty ? 'unstamped' : 'stale',
    'message':
        '${embedded.isEmpty ? 'This running flutter-ui-automation service was not compiled by its build script, so it may not match its sources.' : 'This running flutter-ui-automation service was compiled from different sources than the checkout has now, so its tools may not match the documentation.'} '
        'Rebuild with ${p.join(root, 'tools', 'automation', script)} unless '
        'that was already done, then restart the service. Other sessions may '
        'be using it: ask the user to close them instead of killing processes.',
  };
}
