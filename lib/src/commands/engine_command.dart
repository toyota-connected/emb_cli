import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:emb_cli/src/cache/cache_dir.dart';
import 'package:emb_cli/src/cache/store.dart';
import 'package:emb_cli/src/commands/positional_args.dart';
import 'package:emb_cli/src/engine/engine_abi_gate.dart';
import 'package:emb_cli/src/engine/engine_artifacts.dart';
import 'package:emb_cli/src/engine/engine_builder.dart';
import 'package:emb_cli/src/engine/engine_recipe.dart';
import 'package:emb_cli/src/engine/engine_toolchain.dart';
import 'package:emb_cli/src/exec/container_images.dart';
import 'package:emb_cli/src/exec/container_launcher.dart';
import 'package:emb_cli/src/exec/container_reentry.dart';
import 'package:emb_cli/src/exec/exec_env.dart';
import 'package:emb_cli/src/host/host_info.dart';
import 'package:emb_cli/src/step_reporter.dart';
import 'package:emb_cli/src/verbosity.dart';
import 'package:emb_cli/src/workspace/workspace.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

/// {@template engine_command}
/// `emb engine` — provision Flutter engine runtime artifacts.
///
/// Default mode is **auto**: download the prebuilt engine SDK for the resolved
/// commit when published, otherwise report that a source build is required.
/// With `--build-engine`, an unavailable mode is built from source and adopted
/// into the shared store as a drop-in (opt-in; only flutter-engine CI should
/// build in CI). The build fetches the engine source first when the store has
/// none for the commit; `--fetch-source` does that fetch alone, for a later
/// `--offline` build.
/// {@endtemplate}
class EngineCommand extends Command<int> {
  /// {@macro engine_command}
  EngineCommand({
    required Logger logger,
    HostInfo? host,
    EngineArtifacts Function(Workspace ws)? engineFactory,
    EngineBuildFn? engineBuild,
    EngineSourceFetchFn? engineSourceFetch,
    ContainerLauncher? containerLauncher,
  }) : _logger = logger,
       _host = host,
       _engineFactory = engineFactory ?? EngineArtifacts.new,
       _engineBuild = engineBuild,
       _engineSourceFetch = engineSourceFetch,
       _containerLauncher = containerLauncher {
    argParser
      ..addOption(
        'workspace',
        abbr: 'w',
        help: r'Workspace root (defaults to $FLUTTER_WORKSPACE or cwd).',
      )
      ..addOption(
        'commit',
        help:
            'Engine commit (defaults to '
            '<workspace>/flutter/bin/internal/engine.version).',
      )
      ..addOption(
        'arch',
        help: 'Engine arch token (defaults to the host arch).',
      )
      ..addMultiOption(
        'mode',
        abbr: 'm',
        help:
            'Runtime modes to fetch (others are auto-fetched on demand by '
            '`emb bundle`/`build`).',
        allowed: engineRuntimeModes,
        defaultsTo: const ['release'],
      )
      ..addFlag(
        'clean',
        help: 're-stage bundles even when already present.',
        negatable: false,
      )
      ..addFlag(
        'check',
        help: 'Only check prebuilt availability; do not download.',
        negatable: false,
      )
      ..addFlag(
        'build-engine',
        help:
            'Build the engine from source when no prebuilt is published, and '
            'adopt it into the shared store (opt-in; slow).',
        negatable: false,
      )
      ..addFlag(
        'fetch-source',
        help:
            'Fetch the engine source for the commit into the shared store '
            'and stop, for a later --build-engine --offline (slow; tens of '
            'gigabytes). --build-engine does this itself when online.',
        negatable: false,
      )
      ..addOption(
        'libc',
        allowed: const ['glibc', 'musl'],
        defaultsTo: 'glibc',
        help: 'Target C library / ABI for a source build (glibc | musl).',
      )
      ..addOption(
        'sysroot-id',
        help:
            'Sysroot flavour for musl targets (e.g. poky | alpine); folded '
            'into the artifact key.',
      )
      ..addFlag(
        'no-verify-abi',
        help: 'Skip the post-build ABI gate on libflutter_engine.so.',
        negatable: false,
      )
      ..addFlag(
        'offline',
        help:
            'Build from the fetched closure with the network denied '
            '(run `emb engine --fetch-source` first).',
        negatable: false,
      )
      ..addFlag(
        'offline-strict',
        help:
            'Like --offline, but sandbox the build in a network namespace and '
            'refuse when that isolation is unavailable.',
        negatable: false,
      )
      ..addFlag(
        'exec-native',
        help:
            'Run the build directly instead of routing through a container '
            '(set automatically inside the container; recursion guard).',
        negatable: false,
        hide: true,
      );
  }

