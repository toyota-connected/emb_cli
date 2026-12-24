import 'dart:io';

import 'package:emb_cli/src/command_runner.dart';
import 'package:emb_cli/src/exec/host_owner.dart';
import 'package:emb_cli/src/exec/termination_signals.dart';
import 'package:emb_cli/src/pkg/native_lib.dart';

Future<void> main(List<String> args) async {
  // As a container's PID 1, emb must handle Ctrl-C itself.
  exitOnTerminationWhenInit(beforeExit: restoreHostOwner);
  // Locate the PackageKit native library before any backend use (Linux).
  await configurePackageKitLibrary();
  int code;
  try {
    code = await EmbCliCommandRunner().run(args);
  } finally {
    // In a container run as the host's root, hand back what it wrote.
    restoreHostOwner();
  }
  await _flushThenExit(code);
}

/// Flushes the stdout and stderr streams, then exits the program with the given
/// status code.
///
/// This returns a Future that will never complete, since the program will have
/// exited already. This is useful to prevent Future chains from proceeding
/// after you've decided to exit.
Future<void> _flushThenExit(int status) {
  return Future.wait<void>([
    stdout.close(),
    stderr.close(),
  ]).then<void>((_) => exit(status));
}
