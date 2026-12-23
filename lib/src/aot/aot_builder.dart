import 'dart:convert';
import 'dart:io';

import 'package:emb_cli/src/cross/process_runner.dart';
import 'package:emb_cli/src/engine/engine_artifacts.dart';
import 'package:emb_cli/src/flutter/flutter_sdk.dart';
import 'package:emb_cli/src/host/host_info.dart';
import 'package:emb_cli/src/verbosity.dart';
import 'package:emb_cli/src/workspace/workspace.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

/// Per-runtime-mode AOT build outcome.
class AotModeResult {
  const AotModeResult({
    required this.mode,
    required this.success,
    this.output,
    this.message,
    this.obfuscationMap,
  });

  final String mode;
  final bool success;

  /// Path to the produced `libapp.so.<mode>`, when successful.
  final String? output;
  final String? message;

  /// Path to the JSON obfuscation map, when this mode was obfuscated. Keep it
  /// with the build: without it a stack trace from the shipped image cannot be
  /// turned back into identifiers by anything, ever.
  final String? obfuscationMap;
}

/// Aggregate AOT build result.
class AotResult {
  const AotResult(this.modes);
  final List<AotModeResult> modes;
  bool get success => modes.isNotEmpty && modes.every((m) => m.success);
}

/// Builds release/profile AOT app images for a Flutter app.
///
/// Ports `create_aot.py`'s `create_platform_aot`: for each runtime mode,
/// `flutter build bundle`, then a `frontend_server` kernel snapshot, then
/// `gen_snapshot --snapshot_kind=app-aot-elf` to produce `libapp.so.<mode>`.
/// Takes the engine-artifact-resolution idea from `flutterpi_tool` (locate the
/// toolchain in the workspace rather than relying on a hand-set env), while
/// keeping `create_aot.py`'s explicit snapshot invocation.
class AotBuilder {
  AotBuilder(
    this.workspace, {
    HostInfo? host,
    this.runProcess = defaultProcessRunner,
    this.glibcSysroot,
    EngineArtifacts Function(Workspace ws)? engineFactory,
  }) : host = host ?? HostInfo.detect(),
       _engineFactory = engineFactory ?? EngineArtifacts.new;

  final Workspace workspace;
  final HostInfo host;

  /// Optional override directory holding `ld-linux-*.so` + libc to run
  /// gen_snapshot under. When null, the gen_snapshot's own bundled `../lib64`
  /// is used (engine artifacts ship `clang_x64/lib64`), so the prebuilt runs
  /// regardless of the host's glibc.
  final String? glibcSysroot;

  /// The shared process seam. AOT's flutter/gen_snapshot/kernel-snapshot steps
  /// pass `ProcessOutputMode.inherit`, wiring child stdio to the parent TTY
  /// (as before). Injectable for tests.
  final ProcessRunner runProcess;

  /// Builds the fetcher [_resolveGenSnapshot] falls back to. Injectable so the
  /// fallback is testable without the network.
  final EngineArtifacts Function(Workspace ws) _engineFactory;

  String get _flutterBin => FlutterSdk(workspace).flutterBin;
  Directory get _hostEngine => Directory(
    p.join(
      workspace.flutterDir.path,
      'bin',
      'cache',
      'artifacts',
      'engine',
      '${host.os.configToken}-${host.flutterArch}',
    ),
  );
  Directory get _engineCommon => Directory(
    p.join(
      workspace.flutterDir.path,
      'bin',
      'cache',
      'artifacts',
      'engine',
      'common',
    ),
  );
  String get _dartSdkBin =>
      p.join(workspace.flutterDir.path, 'bin', 'cache', 'dart-sdk', 'bin');

  /// Host-arch AOT `frontend_server` snapshot shipped with the Dart SDK.
  ///
  /// The engine-artifacts copy (`artifacts/engine/<host>/`) is built on x64 CI
  /// and is x86-64 even inside the `linux-arm64` bundle, so it can't run under
  /// the arm64 `dartaotruntime`. The `dart-sdk/bin/snapshots/` copy is always
  /// host-arch — this is the one modern Flutter itself uses.
  String get _frontendServerAot =>
      p.join(_dartSdkBin, 'snapshots', 'frontend_server_aot.dart.snapshot');

