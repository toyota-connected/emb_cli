import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:emb_cli/src/cache/store.dart';
import 'package:emb_cli/src/cross/offline_enforcement.dart' show netnsWrap;
import 'package:emb_cli/src/engine/engine_artifacts.dart';
import 'package:emb_cli/src/engine/engine_toolchain.dart';

/// Outcome of an engine source build.
enum EngineBuildStatus {
  /// Built from source and adopted into the store.
  built,

  /// Already present in the shared store (a prior build/fetch).
  cached,

  /// This profile/host is not yet wired (a later milestone).
  unsupported,

  /// The build ran but failed.
  failed,
}

/// The result of [EngineBuilder.build].
class EngineBuildResult {
  const EngineBuildResult(this.status, {this.storeRoot, this.message});

  final EngineBuildStatus status;
  final Directory? storeRoot;
  final String? message;
}

/// The fetch phase alone, injectable into `EngineCommand` for testing
/// `--fetch-source` without a real checkout.
typedef EngineSourceFetchFn =
    Future<EngineBuildResult> Function({
      required String commit,
      required String arch,
      required String mode,
      ToolchainProfile profile,
    });

/// A single-mode engine build, injectable into `EngineCommand` for testing the
/// fetch-else-build dispatch without a real engine build.
typedef EngineBuildFn =
    Future<EngineBuildResult> Function({
      required String commit,
      required String arch,
      required String mode,
      ToolchainProfile profile,
      bool offline,
      bool strict,
    });

/// A subprocess runner for the build driver, injectable for tests.
typedef EngineProcessRunner =
    Future<ProcessResult> Function(
      String exe,
      List<String> args, {
      String? workingDirectory,
      Map<String, String>? environment,
    });

/// How many of the recipe's last lines [runEngineRecipe] keeps.
const engineRecipeTailLines = 40;

/// Runs the engine recipe, handing each line it prints to [onLine] as it
/// arrives, and keeping only its last [tailLines] lines.
///
/// A fetch or a build runs for minutes to hours and prints throughout
/// (`gclient sync -v`, ninja's edge counter). Buffering all of it until the
/// end showed nothing meanwhile and held the whole log in memory.
///
/// The result's `stderr` is that tail, stdout and stderr together in the order
/// they arrived: ninja reports a failed edge on stdout, the recipe its own
/// errors on stderr, and the last line of either is why it stopped. `stdout`
/// is empty.
Future<ProcessResult> runEngineRecipe(
  String exe,
  List<String> args, {
  String? workingDirectory,
  Map<String, String>? environment,
  void Function(String line)? onLine,
  int tailLines = engineRecipeTailLines,
}) async {
  final proc = await Process.start(
    exe,
    args,
    workingDirectory: workingDirectory,
    environment: environment,
  );
  final tail = Queue<String>();
  void take(String line) {
    tail.addLast(line);
    if (tail.length > tailLines) tail.removeFirst();
    onLine?.call(line);
  }

  Future<void> drain(Stream<List<int>> s) => s
      .transform(const Utf8Decoder(allowMalformed: true))
      .transform(const LineSplitter())
      .forEach(take);

  // Drain while the child runs: a child that fills a pipe blocks.
  final drained = [drain(proc.stdout), drain(proc.stderr)];
  final code = await proc.exitCode;
  // A grandchild may hold a pipe open after the recipe is gone; do not wait
  // on it for long.
  await Future.wait(
    drained,
  ).timeout(const Duration(seconds: 2), onTimeout: () => const <void>[]);
  return ProcessResult(proc.pid, code, '', tail.join('\n'));
}

/// Resolves a target sysroot directory (e.g. an Alpine apk musl sysroot),
/// injected so the build phase can pass `EMB_SYSROOT_DIR` to the recipe.
typedef SysrootResolver = Future<Directory> Function({required String arch});

