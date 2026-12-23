import 'dart:io';

import 'package:emb_cli/src/engine/engine_recipe.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('emb-engine-recipe-test-');
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  File recipeUnder(String root) => File(
    p.join(tmp.path, root, 'tool', 'engine', 'build-engine.sh'),
  )..createSync(recursive: true);

  Directory dir(String name) =>
      Directory(p.join(tmp.path, name))..createSync(recursive: true);

  Future<Uri?> noPackage(Uri _) async => null;

  test('EMB_ENGINE_BUILD_SCRIPT wins, whether or not it exists', () async {
    recipeUnder('cwd');
    final f = await resolveEngineBuildScript(
      environment: {'EMB_ENGINE_BUILD_SCRIPT': '/opt/recipe.sh'},
      currentDirectory: dir('cwd'),
      resolvePackageUri: noPackage,
      programPaths: const [],
    );
    expect(f.path, '/opt/recipe.sh');
  });

  test('an empty EMB_ENGINE_BUILD_SCRIPT is ignored', () async {
    final recipe = recipeUnder('cwd');
    final f = await resolveEngineBuildScript(
      environment: {'EMB_ENGINE_BUILD_SCRIPT': ''},
      currentDirectory: dir('cwd'),
      resolvePackageUri: noPackage,
      programPaths: const [],
    );
    expect(f.path, recipe.path);
  });

  test('an emb_cli checkout as the current directory', () async {
    final recipe = recipeUnder('cwd');
    final f = await resolveEngineBuildScript(
      environment: const {},
      currentDirectory: dir('cwd'),
      resolvePackageUri: noPackage,
      programPaths: const [],
    );
    expect(f.path, recipe.path);
  });

  test('the emb_cli package, from any other directory', () async {
    final recipe = recipeUnder('pkg');
    final lib = File(p.join(tmp.path, 'pkg', 'lib', 'emb_cli.dart'))
      ..createSync(recursive: true);
    final f = await resolveEngineBuildScript(
      environment: const {},
      currentDirectory: dir('elsewhere'),
      resolvePackageUri: (uri) async {
        expect(uri.toString(), 'package:emb_cli/emb_cli.dart');
        return lib.uri;
      },
      programPaths: const [],
    );
    expect(f.path, recipe.path);
  });

  test('above the running program, when there is no package', () async {
    final recipe = recipeUnder('install');
    final f = await resolveEngineBuildScript(
      environment: const {},
      currentDirectory: dir('elsewhere'),
      resolvePackageUri: (_) async => throw UnsupportedError('compiled'),
      programPaths: [p.join(tmp.path, 'install', 'bin', 'emb')],
    );
    expect(f.path, recipe.path);
  });

  test('nothing found names the path under the current directory', () async {
    final cwd = dir('elsewhere');
    final f = await resolveEngineBuildScript(
      environment: const {},
      currentDirectory: cwd,
      resolvePackageUri: noPackage,
      programPaths: [p.join(tmp.path, 'nowhere', 'bin', 'emb')],
    );
    expect(f.path, p.join(cwd.path, 'tool', 'engine', 'build-engine.sh'));
    expect(f.existsSync(), isFalse);
  });
}