  /// Run `flutter build bundle --<mode>` to produce `build/flutter_assets`.
  ///
  /// For **debug** (JIT) this is the whole "build" — the assets include
  /// `kernel_blob.bin` and there is no AOT/`libapp.so`. profile/release go
  /// through [build] instead (which adds the gen_snapshot step).
  Future<bool> buildAssets({
    required String appPath,
    required String mode,
    String? arch,
  }) async {
    // The mode flag and the mode Flutter reports are the same here, unlike the
    // AOT path below.
    final flutterMode = switch (mode) {
      'debug' => 'debug',
      'profile' => 'profile',
      _ => 'release',
    };
    final flag = '--$flutterMode';
    final app = p.absolute(appPath);
    final targetArch = arch ?? host.machineArch;
    await _resolveStalePackages(app, mode);
    final r = await runProcess(
      _flutterBin,
      [
        'build',
        'bundle',
        flag,
        ..._targetPlatformArgs(app, targetArch, flutterMode),
        ...embVerbosity.flutterArgs,
      ],
      workingDirectory: app,
      output: ProcessOutputMode.stream,
      label: '$mode:flutter',
    );
    return r.exitCode == 0;
  }

  /// `--target-platform` for [arch], plus whatever has to exist on disk before
  /// Flutter will accept it.
  ///
  /// [flutterMode] is the mode **Flutter** will run in, which is not always
  /// emb's mode: the AOT path invokes `flutter build bundle` with no mode flag
  /// (it wants the assets, and produces the real image via gen_snapshot), so
  /// Flutter falls back to its own `debug` default. The compiler-config path
  /// below is keyed on Flutter's mode, so getting this wrong writes the cache
  /// where Flutter will not look.
  ///
  /// `flutter build bundle` defaults `--target-platform` to `android-arm`
  /// regardless of the host or which platforms are enabled — it is a literal
  /// default on the argument, not a derived one. For an app with no code assets
  /// that is harmless, but the build hooks key their output off it: leaving it
  /// unset produces a `NativeAssetsManifest.json` keyed `android_arm` with the
  /// libraries under `native_assets/jniLibs/lib/armeabi-v7a/`, which the engine
  /// — looking itself up as `linux_x64` at runtime — never finds.
  ///
  /// Returns an empty list for an arch with no Flutter linux token, leaving the
  /// previous behavior rather than passing something invalid.
  List<String> _targetPlatformArgs(
    String app,
    String arch,
    String flutterMode,
  ) {
    final token = _flutterLinuxArch(arch);
    if (token == null) {
      return const [];
    }
    _writeHookCompilerConfig(app, token, flutterMode);
    return ['--target-platform', 'linux-$token'];
  }

  /// Flutter's linux arch token, which is NOT the engine-artifact token
  /// ([EngineArtifacts.engineArch] answers `x86_64` where Flutter says `x64`).
  /// Null when Flutter has no linux target for the arch (e.g. armv7).
  static String? _flutterLinuxArch(String arch) {
    switch (arch.toLowerCase()) {
      case 'x64':
      case 'x86_64':
      case 'amd64':
        return 'x64';
      case 'arm64':
      case 'aarch64':
        return 'arm64';
      case 'riscv64':
        return 'riscv64';
      default:
        return null;
    }
  }