  final Logger _logger;
  final HostInfo? _host;
  final EngineArtifacts Function(Workspace ws) _engineFactory;
  final EngineBuildFn? _engineBuild;
  final EngineSourceFetchFn? _engineSourceFetch;
  final ContainerLauncher? _containerLauncher;

  @override
  String get description =>
      'Fetch prebuilt Flutter engine artifacts (auto fetch-else-build).';

  @override
  String get name => 'engine';

  @override
  Future<int> run() async {
    rejectPositionals(this);
    final args = argResults!;
    final host = _host ?? HostInfo.detect();
    final workspace = Workspace.resolve(override: args['workspace'] as String?);

    final commit = (args['commit'] as String?) ?? workspace.engineCommit();
    if (commit == null || commit.isEmpty) {
      _logger.err(
        'Could not determine the engine commit. '
        'Provide --commit or ensure '
        '${workspace.flutterDir.path}/bin/internal/engine.version exists.',
      );
      return ExitCode.usage.code;
    }
    // Determine the proper engine SDK arch token for this machine (or honor
    // an explicit --arch for cross-fetching a target architecture).
    final arch = EngineArtifacts.engineArch(
      (args['arch'] as String?) ?? host.machineArch,
    );
    final modes = args['mode'] as List<String>;
    final buildEngine = args['build-engine'] as bool;
    final verifyAbi = !(args['no-verify-abi'] as bool);
    final strict = args['offline-strict'] as bool;
    // EMB_OFFLINE is what emb hands the build recipe for an offline build. Set
    // by the user it used to be ignored, and a build with no source closure
    // then started a download of tens of GB. It means --offline.
    final envOffline = envFlagIsOn(Platform.environment['EMB_OFFLINE']);
    if (envOffline && !(args['offline'] as bool) && !strict) {
      _logger.info('EMB_OFFLINE is set: building offline (as --offline).');
    }
    final offline = (args['offline'] as bool) || strict || envOffline;
    final libc = Libc.fromToken(args['libc'] as String);
    final sysrootId = args['sysroot-id'] as String?;
    final profile = (libc == Libc.glibc && sysrootId == null)
        ? ToolchainProfile.linuxGlibc
        : ToolchainProfile(
            os: TargetOs.linux,
            libc: libc,
            sysrootId: sysrootId,
          );
    final inContainer =
        (args['exec-native'] as bool) ||
        Platform.environment.containsKey('EMB_IN_CONTAINER');

    _logger.info(
      'Engine commit: $commit arch: $arch '
      '(host: ${host.machineArch}) modes: ${modes.join(", ")}',
    );

    if (args['fetch-source'] as bool) {
      if (offline) {
        _logger.err(
          envOffline
              ? '--fetch-source needs the network; unset EMB_OFFLINE.'
              : '--fetch-source needs the network; drop --offline.',
        );
        return ExitCode.usage.code;
      }
      final step = StepReporter(_logger).start('Engine source $commit');
      final fetched = await _fetchSource(
        host: host,
        workspace: workspace,
        commit: commit,
        arch: arch,
        mode: modes.first,
        step: step,
        inContainer: inContainer,
        profile: profile,
      );
      return fetched ? ExitCode.success.code : ExitCode.unavailable.code;
    }

    final engine = _engineFactory(workspace);
    var anyBuildNeeded = false;
    var anyFailed = false;
    try {
      for (final mode in modes) {
        if (args['check'] as bool) {
          final available = await engine.isAvailable(mode, arch, commit);
          _logger.info(' $mode: ${available ? "available" : "NOT published"}');
          if (!available) anyBuildNeeded = true;
          continue;
        }

        final steps = StepReporter(_logger);
        final step = steps.start('Engine $mode');
        final result = await engine.fetch(
          runtime: mode,
          arch: arch,
          commit: commit,
          clean: args['clean'] as bool,
        );
        switch (result.status) {
          case EngineFetchStatus.fetched:
            step.complete('Engine $mode → ${result.bundleDir}');
          case EngineFetchStatus.upToDate:
            step.complete('Engine $mode already up to date');
          case EngineFetchStatus.unavailable:
            final built =
                buildEngine &&
                await _tryBuild(
                  host: host,
                  workspace: workspace,
                  commit: commit,
                  arch: arch,
                  mode: mode,
                  step: step,
                  verifyAbi: verifyAbi,
                  inContainer: inContainer,
                  offline: offline,
                  strict: strict,
                  profile: profile,
                );
            if (!built) {
              if (!buildEngine) {
                step.fail('Engine $mode: no prebuilt — source build required');
              }
              anyBuildNeeded = true;
            }
          case EngineFetchStatus.failed:
            step.fail('Engine $mode: ${result.message}');
            anyFailed = true;
        }
      }
    } finally {
      engine.close();
    }

    if (anyFailed) return ExitCode.software.code;
    if (anyBuildNeeded) {
      _logger
        ..info('')
        ..warn(
          buildEngine
              ? 'One or more modes could not be source-built (see above).'
              : 'One or more modes have no published prebuilt. Re-run with '
                    '--build-engine to build from source, or use '
                    'meta-flutter/flutter-engine.',
        );
      return ExitCode.unavailable.code;
    }
    return ExitCode.success.code;
  }