/// Builds a Flutter engine SDK from source when no prebuilt is published, then
/// adopts the result into the shared store so it is a drop-in for a fetched
/// artifact (same `kind:'engine'` key; see [storeKeyFor]).
///
/// The heavy orchestration (gclient sync + hooks → gn → ninja → prepare-sdk) is
/// delegated to a shared `build-engine.sh` (design decision D1) driven by
/// [_run]; this class owns the emb-side seam: profile → store key → build →
/// adopt. The offline acquire/build split and the container boundary
/// wrap this in later milestones.
class EngineBuilder {
  EngineBuilder({
    required Store store,
    required File buildScript,
    EngineProcessRunner? runProcess,
    SysrootResolver? alpineSysroot,
    void Function(String line)? onOutput,
  }) : _store = store,
       _script = buildScript,
       _run =
           runProcess ??
           ((exe, args, {workingDirectory, environment}) => runEngineRecipe(
             exe,
             args,
             workingDirectory: workingDirectory,
             environment: environment,
             onLine: onOutput,
           )),
       _alpineSysroot = alpineSysroot;

  final Store _store;
  final File _script;
  final EngineProcessRunner _run;
  final SysrootResolver? _alpineSysroot;

  static const String kind = 'engine';

  /// Store kind for the fetched, self-contained engine source closure.
  static const String srcKind = 'engine-src';

  /// The interpreter the recipe is run with. `build-engine.sh` is a bash
  /// script (arrays, `pipefail`); `/bin/sh` is bash on some distributions and
  /// dash on Debian and Ubuntu, where it stops at the first array.
  static const String recipeShell = 'bash';

  /// The store key a build of [commit]/[arch]/[mode] under [profile] is kept
  /// under.
  ///
  /// The native Linux/glibc profile is what the published prebuilts are, so
  /// its build takes the key a fetched prebuilt has
  /// ([EngineArtifacts.engineKey]): `emb build`, `emb bundle` and a later
  /// `emb engine` look an engine up by that key and nothing else. Any other
  /// profile (a musl sysroot, another compiler) is a different artifact, has
  /// no prebuilt to stand in for, and keeps [ToolchainProfile.storeKey].
  static String storeKeyFor({
    required ToolchainProfile profile,
    required String commit,
    required String arch,
    required String mode,
  }) => _isPrebuiltProfile(profile)
      ? EngineArtifacts.engineKey(mode, arch, commit)
      : profile.storeKey(commit: commit, arch: arch, mode: mode);

  static bool _isPrebuiltProfile(ToolchainProfile profile) =>
      profile.os == TargetOs.linux &&
      profile.libc == Libc.glibc &&
      profile.sysrootId == null &&
      profile.compilerId == ToolchainProfile.engineClang;