  /// Write the `CMakeCache.txt` Flutter's linux code-asset path insists on.
  ///
  /// `cCompilerConfigLinux` resolves the compiler for build hooks by reading
  /// the app's CMake cache, so code assets are built with the same toolchain
  /// as the app's GTK desktop half. An embedder app has no desktop build, so
  /// that file does not exist and `--target-platform=linux-*` hard-fails with
  /// "Could not read compiler configurations for build hooks".
  ///
  /// Flutter already supports skipping the lookup (`mustMatchAppBuild: false`
  /// leaves `cmakeDirectory` null) but nothing reaches it from `build bundle`.
  /// Until that is plumbed through upstream, synthesize the three entries it
  /// reads. Nothing consumes the values afterwards for an embedder build: the
  /// hook drives its own compiler, and there is no app-side native code for it
  /// to have to match.
  ///
  /// The path mirrors `_linuxTarget` in flutter_tools:
  /// `<asset-dir>/linux/<arch>/<mode>/CMakeCache.txt`. Failures here are not
  /// fatal — if the cache cannot be written, Flutter reports the missing file
  /// itself, which is a clearer error than anything this could raise.
  void _writeHookCompilerConfig(String app, String archToken, String mode) {
    final cxx = _which('clang++');
    if (cxx == null) {
      return; // Flutter will report what it could not find.
    }
    final dir = Directory(
      p.join(app, 'build', 'flutter_assets', 'linux', archToken, mode),
    );
    try {
      dir.createSync(recursive: true);
      File(p.join(dir.path, 'CMakeCache.txt')).writeAsStringSync(
        'CMAKE_AR:FILEPATH=${_which('ar') ?? '/usr/bin/ar'}\n'
        'CMAKE_CXX_COMPILER:FILEPATH=$cxx\n'
        'CMAKE_LINKER:FILEPATH=${_which('ld') ?? '/usr/bin/ld'}\n',
      );
    } on FileSystemException {
      // Non-fatal; see above.
    }
  }

  /// First [name] on PATH, or null.
  static String? _which(String name) {
    final pathEnv = Platform.environment['PATH'];
    if (pathEnv == null) {
      return null;
    }
    for (final dir in pathEnv.split(':')) {
      if (dir.isEmpty) {
        continue;
      }
      final candidate = p.join(dir, name);
      if (File(candidate).existsSync()) {
        return candidate;
      }
    }
    return null;
  }

