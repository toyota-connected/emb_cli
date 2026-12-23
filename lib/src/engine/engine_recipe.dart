import 'dart:io';
import 'dart:isolate';

import 'package:emb_cli/src/cache/cache_dir.dart';
import 'package:emb_cli/src/cross/cross_keys.dart' show contentHash;
import 'package:emb_cli/src/engine/engine_recipe_assets.g.dart';
import 'package:path/path.dart' as p;

/// Where `build-engine.sh` sits inside an emb_cli tree.
const engineRecipeRelativePath = 'tool/engine/build-engine.sh';

/// Finds `build-engine.sh`, the engine build recipe.
///
/// In order: `EMB_ENGINE_BUILD_SCRIPT`; the path relative to the current
/// directory (an emb_cli checkout); the emb_cli package this program runs
/// from (`dart run`, `dart pub global activate`); and the directories above
/// the running script or executable.
///
/// A compiled emb (`dart install`, a release bundle) has none of those: no
/// emb_cli tree is installed beside it. It carries the recipe in the program
/// ([engineRecipeFiles]) and, when no file is found, writes it out under
/// [cacheDir] with [materializeEngineRecipe] and returns that copy. A file on
/// disk is preferred so that a recipe being edited in a checkout is the one
/// that runs.
Future<File> resolveEngineBuildScript({
  Map<String, String>? environment,
  Directory? currentDirectory,
  Future<Uri?> Function(Uri)? resolvePackageUri,
  List<String>? programPaths,
  Directory? cacheDir,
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
  return materializeEngineRecipe(cacheDir ?? ensureCacheDir());
}

/// Writes the recipe carried in the program ([files], [engineRecipeFiles] by
/// default) to `<cacheDir>/engine-recipe/<hash>/` and returns its
/// `build-engine.sh`. The scripts are executable: the recipe runs its
/// `prepare-sdk-<arch>.sh` directly.
///
/// The directory is named by the content, so another emb version gets its
/// own. A copy already there is used only when every file still holds what the
/// program carries; anything else in the cache directory is rewritten, not
/// run.
Future<File> materializeEngineRecipe(
  Directory cacheDir, {
  Map<String, String> files = engineRecipeFiles,
}) async {
  final names = files.keys.toList()..sort();
  final hash = contentHash([
    for (final n in names) ...[n, files[n]!],
  ]);
  final dir = Directory(p.join(cacheDir.path, 'engine-recipe', hash));
  final script = File(p.join(dir.path, 'build-engine.sh'));

  bool intact() {
    for (final n in names) {
      final f = File(p.join(dir.path, n));
      if (!f.existsSync() || f.readAsStringSync() != files[n]) return false;
    }
    return true;
  }

  if (intact()) return script;

  // Write beside the target and rename, so that a second emb never runs a
  // half-written script.
  dir.parent.createSync(recursive: true);
  final staging = dir.parent.createTempSync('.$hash-');
  for (final n in names) {
    File(p.join(staging.path, n)).writeAsStringSync(files[n]!);
  }
  if (!Platform.isWindows) {
    final r = await Process.run('chmod', [
      '755',
      for (final n in names) p.join(staging.path, n),
    ]);
    if (r.exitCode != 0) {
      staging.deleteSync(recursive: true);
      throw FileSystemException(
        'could not make the engine recipe executable: ${r.stderr}',
        staging.path,
      );
    }
  }
  if (dir.existsSync()) dir.deleteSync(recursive: true);
  try {
    staging.renameSync(dir.path);
  } on FileSystemException {
    // Another emb put its copy there first.
    staging.deleteSync(recursive: true);
    if (!intact()) rethrow;
  }
  return script;
}
