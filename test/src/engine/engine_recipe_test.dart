import 'dart:io';

import 'package:emb_cli/src/engine/engine_recipe.dart';
import 'package:emb_cli/src/engine/engine_recipe_assets.g.dart';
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

  group('a compiled emb, with no emb_cli tree to find', () {
    Future<File> resolve(Directory cache) => resolveEngineBuildScript(
      environment: const {},
      currentDirectory: dir('elsewhere'),
      resolvePackageUri: noPackage,
      programPaths: [p.join(tmp.path, 'nowhere', 'bin', 'emb')],
      cacheDir: cache,
    );

    test('writes out the recipe it carries, and runs from that', () async {
      final cache = dir('cache');
      final f = await resolve(cache);
      expect(p.isWithin(p.join(cache.path, 'engine-recipe'), f.path), isTrue);
      expect(p.basename(f.path), 'build-engine.sh');
      for (final e in engineRecipeFiles.entries) {
        final written = File(p.join(f.parent.path, e.key));
        expect(written.readAsStringSync(), e.value, reason: e.key);
        // The recipe runs prepare-sdk-<arch>.sh directly: `[ -x "$prep" ]`.
        expect(written.statSync().mode & 0x49, 0x49, reason: '${e.key} +x');
      }
      // It is the real script: bash parses it and it gets as far as its own
      // argument check.
      final r = await Process.run('bash', [f.path]);
      expect(r.exitCode, isNot(0));
      expect('${r.stderr}', contains('phase: fetch|build'));
    });

    test('a second call reuses the copy', () async {
      final cache = dir('cache');
      final first = await resolve(cache);
      final stamp = first.lastModifiedSync();
      final second = await resolve(cache);
      expect(second.path, first.path);
      expect(second.lastModifiedSync(), stamp);
      expect(first.parent.parent.listSync(), hasLength(1));
    });

    test('a copy that was changed on disk is rewritten, not run', () async {
      final cache = dir('cache');
      final f = await resolve(cache);
      f.writeAsStringSync('#!/bin/sh\necho planted\n');
      File(p.join(f.parent.path, 'prepare-sdk-arm64.sh')).deleteSync();

      final again = await resolve(cache);
      expect(again.path, f.path);
      expect(
        again.readAsStringSync(),
        engineRecipeFiles['build-engine.sh'],
      );
      expect(
        File(p.join(f.parent.path, 'prepare-sdk-arm64.sh')).existsSync(),
        isTrue,
      );
    });

    test('other content gets another directory', () async {
      final cache = dir('cache');
      final a = await materializeEngineRecipe(
        cache,
        files: const {'build-engine.sh': 'one\n'},
      );
      final b = await materializeEngineRecipe(
        cache,
        files: const {'build-engine.sh': 'two\n'},
      );
      expect(a.path, isNot(b.path));
      expect(a.readAsStringSync(), 'one\n');
      expect(b.readAsStringSync(), 'two\n');
    });
  });

  // The program carries a copy of tool/engine/*.sh; this fails when a script
  // was edited and `dart run tool/gen_engine_recipe.dart` was not run.
  test('the recipe carried in the program matches tool/engine', () {
    final onDisk = {
      for (final f in Directory(
        p.join('tool', 'engine'),
      ).listSync().whereType<File>())
        if (f.path.endsWith('.sh')) p.basename(f.path): f.readAsStringSync(),
    };
    expect(engineRecipeFiles.keys.toSet(), onDisk.keys.toSet());
    for (final e in onDisk.entries) {
      expect(
        engineRecipeFiles[e.key],
        e.value,
        reason: '${e.key} differs: run `dart run tool/gen_engine_recipe.dart`',
      );
    }
    expect(engineRecipeFiles, contains('build-engine.sh'));
  });
}