  /// Build AOT images for [modes] (default release + profile) of the app at
  /// [appPath]. [arch] selects the target engine artifact for the cross
  /// gen_snapshot (defaults to host); [genSnapshot] overrides the resolved one.
  /// Builds the AOT image for each of [modes].
  ///
  /// [obfuscate] renames every identifier in the snapshot. Null (the default)
  /// picks per mode: on for release, off for profile — profile exists to be
  /// inspected, and `--track-widget-creation` is passed there precisely so
  /// DevTools can name widgets, which obfuscating the same image undoes.
  /// Whenever it is on, `--save-obfuscation-map` writes the map next to the
  /// image; gen_snapshot rejects the map flag without `--obfuscate`, and
  /// obfuscating with no map produces an artifact nothing can ever symbolize.
  ///
  /// [strip] drops the symbol table. On by default, as before. Obfuscating
  /// *without* stripping is refused: gen_snapshot leaves the DWARF
  /// unobfuscated, so the image would still carry the identifiers obfuscation
  /// was asked to remove while looking as though it did not.
  Future<AotResult> build({
    required String appPath,
    List<String> modes = const ['release', 'profile'],
    String? arch,
    String? genSnapshot,
    bool? obfuscate,
    bool strip = true,
    void Function(String step)? onStep,
  }) async {
    final app = p.absolute(appPath);
    final appName = _pubspecName(app);
    if (appName == null) {
      return const AotResult([
        AotModeResult(
          mode: '*',
          success: false,
          message: 'Could not read package name from pubspec.yaml',
        ),
      ]);
    }

    final targetArch = arch ?? host.machineArch;
    final gen =
        genSnapshot ??
        await _resolveGenSnapshot(targetArch, modes, onStep: onStep);

    await _resolveStalePackages(app, modes.isEmpty ? 'aot' : modes.first);

    final results = <AotModeResult>[];
    bool? newScheme;
    for (final mode in modes) {
      // gen_snapshot leaves the DWARF unobfuscated when it is not stripping,
      // so this pair yields an image that still carries the identifiers
      // obfuscation was asked to remove — worse than either choice alone,
      // because it looks obfuscated. Refuse it before doing any work.
      if ((obfuscate ?? _obfuscatesByDefault(mode)) && !strip) {
        results.add(
          AotModeResult(
            mode: mode,
            success: false,
            message: obfuscate == null
                ? '$mode obfuscates by default, and --no-strip would '
                      'leave its DWARF unobfuscated — pass --no-obfuscate as '
                      'well to keep symbols, or drop --no-strip'
                : '--obfuscate with --no-strip leaves the DWARF '
                      'unobfuscated, so the image would still carry the '
                      'identifiers obfuscation is meant to remove — pass '
                      '--no-obfuscate to keep symbols, or drop --no-strip',
          ),
        );
        continue;
      }
      onStep?.call('[$mode] flutter build bundle');
      final bundle = await runProcess(
        _flutterBin,
        [
          'build',
          'bundle',
          // No mode flag: this step only needs the assets, and the AOT image
          // comes from gen_snapshot below. Flutter therefore runs in its own
          // default mode, which is what the compiler-config path is keyed on.
          ..._targetPlatformArgs(app, targetArch, 'debug'),
          ...embVerbosity.flutterArgs,
        ],
        workingDirectory: app,
        output: ProcessOutputMode.stream,
        label: '$mode:flutter',
      );
      if (bundle.exitCode != 0) {
        results.add(
          AotModeResult(
            mode: mode,
            success: false,
            message: _withTail('flutter build bundle failed', bundle.stderr),
          ),
        );
        continue;
      }

      final buildDir = _firstBuildDir(app);
      if (buildDir == null) {
        results.add(
          AotModeResult(
            mode: mode,
            success: false,
            message: 'No .dart_tool/flutter_build/<hash> dir found',
          ),
        );
        continue;
      }

      // Resolved before the compile rather than inside the argument list: a
      // missing package config is a reported failure naming the thing to do,
      // not an uncaught throw, and not a compile whose real cause surfaces as
      // "No 'main' method found".
      final packageConfig = _packageConfig(app);
      if (packageConfig == null) {
        results.add(
          AotModeResult(
            mode: mode,
            success: false,
            message:
                'no .dart_tool/package_config.json for $app (searched up to '
                'the workspace root) — run "flutter pub get" first',
          ),
        );
        continue;
      }

      onStep?.call('[$mode] kernel snapshot');
      // Checked after `flutter build bundle` (not before the loop) because
      // that step may download the Dart SDK for the first time — in a fresh
      // container the snapshot doesn't exist until that download finishes.
      // Cached with ??= so the first successful check wins; if a mode fails
      // before reaching this point, newScheme stays null and the next
      // iteration re-checks, which is still correct.
      newScheme ??= File(_frontendServerAot).existsSync();
      final kernel = await _kernelSnapshot(
        app: app,
        appName: appName,
        mode: mode,
        buildDir: buildDir,
        newScheme: newScheme,
        packageConfig: packageConfig,
      );
      if (kernel.exitCode != 0) {
        results.add(
          AotModeResult(
            mode: mode,
            success: false,
            // The frontend writes diagnostics to stdout as often as stderr, so
            // an empty stderr must not swallow the reason.
            message: _withTail(
              'kernel snapshot failed',
              kernel.stderr.isNotEmpty ? kernel.stderr : kernel.stdout,
            ),
          ),
        );
        continue;
      }

      onStep?.call('[$mode] gen_snapshot app-aot-elf');
      if (gen == null) {
        final token = EngineArtifacts.engineArch(targetArch);
        results.add(
          AotModeResult(
            mode: mode,
            success: false,
            message:
                'No $token gen_snapshot for engine '
                '${workspace.engineCommit() ?? "<unknown>"} — run '
                '`emb engine --arch $targetArch` (its gen_snapshot must come '
                'from the same engine as the SDK frontend_server)',
          ),
        );
        continue;
      }
      final out = 'libapp.so.$mode';
      final obfuscateMode = obfuscate ?? _obfuscatesByDefault(mode);
      final mapName = '$out.obfuscation-map.json';
      final (genExe, genLead) = _genSnapshotInvocation(gen);
      final genResult = await runProcess(
        genExe,
        [
          ...genLead,
          '--deterministic',
          '--snapshot_kind=app-aot-elf',
          '--elf=$out',
          if (strip) '--strip',
          // The map must accompany --obfuscate: gen_snapshot errors on the map
          // flag alone, and an obfuscated image without one is unsymbolizable
          // for good. flutter_tools refuses this combination for that reason.
          if (obfuscateMode) ...[
            '--obfuscate',
            '--save-obfuscation-map=$mapName',
          ],
          p.join(buildDir, 'app.dill'),
        ],
        workingDirectory: app,
        output: ProcessOutputMode.stream,
        label: '$mode:gen_snapshot',
      );
      final genCode = genResult.exitCode;
      results.add(
        AotModeResult(
          mode: mode,
          success: genCode == 0,
          output: genCode == 0 ? p.join(app, out) : null,
          obfuscationMap: genCode == 0 && obfuscateMode
              ? p.join(app, mapName)
              : null,
          message: genCode == 0
              ? null
              : _withTail('gen_snapshot failed', genResult.stderr),
        ),
      );
    }
    return AotResult(results);
  }

