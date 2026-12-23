import 'dart:async';
import 'dart:io';

import 'package:emb_cli/src/cache/cas.dart';
import 'package:emb_cli/src/cache/store.dart';
import 'package:emb_cli/src/engine/engine_artifacts.dart';
import 'package:emb_cli/src/engine/engine_builder.dart';
import 'package:emb_cli/src/engine/engine_toolchain.dart';
import 'package:emb_cli/src/workspace/workspace.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// A [Cas] with nothing published: any download is a failure, as it is for an
/// engine commit that has no prebuilt.
class _NoPrebuiltCas extends Cas {
  _NoPrebuiltCas(super.root);
  int calls = 0;
  @override
  Future<File> ensure(String url, {String? expectedSha}) async {
    calls++;
    throw StateError('404 $url');
  }
}

/// A fake recipe: the fetch phase makes a source tree, the build phase the
/// files of a real `engine-sdk/`, in the layout build-engine.sh leaves.
Future<ProcessResult> _recipe(
  String exe,
  List<String> args, {
  String? workingDirectory,
  Map<String, String>? environment,
}) async {
  final out = Directory(args.last)..createSync(recursive: true);
  if (args[1] == 'fetch') {
    Directory(p.join(out.path, 'engine', 'src')).createSync(recursive: true);
    return ProcessResult(0, 0, '', '');
  }
  for (final f in [
    'lib/libflutter_engine.so',
    'data/icudtl.dat',
    'bin/gen_snapshot',
    'clang_x64/bin/gen_snapshot',
  ]) {
    File(p.join(out.path, 'engine-sdk', f))
      ..createSync(recursive: true)
      ..writeAsStringSync(f);
  }
  return ProcessResult(0, 0, '', '');
}