  /// Attempt a source build for one [mode]. Returns true when the artifact is
  /// now present (built or cached); completes/fails [step] accordingly.
  Future<bool> _tryBuild({
    required HostInfo host,
    required Workspace workspace,
    required String commit,
    required String arch,
    required String mode,
    required StepHandle step,
    required bool verifyAbi,
    required bool inContainer,
    required bool offline,
    required bool strict,
    required ToolchainProfile profile,
  }) async {
    final env = resolveExecEnv(
      host,
      image: _builderImage(),
      inContainer: inContainer,
    );
    if (env is ContainerExec) {
      return _buildInContainer(
        env: env,
        workspace: workspace,
        commit: commit,
        arch: arch,
        mode: mode,
        step: step,
        offline: offline,
        strict: strict,
        profile: profile,
      );
    }

    final build =
        _engineBuild ??
        (await _defaultBuilder(
          onOutput: recipeOutputSink(step, 'Engine $mode'),
        )).build;
    final result = await build(
      commit: commit,
      arch: arch,
      mode: mode,
      profile: profile,
      offline: offline,
      strict: strict,
    );
    switch (result.status) {
      case EngineBuildStatus.cached:
        step.complete(
          'Engine $mode (cached build) → ${result.storeRoot?.path}',
        );
        return true;
      case EngineBuildStatus.built:
        if (verifyAbi && result.storeRoot != null) {
          final violations = await _verifyAbi(result.storeRoot!, arch, profile);
          if (violations.isNotEmpty) {
            step.fail('Engine $mode: ABI gate failed');
            for (final v in violations) {
              _logger.err(' $v');
            }
            return false;
          }
        }
        step.complete(
          'Engine $mode built from source → ${result.storeRoot?.path}',
        );
        return true;
      case EngineBuildStatus.unsupported:
      case EngineBuildStatus.failed:
        step.fail('Engine $mode: ${result.message ?? "build failed"}');
        return false;
    }
  }

  /// Run the fetch phase alone for [commit]. Returns true when the source
  /// closure is in the store afterwards; completes/fails [step] accordingly.
  Future<bool> _fetchSource({
    required HostInfo host,
    required Workspace workspace,
    required String commit,
    required String arch,
    required String mode,
    required StepHandle step,
    required bool inContainer,
    required ToolchainProfile profile,
  }) async {
    final env = resolveExecEnv(
      host,
      image: _builderImage(),
      inContainer: inContainer,
    );
    if (env is ContainerExec) {
      return _buildInContainer(
        env: env,
        workspace: workspace,
        commit: commit,
        arch: arch,
        mode: mode,
        step: step,
        offline: false,
        strict: false,
        profile: profile,
        fetchOnly: true,
      );
    }
    final fetch =
        _engineSourceFetch ??
        (await _defaultBuilder(
          onOutput: recipeOutputSink(step, 'Engine source'),
        )).fetch;
    final result = await fetch(
      commit: commit,
      arch: arch,
      mode: mode,
      profile: profile,
    );
    switch (result.status) {
      case EngineBuildStatus.cached:
        step.complete(
          'Engine source already fetched → ${result.storeRoot?.path}',
        );
        return true;
      case EngineBuildStatus.built:
        step.complete('Engine source fetched → ${result.storeRoot?.path}');
        return true;
      case EngineBuildStatus.unsupported:
      case EngineBuildStatus.failed:
        step.fail('Engine source: ${result.message ?? "fetch failed"}');
        return false;
    }
  }