  /// Whether [mode] obfuscates when the caller expressed no preference.
  ///
  /// Release only. Profile is the mode built to be inspected —
  /// `--track-widget-creation` is passed there so DevTools can name widgets,
  /// which obfuscating the same image undoes.
  static bool _obfuscatesByDefault(String mode) => mode == 'release';

  Future<RunResult> _kernelSnapshot({
    required String app,
    required String appName,
    required String mode,
    required String buildDir,
    required bool newScheme,
    required String packageConfig,
  }) async {
    final dartRuntime = newScheme
        ? p.join(_dartSdkBin, 'dartaotruntime')
        : p.join(_dartSdkBin, 'dart');
    final frontend = newScheme
        ? _frontendServerAot
        : p.join(_hostEngine.path, 'frontend_server.dart.snapshot');
    final depfile = p.join(
      buildDir,
      newScheme ? 'kernel_snapshot_program.d' : 'kernel_snapshot.d',
    );

    final isRelease = mode == 'release';
    var patched = p.join(
      _engineCommon.path,
      isRelease ? 'flutter_patched_sdk_product' : 'flutter_patched_sdk',
    );
    if (!Directory(patched).existsSync()) {
      patched = p.join(_engineCommon.path, 'flutter_patched_sdk');
    }

    final args = <String>[
      '--disable-dart-dev',
      frontend,
      '--sdk-root',
      '$patched/',
      '--target=flutter',
      '--no-print-incremental-dependencies',
      '-Ddart.vm.profile=${mode == "profile"}',
      '-Ddart.vm.product=$isRelease',
      '--delete-tostring-package-uri=dart:ui',
      '--delete-tostring-package-uri=package:flutter',
      if (mode == 'profile') '--track-widget-creation',
      '--aot',
      '--tfa',
      '--target-os',
      'linux',
      // Declares the root that _sourceFlags' scheme resolves against; without
      // it the frontend has nothing to make the registrant URI relative to.
      '--filesystem-root',
      app,
      '--filesystem-scheme',
      kRegistrantScheme,
      '--packages',
      packageConfig,
      '--output-dill',
      p.join(buildDir, 'app.dill'),
      '--depfile',
      depfile,
      ..._sourceFlags(app),
      ..._nativeAssets(buildDir),
      '--verbosity=error',
      'package:$appName/main.dart',
    ];
    return runProcess(
      dartRuntime,
      args,
      workingDirectory: app,
      output: ProcessOutputMode.stream,
      label: '$mode:kernel',
    );
  }

  /// Appends a trimmed stderr [tail] to a failure [message] when present, so an
  /// AOT failure is diagnosable (the runner retains a bounded tail even when
  /// the step didn't stream live).
  String _withTail(String message, String tail) {
    final t = tail.trim();
    return t.isEmpty ? message : '$message\n$t';
  }

