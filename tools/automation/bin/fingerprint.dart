import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:flutter_ui_automation/src/build_status.dart';

/// Prints the value the build scripts pass as `SOURCE_FINGERPRINT`.
void main() {
  final root = p.normalize(
    p.join(p.dirname(Platform.script.toFilePath()), '..', '..', '..'),
  );
  final fingerprint = sourceFingerprint(root);
  if (fingerprint == null) {
    stderr.writeln('Service sources not found under $root');
    exitCode = 1;
    return;
  }
  stdout.writeln(fingerprint);
}