  /// Re-enter emb inside the builder container on a non-Linux / non-x86_64
  /// host. Returns true when the container build, or with [fetchOnly] the
  /// container fetch, succeeds.
  Future<bool> _buildInContainer({
    required ContainerExec env,
    required Workspace workspace,
    required String commit,
    required String arch,
    required String mode,
    required StepHandle step,
    required bool offline,
    required bool strict,
    required ToolchainProfile profile,
    bool fetchOnly = false,
  }) async {
    final what = fetchOnly ? 'Engine source' : 'Engine $mode';
    step.update(
      '$what: ${fetchOnly ? "fetching" : "building"} in ${env.image} '
      '(${env.reason})',
    );
    final cache = ensureCacheDir();
    final tool = _containerTool();
    final auth = ContainerReentry.containerAuthContext(tool: tool);
    final launcher =
        _containerLauncher ??
        ContainerLauncher(
          tool: tool,
          selinuxEnforcing: hostSelinuxEnforcing(),
        );
    final int code;
    try {
      code = await launcher.run(
        image: env.image,
        embArgs: [
          'engine',
          if (fetchOnly) '--fetch-source' else '--build-engine',
          '--commit',
          commit,
          '--arch',
          arch,
          '--mode',
          mode,
          '--libc',
          profile.libc.token,
          if (profile.sysrootId != null) ...[
            '--sysroot-id',
            profile.sysrootId!,
          ],
          if (strict) '--offline-strict' else if (offline) '--offline',
          // Do not pass -w: the builder image sets FLUTTER_WORKSPACE=/emb.
          // Overriding it with the host workspace would resolve macOS binaries
          // inside the Linux container.
        ],
        mounts: [Mount(workspace.root.path), Mount(cache.path), ...auth.mounts],
        workdir: workspace.root.path,
        env: {...auth.env, 'EMB_CACHE_DIR': cache.path},
      );
    } on ContainerToolNotFound catch (e) {
      step.fail(
        '$what: ${e.tool} not found (${e.message}). '
        'Is Docker installed and running?',
      );
      return false;
    }
    if (code == 0) {
      step.complete('$what ${fetchOnly ? "fetched" : "built"} in ${env.image}');
      return true;
    }
    step.fail(
      '$what: container ${fetchOnly ? "fetch" : "build"} failed (exit $code)',
    );
    return false;
  }

  Future<EngineBuilder> _defaultBuilder({
    void Function(String line)? onOutput,
  }) async => EngineBuilder(
    store: Store(ensureCacheDir()),
    buildScript: await resolveEngineBuildScript(),
    onOutput: onOutput,
  );

  /// Where the recipe's output goes while it runs. At `-v` every line is
  /// printed. Otherwise the step's label follows it: the latest line, cut to
  /// fit and changed at most once in [every], so that an hour of fetch or
  /// build shows that it is moving and where it is.
  @visibleForTesting
  void Function(String line) recipeOutputSink(
    StepHandle step,
    String what, {
    Verbosity? verbosity,
    Duration every = const Duration(seconds: 1),
    DateTime Function() now = DateTime.now,
  }) {
    if ((verbosity ?? embVerbosity).streamsChildOutput) {
      return (line) => _logger.info('  $line');
    }
    DateTime? last;
    return (line) {
      final text = line.replaceAll(_controlChars, '').trim();
      if (text.isEmpty) return;
      final t = now();
      if (last != null && t.difference(last!) < every) return;
      last = t;
      step.update(
        '$what: ${text.length > 64 ? "${text.substring(0, 64)}…" : text}',
      );
    };
  }

  static final _controlChars = RegExp(
    r'\x1B\[[0-9;?]*[ -/]*[@-~]|[\x00-\x1F\x7F]',
  );

  String _containerTool() =>
      Platform.environment['EMB_CONTAINER_TOOL'] ?? 'docker';

  String _builderImage() =>
      Platform.environment['EMB_ENGINE_BUILDER_IMAGE'] ?? defaultBuilderImage();

  Future<List<AbiViolation>> _verifyAbi(
    Directory root,
    String arch,
    ToolchainProfile profile,
  ) async {
    final so = _findFile(root, 'libflutter_engine.so');
    if (so == null) return const [];
    return EngineAbiGate().verify(so, profile: profile, arch: arch);
  }

  File? _findFile(Directory dir, String name) {
    for (final entry in dir.listSync(recursive: true, followLinks: false)) {
      if (entry is File && p.basename(entry.path) == name) return entry;
    }
    return null;
  }
}