  /// Run `flutter pub get` in [app] when its package config names a package
  /// directory that is not there.
  ///
  /// Flutter resolves packages itself, but only when the config is older than
  /// the pubspec. A config written somewhere else is newer and wrong: one made
  /// on the host names the host's pub cache, which the runtime container does
  /// not have, and one made in a container names that container's. The
  /// compile then fails on every import of the missing package ("The method
  /// 'Scaffold' isn't defined"), nowhere near the cause.
  ///
  /// A failure here is not reported: the build that follows fails with
  /// Flutter's own message.
  Future<void> _resolveStalePackages(String app, String label) async {
    final config = _packageConfig(app);
    if (config == null || !packageConfigIsStale(config)) return;
    await runProcess(
      _flutterBin,
      ['pub', 'get', ...embVerbosity.flutterArgs],
      workingDirectory: app,
      output: ProcessOutputMode.stream,
      label: '$label:pub',
    );
  }

  /// Whether the package config at [path] names a package root that does not
  /// exist. False for a config that cannot be read: that is for the compiler
  /// to report.
  static bool packageConfigIsStale(String path) {
    final Object? doc;
    try {
      doc = jsonDecode(File(path).readAsStringSync());
    } on FileSystemException {
      return false;
    } on FormatException {
      return false;
    }
    if (doc is! Map<String, dynamic>) return false;
    final packages = doc['packages'];
    if (packages is! List<dynamic>) return false;
    final base = Uri.directory(p.dirname(p.absolute(path)));
    for (final entry in packages) {
      if (entry is! Map<String, dynamic>) continue;
      final rootUri = entry['rootUri'];
      if (rootUri is! String || rootUri.isEmpty) continue;
      final Uri resolved;
      try {
        resolved = base.resolve(rootUri);
      } on FormatException {
        continue;
      }
      if (resolved.scheme != 'file') continue;
      try {
        if (!Directory(resolved.toFilePath()).existsSync()) return true;
      } on FileSystemException {
        // Not reachable is as good as not there: a config written as root in
        // a container names /root/.pub-cache, which a user may not look into.
        return true;
      }
    }
    return false;
  }

  /// The package config to compile [app] against, or null when there is none.
  ///
  /// A pub *workspace* (`resolution: workspace`) resolves once at the workspace
  /// root and writes a single `.dart_tool/package_config.json` there; its member
  /// packages get a `.dart_tool/` with no config of their own. An app inside a
  /// monorepo therefore has to look upward for it, the way pub and the analyzer
  /// do -- the FirebaseUI-Flutter examples are each a workspace member, and
  /// against an app-local path every one of them fails to compile with
  /// "No 'main' method found", the unreadable package config being reported
  /// only afterwards.
  ///
  /// The walk is bounded, so it cannot wander into an unrelated config -- a
  /// stray `~/.dart_tool/package_config.json` left by a `dart pub get` in
  /// `$HOME` would otherwise be handed to `--packages` and produce a compile
  /// error pointing nowhere near the real problem. It stops at whichever comes
  /// first:
  ///
  /// * the **pub workspace root**, the ancestor whose `pubspec.yaml` declares a
  ///   `workspace:` list. That is the marker pub itself uses; "nearest ancestor
  ///   with a pubspec.yaml" is not, because in the common
  ///   `packages/<pkg>/example` layout the app's parent is the library package,
  ///   one level below the root that owns the config.
  /// * the **emb workspace root**, for an app that is not in a pub workspace at
  ///   all.
  /// * the filesystem root.
  String? _packageConfig(String app) {
    final appDir = p.absolute(app);
    final embRoot = p.absolute(workspace.root.path);
    for (var dir = appDir; ; dir = p.dirname(dir)) {
      final candidate = p.join(dir, '.dart_tool', 'package_config.json');
      if (File(candidate).existsSync()) return candidate;
      if (_declaresPubWorkspace(dir)) return null;
      if (dir == embRoot || p.dirname(dir) == dir) return null;
    }
  }

