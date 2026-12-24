import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:args/command_runner.dart';
import 'package:emb_cli/src/aot/aot_builder.dart';
import 'package:emb_cli/src/bundle/bundle_builder.dart';
import 'package:emb_cli/src/commands/cross_command.dart';
import 'package:emb_cli/src/cross/cross_keys.dart';
import 'package:emb_cli/src/cross/cross_profile.dart';
import 'package:emb_cli/src/cross/cross_target.dart';
import 'package:emb_cli/src/cross/dockerfile_emitter.dart';
import 'package:emb_cli/src/cross/process_runner.dart';
import 'package:emb_cli/src/cross/source_checkout.dart';
import 'package:emb_cli/src/engine/engine_artifacts.dart';
import 'package:emb_cli/src/host/host_info.dart';
import 'package:emb_cli/src/workspace/workspace.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Captures `info` lines so a `--json` envelope can be parsed back.
class _CaptureLogger extends Logger {
  _CaptureLogger() : super(level: Level.quiet);

  final StringBuffer buffer = StringBuffer();
  @override
  void info(String? message, {LogStyle? style}) => buffer.writeln(message);

  /// Errors land in the same buffer: a test asserting on a failure message
  /// should not have to know which channel it came out of. `runJson` only ever
  /// reads a successful run's JSON, so nothing is muddied by this.
  final StringBuffer errors = StringBuffer();
  @override
  void err(String? message, {LogStyle? style}) => errors.writeln(message);

  @override
  void warn(String? message, {String tag = 'WARN', LogStyle? style}) =>
      errors.writeln(message);
}

/// An engine that records what it is asked to fetch.
class _RecordingEngine extends EngineArtifacts {
  _RecordingEngine(super.workspace, this.fetches);
  final List<String> fetches;

  @override
  Future<EngineFetchResult> fetch({
    required String runtime,
    required String arch,
    required String commit,
    bool clean = false,
  }) async {
    fetches.add('$runtime/$arch@$commit');
    return EngineFetchResult(
      runtime: runtime,
      arch: arch,
      status: EngineFetchStatus.fetched,
    );
  }
}

/// An AOT step that builds nothing: a debug build only asks for assets.
class _AssetsOnlyAot extends AotBuilder {
  _AssetsOnlyAot(super.workspace, HostInfo host) : super(host: host);

  @override
  Future<bool> buildAssets({
    required String appPath,
    required String mode,
    String? arch,
  }) async => true;
}

/// A bundle with nothing in it: an empty lib/ passes the bundle audit.
class _EmptyBundle extends BundleBuilder {
  const _EmptyBundle(super.workspace);

  @override
  BundleResult assemble({
    required String appPath,
    required String mode,
    required String arch,
    required String outputDir,
  }) {
    for (final d in ['data', 'lib']) {
      Directory(p.join(outputDir, d)).createSync(recursive: true);
    }
    return BundleResult(success: true, outputDir: outputDir);
  }
}

/// Thrown by a fake process runner to end a command early.
class _Stop implements Exception {
  const _Stop();
}

const _host = HostInfo(
  os: HostOs.linux,
  machineArch: 'x86_64',
  archAliases: {'x86_64', 'x64', 'amd64'},
  hostType: 'fedora',
  versionId: '43',
);