void main() {
  late Directory tmp;
  late Store store;
  late File script;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('emb-engine-builder-test-');
    store = Store(Directory(p.join(tmp.path, 'cache')));
    script = File(p.join(tmp.path, 'build-engine.sh'))
      ..writeAsStringSync('#!/bin/sh\n');
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  /// A fake recipe that writes a minimal engine-sdk tree into the out dir.
  EngineProcessRunner fakeRecipe({required List<int> callCount}) {
    return (exe, args, {workingDirectory, environment}) async {
      final out = Directory(args.last)..createSync(recursive: true);
      if (args[1] == 'fetch') {
        Directory(
          p.join(out.path, 'engine', 'src'),
        ).createSync(recursive: true);
        return ProcessResult(0, 0, '', '');
      }
      callCount[0]++;
      File(p.join(out.path, 'engine-sdk', 'libflutter_engine.so'))
        ..createSync(recursive: true)
        ..writeAsStringSync('elf');
      return ProcessResult(0, 0, '', '');
    };
  }

  test('builds once, adopts into the store, and reuses the cache', () async {
    final calls = [0];
    final builder = EngineBuilder(
      store: store,
      buildScript: script,
      runProcess: fakeRecipe(callCount: calls),
    );

    final first = await builder.build(
      commit: 'abc',
      arch: 'arm64',
      mode: 'release',
    );
    expect(first.status, EngineBuildStatus.built);
    expect(calls[0], 1);
    expect(first.storeRoot, isNotNull);
    expect(
      File(
        p.join(first.storeRoot!.path, 'engine-sdk', 'libflutter_engine.so'),
      ).existsSync(),
      isTrue,
    );

    final second = await builder.build(
      commit: 'abc',
      arch: 'arm64',
      mode: 'release',
    );
    expect(second.status, EngineBuildStatus.cached);
    expect(calls[0], 1, reason: 'a cache hit must not re-run the recipe');
  });

  test('reports unsupported when the recipe script is missing', () async {
    final builder = EngineBuilder(
      store: store,
      buildScript: File(p.join(tmp.path, 'does-not-exist.sh')),
    );
    final r = await builder.build(
      commit: 'abc',
      arch: 'arm64',
      mode: 'release',
    );
    expect(r.status, EngineBuildStatus.unsupported);
  });

  test('reports unsupported for a non-linux target', () async {
    final builder = EngineBuilder(store: store, buildScript: script);
    final r = await builder.build(
      commit: 'abc',
      arch: 'arm64',
      mode: 'release',
      profile: const ToolchainProfile(os: TargetOs.android, libc: Libc.bionic),
    );
    expect(r.status, EngineBuildStatus.unsupported);
  });

  test('reports failed when the recipe exits non-zero', () async {
    final builder = EngineBuilder(
      store: store,
      buildScript: script,
      runProcess: (exe, args, {workingDirectory, environment}) async =>
          ProcessResult(0, 2, '', 'boom'),
    );
    final r = await builder.build(
      commit: 'abc',
      arch: 'arm64',
      mode: 'release',
    );
    expect(r.status, EngineBuildStatus.failed);
  });

  test('an online build fetches the source when the store has none', () async {
    final phases = <String>[];
    final srcDirs = <String?>[];
    final builder = EngineBuilder(
      store: store,
      buildScript: script,
      runProcess: (exe, args, {workingDirectory, environment}) async {
        phases.add(args[1]);
        final out = Directory(args.last)..createSync(recursive: true);
        if (args[1] == 'fetch') {
          Directory(
            p.join(out.path, 'engine', 'src'),
          ).createSync(recursive: true);
        } else {
          srcDirs.add(environment?['EMB_SRC_DIR']);
          File(p.join(out.path, 'engine-sdk', 'libflutter_engine.so'))
            ..createSync(recursive: true)
            ..writeAsStringSync('elf');
        }
        return ProcessResult(0, 0, '', '');
      },
    );

    final first = await builder.build(
      commit: 'abc',
      arch: 'x86_64',
      mode: 'release',
    );
    expect(first.status, EngineBuildStatus.built);
    expect(phases, ['fetch', 'build']);
    final closure = store.rootOf(EngineBuilder.srcKind, 'abc');
    expect(srcDirs.single, closure.path);
    expect(
      Directory(p.join(closure.path, 'engine', 'src')).existsSync(),
      isTrue,
    );

    // A second mode of the same commit builds from the closure already there.
    final second = await builder.build(
      commit: 'abc',
      arch: 'x86_64',
      mode: 'debug',
    );
    expect(second.status, EngineBuildStatus.built);
    expect(phases, ['fetch', 'build', 'build']);
  });

  test('a failed fetch stops the build, says why, and is resumed', () async {
    final outs = <String>[];
    var fail = true;
    final builder = EngineBuilder(
      store: store,
      buildScript: script,
      runProcess: (exe, args, {workingDirectory, environment}) async {
        final out = Directory(args.last)..createSync(recursive: true);
        if (args[1] == 'fetch') {
          outs.add(out.path);
          if (fail) {
            File(p.join(out.path, 'partial')).writeAsStringSync('x');
            return ProcessResult(0, 1, '', 'noise\nfatal: no route to host\n');
          }
          Directory(
            p.join(out.path, 'engine', 'src'),
          ).createSync(recursive: true);
        } else {
          File(p.join(out.path, 'engine-sdk', 'libflutter_engine.so'))
            ..createSync(recursive: true)
            ..writeAsStringSync('elf');
        }
        return ProcessResult(0, 0, '', '');
      },
    );

    final failed = await builder.build(
      commit: 'abc',
      arch: 'x86_64',
      mode: 'release',
    );
    expect(failed.status, EngineBuildStatus.failed);
    expect(failed.message, contains('(fetch) exited 1'));
    expect(failed.message, contains('fatal: no route to host'));
    expect(failed.message, contains(outs.single));
    expect(store.rootOf(EngineBuilder.srcKind, 'abc').existsSync(), isFalse);

    fail = false;
    final ok = await builder.build(
      commit: 'abc',
      arch: 'x86_64',
      mode: 'release',
    );
    expect(ok.status, EngineBuildStatus.built);
    expect(outs, hasLength(2));
    expect(outs[1], outs[0], reason: 'the partial checkout is picked up');
    expect(
      File(
        p.join(store.rootOf(EngineBuilder.srcKind, 'abc').path, 'partial'),
      ).existsSync(),
      isTrue,
    );
  });

  test('the trees are made beside the store, not in the system temp', () async {
    final outs = <String>[];
    final builder = EngineBuilder(
      store: store,
      buildScript: script,
      runProcess: (exe, args, {workingDirectory, environment}) async {
        outs.add(args.last);
        final out = Directory(args.last)..createSync(recursive: true);
        if (args[1] == 'fetch') {
          Directory(
            p.join(out.path, 'engine', 'src'),
          ).createSync(recursive: true);
        } else {
          File(p.join(out.path, 'engine-sdk', 'libflutter_engine.so'))
            ..createSync(recursive: true)
            ..writeAsStringSync('elf');
        }
        return ProcessResult(0, 0, '', '');
      },
    );
    await builder.build(commit: 'abc', arch: 'x86_64', mode: 'release');
    expect(outs, hasLength(2));
    for (final out in outs) {
      expect(p.isWithin(store.root.path, out), isTrue, reason: out);
      expect(Directory(out).existsSync(), isFalse, reason: 'moved, not copied');
    }
  });

  test('a failed build says why and leaves no tree behind', () async {
    late String buildOut;
    final builder = EngineBuilder(
      store: store,
      buildScript: script,
      runProcess: (exe, args, {workingDirectory, environment}) async {
        final out = Directory(args.last)..createSync(recursive: true);
        if (args[1] == 'fetch') {
          Directory(
            p.join(out.path, 'engine', 'src'),
          ).createSync(recursive: true);
          return ProcessResult(0, 0, '', '');
        }
        buildOut = out.path;
        return ProcessResult(0, 4, '', 'ninja: build stopped\n');
      },
    );
    final r = await builder.build(
      commit: 'abc',
      arch: 'x86_64',
      mode: 'release',
    );
    expect(r.status, EngineBuildStatus.failed);
    expect(r.message, contains('(build) exited 4: ninja: build stopped'));
    expect(Directory(buildOut).existsSync(), isFalse);
  });

  group('runEngineRecipe', () {
    test('hands over every line as it arrives and keeps only a tail', () async {
      final lines = <String>[];
      final r = await runEngineRecipe(
        'bash',
        const [
          '-c',
          r'''
for i in $(seq 1 500); do echo "out $i"; done
echo "why it stopped" >&2
exit 7
''',
        ],
        onLine: lines.add,
        tailLines: 10,
      );
      expect(r.exitCode, 7);
      expect(lines, hasLength(501));
      expect(lines.where((l) => l.startsWith('out ')), hasLength(500));
      expect(lines, contains('why it stopped'));
      expect(r.stdout, isEmpty);
      expect('${r.stderr}'.split('\n'), hasLength(10));
    });

    test('a line arrives while the recipe is still running', () async {
      final seen = Completer<void>();
      final sw = Stopwatch()..start();
      Duration? at;
      final done = runEngineRecipe(
        'bash',
        ['-c', 'echo early; sleep 2; echo late'],
        onLine: (l) {
          if (l == 'early' && !seen.isCompleted) {
            at = sw.elapsed;
            seen.complete();
          }
        },
      );
      await seen.future.timeout(const Duration(seconds: 2));
      await done;
      expect(at, lessThan(const Duration(seconds: 1)));
      expect(sw.elapsed, greaterThan(const Duration(seconds: 1)));
    });

    test('ninja reports on stdout: its last line is the reason', () async {
      final builder = EngineBuilder(store: store, buildScript: script);
      script.writeAsStringSync(
        r'''
case "$1" in
  fetch) mkdir -p "$6/engine/src" ;;
  build)
    echo "[build-engine build] gn" >&2
    sleep 0.2
    echo "ninja: build stopped: subcommand failed."
    exit 1 ;;
esac
''',
      );
      final r = await builder.build(
        commit: 'abc',
        arch: 'x86_64',
        mode: 'release',
      );
      expect(r.status, EngineBuildStatus.failed);
      expect(
        r.message,
        contains('(build) exited 1: ninja: build stopped: subcommand failed.'),
      );
    });

    test('the builder passes the lines of the recipe to onOutput', () async {
      final lines = <String>[];
      script.writeAsStringSync(
        r'''
echo "phase $1"
case "$1" in
  fetch) mkdir -p "$6/engine/src" ;;
  build) mkdir -p "$6/engine-sdk" ;;
esac
''',
      );
      final builder = EngineBuilder(
        store: store,
        buildScript: script,
        onOutput: lines.add,
      );
      final r = await builder.build(
        commit: 'abc',
        arch: 'x86_64',
        mode: 'release',
      );
      expect(r.status, EngineBuildStatus.built);
      expect(lines, ['phase fetch', 'phase build']);
    });
  });

  group('store key', () {
    test('a glibc build takes the key a fetched prebuilt has', () async {
      final builder = EngineBuilder(
        store: store,
        buildScript: script,
        runProcess: _recipe,
      );
      final r = await builder.build(
        commit: 'abc',
        arch: 'x86_64',
        mode: 'release',
      );
      expect(r.status, EngineBuildStatus.built);
      final key = EngineArtifacts.engineKey('release', 'x86_64', 'abc');
      expect(key, 'abc-x86_64-release');
      expect(store.has(EngineBuilder.kind, key), isTrue);
      expect(r.storeRoot!.path, store.rootOf(EngineBuilder.kind, key).path);
      expect(
        store.has(EngineBuilder.kind, 'abc-linux-x86_64-release-glibc'),
        isFalse,
      );
    });

    // What `emb build` and `emb bundle` do: EngineArtifacts.fetch, which
    // reported "No published prebuilt" for an engine that had just been built.
    test(
      'the engine lookup finds a source build and downloads nothing',
      () async {
        final builder = EngineBuilder(
          store: store,
          buildScript: script,
          runProcess: _recipe,
        );
        await builder.build(commit: 'abc', arch: 'x86_64', mode: 'release');

        final ws = Directory(p.join(tmp.path, 'ws'))..createSync();
        final cas = _NoPrebuiltCas(Directory(p.join(tmp.path, 'cache')));
        final engine = EngineArtifacts(Workspace(ws), cas: cas, store: store);
        addTearDown(engine.close);

        expect(
          engine.isCached(runtime: 'release', arch: 'x86_64', commit: 'abc'),
          isTrue,
        );
        final r = await engine.fetch(
          runtime: 'release',
          arch: 'x86_64',
          commit: 'abc',
        );
        expect(r.status, EngineFetchStatus.fetched, reason: r.message);
        expect(cas.calls, 0);

        // The bundle is staged from the build's flat `engine-sdk/` layout.
        expect(
          File(
            p.join(r.bundleDir!, 'lib', 'libflutter_engine.so'),
          ).readAsStringSync(),
          'lib/libflutter_engine.so',
        );
        expect(
          File(p.join(r.bundleDir!, 'data', 'icudtl.dat')).existsSync(),
          isTrue,
        );
        // And the SDK link AotBuilder scans holds both gen_snapshots.
        final link = p.join(
          Workspace(ws).platformDir('flutter-engine').path,
          'abc',
          'engine-sdk-release-x86_64',
        );
        for (final gen in ['bin', 'clang_x64/bin']) {
          expect(
            File(p.join(link, 'engine-sdk', gen, 'gen_snapshot')).existsSync(),
            isTrue,
            reason: gen,
          );
        }

        // Another mode of the same commit was not built, and is not found.
        final other = await engine.fetch(
          runtime: 'debug',
          arch: 'x86_64',
          commit: 'abc',
        );
        expect(other.status, EngineFetchStatus.unavailable);
      },
    );

    test(
      'a musl build keeps its profile key, apart from the prebuilt',
      () async {
        final builder = EngineBuilder(
          store: store,
          buildScript: script,
          runProcess: _recipe,
        );
        const musl = ToolchainProfile(
          os: TargetOs.linux,
          libc: Libc.musl,
          sysrootId: 'poky',
        );
        final r = await builder.build(
          commit: 'abc',
          arch: 'arm64',
          mode: 'release',
          profile: musl,
        );
        expect(r.status, EngineBuildStatus.built);
        expect(
          store.has(EngineBuilder.kind, 'abc-linux-arm64-release-musl-poky'),
          isTrue,
        );
        expect(store.has(EngineBuilder.kind, 'abc-arm64-release'), isFalse);
      },
    );

    test('a build under the old key is moved, not rebuilt', () async {
      const oldKey = 'abc-linux-x86_64-release-glibc';
      final old = Directory(p.join(tmp.path, 'old'));
      File(p.join(old.path, 'engine-sdk', 'lib', 'libflutter_engine.so'))
        ..createSync(recursive: true)
        ..writeAsStringSync('built earlier');
      await store.adopt(
        kind: EngineBuilder.kind,
        key: oldKey,
        existingDir: old,
      );

      var ran = 0;
      final builder = EngineBuilder(
        store: store,
        buildScript: script,
        runProcess: (exe, args, {workingDirectory, environment}) async {
          ran++;
          return ProcessResult(0, 1, '', '');
        },
      );
      final r = await builder.build(
        commit: 'abc',
        arch: 'x86_64',
        mode: 'release',
      );
      expect(r.status, EngineBuildStatus.cached);
      expect(ran, 0);
      expect(store.has(EngineBuilder.kind, 'abc-x86_64-release'), isTrue);
      expect(
        File(
          p.join(
            r.storeRoot!.path,
            'engine-sdk',
            'lib',
            'libflutter_engine.so',
          ),
        ).readAsStringSync(),
        'built earlier',
      );
      expect(store.entryDir(EngineBuilder.kind, oldKey).existsSync(), isFalse);
    });
  });

  // The recipe is a bash script; `/bin/sh` is dash on Debian and Ubuntu.
  test('both phases run the recipe with bash, not /bin/sh', () async {
    final exes = <String>[];
    final builder = EngineBuilder(
      store: store,
      buildScript: script,
      runProcess: (exe, args, {workingDirectory, environment}) async {
        exes.add(exe);
        expect(args.first, script.path);
        final out = Directory(args.last)..createSync(recursive: true);
        if (args[1] == 'fetch') {
          Directory(
            p.join(out.path, 'engine', 'src'),
          ).createSync(recursive: true);
        } else {
          File(p.join(out.path, 'engine-sdk', 'libflutter_engine.so'))
            ..createSync(recursive: true)
            ..writeAsStringSync('elf');
        }
        return ProcessResult(0, 0, '', '');
      },
    );
    await builder.build(commit: 'abc', arch: 'x86_64', mode: 'release');
    expect(exes, ['bash', 'bash']);
  });

  test(
    'offline-strict runs the recipe with bash inside the namespace',
    () async {
      List<String>? wrapped;
      final builder = EngineBuilder(
        store: store,
        buildScript: script,
        runProcess: (exe, args, {workingDirectory, environment}) async {
          if (exe == 'unshare' && args.length == 3) {
            return ProcessResult(0, 0, '', '');
          }
          final out = Directory(args.last)..createSync(recursive: true);
          if (exe == 'unshare') {
            wrapped = args;
            File(p.join(out.path, 'engine-sdk', 'libflutter_engine.so'))
              ..createSync(recursive: true)
              ..writeAsStringSync('elf');
          } else {
            Directory(
              p.join(out.path, 'engine', 'src'),
            ).createSync(recursive: true);
          }
          return ProcessResult(0, 0, '', '');
        },
      );
      await builder.fetch(commit: 'abc', arch: 'x86_64', mode: 'release');
      await builder.build(
        commit: 'abc',
        arch: 'x86_64',
        mode: 'release',
        strict: true,
      );
      final at = wrapped!.indexOf(script.path);
      expect(wrapped![at - 1], 'bash');
      expect(wrapped, isNot(contains('/bin/sh')));
    },
  );

  test('a host with no bash is told so', () async {
    final builder = EngineBuilder(
      store: store,
      buildScript: script,
      runProcess: (exe, args, {workingDirectory, environment}) async =>
          throw ProcessException(exe, args, 'No such file or directory', 2),
    );
    final r = await builder.build(
      commit: 'abc',
      arch: 'x86_64',
      mode: 'release',
    );
    expect(r.status, EngineBuildStatus.unsupported);
    expect(r.message, contains('could not run bash'));
    expect(r.message, contains('needs bash on PATH'));
  });

  test('the shipped recipe parses under bash', () async {
    final r = await Process.run('bash', [
      '-n',
      p.join('tool', 'engine', 'build-engine.sh'),
    ]);
    expect(r.exitCode, 0, reason: '${r.stderr}');
  });

  test('offline build requires a fetched closure; fetch then build', () async {
    final phases = <String>[];
    EngineProcessRunner recorder() {
      return (exe, args, {workingDirectory, environment}) async {
        // args = [script, phase, mode, arch, commit, libc, out]
        final phase = args[1];
        phases.add(phase);
        final out = Directory(args.last)..createSync(recursive: true);
        if (phase == 'fetch') {
          Directory(
            p.join(out.path, 'flutter', 'engine', 'src'),
          ).createSync(recursive: true);
        } else {
          File(p.join(out.path, 'engine-sdk', 'libflutter_engine.so'))
            ..createSync(recursive: true)
            ..writeAsStringSync('elf');
        }
        return ProcessResult(0, 0, '', '');
      };
    }

    final builder = EngineBuilder(
      store: store,
      buildScript: script,
      runProcess: recorder(),
    );

    // No closure yet → an offline build is blocked (no network to fetch).
    final blocked = await builder.build(
      commit: 'abc',
      arch: 'arm64',
      mode: 'release',
      offline: true,
    );
    expect(blocked.status, EngineBuildStatus.unsupported);
    expect(phases, isEmpty);

    // Fetch the closure, then the offline build succeeds.
    final fetched = await builder.fetch(
      commit: 'abc',
      arch: 'arm64',
      mode: 'release',
    );
    expect(fetched.status, EngineBuildStatus.built);

    final built = await builder.build(
      commit: 'abc',
      arch: 'arm64',
      mode: 'release',
      offline: true,
    );
    expect(built.status, EngineBuildStatus.built);
    expect(phases, containsAllInOrder(<String>['fetch', 'build']));
  });

  test(
    'offline-strict refuses when no network namespace is available',
    () async {
      final builder = EngineBuilder(
        store: store,
        buildScript: script,
        runProcess: (exe, args, {workingDirectory, environment}) async {
          if (exe == 'unshare') return ProcessResult(0, 1, '', 'no userns');
          final out = Directory(args.last)..createSync(recursive: true);
          if (args[1] == 'fetch') {
            Directory(
              p.join(out.path, 'flutter', 'engine', 'src'),
            ).createSync(recursive: true);
          }
          return ProcessResult(0, 0, '', '');
        },
      );
      await builder.fetch(commit: 'abc', arch: 'arm64', mode: 'release');
      final r = await builder.build(
        commit: 'abc',
        arch: 'arm64',
        mode: 'release',
        strict: true,
      );
      expect(r.status, EngineBuildStatus.unsupported);
      expect(r.message, contains('network namespace'));
    },
  );

  test('offline-strict wraps the build in a network namespace', () async {
    var wrapped = false;
    final builder = EngineBuilder(
      store: store,
      buildScript: script,
      runProcess: (exe, args, {workingDirectory, environment}) async {
        if (exe == 'unshare' && args.length == 3) {
          return ProcessResult(0, 0, '', ''); // the availability probe
        }
        final out = Directory(args.last)..createSync(recursive: true);
        if (exe == 'unshare') {
          wrapped = true; // the netns-wrapped build phase
          File(p.join(out.path, 'engine-sdk', 'libflutter_engine.so'))
            ..createSync(recursive: true)
            ..writeAsStringSync('elf');
        } else {
          Directory(
            p.join(out.path, 'flutter', 'engine', 'src'),
          ).createSync(recursive: true); // the fetch phase
        }
        return ProcessResult(0, 0, '', '');
      },
    );
    await builder.fetch(commit: 'abc', arch: 'arm64', mode: 'release');
    final r = await builder.build(
      commit: 'abc',
      arch: 'arm64',
      mode: 'release',
      strict: true,
    );
    expect(wrapped, isTrue);
    expect(r.status, EngineBuildStatus.built);
  });

  test(
    'an alpine musl build passes the resolved sysroot to the recipe',
    () async {
      Map<String, String>? seenEnv;
      final sysroot = Directory(p.join(tmp.path, 'alpine-sysroot'))
        ..createSync(recursive: true);
      final builder = EngineBuilder(
        store: store,
        buildScript: script,
        alpineSysroot: ({required arch}) async => sysroot,
        runProcess: (exe, args, {workingDirectory, environment}) async {
          seenEnv = environment;
          final out = Directory(args.last)..createSync(recursive: true);
          File(p.join(out.path, 'engine-sdk', 'libflutter_engine.so'))
            ..createSync(recursive: true)
            ..writeAsStringSync('elf');
          return ProcessResult(0, 0, '', '');
        },
      );
      final r = await builder.build(
        commit: 'abc',
        arch: 'arm64',
        mode: 'release',
        profile: const ToolchainProfile(
          os: TargetOs.linux,
          libc: Libc.musl,
          sysrootId: 'alpine',
        ),
      );
      expect(r.status, EngineBuildStatus.built);
      expect(seenEnv?['EMB_SYSROOT_DIR'], sysroot.path);
      expect(seenEnv?['EMB_SYSROOT_ID'], 'alpine');
    },
  );
}