  /// Whether [dir]'s `pubspec.yaml` declares a `workspace:` member list, which
  /// is what makes it a pub workspace root.
  static bool _declaresPubWorkspace(String dir) {
    final pubspec = File(p.join(dir, 'pubspec.yaml'));
    if (!pubspec.existsSync()) return false;
    try {
      final doc = loadYaml(pubspec.readAsStringSync());
      return doc is YamlMap && doc['workspace'] != null;
    } on YamlException {
      // A pubspec we cannot parse is not a reason to fail the build here; the
      // walk simply does not treat it as a boundary.
      return false;
    }
  }

  /// Multi-root scheme for app-relative source URIs, so nothing in the AOT
  /// image names the build directory. Matches the scheme `flutter build` uses.
  static const kRegistrantScheme = 'org-dartlang-root';

  /// Optional dart_plugin_registrant source flags (mirrors create_aot.py).
  List<String> _sourceFlags(String app) {
    final reg = File(
      p.join(app, '.dart_tool', 'flutter_build', 'dart_plugin_registrant.dart'),
    );
    if (!reg.existsSync()) return const [];
    // The registrant is named to the frontend through the multi-root scheme
    // declared by `--filesystem-root`, not as a file path. Its URI becomes the
    // generated library's import URI, which the AOT image retains verbatim --
    // an absolute path here leaks the build directory into every shipped
    // libapp.so, and survives `--obfuscate` because it is a URI, not a symbol.
    // See #186.
    //
    // `flutter build` reaches the same form via toMultiRootPath(), but only
    // when it has roots to offer; for a desktop AOT build it has none and
    // falls back to the absolute file URI, so this is where it has to be set.
    final uri =
        '$kRegistrantScheme://'
        '${p.separator}${p.relative(reg.path, from: app)}';
    return [
      '--source',
      uri,
      '--source',
      'package:flutter/src/dart_plugin_registrant.dart',
      '-Dflutter.dart_plugin_registrant=$uri',
    ];
  }

  /// Optional `--native-assets` flag for the kernel compile.
  ///
  /// Flutter emits `native_assets.json`; it was `native_assets.yaml` when
  /// create_aot.py was written, and probing only for the old name meant the
  /// flag was never passed. Accept both, newest spelling first.
  List<String> _nativeAssets(String buildDir) {
    for (final name in const ['native_assets.json', 'native_assets.yaml']) {
      final f = File(p.join(buildDir, name));
      if (f.existsSync()) {
        return ['--native-assets', f.path];
      }
    }
    return const [];
  }

  /// Resolve the gen_snapshot for [arch] from the engine-sdk artifact.
  ///
  /// The host is x86_64 (engine artifacts are built on x86_64 CI). Selection is
  /// deterministic by host-vs-target:
  ///  * **cross** (target ≠ host) → the host simulator
  ///    `…/engine-sdk/clang_x64/bin/gen_snapshot` (e.g. `linux_simarm64`),
  ///    which runs on the x86_64 host and emits target code;
  ///  * **native** (target == host) → `…/engine-sdk/bin/gen_snapshot`, or the
  ///    host Flutter SDK's cached gen_snapshot.
  ///
  /// No implicit `$GEN_SNAPSHOT` (it caused stale/arch-mismatched picks); use
  /// the explicit `--gen-snapshot` override for that.
  Future<String?> _resolveGenSnapshot(
    String arch,
    List<String> modes, {
    void Function(String)? onStep,
  }) async {
    final targetToken = EngineArtifacts.engineArch(arch);
    final hostToken = EngineArtifacts.engineArch(host.machineArch);
    final cross = targetToken != hostToken;

    final commit = workspace.engineCommit();
    final hostGen = p.join(_hostEngine.path, 'gen_snapshot');
    final haveHostGen = !cross && File(hostGen).existsSync();
    if (commit != null) {
      final found = _scanEngineGenSnapshot(commit, targetToken, cross, modes);
      if (found != null) return found;

      // The engine SDK may be in the shared cache but not materialized into
      // this workspace — common in container re-entry where a prior container
      // cached the download but workspace symlinks were ephemeral. Fetching
      // re-materializes from the store (no re-download when cached) or
      // downloads when absent.
      //
      // A native build with the Flutter SDK's own gen_snapshot on disk goes
      // as far as the store and no further: an SDK already cached is linked
      // back and used, so the pick does not depend on whether the workspace
      // links survived, but nothing is downloaded for a binary the host
      // already has.
      //
      // One gen_snapshot serves every mode, so stop at the first mode whose
      // SDK yields one rather than fetching them all.
      final engine = _engineFactory(workspace);
      try {
        var announced = false;
        for (final mode in modes) {
          if (haveHostGen &&
              !engine.isCached(
                runtime: mode,
                arch: targetToken,
                commit: commit,
              )) {
            continue;
          }
          if (!announced) {
            onStep?.call('Fetching engine SDK for gen_snapshot');
            announced = true;
          }
          final r = await engine.fetch(
            runtime: mode,
            arch: targetToken,
            commit: commit,
          );
          if (!r.ok) {
            // Otherwise the build ends at "No gen_snapshot" with nothing
            // naming the fetch that failed.
            onStep?.call(
              'engine SDK $mode/$targetToken: '
              '${r.message ?? r.status.name}',
            );
            continue;
          }
          final restored = _scanEngineGenSnapshot(
            commit,
            targetToken,
            cross,
            modes,
          );
          if (restored != null) return restored;
        }
      } finally {
        engine.close();
      }
    }

    return haveHostGen ? hostGen : null;
  }