/// A 64-byte ELF64 file header of type ET_EXEC: the least the embedder
/// search accepts as a program.
final _fakeExecutable = Uint8List(64)
  ..setAll(0, [0x7f, 0x45, 0x4c, 0x46, 2, 1])
  ..[16] = 2;

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('emb_xcmd_'));
  tearDown(() => tmp.deleteSync(recursive: true));

  Future<int?> run(List<String> args) {
    final runner = CommandRunner<int>('emb', 'test')
      ..addCommand(
        CrossCommand(
          logger: Logger(level: Level.quiet),
          host: _host,
        ),
      );
    return runner.run(args);
  }

  Future<(int?, Map<String, dynamic>)> runJson(List<String> args) async {
    final logger = _CaptureLogger();
    final runner = CommandRunner<int>('emb', 'test')
      ..addCommand(CrossCommand(logger: logger, host: _host));
    final code = await runner.run(args);
    return (code, jsonDecode(logger.buffer.toString()) as Map<String, dynamic>);
  }

  Directory pkgWith(String name, String embYaml) {
    final pkg = Directory(p.join(tmp.path, name))..createSync();
    File(p.join(pkg.path, 'emb.yaml')).writeAsStringSync(embYaml);
    return pkg;
  }

  test('usage error with no package argument', () async {
    expect(await run(['cross']), ExitCode.usage.code);
  });

  test('usage error when the dir has no manifest', () async {
    expect(await run(['cross', tmp.path]), ExitCode.usage.code);
  });

  test('usage error when the manifest has no cross: block', () async {
    final pkg = pkgWith('a', 'id: a\ntype: app\n');
    expect(await run(['cross', pkg.path]), ExitCode.usage.code);
  });

  test('usage error on an unknown provider token (G-03)', () async {
    final pkg = pkgWith('b', 'id: b\ntype: app\ncross:\n  provider: nope\n');
    expect(await run(['cross', pkg.path]), ExitCode.usage.code);
  });

  test('--publish without --image fails fast before any resolve', () async {
    final pkg = pkgWith(
      'pub',
      'id: pub\ntype: app\ncross:\n  provider: arm-gnu\n'
          '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n',
    );
    // No --image, so it must error without downloading anything.
    expect(await run(['cross', pkg.path, '--publish']), ExitCode.usage.code);
  });

  test('a malformed --define fails fast before any resolve', () async {
    final pkg = pkgWith(
      'defbad',
      'id: defbad\ntype: app\ncross:\n  provider: arm-gnu\n'
          '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n',
    );
    expect(
      await run(['cross', pkg.path, '-D', 'NO_EQUALS']),
      ExitCode.usage.code,
    );
  });

  test('--define overrides plan cleanly through --dry-run', () async {
    final pkg = pkgWith(
      'defok',
      'id: defok\ntype: app\ncross:\n  provider: arm-gnu\n'
          '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n'
          '  defines:\n    ENABLE_SENTRY: OFF\n'
          '  backends:\n    wayland-egl:\n'
          '      BUILD_BACKEND_WAYLAND_EGL: ON\n'
          '      ENABLE_SENTRY: OFF\n',
    );
    expect(
      await run(['cross', '--dry-run', pkg.path, '-D', 'ENABLE_SENTRY=ON']),
      ExitCode.success.code,
    );
  });

  test('--define overrides plan cleanly for a meson embedder', () async {
    final pkg = pkgWith(
      'defmeson',
      'id: defmeson\ntype: app\ncross:\n  provider: arm-gnu\n'
          '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n'
          '  generator: meson\n'
          '  defines:\n    backend: drm-gl\n',
    );
    expect(
      await run(['cross', '--dry-run', pkg.path, '-D', 'backend=wayland']),
      ExitCode.success.code,
    );
  });

  test('the glued -DKEY=VALUE form is accepted', () async {
    final pkg = pkgWith(
      'defglue',
      'id: defglue\ntype: app\ncross:\n  provider: arm-gnu\n'
          '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n',
    );
    expect(
      await run(['cross', '--dry-run', pkg.path, '-DENABLE_SENTRY=ON']),
      ExitCode.success.code,
    );
  });

  test('an empty --define value is accepted (CMake unset-style)', () async {
    final pkg = pkgWith(
      'defempty',
      'id: defempty\ntype: app\ncross:\n  provider: arm-gnu\n'
          '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n',
    );
    expect(
      await run(['cross', '--dry-run', pkg.path, '-D', 'ENABLE_SENTRY=']),
      ExitCode.success.code,
    );
  });

  test('a value containing = survives (split on first = only)', () async {
    final pkg = pkgWith(
      'defeq',
      'id: defeq\ntype: app\ncross:\n  provider: arm-gnu\n'
          '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n',
    );
    expect(
      await run([
        'cross',
        '--dry-run',
        pkg.path,
        '-D',
        'CMAKE_CXX_FLAGS=-DFOO=1',
      ]),
      ExitCode.success.code,
    );
  });

  test('repeated --define entries plan cleanly (last wins)', () async {
    final pkg = pkgWith(
      'defrepeat',
      'id: defrepeat\ntype: app\ncross:\n  provider: arm-gnu\n'
          '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n',
    );
    expect(
      await run([
        'cross',
        '--dry-run',
        pkg.path,
        '-D',
        'ENABLE_SENTRY=OFF',
        '-D',
        'ENABLE_SENTRY=ON',
      ]),
      ExitCode.success.code,
    );
  });

  test('publish skip probe uses the resolved triple', () async {
    // A manifest that omits `triple` resolves to the arm-gnu default; the
    // skip-on-exists probe must use that resolved triple, not an empty one, or
    // it would never match the published tag and would re-resolve every run.
    const cross = {
      'provider': 'arm-gnu',
      'toolchain_version': '12.3.rel1',
      'image_url': 'https://x/y.img.xz',
    };
    final pkg = pkgWith(
      'skip',
      'id: skip\ntype: app\ncross:\n  provider: arm-gnu\n'
          '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n',
    );
    final target = CrossTarget.fromMap(cross);
    final publishedTag = ToolchainImage.imageTag(
      triple: 'aarch64-none-linux-gnu',
      sysrootKey: sysrootKey(target),
      toolchainVersion: target.toolchainVersion,
      hostDevPackages: target.hostDevPackages,
    );
    const image = 'reg.example/x';

    final calls = <String>[];
    Future<RunResult> runner(
      String exe,
      List<String> args, {
      String? workingDirectory,
      Map<String, String>? environment,
      bool includeParentEnvironment = true,
      bool runInShell = false,
      ProcessOutputMode output = ProcessOutputMode.capture,
      String? label,
    }) async {
      calls.add('$exe ${args.join(' ')}');
      // docker is present, skopeo is not (so the probe is `manifest inspect`).
      if (args.length == 1 && args.first == '--version') {
        return RunResult(exe == 'docker' ? 0 : 1, '', '');
      }
      // "Published" only for the correct, resolved-triple ref.
      if (args.length >= 2 && args[0] == 'manifest' && args[1] == 'inspect') {
        return RunResult(args.last == '$image:$publishedTag' ? 0 : 1, '', '');
      }
      return const RunResult(1, '', '');
    }

    final crossRunner = CommandRunner<int>('emb', 'test')
      ..addCommand(
        CrossCommand(
          logger: Logger(level: Level.quiet),
          host: _host,
          processRunner: runner,
        ),
      );
    final code = await crossRunner.run([
      'cross',
      pkg.path,
      '--publish',
      '--image',
      image,
    ]);

    // Skipped (no resolve/download), and the probe used the resolved-triple tag.
    expect(code, ExitCode.success.code);
    expect(calls, contains('docker manifest inspect $image:$publishedTag'));
  });

  test('--dry-run reports the backends matrix', () async {
    final pkg = pkgWith(
      'be',
      'id: be\ntype: app\ncross:\n  provider: arm-gnu\n'
          '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n'
          '  backends:\n    wayland-egl:\n'
          '      BUILD_BACKEND_WAYLAND_EGL: ON\n',
    );
    expect(await run(['cross', '--dry-run', pkg.path]), ExitCode.success.code);
  });

  test('--dry-run plans a manifest file', () async {
    final pkg = Directory(p.join(tmp.path, 'c'))..createSync();
    final f = File(p.join(pkg.path, 'pi.emb.yaml'))
      ..writeAsStringSync(
        'id: pi\ntype: app\ncross:\n  provider: arm-gnu\n'
        '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n',
      );
    expect(await run(['cross', '--dry-run', f.path]), ExitCode.success.code);
  });

  test('an unknown --backend fails before fetching sources', () async {
    final ws = Directory(p.join(tmp.path, 'ws'))..createSync();
    final pkg = pkgWith(
      'badbe',
      'id: badbe\ntype: app\n'
          'cross:\n  provider: arm-gnu\n'
          '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n'
          '  source: { uri: https://invalid.example/nope.git }\n'
          '  app: { uri: https://invalid.example/app.git }\n'
          '  backends:\n    wayland-egl: { BUILD_BACKEND_WAYLAND_EGL: ON }\n',
    );
    final code = await run([
      'cross',
      '--build',
      '--backend',
      'wayland-typo',
      '-w',
      ws.path,
      pkg.path,
    ]);
    expect(code, ExitCode.usage.code);
    expect(Directory(p.join(ws.path, 'app')).existsSync(), isFalse);
  });

  test('--offline does not install a missing Flutter SDK', () async {
    final ws = Directory(p.join(tmp.path, 'ws'))..createSync();
    final pkg = pkgWith(
      'offsdk',
      'id: offsdk\ntype: app\nflutter_version: 3.47.7\n'
          'cross:\n  provider: arm-gnu\n'
          '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n',
    );
    final code = await run([
      'cross',
      '--build',
      '--offline',
      '-w',
      ws.path,
      pkg.path,
    ]);
    expect(code, ExitCode.software.code);
    expect(Directory(p.join(ws.path, 'flutter')).existsSync(), isFalse);
  });

  group('app package resolution', () {
    late Directory ws;
    late Directory app;
    late List<List<String>> calls;

    setUp(() {
      ws = Directory(p.join(tmp.path, 'ws'))..createSync();
      File(p.join(ws.path, 'flutter', 'bin', 'flutter'))
        ..createSync(recursive: true)
        ..writeAsStringSync('');
      app = Directory(p.join(tmp.path, 'app'))..createSync();
      File(p.join(app.path, 'pubspec.yaml')).writeAsStringSync('name: app\n');
      calls = [];
    });

    Future<void> build() async {
      final pkg = pkgWith(
        'pub',
        'id: pub\ntype: app\ncross:\n  provider: arm-gnu\n'
            '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n',
      );
      Future<RunResult> runner(
        String exe,
        List<String> args, {
        String? workingDirectory,
        Map<String, String>? environment,
        bool includeParentEnvironment = true,
        bool runInShell = false,
        ProcessOutputMode output = ProcessOutputMode.capture,
        String? label,
      }) async {
        calls.add([exe, ...args]);
        // Stop at the first process: nothing past resolution is under test.
        throw const _Stop();
      }

      final crossRunner = CommandRunner<int>('emb', 'test')
        ..addCommand(
          CrossCommand(
            logger: Logger(level: Level.quiet),
            host: _host,
            processRunner: runner,
          ),
        );
      try {
        await crossRunner.run([
          'cross',
          '--build',
          '-t',
          'local',
          '--app',
          app.path,
          '-w',
          ws.path,
          pkg.path,
        ]);
      } on _Stop {
        // Expected: the runner stops the build.
      }
    }

    bool ranPubGet() =>
        calls.any((c) => c.contains('pub') && c.contains('get'));

    test('runs pub get when there is no package config', () async {
      await build();
      expect(ranPubGet(), isTrue);
    });

    test('skips pub get when the package config is current', () async {
      File(p.join(app.path, '.dart_tool', 'package_config.json'))
        ..createSync(recursive: true)
        ..setLastModifiedSync(DateTime.now().add(const Duration(hours: 1)));
      await build();
      expect(ranPubGet(), isFalse);
    });

    test('reruns pub get when pubspec.yaml is newer', () async {
      File(p.join(app.path, '.dart_tool', 'package_config.json'))
        ..createSync(recursive: true)
        ..setLastModifiedSync(
          DateTime.now().subtract(const Duration(hours: 1)),
        );
      await build();
      expect(ranPubGet(), isTrue);
    });
  });

  // An app manifest prepared on its own has no embedder beside it. --prepare
  // builds the embedder since #195, and used to fail the configure on a
  // directory with no CMakeLists.txt after the augments had already built.
  group('--prepare without an embedder', () {
    late Directory ws;
    late Directory pkg;
    late List<List<String>> calls;
    late _CaptureLogger logger;

    setUp(() {
      ws = Directory(p.join(tmp.path, 'ws'))..createSync();
      pkg = pkgWith(
        'apponly',
        'id: apponly\ntype: app\ncross:\n  provider: arm-gnu\n'
            '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n',
      );
      calls = [];
      logger = _CaptureLogger();
    });

    Future<int?> run(List<String> flags, {Directory? manifest}) async {
      Future<RunResult> runner(
        String exe,
        List<String> args, {
        String? workingDirectory,
        Map<String, String>? environment,
        bool includeParentEnvironment = true,
        bool runInShell = false,
        ProcessOutputMode output = ProcessOutputMode.capture,
        String? label,
      }) async {
        calls.add([exe, ...args]);
        // Stop at the configure. Anything earlier is a probe (--offline asks
        // `unshare` whether isolation is available) and reports failure.
        if (exe.endsWith('cmake') || exe.endsWith('meson')) throw const _Stop();
        return const RunResult(1, '', '');
      }

      final crossRunner = CommandRunner<int>('emb', 'test')
        ..addCommand(
          CrossCommand(logger: logger, host: _host, processRunner: runner),
        );
      return crossRunner.run([
        'cross',
        ...flags,
        '-t',
        'local',
        '-w',
        ws.path,
        (manifest ?? pkg).path,
      ]);
    }

    bool ran(String tool) => calls.any((c) => c.first.endsWith(tool));
    bool ranCmake() => ran('cmake');

    test('stops after the augments', () async {
      expect(await run(['--prepare']), ExitCode.success.code);
      expect(ranCmake(), isFalse);
      expect(logger.buffer.toString(), contains('nothing to configure'));
    });

    test('configures when the source has a CMakeLists.txt', () async {
      File(p.join(pkg.path, 'CMakeLists.txt')).writeAsStringSync('');
      await expectLater(run(['--prepare']), throwsA(isA<_Stop>()));
      expect(ranCmake(), isTrue);
    });

    test('a meson project is recognized by its meson.build', () async {
      final meson = pkgWith(
        'mesonapp',
        'id: mesonapp\ntype: app\ncross:\n  provider: arm-gnu\n'
            '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n'
            '  generator: meson\n',
      );
      // A CMakeLists.txt is not what a meson project configures from.
      File(p.join(meson.path, 'CMakeLists.txt')).writeAsStringSync('');
      expect(await run(['--prepare'], manifest: meson), ExitCode.success.code);
      expect(ran('meson'), isFalse);
      expect(logger.buffer.toString(), contains('nothing to configure'));

      File(p.join(meson.path, 'meson.build')).writeAsStringSync('');
      await expectLater(
        run(['--prepare'], manifest: meson),
        throwsA(isA<_Stop>()),
      );
      expect(ran('meson'), isTrue);
    });

    // A declared cross.source says where the embedder is. A checkout with
    // nothing to configure is a wrong URI or subdirectory, not an app-only
    // manifest, and has to fail where it always did.
    test('a declared cross.source is still configured', () async {
      final declared = pkgWith(
        'declared',
        'id: declared\ntype: app\ncross:\n  provider: arm-gnu\n'
            '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n'
            '  source: { uri: https://invalid.example/nope.git }\n',
      );
      // --offline reuses an existing checkout rather than fetching.
      Directory(p.join(ws.path, 'app', 'nope')).createSync(recursive: true);
      await expectLater(
        run(['--prepare', '--offline'], manifest: declared),
        throwsA(isA<_Stop>()),
      );
      expect(ranCmake(), isTrue);
      expect(logger.buffer.toString(), isNot(contains('nothing to configure')));
    });

    test('--build still needs an embedder', () async {
      await expectLater(run(['--prepare', '--build']), throwsA(isA<_Stop>()));
      expect(ranCmake(), isTrue);
    });
  });

  // #335: a native build has no toolchain file, so an augment's find_package
  // searched the host's /usr. A flatpak runs against its runtime, where those
  // host packages are missing.
  group('a native --flatpak build confines augment packages', () {
    late Directory ws;
    late Directory pkg;

    setUp(() {
      ws = Directory(p.join(tmp.path, 'ws'))..createSync();
      pkg = pkgWith(
        'confined',
        'id: confined\ntype: app\ncross:\n  provider: arm-gnu\n'
            '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n'
            '  augment:\n'
            '    - pkg: vulkan-headers\n'
            '      min: 1.4.309\n'
            '      url: https://x/vulkan-headers-1.4.309.tar.gz\n'
            '      build: cmake\n',
      );
      // The source as an earlier fetch left it, so nothing is downloaded.
      final src = Directory(p.join(pkg.path, '.cache', 'overlay-src'))
        ..createSync(recursive: true);
      File(
        p.join(src.path, 'vulkan-headers-vulkan-headers-1.4.309.tar.gz'),
      ).writeAsBytesSync(gzip.encode(utf8.encode('stub\n')));
      final tree = Directory(p.join(src.path, 'vulkan-headers-1.4.309'))
        ..createSync();
      File(p.join(tree.path, '.emb-patch-stamp')).writeAsStringSync(
        contentHash(['https://x/vulkan-headers-1.4.309.tar.gz', '', '']),
      );
    });

    /// The augment's cmake configure under [flags], which is the first cmake
    /// call: the run stops there.
    Future<List<String>> augmentConfigure(List<String> flags) async {
      final calls = <List<String>>[];
      Future<RunResult> runner(
        String exe,
        List<String> args, {
        String? workingDirectory,
        Map<String, String>? environment,
        bool includeParentEnvironment = true,
        bool runInShell = false,
        ProcessOutputMode output = ProcessOutputMode.capture,
        String? label,
      }) async {
        calls.add([exe, ...args]);
        if (exe.endsWith('cmake')) throw const _Stop();
        return const RunResult(1, '', '');
      }

      final crossRunner = CommandRunner<int>('emb', 'test')
        ..addCommand(
          CrossCommand(
            logger: _CaptureLogger(),
            host: _host,
            processRunner: runner,
          ),
        );
      await expectLater(
        crossRunner.run([
          'cross',
          ...flags,
          '-t',
          'local',
          '-w',
          ws.path,
          pkg.path,
        ]),
        throwsA(isA<_Stop>()),
      );
      final cfg = calls.firstWhere((c) => c.first.endsWith('cmake'));
      expect(cfg, contains('-DCMAKE_INSTALL_PREFIX=/usr'));
      return cfg;
    }

    test('with --flatpak', () async {
      final cfg = await augmentConfigure(['--prepare', '--flatpak']);
      expect(cfg, contains('-DCMAKE_FIND_ROOT_PATH_MODE_PACKAGE=ONLY'));
    });

    test('and not without it', () async {
      final cfg = await augmentConfigure(['--prepare']);
      expect(cfg.where((a) => a.startsWith('-DCMAKE_FIND_ROOT_PATH')), isEmpty);
    });
  });

  // --dry-run/--json promise to report the plan without touching the network.
  // cross.source:/cross.app: would otherwise clone on the way past.
  test('--json does not fetch a declared cross.source', () async {
    final ws = Directory(p.join(tmp.path, 'ws'))..createSync();
    final pkg = pkgWith(
      'nofetch',
      'id: nofetch\ntype: app\n'
          'cross:\n  provider: arm-gnu\n'
          '  triple: aarch64-none-linux-gnu\n'
          '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n'
          '  source: { uri: https://invalid.example/nope.git }\n'
          '  app: { uri: https://invalid.example/app.git }\n',
    );
    final (code, _) = await runJson([
      'cross',
      '--json',
      '-w',
      ws.path,
      pkg.path,
    ]);
    expect(code, ExitCode.success.code);
    // A clone would have created <workspace>/app to clone into.
    expect(Directory(p.join(ws.path, 'app')).existsSync(), isFalse);
  });

  test('--json emits the plan envelope (implies --dry-run)', () async {
    final pkg = pkgWith(
      'j',
      'id: j\ntype: app\ncross:\n  provider: arm-gnu\n'
          '  triple: aarch64-none-linux-gnu\n'
          '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n'
          '  cpu_flags: [-mcpu=cortex-a76]\n'
          '  backends:\n    wayland-egl:\n'
          '      BUILD_BACKEND_WAYLAND_EGL: ON\n',
    );
    final (code, json) = await runJson(['cross', '--json', pkg.path]);
    expect(code, ExitCode.success.code);
    expect(json['schema'], 1);
    expect(json['command'], 'cross');
    expect(json['ok'], true);
    final data = json['data'] as Map<String, dynamic>;
    expect(data['provider'], 'arm-gnu');
    expect(data['triple'], 'aarch64-none-linux-gnu');
    expect(data['cpuFlags'], ['-mcpu=cortex-a76']);
    expect(data['backends'], ['wayland-egl']);
    expect((data['sysroot'] as Map)['source'], 'image');
  });

  // #309: `extends:` can name a target in the embedder cross.source clones.
  // The clone has to come before the resolve, and a target that cannot
  // resolve must not take the others down with it.
  group('extends into cross.source', () {
    late Directory ws;
    late _CaptureLogger logger;

    setUp(() {
      ws = Directory(p.join(tmp.path, 'ws'))..createSync();
      logger = _CaptureLogger();
    });

    Future<int?> cross(List<String> args) {
      final runner = CommandRunner<int>('emb', 'test')
        ..addCommand(CrossCommand(logger: logger, host: _host));
      return runner.run(['cross', ...args, '-w', ws.path]);
    }

    /// An embedder project with one board target, `rpi`.
    void writeEmbedder(Directory dir, {String provider = 'arm-gnu'}) {
      Directory(p.join(dir.path, '.emb')).createSync(recursive: true);
      File(p.join(dir.path, '.emb', 'rpi.emb.yaml')).writeAsStringSync(
        'id: embedder\ncross:\n  targets:\n    rpi:\n'
        '      provider: $provider\n'
        '      triple: aarch64-none-linux-gnu\n'
        '      toolchain_version: 12.3.rel1\n'
        '      image_url: https://x/y.img.xz\n'
        '      cpu_flags: [-mcpu=cortex-a76]\n',
      );
    }

    File manifest(String uri, {String ref = 'source#rpi'}) =>
        File(p.join(tmp.path, 'app.emb.yaml'))..writeAsStringSync(
          'id: app\ntype: app\ncross:\n'
          '  source: { uri: $uri }\n'
          '  targets:\n'
          "    pi: { extends: '$ref' }\n",
        );

    const remote = 'https://invalid.example/embedder.git';

    test('--list-targets works before anything is cloned', () async {
      final f = manifest(remote);
      expect(await cross(['--list-targets', f.path]), ExitCode.success.code);
      final out = logger.buffer.toString();
      expect(out, contains('pi'));
      expect(out, contains('extends source#rpi, not resolved'));
      // And why, so a missing board library is not read as a typo.
      expect(logger.errors.toString(), contains('is not fetched'));
      expect(out, contains('local'));
      expect(Directory(p.join(ws.path, 'app')).existsSync(), isFalse);
    });

    test('--list-targets reads a checkout that is there', () async {
      writeEmbedder(Directory(p.join(ws.path, 'app', 'embedder')));
      final f = manifest(remote);
      expect(await cross(['--list-targets', f.path]), ExitCode.success.code);
      final out = logger.buffer.toString();
      expect(out, contains('arm-gnu'));
      expect(out, isNot(contains('not resolved')));
    });

    test('the native build is not held up by it', () async {
      final f = File(p.join(tmp.path, 'app.emb.yaml'))
        ..writeAsStringSync(
          'id: app\ntype: app\ncross:\n  provider: arm-gnu\n'
          '  source: { uri: $remote }\n'
          '  targets:\n'
          "    pi: { extends: 'source#rpi' }\n",
        );
      expect(
        await cross(['--dry-run', '--target', 'local', f.path]),
        ExitCode.success.code,
        reason: logger.errors.toString(),
      );
    });

    test('--dry-run fetches nothing and says what to do', () async {
      final f = manifest(remote);
      expect(
        await cross(['--dry-run', '--target', 'pi', f.path]),
        ExitCode.software.code,
      );
      expect(
        logger.errors.toString(),
        allOf(contains('not fetched yet'), contains('--prepare')),
      );
      expect(Directory(p.join(ws.path, 'app')).existsSync(), isFalse);
    });

    test('--dry-run resolves against a checkout that is there', () async {
      writeEmbedder(Directory(p.join(ws.path, 'app', 'embedder')));
      final f = manifest(remote);
      final code = await cross(['--json', '--target', 'pi', f.path]);
      expect(code, ExitCode.success.code);
      final json = jsonDecode(logger.buffer.toString()) as Map;
      expect((json['data'] as Map)['cpuFlags'], ['-mcpu=cortex-a76']);
    });

    // The path form names where the clone lands. It resolves the same way,
    // as long as the path and the workspace agree.
    test('a path into the workspace resolves once it is there', () async {
      writeEmbedder(Directory(p.join(ws.path, 'app', 'embedder')));
      final f = manifest(remote, ref: 'ws/app/embedder#rpi');
      final code = await cross(['--json', '--target', 'pi', f.path]);
      expect(code, ExitCode.success.code);
    });

    test('a failed fetch is reported as one', () async {
      final f = manifest(p.join(tmp.path, 'no-such-repo'));
      expect(await cross(['--target', 'pi', f.path]), ExitCode.software.code);
      expect(
        Directory(p.join(ws.path, 'app', 'no-such-repo')).existsSync(),
        isFalse,
      );
    });

    // --fetch-only is what an offline build is prepared with, and an offline
    // build cannot clone. The clone comes before any toolchain download, so
    // a source that cannot be had ends the run here.
    test('--fetch-only clones a declared cross.source', () async {
      final f = File(p.join(tmp.path, 'app.emb.yaml'))
        ..writeAsStringSync(
          'id: app\ntype: app\ncross:\n  provider: arm-gnu\n'
          '  toolchain_version: 12.3.rel1\n'
          '  image_url: https://invalid.example/y.img.xz\n'
          '  source: { uri: ${p.join(tmp.path, 'no-such-repo')} }\n',
        );
      expect(await cross(['--fetch-only', f.path]), ExitCode.software.code);
      expect(Directory(p.join(ws.path, 'app')).existsSync(), isTrue);
    });

    // --fetch-only fetches what `emb fetch` does for a declared app: the
    // clone, its pub packages, and the engine for the mode it will be built
    // in. `--target local` has no toolchain to fetch, so that is all of it.
    group('--fetch-only with a declared cross.app', () {
      late List<List<String>> ran;
      late List<String> engines;
      late File manifest;
      late File clone;

      Future<int?> fetchOnly(List<String> args) {
        final runner = CommandRunner<int>('emb', 'test')
          ..addCommand(
            CrossCommand(
              logger: logger,
              host: _host,
              toolProbe: (tool) async => false,
              engineFactory: (w) => _RecordingEngine(w, engines),
              processRunner:
                  (
                    exe,
                    args, {
                    workingDirectory,
                    environment,
                    includeParentEnvironment = true,
                    runInShell = false,
                    output = ProcessOutputMode.capture,
                    label,
                  }) async {
                    ran.add([exe, ...args, '@$workingDirectory']);
                    return const RunResult(0, '', '');
                  },
            ),
          );
        return runner.run([
          'cross',
          '--fetch-only',
          '--target',
          'local',
          ...args,
          '-w',
          ws.path,
          manifest.path,
        ]);
      }

      /// The SDK `emb flutter` would have put in the workspace.
      String workspaceSdk() {
        final bin = File(p.join(ws.path, 'flutter', 'bin', 'flutter'))
          ..createSync(recursive: true);
        File(p.join(bin.parent.path, 'internal', 'engine.version'))
          ..createSync(recursive: true)
          ..writeAsStringSync('abc123\n');
        return bin.path;
      }

      setUp(() async {
        ran = [];
        engines = [];
        final origin = Directory(p.join(tmp.path, 'origin', 'my_app'))
          ..createSync(recursive: true);
        File(
          p.join(origin.path, 'pubspec.yaml'),
        ).writeAsStringSync('name: a\n');
        File(p.join(origin.path, 'pubspec.lock')).writeAsStringSync('');
        for (final args in [
          ['init', '-q'],
          ['add', '-A'],
          ['commit', '-q', '-m', 'init'],
        ]) {
          final r = await Process.run('git', [
            '-c',
            'user.name=t',
            '-c',
            'user.email=t@example.invalid',
            '-c',
            'init.defaultBranch=main',
            ...args,
          ], workingDirectory: origin.path);
          expect(r.exitCode, 0, reason: '${r.stderr}');
        }
        manifest = File(p.join(tmp.path, 'app.emb.yaml'))
          ..writeAsStringSync(
            'id: app\ntype: app\ncross:\n  provider: arm-gnu\n'
            '  app: { uri: ${origin.path} }\n',
          );
        clone = File(p.join(ws.path, 'app', 'my_app', 'pubspec.yaml'));
      });

      test('clones it, resolves its packages and fetches the engine', () async {
        final sdk = workspaceSdk();
        expect(await fetchOnly([]), ExitCode.success.code);
        expect(clone.existsSync(), isTrue);
        expect(ran, [
          [sdk, 'pub', 'get', '--enforce-lockfile', '@${clone.parent.path}'],
        ]);
        expect(engines, ['release/x86_64@abc123']);
      });

      test('fetches the engine for --mode', () async {
        workspaceSdk();
        expect(await fetchOnly(['--mode', 'profile']), ExitCode.success.code);
        expect(engines, ['profile/x86_64@abc123']);
      });

      test('with no Flutter SDK it still clones, and names the gaps', () async {
        expect(await fetchOnly([]), ExitCode.success.code);
        expect(clone.existsSync(), isTrue);
        expect(engines, isEmpty);
        final warned = logger.errors.toString();
        expect(warned, contains('pub packages'));
        expect(warned, contains('the engine is not fetched'));
      });

      test('a reporting mode fetches nothing', () async {
        workspaceSdk();
        await fetchOnly(['--dry-run']);
        expect(clone.existsSync(), isFalse);
        expect(engines, isEmpty);
      });
    });

    test('--fetch-only fails when cross.app cannot be cloned', () async {
      final f = File(p.join(tmp.path, 'app.emb.yaml'))
        ..writeAsStringSync(
          'id: app\ntype: app\ncross:\n  provider: arm-gnu\n'
          '  app: { uri: ${p.join(tmp.path, 'no-such-repo')} }\n',
        );
      expect(
        await cross(['--fetch-only', '--target', 'local', f.path]),
        ExitCode.software.code,
      );
    });

    test('a target with no cross.source reports its own error', () async {
      final f = File(p.join(tmp.path, 'app.emb.yaml'))
        ..writeAsStringSync(
          'id: app\ntype: app\ncross:\n  targets:\n'
          "    pi: { extends: 'source#rpi' }\n",
        );
      expect(await cross(['--target', 'pi', f.path]), ExitCode.usage.code);
      expect(logger.errors.toString(), contains('declares none'));
    });

    test('an unknown target is still unknown', () async {
      final f = manifest(remote);
      expect(await cross(['--target', 'nope', f.path]), ExitCode.usage.code);
      expect(logger.errors.toString(), contains('Unknown target "nope"'));
    });

    // The whole path, with a real repository. The cloned target names a
    // provider emb does not have, which stops the run right after the resolve
    // and puts a value only the clone holds into the message.
    test('clones the source, then resolves the target in it', () async {
      final origin = Directory(p.join(tmp.path, 'origin', 'embedder'))
        ..createSync(recursive: true);
      writeEmbedder(origin, provider: 'only-in-the-clone');
      Future<void> git(List<String> args) async {
        final r = await Process.run('git', [
          '-c',
          'user.name=t',
          '-c',
          'user.email=t@example.invalid',
          '-c',
          'init.defaultBranch=main',
          ...args,
        ], workingDirectory: origin.path);
        expect(r.exitCode, 0, reason: '${r.stderr}');
      }

      await git(['init', '-q']);
      await git(['add', '-A']);
      await git(['commit', '-q', '-m', 'init']);

      final f = manifest(origin.path);
      expect(await cross(['--target', 'pi', f.path]), ExitCode.usage.code);
      expect(logger.errors.toString(), contains('only-in-the-clone'));
      expect(
        File(
          p.join(ws.path, 'app', 'embedder', '.emb', 'rpi.emb.yaml'),
        ).existsSync(),
        isTrue,
      );
    });
  });

  // A manifest whose cross: block defines several platforms via cross.targets.
  String targetsManifest() =>
      'id: multi\ntype: app\ncross:\n  provider: arm-gnu\n'
      '  toolchain_version: 12.3.rel1\n'
      '  targets:\n'
      '    rpi5:        { image_url: https://x/raspios.img.xz, '
      'cpu_flags: [-mcpu=cortex-a76] }\n'
      '    rpi4:        { image_url: https://x/raspios.img.xz, '
      'cpu_flags: [-mcpu=cortex-a72] }\n'
      '    radxa-zero3: { image_url: https://x/radxa.img.xz, '
      'cpu_flags: [-mcpu=cortex-a55] }\n';

  test('--list-targets prints the platforms and exits', () async {
    final pkg = pkgWith('mt', targetsManifest());
    expect(
      await run(['cross', '--list-targets', pkg.path]),
      ExitCode.success.code,
    );
  });

  test('a targets manifest defaults to the native local build', () async {
    final pkg = pkgWith('mt2', targetsManifest());
    // No --target → local (native host build), which plans successfully.
    expect(await run(['cross', '--dry-run', pkg.path]), ExitCode.success.code);
  });

  test('--target local / host select the native build', () async {
    final pkg = pkgWith('mt2b', targetsManifest());
    for (final t in ['local', 'host']) {
      expect(
        await run(['cross', '--dry-run', '--target', t, pkg.path]),
        ExitCode.success.code,
        reason: '--target $t failed',
      );
    }
  });

  test('--target local works on a single-block manifest too', () async {
    final pkg = pkgWith(
      'sb',
      'id: sb\ntype: app\ncross:\n  provider: arm-gnu\n'
          '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n',
    );
    expect(
      await run(['cross', '--dry-run', '--target', 'local', pkg.path]),
      ExitCode.success.code,
    );
  });

  test('--target selects a platform and plans it (--dry-run)', () async {
    final pkg = pkgWith('mt3', targetsManifest());
    expect(
      await run(['cross', '--dry-run', '--target', 'rpi5', pkg.path]),
      ExitCode.success.code,
    );
  });

  test('an unknown --target is a usage error', () async {
    final pkg = pkgWith('mt4', targetsManifest());
    expect(
      await run(['cross', '--dry-run', '--target', 'nope', pkg.path]),
      ExitCode.usage.code,
    );
  });

  test('--target on a single-block manifest is a usage error', () async {
    final pkg = pkgWith(
      'single',
      'id: single\ntype: app\ncross:\n  provider: arm-gnu\n'
          '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n',
    );
    expect(
      await run(['cross', '--dry-run', '--target', 'rpi5', pkg.path]),
      ExitCode.usage.code,
    );
  });

  // A project whose manifests live under a `.emb/` directory: a shared base, a
  // flat per-board file, and a family file grouping image-sharing variants.
  Directory embProject(String name) {
    final emb = Directory(p.join(tmp.path, name, '.emb'))
      ..createSync(recursive: true);
    File(p.join(emb.path, 'base.emb.yaml')).writeAsStringSync(
      'id: ivi\ncross:\n  provider: arm-gnu\n'
      '  toolchain_version: 12.3.rel1\n',
    );
    File(p.join(emb.path, 'imx93.emb.yaml')).writeAsStringSync(
      'platform: {name: imx93-evk, description: NXP i.MX93}\n'
      'cross:\n  image_url: https://x/imx93.img.xz\n',
    );
    File(p.join(emb.path, 'rpi.emb.yaml')).writeAsStringSync(
      'platform: {name: raspberry-pi}\n'
      'cross:\n  targets:\n'
      '    rpi5: { image_url: https://x/raspios.img.xz, '
      'cpu_flags: [-mcpu=cortex-a76] }\n'
      '    rpi4: { image_url: https://x/raspios.img.xz, '
      'cpu_flags: [-mcpu=cortex-a72] }\n',
    );
    return Directory(p.join(tmp.path, name));
  }

  test('.emb/ project lists the union of flat + family targets', () async {
    final proj = embProject('p1');
    expect(
      await run(['cross', '--list-targets', proj.path]),
      ExitCode.success.code,
    );
  });

  test('.emb/ flat-file target inherits the shared base + plans', () async {
    final proj = embProject('p2');
    // imx93-evk only sets image_url; provider comes from base.emb.yaml.
    expect(
      await run(['cross', '--dry-run', '--target', 'imx93-evk', proj.path]),
      ExitCode.success.code,
    );
  });

  test('.emb/ family variant inherits the base provider + plans', () async {
    final proj = embProject('p3');
    expect(
      await run(['cross', '--dry-run', '--target', 'rpi5', proj.path]),
      ExitCode.success.code,
    );
  });

  test('.emb/ with no --target defaults to the native local build', () async {
    final proj = embProject('p4');
    expect(await run(['cross', '--dry-run', proj.path]), ExitCode.success.code);
  });

  test('.emb/ duplicate target names across files is a usage error', () async {
    final emb = Directory(p.join(tmp.path, 'dup', '.emb'))
      ..createSync(recursive: true);
    for (final f in ['a', 'b']) {
      File(p.join(emb.path, '$f.emb.yaml')).writeAsStringSync(
        'platform: {name: board}\n'
        'cross: {provider: arm-gnu, toolchain_version: 12.3.rel1}\n',
      );
    }
    expect(
      await run(['cross', '--list-targets', p.join(tmp.path, 'dup')]),
      ExitCode.usage.code,
    );
  });

  test(
    '--backend with an unknown name is a usage error (no download)',
    () async {
      final pkg = pkgWith(
        'bk',
        'id: bk\ntype: app\ncross:\n  provider: arm-gnu\n'
            '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n'
            '  backends:\n    drm-kms-egl:\n'
            '      BUILD_BACKEND_DRM_KMS_EGL: ON\n',
      );
      // 'wayland-egl' isn't in the manifest → fail fast before resolving.
      final code = await run([
        'cross',
        '--build',
        '--backend',
        'wayland-egl',
        pkg.path,
      ]);
      expect(code, ExitCode.usage.code);
    },
  );

  // The cross config staged here must match the manifest so the keys align.
  final cleanTarget = CrossTarget.fromMap(const {
    'provider': 'arm-gnu',
    'toolchain_version': '12.3.rel1',
    'image_url': 'https://x/y.img.xz',
  });

  test('--clean removes build + overlay dirs, keeps the toolchain', () async {
    final pkg = pkgWith(
      'cl',
      'id: cl\ntype: app\ncross:\n  provider: arm-gnu\n'
          '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n',
    );
    const triple = 'aarch64-none-linux-gnu';
    final sk = sysrootKey(cleanTarget);
    final bk = buildKey(cleanTarget);
    final root = p.join(tmp.path, '.config', 'flutter_workspace');
    for (final d in [
      'cross-$triple-$sk',
      'cross-build-$triple-$bk',
      'overlay-$triple',
    ]) {
      Directory(p.join(root, d)).createSync(recursive: true);
    }

    final code = await run(['cross', '-w', tmp.path, '--clean', pkg.path]);
    expect(code, ExitCode.success.code);
    expect(
      Directory(p.join(root, 'cross-build-$triple-$bk')).existsSync(),
      isFalse,
    );
    expect(Directory(p.join(root, 'overlay-$triple')).existsSync(), isFalse);
    // The expensive toolchain/sysroot dir is preserved by plain --clean.
    expect(Directory(p.join(root, 'cross-$triple-$sk')).existsSync(), isTrue);
  });

  test("--clean removes this checkout's build dirs whatever key built them "
      'and leaves another checkout alone', () async {
    final pkg = pkgWith(
      'cl2',
      'id: cl2\ntype: app\ncross:\n  provider: arm-gnu\n'
          '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n',
    );
    const triple = 'aarch64-none-linux-gnu';
    final root = p.join(tmp.path, '.config', 'flutter_workspace');
    final mine = projectKey(pkg.path);
    final theirs = projectKey(p.join(tmp.path, 'somewhere-else'));

    // Two configurations of this checkout (say --backend a and --backend b),
    // neither of which is the key a bare --clean resolves, plus one that
    // belongs to a different checkout entirely.
    for (final d in [
      'cross-build-$triple-aaaaaaaaaaaa-$mine',
      'cross-build-$triple-bbbbbbbbbbbb-$mine',
      'cross-build-$triple-cccccccccccc-$theirs',
    ]) {
      Directory(p.join(root, d)).createSync(recursive: true);
    }

    final code = await run(['cross', '-w', tmp.path, '--clean', pkg.path]);
    expect(code, ExitCode.success.code);
    for (final d in [
      'cross-build-$triple-aaaaaaaaaaaa-$mine',
      'cross-build-$triple-bbbbbbbbbbbb-$mine',
    ]) {
      expect(
        Directory(p.join(root, d)).existsSync(),
        isFalse,
        reason: '$d belongs to this checkout',
      );
    }
    expect(
      Directory(
        p.join(root, 'cross-build-$triple-cccccccccccc-$theirs'),
      ).existsSync(),
      isTrue,
      reason: 'another checkout keeps its build tree',
    );
  });

  test('--clean-all also removes the toolchain + sysroot dir', () async {
    final pkg = pkgWith(
      'ca',
      'id: ca\ntype: app\ncross:\n  provider: arm-gnu\n'
          '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n',
    );
    const triple = 'aarch64-none-linux-gnu';
    final sk = sysrootKey(cleanTarget);
    final root = p.join(tmp.path, '.config', 'flutter_workspace');
    Directory(p.join(root, 'cross-$triple-$sk')).createSync(recursive: true);

    final code = await run(['cross', '-w', tmp.path, '--clean-all', pkg.path]);
    expect(code, ExitCode.success.code);
    expect(Directory(p.join(root, 'cross-$triple-$sk')).existsSync(), isFalse);
  });

  test('--dry-run plans the all-backends example (local)', () async {
    final example = p.join('examples', 'cross', 'all-backends.emb.yaml');
    expect(
      await run(['cross', '--dry-run', '--target', 'local', example]),
      ExitCode.success.code,
    );
  });

  test('--dry-run plans a manifest with modules declared', () async {
    final pkg = pkgWith(
      'withmod',
      'id: withmod\ntype: app\ncross:\n  provider: arm-gnu\n'
          '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n'
          '  modules:\n    - name: plugin_a\n      path: native/plugin_a\n'
          '      artifacts: [libplugin_a.so]\n',
    );
    expect(await run(['cross', '--dry-run', pkg.path]), ExitCode.success.code);
  });

  test('--dry-run plans a manifest with app_root module paths', () async {
    final pkg = pkgWith(
      'withappmod',
      'id: withappmod\ntype: app\ncross:\n  provider: arm-gnu\n'
          '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n'
          '  modules:\n'
          '    - name: app_plugin\n'
          '      path: \${app_root}/native/app_plugin\n'
          '      artifacts: [libapp_plugin.so]\n',
    );
    expect(await run(['cross', '--dry-run', pkg.path]), ExitCode.success.code);
  });

  test(
    r'--build --target local skips ${app_root} modules without --app',
    () async {
      final ws = Directory(p.join(tmp.path, 'ws'))..createSync();
      // Use arm-gnu manifest; --target local selects the native build path,
      // which uses LocalCrossProvider (no toolchain download).
      final pkg = pkgWith(
        'appmod',
        'id: appmod\ntype: app\ncross:\n  provider: arm-gnu\n'
            '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n'
            '  modules:\n'
            '    - name: app_plugin\n'
            r'      path: ${app_root}/native/app_plugin'
            '\n'
            '      artifacts: [libapp_plugin.so]\n',
      );

      // CrossCommand uses LocalCrossProvider for --target local, which sets
      // targetTriple = machineArch-linux-gnu.  The target itself comes from
      // the manifest's cross: block (nativeCross), so provider stays arm-gnu
      // for buildKey computation purposes.
      final rawCross = {
        'provider': 'arm-gnu',
        'toolchain_version': '12.3.rel1',
        'image_url': 'https://x/y.img.xz',
        'modules': [
          {
            'name': 'app_plugin',
            'path': r'${app_root}/native/app_plugin',
            'artifacts': ['libapp_plugin.so'],
          },
        ],
      };
      final sourcePath = p.join(pkg.path, 'emb.yaml');
      final target = CrossTarget.fromMap(rawCross).withResolvedPaths(
        sourcePath,
        vars: {'embedder_root': p.normalize(pkg.path)},
      );
      final triple = '${_host.machineArch}-linux-gnu';
      final buildRootName =
          'cross-build-$triple-${buildKey(target)}-${projectKey(pkg.path)}';
      final buildRoot = Directory(
        p.join(ws.path, '.config', 'flutter_workspace', buildRootName),
      )..createSync(recursive: true);

      // Pre-seed stamp so _buildEmbedder's skipIfBuilt path exits early
      // without running a real cmake/ninja build.
      final fingerprint = await sourceFingerprint(pkg);

      // Fake ELF binary (with execute bit) so _artifactFor returns it.
      final buildDir = Directory(p.join(buildRoot.path, 'build'))..createSync();
      File(
        p.join(buildDir.path, sourceStampName),
      ).writeAsStringSync(fingerprint);
      final bin = File(p.join(buildDir.path, 'embedder'))
        ..writeAsBytesSync(_fakeExecutable);
      await Process.run('chmod', ['+x', bin.path]);

      final logger = _CaptureLogger();
      final runner = CommandRunner<int>('emb', 'test')
        ..addCommand(CrossCommand(logger: logger, host: _host));
      final code = await runner.run([
        'cross',
        '--build',
        '--target',
        'local',
        '-w',
        ws.path,
        pkg.path,
      ]);

      expect(code, ExitCode.success.code);
      // The message, not just the token: `${app_root}` also appears in the
      // "source dir not found" error this path produces if the skip regresses.
      expect(logger.buffer.toString(), contains('module app_plugin: skipped'));
    },
  );

  test('--build warns that build.app_path has no effect', () async {
    final ws = Directory(p.join(tmp.path, 'ws'))..createSync();
    final pkg = pkgWith(
      'apppathdep',
      'id: apppathdep\ntype: app\nbuild:\n  app_path: .\ncross:\n'
          '  provider: arm-gnu\n  toolchain_version: 12.3.rel1\n'
          '  image_url: https://x/y.img.xz\n',
    );

    // Same route into the build as the ${app_root} test above: --target local
    // takes the native path, and a pre-seeded stamp plus an ELF-shaped binary
    // satisfies skipIfBuilt so no real cmake/ninja runs.
    final rawCross = {
      'provider': 'arm-gnu',
      'toolchain_version': '12.3.rel1',
      'image_url': 'https://x/y.img.xz',
    };
    final target = CrossTarget.fromMap(rawCross).withResolvedPaths(
      p.join(pkg.path, 'emb.yaml'),
      vars: {'embedder_root': p.normalize(pkg.path)},
    );
    final triple = '${_host.machineArch}-linux-gnu';
    final buildRoot = Directory(
      p.join(
        ws.path,
        '.config',
        'flutter_workspace',
        'cross-build-$triple-${buildKey(target)}-${projectKey(pkg.path)}',
      ),
    )..createSync(recursive: true);
    final buildDir = Directory(p.join(buildRoot.path, 'build'))..createSync();
    File(
      p.join(buildDir.path, sourceStampName),
    ).writeAsStringSync(await sourceFingerprint(pkg));
    final bin = File(p.join(buildDir.path, 'embedder'))
      ..writeAsBytesSync(_fakeExecutable);
    await Process.run('chmod', ['+x', bin.path]);

    final logger = _CaptureLogger();
    final runner = CommandRunner<int>('emb', 'test')
      ..addCommand(CrossCommand(logger: logger, host: _host));
    final code = await runner.run([
      'cross',
      '--build',
      '--target',
      'local',
      '-w',
      ws.path,
      pkg.path,
    ]);

    expect(code, ExitCode.success.code);
    expect(logger.errors.toString(), contains('build.app_path is deprecated'));
  });

  test('--dry-run does not warn about build.app_path', () async {
    final pkg = pkgWith(
      'apppathdry',
      'id: apppathdry\ntype: app\nbuild:\n  app_path: .\ncross:\n'
          '  provider: arm-gnu\n  toolchain_version: 12.3.rel1\n'
          '  image_url: https://x/y.img.xz\n',
    );
    final logger = _CaptureLogger();
    final runner = CommandRunner<int>('emb', 'test')
      ..addCommand(CrossCommand(logger: logger, host: _host));
    expect(
      await runner.run(['cross', '--dry-run', pkg.path]),
      ExitCode.success.code,
    );
    expect(logger.errors.toString(), isNot(contains('build.app_path')));
  });

  test('--dry-run plans every target of the multi-platform example', () async {
    final example = p.join('examples', 'cross', 'raspberry-pi-family.emb.yaml');
    for (final t in [
      'rpi5-bookworm',
      'rpi5-trixie',
      'rpi4-bookworm',
      'rpi4-trixie',
      'rpi-zero-2w-bookworm',
      'rpi-zero-2w-trixie',
    ]) {
      final code = await run(['cross', '--dry-run', '--target', t, example]);
      expect(code, ExitCode.success.code, reason: '$t dry-run failed');
    }
  });

  test(
    '--dry-run plans the app-extends example (app → project → board)',
    () async {
      final app = p.join('examples', 'cross', 'app-extends.emb.yaml');
      final code = await run([
        'cross',
        '--dry-run',
        '--target',
        'rpi5-bookworm',
        app,
      ]);
      expect(code, ExitCode.success.code);
    },
  );

  // Every shipped example must parse -> dispatch -> plan with no side effects:
  // this validates all of the listed use cases hermetically.
  test('--dry-run plans every example manifest', () async {
    const examples = [
      'pi5',
      'unoq',
      'radxa_zero3',
      'beagleplay',
      'nitrogen8mm',
      'agl_sdk_local',
      'agl_sdk_url',
    ];
    for (final name in examples) {
      final code = await run([
        'cross',
        '--dry-run',
        p.join('examples', 'cross', '$name.emb.yaml'),
      ]);
      expect(code, ExitCode.success.code, reason: '$name dry-run failed');
    }
  });

  group('sourceFingerprint', () {
    test('deterministic for identical content', () async {
      final dir = Directory(p.join(tmp.path, 'fp'))..createSync();
      File(p.join(dir.path, 'a.c')).writeAsStringSync('int main() {}');
      File(p.join(dir.path, 'b.h')).writeAsStringSync('#pragma once');

      final a = await sourceFingerprint(dir);
      final b = await sourceFingerprint(dir);
      expect(a, b);
    });

    test('changes when file content changes', () async {
      final dir = Directory(p.join(tmp.path, 'fp'))..createSync();
      final f = File(p.join(dir.path, 'a.c'))
        ..writeAsStringSync('int main() {}');

      final before = await sourceFingerprint(dir);
      f.writeAsStringSync('int main() { return 1; }');
      final after = await sourceFingerprint(dir);
      expect(before, isNot(after));
    });

    test('changes when a file is added', () async {
      final dir = Directory(p.join(tmp.path, 'fp'))..createSync();
      File(p.join(dir.path, 'a.c')).writeAsStringSync('int main() {}');

      final before = await sourceFingerprint(dir);
      File(p.join(dir.path, 'b.c')).writeAsStringSync('void f() {}');
      final after = await sourceFingerprint(dir);
      expect(before, isNot(after));
    });

    test('changes when a file is removed', () async {
      final dir = Directory(p.join(tmp.path, 'fp'))..createSync();
      File(p.join(dir.path, 'a.c')).writeAsStringSync('int main() {}');
      final extra = File(p.join(dir.path, 'b.c'))
        ..writeAsStringSync('void f() {}');

      final before = await sourceFingerprint(dir);
      extra.deleteSync();
      final after = await sourceFingerprint(dir);
      expect(before, isNot(after));
    });

    test('excludes hidden directories', () async {
      final dir = Directory(p.join(tmp.path, 'fp'))..createSync();
      File(p.join(dir.path, 'a.c')).writeAsStringSync('int main() {}');

      final before = await sourceFingerprint(dir);
      Directory(p.join(dir.path, '.git')).createSync();
      File(p.join(dir.path, '.git', 'index')).writeAsStringSync('binary blob');
      final after = await sourceFingerprint(dir);
      expect(before, after);
    });

    test(
      'stable across same-content recreations (not mtime-dependent)',
      () async {
        final dir = Directory(p.join(tmp.path, 'fp'))..createSync();
        File(p.join(dir.path, 'a.c')).writeAsStringSync('int main() {}');

        final first = await sourceFingerprint(dir);

        // Delete and recreate with the same content (different mtime).
        File(p.join(dir.path, 'a.c')).deleteSync();
        File(p.join(dir.path, 'a.c')).writeAsStringSync('int main() {}');

        final second = await sourceFingerprint(dir);
        expect(first, second);
      },
    );

    test('empty directory produces a consistent fingerprint', () async {
      final dir = Directory(p.join(tmp.path, 'fp'))..createSync();
      final a = await sourceFingerprint(dir);
      final b = await sourceFingerprint(dir);
      expect(a, b);
      expect(a, isNotEmpty);
    });

    test('follows a symlinked file', () async {
      final dir = Directory(p.join(tmp.path, 'fp'))..createSync();
      final outside = Directory(p.join(tmp.path, 'vendor'))..createSync();
      final real = File(p.join(outside.path, 'lib.c'))
        ..writeAsStringSync('int v() { return 0; }');
      Link(p.join(dir.path, 'lib.c')).createSync(real.path);

      final before = await sourceFingerprint(dir);
      real.writeAsStringSync('int v() { return 1; }');
      final after = await sourceFingerprint(dir);
      expect(before, isNot(after), reason: 'edit behind a symlink was missed');
    });

    test('descends into a symlinked directory', () async {
      final dir = Directory(p.join(tmp.path, 'fp'))..createSync();
      final outside = Directory(p.join(tmp.path, 'vendor'))..createSync();
      final real = File(p.join(outside.path, 'lib.c'))
        ..writeAsStringSync('int v() { return 0; }');
      Link(p.join(dir.path, 'vendor')).createSync(outside.path);

      final before = await sourceFingerprint(dir);
      real.writeAsStringSync('int v() { return 1; }');
      final after = await sourceFingerprint(dir);
      expect(before, isNot(after), reason: 'edit under a linked dir missed');
    });

    test('terminates on a symlink cycle', () async {
      final dir = Directory(p.join(tmp.path, 'fp'))..createSync();
      File(p.join(dir.path, 'a.c')).writeAsStringSync('int main() {}');
      final sub = Directory(p.join(dir.path, 'sub'))..createSync();
      // sub/loop -> the tree root: a naive recursive walk never terminates.
      Link(p.join(sub.path, 'loop')).createSync(dir.path);

      expect(await sourceFingerprint(dir), isNotEmpty);
    });

    test('a dangling symlink is recorded, not fatal', () async {
      final dir = Directory(p.join(tmp.path, 'fp'))..createSync();
      File(p.join(dir.path, 'a.c')).writeAsStringSync('int main() {}');

      final before = await sourceFingerprint(dir);
      Link(p.join(dir.path, 'gone.c')).createSync(p.join(tmp.path, 'nowhere'));
      final after = await sourceFingerprint(dir);
      expect(before, isNot(after));
    });

    test('changes when a file is renamed', () async {
      final dir = Directory(p.join(tmp.path, 'fp'))..createSync();
      final f = File(p.join(dir.path, 'a.c'))
        ..writeAsStringSync('int main() {}');

      final before = await sourceFingerprint(dir);
      f.renameSync(p.join(dir.path, 'b.c'));
      final after = await sourceFingerprint(dir);
      expect(before, isNot(after));
    });

    test('includes files in subdirectories', () async {
      final dir = Directory(p.join(tmp.path, 'fp'))..createSync();
      File(p.join(dir.path, 'a.c')).writeAsStringSync('int main() {}');

      final before = await sourceFingerprint(dir);
      Directory(p.join(dir.path, 'sub')).createSync();
      File(
        p.join(dir.path, 'sub', 'b.c'),
      ).writeAsStringSync('void helper() {}');
      final after = await sourceFingerprint(dir);
      expect(before, isNot(after));
    });
  });
  // One stamp for the whole build root let a rebuild of one backend vouch for
  // the others, whose old binaries then came back as "up-to-date".
  group('--build keeps a source stamp per backend', () {
    const manifest =
        'id: twoback\ntype: app\ncross:\n  provider: arm-gnu\n'
        '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n'
        '  package:\n    bin: homescreen\n'
        '  backends:\n'
        '    egl: { BACKEND: egl }\n'
        '    vulkan: { BACKEND: vulkan }\n';

    late Directory pkg;
    late Directory ws;
    late File source;

    /// The build directories each run compiled, in order.
    late List<List<String>> compiled;
    late bool failVulkan;

    /// A cmake that "links" `homescreen` from the source file as it stands, so
    /// a binary says which source it was built from.
    Future<RunResult> fakeCmake(
      String exe,
      List<String> args, {
      String? workingDirectory,
      Map<String, String>? environment,
      bool includeParentEnvironment = true,
      bool runInShell = false,
      ProcessOutputMode output = ProcessOutputMode.capture,
      String? label,
    }) async {
      if (p.basename(exe) == 'cmake' && args.first == '--build') {
        final dir = args[1];
        compiled.last.add(p.basename(dir));
        if (failVulkan && dir.endsWith('build-vulkan')) {
          return const RunResult(1, '', 'link failed');
        }
        final bin = File(p.join(dir, 'homescreen'))
          ..createSync(recursive: true)
          ..writeAsBytesSync([
            ..._fakeExecutable,
            ...utf8.encode(source.readAsStringSync()),
          ]);
        await Process.run('chmod', ['+x', bin.path]);
      }
      return const RunResult(0, '', '');
    }

    late _CaptureLogger logger;

    Future<int?> build(List<String> backends) {
      compiled.add([]);
      logger = _CaptureLogger();
      final runner = CommandRunner<int>('emb', 'test')
        ..addCommand(
          CrossCommand(logger: logger, host: _host, processRunner: fakeCmake),
        );
      return runner.run([
        'cross',
        '--build',
        '--target',
        'local',
        for (final b in backends) ...['--backend', b],
        '-w',
        ws.path,
        pkg.path,
      ]);
    }

    String builtFrom(String backend) {
      final root = Directory(p.join(ws.path, '.config', 'flutter_workspace'))
          .listSync()
          .whereType<Directory>()
          .singleWhere((d) => p.basename(d.path).startsWith('cross-build-'));
      final bytes = File(
        p.join(root.path, 'build-$backend', 'homescreen'),
      ).readAsBytesSync();
      return utf8.decode(bytes.sublist(_fakeExecutable.length));
    }

    bool skipped() => logger.buffer.toString().contains('up-to-date (skipped)');

    setUp(() {
      pkg = pkgWith('twoback', manifest);
      File(
        p.join(pkg.path, 'CMakeLists.txt'),
      ).writeAsStringSync('project(twoback)\n');
      source = File(p.join(pkg.path, 'main.cc'))..writeAsStringSync('v1');
      ws = Directory(p.join(tmp.path, 'ws2b'))..createSync();
      compiled = [];
      failVulkan = false;
    });

    test('a backend is rebuilt after another backend was rebuilt from changed '
        'source', () async {
      expect(await build(['egl']), ExitCode.success.code);
      expect(await build(['vulkan']), ExitCode.success.code);
      expect(compiled, [
        ['build-egl'],
        ['build-vulkan'],
      ]);

      source.writeAsStringSync('v2');
      expect(await build(['egl']), ExitCode.success.code);
      expect(builtFrom('egl'), 'v2');
      expect(builtFrom('vulkan'), 'v1');

      // The bug: this run printed "up-to-date (skipped)" and left v1.
      expect(await build(['vulkan']), ExitCode.success.code);
      expect(skipped(), isFalse);
      expect(compiled.last, ['build-vulkan']);
      expect(builtFrom('vulkan'), 'v2');
    });

    test(
      'an unchanged source is still skipped, per backend and together',
      () async {
        expect(await build(['egl']), ExitCode.success.code);
        expect(await build(['vulkan']), ExitCode.success.code);

        for (final sel in [
          ['egl'],
          ['vulkan'],
          ['egl', 'vulkan'],
        ]) {
          expect(await build(sel), ExitCode.success.code);
          expect(skipped(), isTrue, reason: '$sel');
          expect(compiled.last, isEmpty, reason: '$sel');
        }
      },
    );

    test('both selected with one of them stale is not skipped', () async {
      expect(await build(['egl', 'vulkan']), ExitCode.success.code);
      source.writeAsStringSync('v2');
      expect(await build(['egl']), ExitCode.success.code);

      expect(await build(['egl', 'vulkan']), ExitCode.success.code);
      expect(skipped(), isFalse);
      expect(compiled.last, contains('build-vulkan'));
      expect(builtFrom('vulkan'), 'v2');
    });

    test('a failed backend is not taken for current on the next run', () async {
      expect(await build(['egl', 'vulkan']), ExitCode.success.code);
      source.writeAsStringSync('v2');

      failVulkan = true;
      expect(await build(['egl', 'vulkan']), isNot(ExitCode.success.code));
      expect(builtFrom('vulkan'), 'v1');

      failVulkan = false;
      expect(await build(['vulkan']), ExitCode.success.code);
      expect(skipped(), isFalse);
      expect(builtFrom('vulkan'), 'v2');
      // egl was built from v2 by the run that failed on vulkan, and stays so.
      expect(await build(['egl']), ExitCode.success.code);
      expect(skipped(), isTrue);
    });

    test(
      'the one stamp per build root of an older emb is not trusted',
      () async {
        expect(await build(['egl']), ExitCode.success.code);
        final root = Directory(p.join(ws.path, '.config', 'flutter_workspace'))
            .listSync()
            .whereType<Directory>()
            .singleWhere((d) => p.basename(d.path).startsWith('cross-build-'));
        // As an older emb left it: a root stamp, none in the build directory.
        final own = File(p.join(root.path, 'build-egl', sourceStampName));
        final legacy = File(p.join(root.path, sourceStampName));
        own.renameSync(legacy.path);

        expect(await build(['egl']), ExitCode.success.code);
        expect(skipped(), isFalse);
        expect(own.existsSync(), isTrue);
        expect(legacy.existsSync(), isFalse);
      },
    );
  });

  group('--deploy/--run without --build', () {
    // A native (--target local) manifest resolves without downloading a
    // toolchain, which is what lets these drive the real command.
    String nativeManifest() =>
        'id: redeploy\ntype: app\ncross:\n  provider: arm-gnu\n'
        '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n'
        '  package:\n    bin: homescreen\n';

    /// The build root the command would use, read out of the command's own
    /// "nothing to deploy" message rather than recomputed — recomputing it here
    /// would duplicate the very derivation this is meant to exercise.
    Future<Directory> buildRootFrom(Directory ws, Directory pkg) async {
      final logger = _CaptureLogger();
      final runner = CommandRunner<int>('emb', 'test')
        ..addCommand(CrossCommand(logger: logger, host: _host));
      await runner.run([
        'cross',
        '--target',
        'local',
        '--deploy',
        'pi@board',
        '-w',
        ws.path,
        pkg.path,
      ]);
      final match = RegExp(r'under (\S+)').firstMatch(logger.errors.toString());
      expect(match, isNotNull, reason: logger.errors.toString());
      return Directory(match!.group(1)!);
    }

    test('fails with guidance when nothing has been built', () async {
      final pkg = pkgWith('rd1', nativeManifest());
      final ws = Directory(p.join(tmp.path, 'ws1'))..createSync();
      final logger = _CaptureLogger();
      final runner = CommandRunner<int>('emb', 'test')
        ..addCommand(CrossCommand(logger: logger, host: _host));
      final code = await runner.run([
        'cross',
        '--target',
        'local',
        '--deploy',
        'pi@board',
        '-w',
        ws.path,
        pkg.path,
      ]);
      expect(code, ExitCode.noInput.code);
      expect(logger.errors.toString(), contains('nothing to deploy'));
      expect(logger.buffer.toString(), contains('--build'));
    });

    test('deploys the existing runnable without rebuilding', () async {
      final pkg = pkgWith('rd2', nativeManifest());
      final ws = Directory(p.join(tmp.path, 'ws2'))..createSync();
      final calls = <List<String>>[];
      Future<RunResult> fake(
        String exe,
        List<String> args, {
        String? workingDirectory,
        Map<String, String>? environment,
        bool includeParentEnvironment = true,
        bool runInShell = false,
        ProcessOutputMode output = ProcessOutputMode.capture,
        String? label,
      }) async {
        calls.add([exe, ...args]);
        // rsync is "present" on the board, so the push takes that path.
        return const RunResult(0, '', '');
      }

      // Stand in for what a build leaves behind: a runnable bundle with the
      // embedder at its root.
      final runnable = Directory(
        p.join((await buildRootFrom(ws, pkg)).path, 'runnable'),
      )..createSync(recursive: true);
      File(p.join(runnable.path, 'homescreen')).writeAsStringSync('elf');
      Directory(p.join(runnable.path, 'lib')).createSync();

      final logger = _CaptureLogger();
      final runner = CommandRunner<int>('emb', 'test')
        ..addCommand(
          CrossCommand(logger: logger, host: _host, processRunner: fake),
        );
      final code = await runner.run([
        'cross',
        '--target',
        'local',
        '--deploy',
        'pi@board',
        '-w',
        ws.path,
        pkg.path,
      ]);

      expect(code, ExitCode.success.code);
      // The bundle was pushed, and no compiler ran.
      expect(
        calls.any((c) => c.first == 'rsync' || c.first == 'sh'),
        isTrue,
        reason: 'expected a push, got ${calls.map((c) => c.first).toSet()}',
      );
      expect(
        calls.any((c) => c.first == 'cmake' || c.first == 'ninja'),
        isFalse,
      );
    });

    test('warns when the embedder source changed since the build', () async {
      final pkg = pkgWith('rd3', nativeManifest());
      final ws = Directory(p.join(tmp.path, 'ws3'))..createSync();
      final root = await buildRootFrom(ws, pkg);
      final runnable = Directory(p.join(root.path, 'runnable'))
        ..createSync(recursive: true);
      File(p.join(runnable.path, 'homescreen')).writeAsStringSync('elf');
      // A stamp that cannot match any fingerprint of the source tree.
      File(p.join(root.path, 'build', sourceStampName))
        ..createSync(recursive: true)
        ..writeAsStringSync('stale-fingerprint');

      final logger = _CaptureLogger();
      final runner = CommandRunner<int>('emb', 'test')
        ..addCommand(
          CrossCommand(
            logger: logger,
            host: _host,
            processRunner:
                (
                  exe,
                  args, {
                  workingDirectory,
                  environment,
                  includeParentEnvironment = true,
                  runInShell = false,
                  output = ProcessOutputMode.capture,
                  label,
                }) async => const RunResult(0, '', ''),
          ),
        );
      final code = await runner.run([
        'cross',
        '--target',
        'local',
        '--deploy',
        'pi@board',
        '-w',
        ws.path,
        pkg.path,
      ]);
      expect(code, ExitCode.success.code);
      expect(
        logger.errors.toString(),
        contains('embedder source has changed'),
        reason: 'deploying a stale bundle is allowed, but must be said',
      );
    });

    test('--run with no bundle fails the same way as --deploy', () async {
      final pkg = pkgWith('rd4', nativeManifest());
      final ws = Directory(p.join(tmp.path, 'ws4'))..createSync();
      final logger = _CaptureLogger();
      final runner = CommandRunner<int>('emb', 'test')
        ..addCommand(CrossCommand(logger: logger, host: _host));
      final code = await runner.run([
        'cross',
        '--target',
        'local',
        '--run',
        '-w',
        ws.path,
        pkg.path,
      ]);
      expect(code, ExitCode.noInput.code);
      expect(logger.errors.toString(), contains('nothing to run'));
    });
  });

  // #349: the launcher took package.name, so an app built onto an embedder
  // showed as the embedder.
  group('flatpak launcher entry', () {
    PackageSpec spec(Map<String, Object?> package) => CrossTarget.fromMap({
      'provider': 'arm-gnu',
      'toolchain_version': '12.3.rel1',
      'image_url': 'https://x/y.img.xz',
      'package': package,
    }).package!;

    const flatpak = {'app_id': 'com.example.Kiosk'};

    test('package.flatpak.name wins over package.name', () {
      final t = flatpakLauncherText(
        spec({
          'name': 'ivi-homescreen',
          'flatpak': {...flatpak, 'name': 'Kiosk', 'comment': 'A kiosk'},
        }),
        'project-id',
      );
      expect(t.name, 'Kiosk');
      expect(t.comment, 'A kiosk');
    });

    test('without it, package.name, as before', () {
      final t = flatpakLauncherText(
        spec({'name': 'ivi-homescreen', 'flatpak': flatpak}),
        'project-id',
      );
      expect(t.name, 'ivi-homescreen');
      expect(t.comment, isNull);
    });

    test('without either, the project id', () {
      final t = flatpakLauncherText(spec({'flatpak': flatpak}), 'project-id');
      expect(t.name, 'project-id');
    });

    // package.name is not touched: the deb and rpm keep it.
    test('package.flatpak.name leaves package.name alone', () {
      final s = spec({
        'name': 'kiosk-app',
        'flatpak': {...flatpak, 'name': 'Kiosk'},
      });
      expect(flatpakLauncherText(s, 'project-id').name, 'Kiosk');
      expect(s.name, 'kiosk-app');
    });
  });

  // #372: flatpakLauncherText is tested on its own; this pins what the
  // command hands it. The launcher of an app with no package.name and no
  // package.flatpak.name is named after the project id, not the target or
  // the app.
  test('--build --flatpak names the launcher after the project id', () async {
    final ws = Directory(p.join(tmp.path, 'ws'))..createSync();
    File(p.join(ws.path, 'flutter', 'bin', 'flutter'))
      ..createSync(recursive: true)
      ..writeAsStringSync('');
    final app = Directory(p.join(tmp.path, 'my_app'))..createSync();
    File(p.join(app.path, 'pubspec.yaml')).writeAsStringSync('name: my_app\n');
    final pkg = pkgWith(
      'kiosk-proj',
      'id: kiosk-proj\ntype: app\ncross:\n  provider: arm-gnu\n'
          '  toolchain_version: 12.3.rel1\n  image_url: https://x/y.img.xz\n'
          '  package:\n    flatpak: {app_id: io.example.Kiosk}\n',
    );
    File(p.join(pkg.path, 'CMakeLists.txt')).writeAsStringSync('');
    String? desktop;

    Future<RunResult> runner(
      String exe,
      List<String> args, {
      String? workingDirectory,
      Map<String, String>? environment,
      bool includeParentEnvironment = true,
      bool runInShell = false,
      ProcessOutputMode output = ProcessOutputMode.capture,
      String? label,
    }) async {
      if (exe == 'command') return RunResult(0, '/usr/bin/${args.last}', '');
      if (exe == 'cp') {
        final r = await Process.run(
          exe,
          args,
          workingDirectory: workingDirectory,
        );
        return RunResult(r.exitCode, '${r.stdout}', '${r.stderr}');
      }
      if (p.basename(exe) == 'cmake' && args.contains('--build')) {
        final dir = args[args.indexOf('--build') + 1];
        File('/usr/bin/true').copySync(p.join(dir, 'homescreen'));
      }
      if (exe == 'flatpak-builder') {
        desktop = File(
          p.join(workingDirectory!, 'io.example.Kiosk.desktop'),
        ).readAsStringSync();
        throw const _Stop();
      }
      return const RunResult(0, '', '');
    }

    final crossRunner = CommandRunner<int>('emb', 'test')
      ..addCommand(
        CrossCommand(
          logger: Logger(level: Level.quiet),
          host: _host,
          processRunner: runner,
          // The packager's context dir is under the cache; keep it in tmp.
          environment: {
            ...Platform.environment,
            'EMB_CACHE_DIR': p.join(tmp.path, 'cache'),
          },
          aotFactory: _AssetsOnlyAot.new,
          bundleFactory: _EmptyBundle.new,
        ),
      );
    try {
      await crossRunner.run([
        'cross',
        '--build',
        '--flatpak',
        '-t',
        'local',
        '--mode',
        'debug',
        '--app',
        app.path,
        '-w',
        ws.path,
        pkg.path,
      ]);
    } on _Stop {
      // Expected: the runner stops at flatpak-builder.
    }
    expect(desktop, isNotNull, reason: 'never reached flatpak-builder');
    expect(desktop, contains('\nName=kiosk-proj\n'));
  });

  group('augment summary', () {
    test('all built, as before', () {
      expect(augmentSummary(['a', 'b'], const []), 'a, b built');
    });

    // Said "built (0.0s)" for a run that built nothing.
    test('all cached', () {
      expect(augmentSummary(['a', 'b'], const ['a', 'b']), 'a, b cached');
    });

    test('mixed, in manifest order', () {
      expect(
        augmentSummary(['a', 'b', 'c', 'd'], const ['b', 'c']),
        'a built, b, c cached, d built',
      );
    });
  });

  // #367: a code-asset hook's cmake did not see the augment overlay beside a
  // flatpak-sdk sysroot. Run the wrapper for real against a cmake that
  // reports what it was given.
  group('the hook cmake wrapper', () {
    const sysroot = '/sdk/sysroot';
    const profile = CrossProfile(
      providerName: 'flatpak-sdk',
      targetTriple: 'x86_64-flatpak-linux-gnu',
      cc: 'clang',
      cxx: 'clang++',
      ar: 'llvm-ar',
      strip: 'llvm-strip',
      targetSysroot: sysroot,
      pkgConfig: PkgConfig(
        sysrootDir: sysroot,
        libdir: ['$sysroot/usr/lib/pkgconfig'],
      ),
    );

    /// Runs the wrapper with [args]; returns cmake's arguments, one per
    /// entry, then PKG_CONFIG_LIBDIR.
    List<String> run(String script, List<String> args) {
      final fake = File(p.join(tmp.path, 'real-cmake'))
        ..writeAsStringSync(
          '#!/bin/sh\n'
          'for a in "\$@"; do echo "arg:\$a"; done\n'
          'echo "libdir:\$PKG_CONFIG_LIBDIR"\n',
        );
      Process.runSync('chmod', ['+x', fake.path]);
      final wrapper = File(p.join(tmp.path, 'cmake'))
        ..writeAsStringSync(script.replaceAll("'REAL'", "'${fake.path}'"));
      final r = Process.runSync('sh', [wrapper.path, ...args]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      return '${r.stdout}'.trim().split('\n');
    }

    test('configure gets the overlay as a find root and a prefix', () {
      const overlay = '/ws/overlay dir';
      final out = run(
        hookCmakeScript(
          realCmake: 'REAL',
          toolchain: '/tc.cmake',
          profile: profile,
          overlayPrefix: overlay,
        ),
        ['-S', 'src', '-B', 'build'],
      );
      expect(out, [
        'arg:-DCMAKE_TOOLCHAIN_FILE=/tc.cmake',
        'arg:-DCMAKE_FIND_ROOT_PATH=$overlay',
        'arg:-DCMAKE_PREFIX_PATH=$overlay',
        'arg:-S',
        'arg:src',
        'arg:-B',
        'arg:build',
        'libdir:${[
          '$overlay/usr/lib/pkgconfig',
          '$overlay/usr/share/pkgconfig',
          '$sysroot/usr/lib/pkgconfig',
        ].join(':')}',
      ]);
    });

    test('--build is passed through', () {
      final out = run(
        hookCmakeScript(
          realCmake: 'REAL',
          toolchain: '/tc.cmake',
          profile: profile,
          overlayPrefix: '/ws/overlay',
        ),
        ['--build', 'build'],
      );
      expect(out.where((l) => l.startsWith('arg:')), [
        'arg:--build',
        'arg:build',
      ]);
    });

    // The point of it, with real cmake: a package only the overlay has is
    // found under a toolchain that confines find_package to the sysroot.
    test(
      'find_package sees a package only the overlay has',
      skip: Process.runSync('which', ['cmake']).exitCode == 0
          ? false
          : 'cmake not installed',
      () {
        final root = p.join(tmp.path, 'pkg');
        final sr = Directory(p.join(root, 'sysroot'))
          ..createSync(recursive: true);
        final overlay = p.join(root, 'overlay');
        File(p.join(overlay, 'usr', 'lib', 'cmake', 'aug', 'augConfig.cmake'))
          ..createSync(recursive: true)
          ..writeAsStringSync('set(aug_FOUND TRUE)\n');
        final tc = File(p.join(root, 'tc.cmake'))
          ..writeAsStringSync('''
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSROOT "${sr.path}")
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)
''');
        final src = Directory(p.join(root, 'src'))..createSync();
        File(p.join(src.path, 'CMakeLists.txt')).writeAsStringSync('''
cmake_minimum_required(VERSION 3.16)
project(hook NONE)
find_package(aug CONFIG REQUIRED)
''');
        final real = Process.runSync('which', ['cmake']).stdout.toString();
        ProcessResult configure(String? overlayPrefix, String build) {
          final wrapper = File(p.join(root, 'cmake-$build'))
            ..writeAsStringSync(
              hookCmakeScript(
                realCmake: real.trim(),
                toolchain: tc.path,
                profile: CrossProfile(
                  providerName: 'flatpak-sdk',
                  targetTriple: 'x86_64-flatpak-linux-gnu',
                  cc: 'clang',
                  cxx: 'clang++',
                  ar: 'llvm-ar',
                  strip: 'llvm-strip',
                  targetSysroot: sr.path,
                ),
                overlayPrefix: overlayPrefix,
              ),
            );
          return Process.runSync('sh', [
            wrapper.path,
            '-S',
            src.path,
            '-B',
            p.join(root, build),
          ]);
        }

        // As it was: the overlay unknown, find_package fails.
        expect(configure(null, 'without').exitCode, isNot(0));
        final r = configure(overlay, 'with');
        expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
      },
    );

    // #382: pkg-config rebases an overlay .pc's paths under the sysroot, so
    // the overlay's dirs go into the flags CMake adds to the toolchain's.
    test('configure gets the overlay in CFLAGS, CXXFLAGS and LDFLAGS', () {
      final fake = File(p.join(tmp.path, 'flags-cmake'))
        ..writeAsStringSync(
          '#!/bin/sh\n'
          'echo "CFLAGS=\$CFLAGS"\n'
          'echo "CXXFLAGS=\$CXXFLAGS"\n'
          'echo "LDFLAGS=\$LDFLAGS"\n',
        );
      Process.runSync('chmod', ['+x', fake.path]);
      final wrapper = File(p.join(tmp.path, 'cmake-flags'))
        ..writeAsStringSync(
          hookCmakeScript(
            realCmake: fake.path,
            toolchain: '/tc.cmake',
            profile: profile,
            overlayPrefix: '/ws/overlay',
          ),
        );
      final r = Process.runSync(
        'sh',
        [wrapper.path, '-S', 'src'],
        // What the hook's environment had is kept, after the overlay's.
        environment: {'CFLAGS': '-O2', 'LDFLAGS': '-Wl,--as-needed'},
      );
      expect(r.exitCode, 0, reason: '${r.stderr}');
      expect('${r.stdout}'.trim().split('\n'), [
        'CFLAGS=-I/ws/overlay/usr/include -O2',
        'CXXFLAGS=-I/ws/overlay/usr/include',
        'LDFLAGS=-L/ws/overlay/usr/lib -Wl,--as-needed',
      ]);
    });

    // And with real cmake: the env flags join the toolchain's own, not
    // replace them.
    test(
      "CMake takes the overlay's flags alongside the toolchain's",
      skip:
          Process.runSync('which', ['cmake']).exitCode == 0 &&
              Process.runSync('which', ['cc']).exitCode == 0
          ? false
          : 'cmake or cc not installed',
      () {
        final root = p.join(tmp.path, 'flags');
        final sr = Directory(p.join(root, 'sysroot'))
          ..createSync(recursive: true);
        final overlay = p.join(root, 'overlay');
        final tc = File(p.join(root, 'tc.cmake'))
          ..writeAsStringSync('set(CMAKE_C_FLAGS_INIT "-DFROM_TOOLCHAIN")');
        final src = Directory(p.join(root, 'src'))..createSync();
        File(p.join(src.path, 'CMakeLists.txt')).writeAsStringSync(r'''
cmake_minimum_required(VERSION 3.16)
project(hook C)
message(STATUS "flags=[${CMAKE_C_FLAGS}]")
''');
        final real = '${Process.runSync('which', ['cmake']).stdout}'.trim();
        final wrapper = File(p.join(root, 'cmake'))
          ..writeAsStringSync(
            hookCmakeScript(
              realCmake: real,
              toolchain: tc.path,
              profile: CrossProfile(
                providerName: 'flatpak-sdk',
                targetTriple: 'x86_64-flatpak-linux-gnu',
                cc: 'cc',
                cxx: 'c++',
                ar: 'ar',
                strip: 'strip',
                targetSysroot: sr.path,
              ),
              overlayPrefix: overlay,
            ),
          );
        final r = Process.runSync('sh', [
          wrapper.path,
          '-S',
          src.path,
          '-B',
          p.join(root, 'build'),
        ]);
        expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
        final flags = RegExp(
          r'flags=\[(.*)\]',
        ).firstMatch('${r.stdout}')![1]!;
        expect(flags, contains('-DFROM_TOOLCHAIN'));
        expect(flags, contains('-I$overlay/usr/include'));
      },
    );

    // arm-gnu stages augments into the sysroot itself.
    test('an overlay that is the sysroot adds nothing', () {
      final out = run(
        hookCmakeScript(
          realCmake: 'REAL',
          toolchain: '/tc.cmake',
          profile: profile,
          overlayPrefix: sysroot,
        ),
        ['-S', 'src'],
      );
      expect(out, [
        'arg:-DCMAKE_TOOLCHAIN_FILE=/tc.cmake',
        'arg:-S',
        'arg:src',
        'libdir:$sysroot/usr/lib/pkgconfig',
      ]);
    });
  });

  // #380: a dry run applied no layer for a declared cross.app, so its plan
  // was not the build's.
  group('--dry-run with a declared cross.app', () {
    const appRepo = {
      'uri': 'https://example.com/me/my_app.git',
      'rev': 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    };
    Directory project() => pkgWith('declared', '''
id: declared
type: app
cross:
  provider: flatpak-sdk
  triple: x86_64-flatpak-linux-gnu
  app: {uri: ${appRepo['uri']}, rev: ${appRepo['rev']}}
  package:
    name: declared
    flatpak: {app_id: io.example.Declared, runtime_version: '25.08'}
''');

    test('uses the app already cloned, layer and all', () async {
      final pkg = project();
      final ws = Directory(p.join(tmp.path, 'ws'))..createSync();
      final clone = sourceCheckoutDir(
        CrossTarget.repoFrom(appRepo)!,
        Workspace(ws),
      );
      File(p.join(clone.path, '.emb', 'app.emb.yaml'))
        ..createSync(recursive: true)
        ..writeAsStringSync('''
id: my_app
cross:
  provider: arm-gnu
  targets:
    declared: {provider: yocto-sdk}
''');
      final (code, json) = await runJson([
        'cross',
        '--dry-run',
        '--json',
        '-w',
        ws.path,
        pkg.path,
      ]);
      expect(code, ExitCode.success.code);
      // The app's own target provider, which only its layer could give.
      expect((json['data'] as Map)['provider'], 'yocto-sdk');
    });

    test('says when the app is not cloned', () async {
      final pkg = project();
      final ws = Directory(p.join(tmp.path, 'ws2'))..createSync();
      final logger = _CaptureLogger();
      final runner = CommandRunner<int>('emb', 'test')
        ..addCommand(CrossCommand(logger: logger, host: _host));
      expect(
        await runner.run(['cross', '--dry-run', '-w', ws.path, pkg.path]),
        ExitCode.success.code,
      );
      expect(
        logger.errors.toString(),
        contains('is not fetched, so its layer is not in this plan'),
      );
    });
  });

  // #381: a target only the --app layer defines.
  group('a target only the --app layer defines', () {
    Directory app() {
      final dir = Directory(p.join(tmp.path, 'app-layer'))..createSync();
      File(p.join(dir.path, 'emb.yaml')).writeAsStringSync('''
id: my_app
type: app
cross:
  provider: arm-gnu
  targets:
    sdk-x86_64:
      provider: flatpak-sdk
      triple: x86_64-flatpak-linux-gnu
''');
      return dir;
    }

    Directory project() => pkgWith('embedder', '''
id: embedder
type: app
cross:
  provider: arm-gnu
  package:
    name: embedder
    flatpak: {app_id: io.example.Emb, runtime_version: '25.08'}
  targets:
    board: {triple: aarch64-none-linux-gnu}
''');

    test('is selectable with --app', () async {
      final (code, json) = await runJson([
        'cross',
        '--dry-run',
        '--json',
        '--app',
        app().path,
        '--target',
        'sdk-x86_64',
        project().path,
      ]);
      expect(code, ExitCode.success.code);
      expect((json['data'] as Map)['provider'], 'flatpak-sdk');
    });

    test('is unknown without --app', () async {
      expect(
        await run([
          'cross',
          '--dry-run',
          '--target',
          'sdk-x86_64',
          project().path,
        ]),
        ExitCode.usage.code,
      );
    });
  });
}