  /// Build (or reuse a cached) engine SDK for [commit]/[arch]/[mode] under
  /// [profile]. An online build runs the fetch phase first when the store has
  /// no source closure for [commit]; an [offline] one requires it to be there
  /// already.
  Future<EngineBuildResult> build({
    required String commit,
    required String arch,
    required String mode,
    ToolchainProfile profile = ToolchainProfile.linuxGlibc,
    Directory? outDir,
    bool offline = false,
    bool strict = false,
  }) async {
    // Milestone 1 wires only the native linux target; other target-OSes land
    // with their pipelines (doc).
    if (profile.os != TargetOs.linux) {
      return const EngineBuildResult(
        EngineBuildStatus.unsupported,
        message: 'only linux targets are wired in this milestone',
      );
    }

    final wantOffline = offline || strict;
    final key = storeKeyFor(
      profile: profile,
      commit: commit,
      arch: arch,
      mode: mode,
    );

    // Cache hit → the drop-in is already in the shared store.
    final cachedRoot = _store.rootOf(kind, key);
    if (cachedRoot.existsSync()) {
      return EngineBuildResult(EngineBuildStatus.cached, storeRoot: cachedRoot);
    }

    // A build made before the key was the prebuilt's sits under the profile
    // key, where nothing reads it. Move it over: rebuilding takes hours.
    final legacyKey = profile.storeKey(commit: commit, arch: arch, mode: mode);
    if (legacyKey != key && _store.has(kind, legacyKey)) {
      final root = await _store.adopt(
        kind: kind,
        key: key,
        existingDir: _store.rootOf(kind, legacyKey),
      );
      try {
        _store.entryDir(kind, legacyKey).deleteSync(recursive: true);
      } on FileSystemException {
        // Another emb moved it first and has removed what was left.
      }
      return EngineBuildResult(EngineBuildStatus.cached, storeRoot: root);
    }

    // An offline build must build from a previously fetched closure.
    final closure = _store.rootOf(srcKind, commit);
    if (wantOffline && !closure.existsSync()) {
      return EngineBuildResult(
        EngineBuildStatus.unsupported,
        message:
            'offline build needs the fetch phase first: no engine-src closure '
            'for $commit (run `emb engine --fetch-source` online)',
      );
    }

    // --offline-strict refuses when real isolation is unavailable, rather than
    // degrading to input-level denial.
    if (strict && !await _netnsAvailable()) {
      return const EngineBuildResult(
        EngineBuildStatus.unsupported,
        message:
            'offline-strict needs a rootless network namespace '
            '(unshare --net --map-root-user), which this host does not '
            'provide; enable unprivileged user namespaces or drop '
            '--offline-strict',
      );
    }

    final missingScript = _requireScript();
    if (missingScript != null) return missingScript;

    // The build phase only builds: the source closure is the fetch phase's to
    // make. Online, fetch what is not there yet.
    if (!closure.existsSync()) {
      final fetched = await fetch(
        commit: commit,
        arch: arch,
        mode: mode,
        profile: profile,
      );
      if (fetched.status != EngineBuildStatus.built &&
          fetched.status != EngineBuildStatus.cached) {
        return fetched;
      }
    }

    // For an Alpine musl target, materialize the apk sysroot and pass it to the
    // recipe via EMB_SYSROOT_DIR (poky-musl uses OE staging instead).
    String? sysrootDir;
    if (profile.libc == Libc.musl &&
        profile.sysrootId == 'alpine' &&
        _alpineSysroot != null) {
      sysrootDir = (await _alpineSysroot(arch: arch)).path;
    }

    // Drive the shared recipe (build phase). It emits `engine-sdk/` under out.
    // Under strict, the whole build tree runs inside one network namespace.
    // The tree is made beside the store, not in the system temp directory,
    // so that adopting it is a rename.
    final built = outDir ?? _store.stagingDir(kind, key);
    final baseArgv = [
      recipeShell,
      _script.path,
      'build',
      mode,
      arch,
      commit,
      profile.libc.token,
      built.path,
    ];
    final argv = strict ? netnsWrap(baseArgv) : baseArgv;
    final ProcessResult result;
    try {
      result = await _run(
        argv.first,
        argv.sublist(1),
        environment: {
          if (wantOffline) 'EMB_OFFLINE': '1',
          'EMB_SRC_DIR': closure.path,
          if (profile.sysrootId != null) 'EMB_SYSROOT_ID': profile.sysrootId!,
          'EMB_SYSROOT_DIR': ?sysrootDir,
        },
      );
    } on ProcessException catch (e) {
      if (outDir == null && built.existsSync()) {
        built.deleteSync(recursive: true);
      }
      return _noShell(e);
    }
    if (result.exitCode != 0) {
      if (outDir == null && built.existsSync()) {
        built.deleteSync(recursive: true);
      }
      return EngineBuildResult(
        EngineBuildStatus.failed,
        message:
            'build-engine.sh (build) exited ${result.exitCode}'
            '${_lastLine(result.stderr)}',
      );
    }

    // Adopt the built tree under the key a fetch would use (storeKeyFor), so
    // the consumers find it as they find a prebuilt. They look the files up by
    // name, so the flatter `engine-sdk/` layout of a build serves them too.
    final root = await _store.adopt(kind: kind, key: key, existingDir: built);
    return EngineBuildResult(EngineBuildStatus.built, storeRoot: root);
  }

