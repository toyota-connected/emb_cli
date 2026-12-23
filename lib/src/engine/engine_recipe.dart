import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

/// Where `build-engine.sh` sits inside an emb_cli tree.
const engineRecipeRelativePath = 'tool/engine/build-engine.sh';

/// Finds `build-engine.sh`, the engine build recipe.
///
/// In order: `EMB_ENGINE_BUILD_SCRIPT`; the path relative to the current
/// directory (an emb_cli checkout); the emb_cli package this program runs
/// from (`dart run`, `dart pub global activate`); and the directories above
/// the running script or executable. emb used to look in the current
/// directory only, so it found the recipe from an emb_cli checkout and nowhere
/// else.
///
/// Returns the path relative to the current directory when none exists, so
/// that the caller's "not found" names a path.
Future<File> resolveEngineBuildScript({
  Map<String, String>? environment,
  Directory? currentDirectory,
  Future<Uri?> Function(Uri)? resolvePackageUri,
  List<String>? programPaths,
}) async {
  final env = environment ?? Platform.environment;
  final override = env['EMB_ENGINE_BUILD_SCRIPT'];
  if (override != null && override.isNotEmpty) return File(override);

  final cwd = currentDirectory ?? Directory.current;
  final fromCwd = File(p.join(cwd.path, engineRecipeRelativePath));
  if (fromCwd.existsSync()) return fromCwd;

  try {
    final lib = await (resolvePackageUri ?? Isolate.resolvePackageUri)(
      Uri.parse('package:emb_cli/emb_cli.dart'),
    );
    if (lib != null && lib.isScheme('file')) {
      final root = p.dirname(p.dirname(lib.toFilePath()));
      final fromPackage = File(p.join(root, engineRecipeRelativePath));
      if (fromPackage.existsSync()) return fromPackage;
    }
  } on Object {
    // No package configuration (a compiled executable): fall through.
  }

  final programs =
      programPaths ??
      [
        if (Platform.script.isScheme('file')) Platform.script.toFilePath(),
        Platform.resolvedExecutable,
      ];
  for (final program in programs) {
    var dir = Directory(p.dirname(program));
    for (var i = 0; i < 6; i++) {
      final found = File(p.join(dir.path, engineRecipeRelativePath));
      if (found.existsSync()) return found;
      if (dir.parent.path == dir.path) break;
      dir = dir.parent;
    }
  }
  return fromCwd;
}