  /// Scan workspace engine-sdk directories for a gen_snapshot binary matching
  /// [cross] (clang_ variant) or native (plain bin/).
  String? _scanEngineGenSnapshot(
    String commit,
    String targetToken,
    bool cross,
    List<String> modes,
  ) {
    for (final mode in {...modes, 'release', 'profile', 'debug'}) {
      final dir = Directory(
        p.join(
          workspace.platformDir('flutter-engine').path,
          commit,
          'engine-sdk-$mode-$targetToken',
        ),
      );
      if (!dir.existsSync()) continue;
      for (final e in dir.listSync(recursive: true, followLinks: false)) {
        if (e is! File || p.basename(e.path) != 'gen_snapshot') continue;
        // cross → the clang_<host> simulator; native → the plain bin/ build.
        if (cross == e.path.contains('${p.separator}clang_')) return e.path;
      }
    }
    return null;
  }

  /// Build the (executable, leading-args) to run [gen] under a compatible
  /// loader. Prefers [glibcSysroot]; otherwise the gen_snapshot's own bundled
  /// `../lib64` (engine artifacts ship `clang_x64/lib64` with `ld-linux` +
  /// libc), so a prebuilt built against a newer glibc still runs on an older
  /// host. Falls back to a direct call when no bundled loader exists (e.g. the
  /// host SDK gen_snapshot, which uses the host's own glibc).
  (String, List<String>) _genSnapshotInvocation(String gen) {
    final libDir = glibcSysroot ?? _bundledLibDir(gen);
    if (libDir == null) return (gen, const []);
    final loader = File(p.join(libDir, 'ld-linux-x86-64.so.2'));
    if (!loader.existsSync()) return (gen, const []);
    return (loader.path, ['--library-path', libDir, gen]);
  }

  /// The `lib64` sibling of [gen]'s `bin/` dir, if it exists
  /// (`<…>/clang_x64/bin/gen_snapshot` → `<…>/clang_x64/lib64`).
  String? _bundledLibDir(String gen) {
    final lib = p.join(p.dirname(p.dirname(gen)), 'lib64');
    return Directory(lib).existsSync() ? lib : null;
  }

  String? _firstBuildDir(String app) {
    final dir = Directory(p.join(app, '.dart_tool', 'flutter_build'));
    if (!dir.existsSync()) return null;
    final hashed = dir.listSync().whereType<Directory>().toList();
    return hashed.isEmpty ? null : hashed.first.path;
  }

  String? _pubspecName(String app) {
    final f = File(p.join(app, 'pubspec.yaml'));
    if (!f.existsSync()) return null;
    final doc = loadYaml(f.readAsStringSync());
    if (doc is YamlMap && doc['name'] is String) return doc['name'] as String;
    return null;
  }
}