  /// Fetch phase: run `gclient sync` WITH hooks online and adopt the
  /// self-contained closure into the store as `engine-src/<commit>`, so a later
  /// [build] with `offline: true` needs no network.
  Future<EngineBuildResult> fetch({
    required String commit,
    required String arch,
    required String mode,
    ToolchainProfile profile = ToolchainProfile.linuxGlibc,
  }) async {
    if (profile.os != TargetOs.linux) {
      return const EngineBuildResult(
        EngineBuildStatus.unsupported,
        message: 'only linux targets are wired in this milestone',
      );
    }
    final cached = _store.rootOf(srcKind, commit);
    if (cached.existsSync()) {
      return EngineBuildResult(EngineBuildStatus.cached, storeRoot: cached);
    }
    final missingScript = _requireScript();
    if (missingScript != null) return missingScript;

    // One checkout of a commit at a time: a second emb waits here, and then
    // finds the first one's closure in the store.
    return _store.withStagingLock(srcKind, commit, () async {
      final landed = _store.rootOf(srcKind, commit);
      if (landed.existsSync()) {
        return EngineBuildResult(EngineBuildStatus.cached, storeRoot: landed);
      }
      // A checkout is tens of gigabytes: it is made beside the store, and a
      // failed one is kept so that the next run picks the sync up.
      final out = _store.stagingDir(srcKind, commit, fresh: false);
      final ProcessResult result;
      try {
        result = await _run(recipeShell, [
          _script.path,
          'fetch',
          mode,
          arch,
          commit,
          profile.libc.token,
          out.path,
        ]);
      } on ProcessException catch (e) {
        return _noShell(e);
      }
      if (result.exitCode != 0) {
        return EngineBuildResult(
          EngineBuildStatus.failed,
          message:
              'build-engine.sh (fetch) exited ${result.exitCode}'
              '${_lastLine(result.stderr)}; the partial checkout is kept in '
              '${out.path} and the next run resumes it',
        );
      }
      final root = await _store.adopt(
        kind: srcKind,
        key: commit,
        existingDir: out,
      );
      return EngineBuildResult(EngineBuildStatus.built, storeRoot: root);
    });
  }

  /// Whether the host can create a rootless network namespace (the
  /// `--offline-strict` sandbox). Mirrors the cross path's `netnsAvailable`.
  Future<bool> _netnsAvailable() async {
    try {
      final r = await _run('unshare', ['--net', '--map-root-user', 'true']);
      return r.exitCode == 0;
    } on ProcessException {
      return false; // unshare absent (non-Linux) or userns disabled
    }
  }

  static EngineBuildResult _noShell(ProcessException e) => EngineBuildResult(
    EngineBuildStatus.unsupported,
    message:
        'could not run ${e.executable} (${e.message.trim()}); '
        'build-engine.sh needs $recipeShell on PATH',
  );

  /// The recipe's last line of output, which is where it says why it stopped.
  static String _lastLine(Object? stderr) {
    final lines = '$stderr'.trim().split('\n');
    final last = lines.isEmpty ? '' : lines.last.trim();
    if (last.isEmpty) return '';
    return last.length > 300 ? ': ${last.substring(0, 300)}…' : ': $last';
  }

  EngineBuildResult? _requireScript() {
    if (_script.existsSync()) return null;
    return EngineBuildResult(
      EngineBuildStatus.unsupported,
      message:
          'engine build recipe not found at ${_script.path}; set '
          'EMB_ENGINE_BUILD_SCRIPT to the path of build-engine.sh, which is '
          'tool/engine/build-engine.sh in an emb_cli checkout',
    );
  }
}
