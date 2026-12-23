import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:crypto/crypto.dart';
import 'package:emb_cli/src/aot/aot_builder.dart';
import 'package:emb_cli/src/bundle/bundle_builder.dart';
import 'package:emb_cli/src/bundle/bundle_pipeline.dart';
import 'package:emb_cli/src/cache/cache_dir.dart';
import 'package:emb_cli/src/cross/app_prefetch.dart';
import 'package:emb_cli/src/cross/bundle_audit.dart';
import 'package:emb_cli/src/cross/cargo_env.dart';
import 'package:emb_cli/src/cross/cargo_vendor.dart';
import 'package:emb_cli/src/cross/cross_arch.dart';
import 'package:emb_cli/src/cross/cross_builder.dart';
import 'package:emb_cli/src/cross/cross_cache.dart';
import 'package:emb_cli/src/cross/cross_keys.dart';
import 'package:emb_cli/src/cross/cross_profile.dart';
import 'package:emb_cli/src/cross/cross_project.dart';
import 'package:emb_cli/src/cross/cross_provider.dart';
import 'package:emb_cli/src/cross/cross_target.dart';
import 'package:emb_cli/src/cross/deb_packager.dart';
import 'package:emb_cli/src/cross/deployer.dart';
import 'package:emb_cli/src/cross/dockerfile_emitter.dart';
import 'package:emb_cli/src/cross/elf_check.dart';
import 'package:emb_cli/src/cross/emb_lock.dart';
import 'package:emb_cli/src/cross/embedder_artifact.dart';
import 'package:emb_cli/src/cross/flatpak_packager.dart';
import 'package:emb_cli/src/cross/flatpak_sdk_cross_provider.dart';
import 'package:emb_cli/src/cross/flatpak_vendor.dart';
import 'package:emb_cli/src/cross/flutter_provision.dart';
import 'package:emb_cli/src/cross/hook_cargo.dart';
import 'package:emb_cli/src/cross/image_publisher.dart';
import 'package:emb_cli/src/cross/ipk_packager.dart';
import 'package:emb_cli/src/cross/local_cross_provider.dart';
import 'package:emb_cli/src/cross/lock_sync.dart';
import 'package:emb_cli/src/cross/manifest_vars.dart';
import 'package:emb_cli/src/cross/module_stager.dart';
import 'package:emb_cli/src/cross/offline_enforcement.dart';
import 'package:emb_cli/src/cross/overlay_builder.dart';
import 'package:emb_cli/src/cross/package_files.dart';
import 'package:emb_cli/src/cross/package_stager.dart';
import 'package:emb_cli/src/cross/process_runner.dart';
import 'package:emb_cli/src/cross/rpm_packager.dart';
import 'package:emb_cli/src/cross/run_command.dart';
import 'package:emb_cli/src/cross/runnable_bundle.dart';
import 'package:emb_cli/src/cross/source_checkout.dart';
import 'package:emb_cli/src/cross/tarball_packager.dart';
import 'package:emb_cli/src/engine/engine_artifacts.dart';
import 'package:emb_cli/src/flutter/flutter_sdk.dart';
import 'package:emb_cli/src/host/host_info.dart';
import 'package:emb_cli/src/host/interactivity.dart';
import 'package:emb_cli/src/host/preflight.dart';
import 'package:emb_cli/src/json_output.dart';
import 'package:emb_cli/src/manifest/build_config.dart';
import 'package:emb_cli/src/manifest/manifest_loader.dart';
import 'package:emb_cli/src/manifest/source_repo.dart';
import 'package:emb_cli/src/step_reporter.dart';
import 'package:emb_cli/src/verbosity.dart';
import 'package:emb_cli/src/workspace/workspace.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:path/path.dart' as p;

/// {@template cross_command}
/// `emb cross <package>` — resolve a target manifest's `cross:` block into a
/// [CrossProfile] (toolchain + sysroot(s) + emitted build files), and with
/// `--prepare` also build its augment libraries into the overlay.
///
/// This is the consumer that turns the cross layer into a usable command; the
/// per-backend configure/build hangs off the resolved profile.
/// {@endtemplate}
/// Bundle-relative rpath, applied to every cross build unless a manifest
/// overrides it.
///
/// A bundle stages the engine, the app image, the embedder's shared library and
/// any Dart code assets into `lib/` beside the executable — a fixed layout (see
/// `auditBundleLib`, which reads exactly that directory). Without this the
/// binary carries absolute build-host paths and dies on the device with
/// "cannot open shared object file"; the build host's checkout is not there.
///
/// `BUILD_WITH_INSTALL_RPATH` because a bundle is assembled straight out of the
/// build tree and never `cmake --install`ed, so the build-tree rpath ships.
/// Both entries are needed: the executable sits at the bundle root and reaches
/// libraries via `$ORIGIN/lib`, while a library already inside `lib/` reaches
/// its siblings via `$ORIGIN`.
///
/// This is exact for the layouts that keep the tree together — the runnable
/// bundle (and so an rsync `--deploy`) and the flatpak, which copies the bundle
/// intact to `/app/<appId>`. It does *not* describe the distro packages, which
/// split the binary to `install_dir` (`/usr/bin`) and the libraries to
/// `/usr/lib/<multiarch>`; there the entries simply resolve to nothing and the
/// loader finds the libraries on its default search path, so the rpath is inert
/// rather than wrong. A board that needs something else states its own
/// `CMAKE_INSTALL_RPATH`, which wins (see [mergeBackendDefines]).
const Map<String, String> rpathDefines = {
  'CMAKE_BUILD_WITH_INSTALL_RPATH': 'ON',
  'CMAKE_INSTALL_RPATH': r'$ORIGIN/lib:$ORIGIN',
};

/// One backend's cache entries: the [rpathDefines] defaults, under the target's
/// shared `cross.defines`, under the backend's own entry. Later wins, so a
/// manifest that states an rpath of its own keeps it.
Map<String, String> mergeBackendDefines(
  Map<String, String> targetDefines,
  Map<String, String> backendDefines,
) => {...rpathDefines, ...targetDefines, ...backendDefines};

/// The augment line of a build's summary: which of [pkgs] were built and
/// which [cached] ones were not, in manifest order, e.g. `a, b built, c
/// cached`. A run that built nothing said `built` before, after 0.0 s.
String augmentSummary(List<String> pkgs, List<String> cached) {
  final parts = <String>[];
  var run = <String>[];
  bool? runCached;
  void flush() {
    if (run.isEmpty) return;
    parts.add('${run.join(', ')} ${runCached! ? 'cached' : 'built'}');
    run = [];
  }

  for (final pkg in pkgs) {
    final isCached = cached.contains(pkg);
    if (runCached != isCached) flush();
    runCached = isCached;
    run.add(pkg);
  }
  flush();
  return parts.join(', ');
}

/// The `cmake` wrapper a code-asset hook finds on PATH: on configure it adds
/// the cross toolchain file, and the augment overlay when it is a prefix of its
/// own beside the sysroot; `cmake --build` is passed through.
///
/// The overlay is a find root and a prefix, as the embedder's own configure
/// gets it, and its pkg-config dirs go ahead of the sysroot's. Without it a
/// hook's `find_package` saw only the sysroot: the toolchain file's
/// `CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY` re-roots any other path under it,
/// so a flatpak-sdk build, whose augments cannot go into the read-only SDK,
/// could not find what emb had just built for it (#367). An overlay that is
/// the sysroot itself (arm-gnu stages there) adds nothing.
///
/// The overlay's include and library dirs also go ahead of `CFLAGS`,
/// `CXXFLAGS` and `LDFLAGS`, as `OverlayPaths.addSearchFlags` does for the
/// embedder (#382). pkg-config rebases an overlay `.pc`'s paths under the
/// sysroot, where they do not exist; CMake adds these to the toolchain's own
/// flags on the first configure, so the overlay's headers and libraries are
/// found whatever pkg-config reports.
String hookCmakeScript({
  required String realCmake,
  required String toolchain,
  required CrossProfile profile,
  String? overlayPrefix,
}) {
  String q(String s) => "'${s.replaceAll("'", r"'\''")}'";
  final overlay =
      overlayPrefix != null &&
          p.normalize(overlayPrefix) != p.normalize(profile.targetSysroot)
      ? overlayPrefix
      : null;
  final pkg = <String, String>{...?profile.pkgConfig?.toEnv()};
  if (overlay != null) {
    final dirs = [
      p.join(overlay, 'usr', 'lib', 'pkgconfig'),
      p.join(overlay, 'usr', 'share', 'pkgconfig'),
    ];
    // As OverlayPaths.pkgConfigEnv: a sysroot's search path is replaced
    // (LIBDIR), a host's is added to (PATH).
    final key = profile.pkgConfig == null
        ? 'PKG_CONFIG_PATH'
        : 'PKG_CONFIG_LIBDIR';
    pkg[key] = [...dirs, ?pkg[key]].join(':');
  }
  // Prepended to what the hook's environment already has, if anything.
  String prepend(String name, String flags) =>
      'export $name=${q(flags)}"\${$name:+ \$$name}"\n';
  final searchFlags = overlay == null
      ? ''
      : prepend('CFLAGS', '-I${p.join(overlay, 'usr', 'include')}') +
            prepend('CXXFLAGS', '-I${p.join(overlay, 'usr', 'include')}') +
            prepend('LDFLAGS', '-L${p.join(overlay, 'usr', 'lib')}');
  final args = [
    '-DCMAKE_TOOLCHAIN_FILE=$toolchain',
    if (overlay != null) ...[
      '-DCMAKE_FIND_ROOT_PATH=$overlay',
      '-DCMAKE_PREFIX_PATH=$overlay',
    ],
  ];
  // `set --` so each argument stays one word, a path with a space included.
  return '#!/bin/sh\n'
      '${pkg.entries.map((e) => 'export ${e.key}=${q(e.value)}\n').join()}'
      '$searchFlags'
      'configuring=true\n'
      'for arg in "\$@"; do\n'
      '    if [ "\$arg" = "--build" ]; then configuring=false; fi\n'
      'done\n'
      'if [ "\$configuring" = "true" ]; then\n'
      '    set -- ${args.map(q).join(' ')} "\$@"\n'
      'fi\n'
      'exec ${q(realCmake)} "\$@"\n';
}

/// What a flatpak's launcher entry says. `Name=` is `package.flatpak.name`,
/// else `package.name`, else [defaultName], the project id: an app built onto
/// an embedder would otherwise show under the embedder's package name.
/// `Comment=` is `package.flatpak.comment`, or none.
({String name, String? comment}) flatpakLauncherText(
  PackageSpec spec,
  String defaultName,
) => (
  name: spec.flatpak?.name ?? spec.name ?? defaultName,
  comment: spec.flatpak?.comment,
);

/// Name of the per-build-directory file that holds a [sourceFingerprint].
const sourceStampName = '.emb-source-stamp';

/// Content-based fingerprint of a source tree: sorted relative paths with a
/// SHA-256 digest of each file's bytes, hashed into a short hex string.
/// Hidden entries (`.git`, `.dart_tool`, etc.) are excluded.
///
/// Uses file content rather than mtime so that `git checkout`, `cp -a`, and
/// filesystems with coarse timestamp granularity (HFS+, FAT32) don't produce
/// false cache hits.
///
/// Symlinks are followed — a source tree that links to vendored or shared
/// sources builds from the link target, so the fingerprint has to see it too
/// or an edit behind a link reads as "unchanged" and the build is wrongly
/// skipped. Directories are tracked by their resolved path, so a link that
/// points at an ancestor is visited once instead of recursing forever.
///
/// File content is hashed by streaming through `sha256.bind` so the memory
/// footprint is bounded regardless of file size.
Future<String> sourceFingerprint(Directory dir) async {
  final parts = <String>[];
  final visited = <String>{};
  final queue = <(Directory, String)>[(dir, '')];

  while (queue.isNotEmpty) {
    final (current, prefix) = queue.removeLast();
    final String resolved;
    final List<FileSystemEntity> entries;
    try {
      resolved = current.resolveSymbolicLinksSync();
      if (!visited.add(resolved)) continue; // already walked (link cycle)
      // followLinks: false, then resolve each entry's own type below — a
      // Link is otherwise reported as a Link and dropped.
      entries = current.listSync(followLinks: false);
    } on FileSystemException {
      continue; // unreadable dir or dangling link
    }
    for (final e in entries) {
      final name = p.basename(e.path);
      if (name.startsWith('.')) continue;
      final rel = prefix.isEmpty ? name : p.join(prefix, name);
      // typeSync follows links, so a linked file/dir resolves to its target.
      final type = FileSystemEntity.typeSync(e.path);
      if (type == FileSystemEntityType.directory) {
        queue.add((Directory(e.path), rel));
      } else if (type == FileSystemEntityType.file) {
        try {
          final digest = await sha256.bind(File(e.path).openRead()).first;
          parts.add('$rel:$digest');
        } on FileSystemException {
          parts.add('$rel:?');
        }
      } else {
        // A dangling link, socket, or fifo: record its presence so adding or
        // removing one still moves the fingerprint.
        parts.add('$rel:?');
      }
    }
  }
  parts.sort();
  return contentHash(parts);
}

class CrossCommand extends Command<int> {
  /// {@macro cross_command}
  CrossCommand({
    required Logger logger,
    HostInfo? host,
    ManifestLoader loader = const ManifestLoader(),
    AotBuilder Function(Workspace ws, HostInfo host)? aotFactory,
    BundleBuilder Function(Workspace ws)? bundleFactory,
    EngineArtifacts Function(Workspace ws)? engineFactory,
    ProcessRunner? processRunner,
    Map<String, String>? environment,
    ToolProbe toolProbe = whichProbe,
  }) : _logger = logger,
       _toolProbe = toolProbe,
       _environment = environment ?? Platform.environment,
       _host = host,
       _loader = loader,
       _project = CrossProjectResolver(loader),
       _aotFactoryInjected = aotFactory,
       _bundleFactory = bundleFactory ?? BundleBuilder.new,
       _engineFactory = engineFactory ?? EngineArtifacts.new,
       _injectedRunner = processRunner {
    argParser
      ..addOption(
        'workspace',
        abbr: 'w',
        help: r'Workspace root (defaults to $FLUTTER_WORKSPACE or cwd).',
      )
      ..addFlag(
        'prepare',
        help: 'Also build augment libraries into the overlay.',
        negatable: false,
      )
      ..addFlag(
        'dry-run',
        help:
            'Report the resolution plan (provider, toolchain, sysroot, '
            'preflight, local inputs) without downloading, mounting, or ssh.',
        negatable: false,
      )
      ..addFlag(
        'json',
        help:
            'With --dry-run (implied), emit the plan as a machine-readable '
            '{schema, command, ok, data} envelope instead of text.',
        negatable: false,
      )
      ..addFlag(
        'build',
        help:
            'Configure + build the embedder under the resolved profile, one '
            'build per cross.backends entry.',
        negatable: false,
      )
      ..addOption(
        'target',
        abbr: 't',
        help:
            'Select a target (e.g. rpi5, imx93-evk): a cross.targets entry, or '
            'a per-board file under the project .emb/ directory. Omit it for '
            'the native local build.',
      )
      ..addFlag(
        'list-targets',
        help:
            'List the targets this project defines (cross.targets entries and '
            '.emb/ files), then exit.',
        negatable: false,
      )
      ..addMultiOption(
        'backend',
        help:
            'Build only the named cross.backends entries. Repeatable; '
            'defaults to every backend in the manifest.',
      )
      ..addMultiOption(
        'define',
        abbr: 'D',
        splitCommas: false,
        valueHelp: 'KEY=VALUE',
        help:
            'Override a build-system -D define (repeatable), for either a '
            'CMake or a Meson embedder. Always wins over the manifest: '
            'cross.defines, any backends entry, and anything an extends '
            'chain merged in. Embedder configure only (augment and module '
            'builds keep their own defines).',
      )
      ..addFlag(
        'deb',
        help:
            'After building, package each backend binary into a .deb '
            '(root-free; Depends derived from the binary + sysroot).',
        negatable: false,
      )
      ..addFlag(
        'ipk',
        help:
            'After building, package each backend binary into an .ipk '
            '(opkg/OpenEmbedded) via opkg-build. Depends is explicit '
            '(cross.package.depends); arch via cross.package.ipk.arch.',
        negatable: false,
      )
      ..addFlag(
        'targz',
        help:
            'After building, package each backend binary into a relocatable '
            '.tar.gz (binary + cross.package.files at their target paths; '
            'unpack with tar -C /). No package manager needed.',
        negatable: false,
      )
      ..addFlag(
        'rpm',
        help:
            'After building, package each backend binary into an .rpm via '
            'rpmbuild. Requires cross.package.rpm.license; Requires is '
            'explicit + rpm auto-soname-deps. Needs rpmbuild on the host.',
        negatable: false,
      )
      ..addFlag(
        'flatpak',
        help:
            'After building, package each runnable bundle into a single-file '
            '.flatpak via flatpak-builder. Requires --app and a '
            'cross.package.flatpak.app_id; needs flatpak-builder + runtime.',
        negatable: false,
      )
      ..addFlag(
        'clean',
        help:
            'Remove this target build + overlay dirs (keeps the toolchain '
            'and sysroot), then exit.',
        negatable: false,
      )
      ..addFlag(
        'clean-all',
        help:
            'Also remove the downloaded/extracted toolchain + sysroot (and '
            'apt/deb caches) for this target, then exit.',
        negatable: false,
      )
      ..addOption(
        'app',
        help:
            'With --build: also build this Flutter app for the target and '
            'assemble a runnable bundle (embedder + engine + assets + libapp).',
      )
      ..addOption(
        'mode',
        abbr: 'm',
        allowed: ['debug', 'profile', 'release'],
        defaultsTo: 'release',
        help: 'Runtime mode for the --app bundle.',
      )
      ..addFlag(
        'tar',
        help: 'Also produce a .tar.gz of each runnable bundle.',
        negatable: false,
      )
      ..addOption(
        'deploy',
        help:
            'Send the build to a board. <user@host> deploys over SSH '
            '(port/opts reused from cross.sysroot when device-sourced); '
            '"adb" or '
            '"adb:<serial>" deploys over adb, as does any value when '
            'cross.sysroot.transport is adb. With --app: push each runnable '
            'bundle. With --deb: scp each .deb and apt-get install it '
            '(SSH only — needs apt on the board).',
      )
      ..addOption(
        'deploy-dir',
        defaultsTo: 'ivi-homescreen',
        help: 'Remote destination dir for --deploy.',
      )
      ..addFlag(
        'run',
        help:
            'Run the assembled bundle: on this host for --target local, or on '
            'the --deploy target over its transport (ssh/adb).',
        negatable: false,
      )
      ..addFlag(
        'update-lock',
        help:
            "Regenerate this target's emb.lock entry from the resolved "
            'toolchain/sysroot (accepts intentional URL/version changes).',
        negatable: false,
      )
      ..addFlag(
        'no-verify',
        help:
            'Skip emb.lock verification for this resolve (do not fail on a '
            'drifted artifact sha or toolchain version).',
        negatable: false,
      )
      ..addFlag(
        'fetch-only',
        help:
            'Resolve and materialize the toolchain + sysroot closure (and pin '
            'emb.lock), then stop before configuring or building. The '
            'acquisition step to run once while online.',
        negatable: false,
      )
      ..addFlag(
        'offline',
        help:
            'Deny all network access: reuse already-cached toolchain/sysroot '
            'inputs and fail on a miss (run --fetch-only online first). Also '
            'builds cargo modules with CARGO_NET_OFFLINE.',
        negatable: false,
      )
      ..addFlag(
        'offline-strict',
        help:
            'Like --offline, but also run build subprocesses inside a network '
            'namespace and refuse to build when that isolation is unavailable '
            '(rather than degrading to input-level denial only).',
        negatable: false,
      )
      ..addFlag(
        'host-tools',
        help:
            "With --build: use the host's cmake/meson instead of the SDK's "
            '(for OE SDKs that pin an old one, e.g. AGL cmake 3.16.5). Also '
            'set via cross.host_build_tools.',
        negatable: false,
      )
      ..addFlag(
        'obfuscate',
        help:
            'Rename every identifier in the app AOT snapshot. Defaults to on '
            'for release and off for profile. Whenever on, the obfuscation '
            'map is written next to the image — keep it, or stack traces from '
            'that build can never be symbolized.',
      )
      ..addFlag(
        'strip',
        defaultsTo: true,
        help:
            'Strip the symbol table from the app AOT snapshot. Pass '
            '--no-strip to keep it for perf/gdb.',
      )
      ..addFlag(
        'install-deps',
        help:
            "Install the provider's missing preflight host tools via the host "
            'package backend (PackageKit/brew) instead of erroring. Opt-in; '
            'needs privileges.',
        negatable: false,
      )
      ..addFlag(
        'interactive',
        help:
            'Allow the system package manager to prompt for authorization '
            'when --install-deps is used. On by default; pass '
            '--no-interactive for unattended runs.',
        defaultsTo: null,
      )
      ..addFlag(
        'dockerfile',
        help:
            'Resolve, then emit a Dockerfile (+ .dockerignore) that bakes the '
            'toolchain + sysroot into an OCI image so CI pulls instead of '
            'resolving (arm-gnu). Does not build; ignores --build.',
        negatable: false,
      )
      ..addFlag(
        'publish',
        help:
            'Resolve, emit, build, and push the toolchain image to a registry '
            '(arm-gnu); skips the build if the tag already exists. Implies the '
            '--dockerfile emit; requires --image. Auth via prior docker login.',
        negatable: false,
      )
      ..addOption(
        'image',
        help:
            'With --publish: image reference base <host>[/<path>]/<name> (the '
            'tag is appended). Registry-agnostic. e.g. '
            'ghcr.io/<org>/emb-cross-<triple>.',
      )
      ..addMultiOption(
        'tag',
        help:
            'With --publish: extra alias tag(s) to push alongside the '
            'immutable sysroot_key (which is always pushed and is the '
            'skip-on-exists target). Repeatable, e.g. --tag bookworm.',
      )
      ..addFlag(
        'force',
        help:
            'With --publish: build and push even if the tag already exists in '
            'the registry (default: skip).',
        negatable: false,
      )
      ..addFlag(
        'push',
        defaultsTo: true,
        help:
            'With --publish: push after building. Use --no-push to build the '
            'image locally only.',
      )
      ..addOption(
        'container-tool',
        help:
            'With --publish: container CLI to invoke (default: auto-detect '
            'docker, then podman).',
      );
  }

  final Logger _logger;
  final Map<String, String> _environment;
  final HostInfo? _host;
  final ManifestLoader _loader;
  final CrossProjectResolver _project;
  final AotBuilder Function(Workspace ws, HostInfo host)? _aotFactoryInjected;
  final BundleBuilder Function(Workspace ws) _bundleFactory;
  final EngineArtifacts Function(Workspace ws) _engineFactory;

  /// A test-injected runner, or null to build one from [embVerbosity] at run
  /// time (commands are constructed before their args, hence the lazy resolve).
  final ProcessRunner? _injectedRunner;

  /// The effective process runner: the injected one, else a verbosity-aware
  /// runner that streams build steps live at `-v`.
  late final ProcessRunner _runProcess =
      _injectedRunner ?? makeProcessRunner(verbosity: embVerbosity);

  /// Builds an [AotBuilder] using the injected factory, else the default wired
  /// to [runProcess] (defaulting to the verbosity-aware [_runProcess] so AOT
  /// output streams at `-v`). Offline builds pass a runner that injects the
  /// store `PUB_CACHE` and (under strict) the network namespace.
  AotBuilder _makeAot(
    Workspace ws,
    HostInfo host, {
    ProcessRunner? runProcess,
  }) =>
      _aotFactoryInjected?.call(ws, host) ??
      AotBuilder(
        ws,
        host: host,
        runProcess: runProcess ?? _runProcess,
        engineFactory: _engine,
      );

  /// The engine artifacts for [ws]. An offline build gets ones that serve
  /// the shared store and download nothing: the engine SDK is emb's own
  /// fetch, which no subprocess sandbox covers.
  EngineArtifacts _engine(Workspace ws) => _offlineMode == OfflineMode.off
      ? _engineFactory(ws)
      : EngineArtifacts(ws, offline: true);

  /// Progress reporter that draws spinners normally but plain banners at `-v`+,
  /// where a spinner would garble streamed toolchain output. Read fresh so it
  /// reflects the verbosity resolved after construction.
  StepReporter get _steps => StepReporter(_logger);

  /// Host-tool preflight (missing-tool probe, install hints, opt-in install),
  /// shared with `emb doctor --target`.
  /// The offline denial level for this run, and whether build subprocesses are
  /// wrapped in a network namespace — resolved in [run] once the host's
  /// isolation capability is known, then read by the module build.
  OfflineMode _offlineMode = OfflineMode.off;

  /// The checkout `cross.source:` produced; null means the manifest's own
  /// directory is the build source.
  Directory? _sourceOverride;
  bool _offlineWrap = false;

  final ToolProbe _toolProbe;
  late final Preflight _preflight = Preflight(_logger, probe: _toolProbe);
  late final LockSync _lockSync = LockSync(
    logger: _logger,
    runProcess: _runProcess,
    preflight: _preflight,
  );

  @override
  String get name => 'cross';

  @override
  String get description =>
      'Resolve a manifest cross: block into a toolchain + sysroot profile.';

  @override
  Future<int> run() async {
    final args = argResults!;
    if (args.rest.isEmpty) {
      _logger.err('Usage: emb cross <package-dir|manifest.yaml> [--dry-run]');
      return ExitCode.usage.code;
    }

    // Accept a project directory (with a `.emb/` manifest home or a top-level
    // emb.yaml), a package directory, or an explicit manifest file (e.g.
    // examples/cross/pi5.emb.yaml).
    final inputPath = args.rest.first;
    // The checkout every build tree below is keyed against; resolved here
    // because --clean needs it too, before any target work happens.
    //
    // This stays the *manifest's* directory even when `cross.source:` clones
    // the embedder elsewhere: it is what `icon:`, `files:` and
    // `modules[].path` resolve against, and what projectKey names, so a clean
    // (which clones nothing) matches the build dirs a build produced. Which
    // embedder source was configured is carried by buildKey instead.
    final manifestDir =
        FileSystemEntity.typeSync(inputPath) == FileSystemEntityType.file
        ? File(inputPath).absolute.parent
        : Directory(inputPath).absolute;
    // A target whose `extends:` does not resolve is set aside, not fatal:
    // it may be another target's problem, or need `cross.source` fetched
    // first (below).
    var project = _resolveProject(inputPath);
    if (project == null) return ExitCode.usage.code;

    // --list-targets: print the targets this project defines, then exit.
    if (args['list-targets'] == true) {
      // Fetches nothing, but a cross.source already cloned is there to read.
      final cloned = clonedSources(
        project,
        _resolveWorkspace(project, args['workspace'] as String?),
      );
      if (cloned.isNotEmpty) {
        project = _resolveProject(inputPath, sourceDirs: cloned);
        if (project == null) return ExitCode.usage.code;
      }
      _listTargets(project);
      return ExitCode.success.code;
    }

    // Resolve the effective target. `local`/`host` is the native host build;
    // it is the default when selection is required but no --target is given.
    // Native uses the shared fields (backends / defines / package); the
    // cross-only fields (image_url, toolchain, cpu_flags) don't apply.
    final targetArg = args['target'] as String?;
    var picked = project.selectTarget(targetArg);
    // The checkout of cross.source, when resolving the target needed it.
    Directory? fetchedSource;
    final pending = project.unresolved[targetArg ?? project.defaultTarget];
    if (picked == null && pending != null) {
      // `extends:` can name a target inside the embedder cross.source clones,
      // so the clone has to come first. The source is read from the target's
      // own block, which is known before what it extends.
      final repo = CrossTarget.repoFrom(pending.block['source']);
      if (repo == null) {
        _logger.err(pending.message);
        return ExitCode.usage.code;
      }
      fetchedSource = await _sourceForExtends(
        repo,
        pending,
        _resolveWorkspace(project, args['workspace'] as String?),
      );
      if (fetchedSource == null) return ExitCode.software.code;
      project = _resolveProject(
        inputPath,
        sourceDirs: {pending.name: fetchedSource.path},
      );
      if (project == null) return ExitCode.usage.code;
      picked = project.selectTarget(targetArg);
      final still = project.unresolved[pending.name];
      if (picked == null && still != null) {
        _logger.err(still.message);
        return ExitCode.usage.code;
      }
    }
    // A target only the --app layer defines, built on the project's shared
    // fields (#381).
    final selection =
        picked ??
        _project.appOnlySelection(project, args['app'] as String?, targetArg);
    final appOnly = picked == null && selection != null;
    if (selection == null) {
      final declared = CrossTarget.repoFrom(project.nativeCross['app']);
      _logger.err(
        'Unknown target "${args['target']}". '
        'Available: ${project.targets.keys.join(", ")}'
        '${args['app'] == null && declared != null ? '. A target the app '
                  "defines is selectable with --app <dir>; cross.app's own "
                  'layer is not read until it is fetched' : ''}',
      );
      return ExitCode.usage.code;
    }
    project.warningsFor(selection.name).forEach(_logger.warn);
    final effectiveTarget = selection.name;
    final isNative = selection.isNative;

    // --define KEY=VALUE overrides: parsed up front (usage error before any
    // download), then baked into the target itself so buildKey, the backend
    // matrix, the no-backend build, and --dry-run all see the final values.
    final Map<String, String> cliDefines;
    try {
      cliDefines = CrossTarget.parseDefineOverrides(
        args['define'] as List<String>,
      );
    } on FormatException catch (e) {
      _logger.err(e.message);
      return ExitCode.usage.code;
    }

    // --publish needs a registry target up front (before any download).
    final publishImage = args['image'] as String?;
    if (args['publish'] == true &&
        (publishImage == null || publishImage.isEmpty)) {
      _logger.err('--publish requires --image <host>[/<path>]/<name>.');
      return ExitCode.usage.code;
    }

    final host = _host ?? HostInfo.detect();
    final workspace = _resolveWorkspace(project, args['workspace'] as String?);
    // --offline-strict implies --offline; it additionally requires a network
    // namespace around build subprocesses (see the build dispatch below).
    _offlineMode = args['offline-strict'] == true
        ? OfflineMode.strict
        : args['offline'] == true
        ? OfflineMode.deny
        : OfflineMode.off;
    final offline = _offlineMode != OfflineMode.off;

    // Only --prepare and --build compile the embedder, and only --build needs
    // the app, the SDK and resolved packages. Reporting and cleaning modes
    // touch no network.
    final inspecting =
        args['dry-run'] == true ||
        args['json'] == true ||
        args['clean'] == true ||
        args['clean-all'] == true;
    final building = args['build'] == true && !inspecting;
    final compiling = building || (args['prepare'] == true && !inspecting);

    // --fetch-only clones what the build would: an offline build reuses a
    // checkout and cannot make one.
    final fetching = args['fetch-only'] == true && !inspecting;
    var appDirArg = args['app'] as String?;
    final declaredApp = (building || fetching) && appDirArg == null
        ? CrossTarget.repoFrom(selection.cross['app'])
        : null;

    // A dry run fetches nothing, but an app already cloned is there to read.
    // Without its layer the plan is not the build's: it said flatpak-sdk while
    // the build, with the layer, resolved arm-gnu (#380).
    if (inspecting && appDirArg == null) {
      if (CrossTarget.repoFrom(selection.cross['app']) case final app?) {
        final dir = sourceCheckoutDir(app, workspace);
        if (dir.existsSync()) {
          final sub = app.pubspecPath;
          appDirArg = sub == null || sub.isEmpty
              ? dir.path
              : p.join(dir.path, sub);
        } else {
          _logger.warn(
            'cross.app (${app.uri}) is not fetched, so its layer is not in '
            'this plan. `emb fetch` fetches it.',
          );
        }
      }
    }

    // An `--app` may carry its own `.emb/` layer, merged over the project's.
    // The project owns the board profile its apps share; this is where one app
    // states what only it needs — a `-dev` package its Dart build hooks link
    // against, or a source-built dependency the embedder links — without every
    // consumer of that board carrying it. A native build reads the app's
    // shared `cross:` block, the same one the project's native build uses:
    // `sysroot` has nothing to add to on the host, but `defines` and `augment`
    // apply to a host build exactly as they do to a cross one.
    final warned = <String>{};
    CrossTarget? resolveTarget() {
      final appDir = appDirArg;
      final layer = _project.layered(
        selection,
        appDir: appDir,
        appOnly: appOnly,
      );
      // Resolved again once a cloned app is in: say each once.
      layer.warnings.where(warned.add).forEach(_logger.warn);
      final selected = layer.cross;
      final CrossTarget t;
      try {
        final patchVars = {
          'embedder_root': p.normalize(manifestDir.path),
          if (appDir != null) 'app_root': _appDir(appDir)!,
        };
        t = CrossTarget.fromMap(selected)
            .withResolvedPaths(layer.sourcePath, vars: patchVars)
            .withDefineOverrides(cliDefines);
        // fromMap throws ArgumentError on an unknown provider token,
        // FormatException on a malformed run: block.
        // ignore: avoid_catching_errors
      } on ArgumentError catch (e) {
        _logger.err('Invalid cross: block — ${e.message}');
        return null;
      } on FormatException catch (e) {
        _logger.err('Invalid cross: block — ${e.message}');
        return null;
      }
      final unknown = (args['backend'] as List<String>).where(
        (b) => !t.backends.containsKey(b),
      );
      if (unknown.isNotEmpty) {
        _logger.err(
          'Unknown backend(s): ${unknown.join(", ")}. '
          'Available: ${t.backends.keys.join(", ")}',
        );
        return null;
      }
      return t;
    }

    // Validate before any download; re-checked once a cloned app's layer
    // merges.
    var resolved = resolveTarget();
    if (resolved == null) return ExitCode.usage.code;

    // `build.app_path` has no effect here: BuildConfig is read by `emb build`.
    // Checked in both manifests this build read, because a `.emb/` project can
    // declare a shared `build:` block in its base while the selected target
    // comes from a sibling file — the two are the same path for a flat
    // manifest, which the set collapses.
    if (building) {
      for (final path in {
        selection.sourcePath,
        project.nativeSourcePath,
      }.whereType<String>()) {
        final raw = _loader.loadManifestFile(File(path))?.raw;
        if (declaresAppPath(raw?['build'])) {
          _logger.warn(
            '$path: build.app_path is deprecated and has no effect; '
            'pass --app <path> on the command line instead.',
          );
        }
      }
    }

    if (building &&
        args['flatpak'] == true &&
        appDirArg == null &&
        declaredApp == null) {
      _logger.err(
        '--flatpak needs an app (a flatpak bundles the whole app): pass '
        '--app <dir>, or declare cross.app in the manifest.',
      );
      return ExitCode.usage.code;
    }

    if (compiling || fetching) {
      final declaredSource = CrossTarget.repoFrom(selection.cross['source']);
      if (declaredSource != null) {
        // Already synced when resolving `extends:` needed the checkout.
        final dir =
            fetchedSource ??
            await _syncRepo(
              declaredSource,
              workspace,
              what: 'embedder source',
              sourcePath: selection.sourcePath,
              offline: offline,
            );
        if (dir == null) return ExitCode.software.code;
        _sourceOverride = dir;
      }
    }

    if ((building || fetching) &&
        !await _ensureFlutterSdk(project, workspace, host, offline)) {
      return ExitCode.software.code;
    }

    if (declaredApp != null) {
      final dir = await _syncRepo(
        declaredApp,
        workspace,
        what: 'app source',
        sourcePath: selection.sourcePath,
        offline: offline,
      );
      if (dir == null) return ExitCode.software.code;
      // `pubspec_path` addresses an app inside a larger repo.
      final sub = declaredApp.pubspecPath;
      appDirArg = sub == null || sub.isEmpty ? dir.path : p.join(dir.path, sub);
      resolved = resolveTarget();
      if (resolved == null) return ExitCode.usage.code;
    }

    if (building) {
      final appDir = appDirArg;
      if (appDir != null &&
          !await _ensureAppResolved(Directory(appDir), workspace, offline)) {
        return ExitCode.software.code;
      }
    }
    final target = resolved;
    final selectedBackends = args['backend'] as List<String>;

    final provider = isNative
        ? LocalCrossProvider(host)
        : CrossProvider.forTarget(
            target,
            workspace: workspace,
            host: host,
            offline: offline,
            manifestDir: manifestDir,
          );
    if (provider case final FlatpakSdkCrossProvider f) {
      if (f.unverifiedRepoWarning case final w?) _logger.warn(w);
    }

    // --clean / --clean-all: remove working dirs and exit (no download).
    if (args['clean'] == true || args['clean-all'] == true) {
      return _clean(
        provider,
        target,
        workspace,
        manifestDir,
        all: args['clean-all'] == true,
        sourceDir: manifestDir,
      );
    }

    // --dry-run (implied by --json): report the plan without any download /
    // mount / ssh side effects, so every target validates on any host.
    if (args['dry-run'] == true || args['json'] == true) {
      if (args['json'] == true) {
        _logger.info(
          jsonEnvelope(
            'cross',
            ok: true,
            data: await _planData(provider, target, host, isNative: isNative),
          ),
        );
        return ExitCode.success.code;
      }
      if (isNative) {
        final be = target.backends.isEmpty
            ? '(plain)'
            : target.backends.keys.join(', ');
        _logger
          ..info(styleBold.wrap('Cross plan (local)'))
          ..info('  native build  : ${host.machineArch} (host toolchain)')
          ..info('  backends      : $be');
        return ExitCode.success.code;
      }
      await _plan(provider, target, host);
      return ExitCode.success.code;
    }

    // --publish fast path: the image tag is content-addressed by the manifest
    // (sysroot key + toolset), so check skip-on-exists BEFORE the resolve. When
    // the image is already published there is no need to download/extract the
    // toolchain + sysroot at all.
    if (args['publish'] == true &&
        args['force'] != true &&
        args['push'] != false &&
        provider.name == 'arm-gnu') {
      // The image is only half of what a consuming build needs. It carries no
      // toolchain -- its dockerignore is `*` and it copies nothing -- so the
      // sysroot base and toolchain reach a build through the shared cache
      // instead. Skipping on the image alone leaves that cache empty, and
      // leaves it empty permanently: the push that would fill it lives after
      // the resolve this skip is avoiding, so every consuming build re-resolves
      // from scratch forever while the image keeps looking up to date.
      final fastPathCache = CrossCache.fromEnv(
        environment: Platform.environment,
        run: _runProcess,
        logger: _logger,
      );
      final fastPathSelectors = provider.cacheSelectors();
      final cacheReady =
          fastPathCache == null ||
          fastPathSelectors.isEmpty ||
          await fastPathCache.hasAll(fastPathSelectors);

      if (cacheReady &&
          await _publishedAlready(
            target,
            triple: provider.triple,
            image: publishImage!,
            toolOverride: args['container-tool'] as String?,
            requestedTags: args['tag'] as List<String>,
          )) {
        return ExitCode.success.code;
      }
      if (!cacheReady) {
        _logger.info(
          'shared cache is missing artifacts a build would need — '
          'resolving so they can be published.',
        );
      }
    }

    // Provider-declared preflight (tar/xz/rsync for arm-gnu, etc.).
    final missing = await _preflight.missingTools(provider.preflightTools);
    if (missing.isNotEmpty) {
      if (args['install-deps'] == true) {
        final interactivity = Interactivity.resolve(
          explicit: args.wasParsed('interactive')
              ? args['interactive'] as bool
              : null,
          environment: _environment,
        );
        _logger.detail('interactivity: ${interactivity.describe()}');
        if (!await _preflight.install(
          host,
          provider.name,
          missing,
          interactive: interactivity.interactive,
        )) {
          return ExitCode.unavailable.code;
        }
      } else {
        _logger.err(
          'Missing host tools for ${provider.name}: ${missing.join(", ")}',
        );
        await _preflight.logInstallHint(host, missing);
        return ExitCode.unavailable.code;
      }
    }

    // When a cache registry is configured, pull the provider's shared artifacts
    // (sysroot base + toolchain) before resolving so the resolve is a store
    // cache hit instead of re-downloading + re-extracting them (the slow,
    // root-only sysroot path fails in a non-privileged container). No-op
    // without a registry or for providers with no content-addressed base, and
    // a miss simply falls through to the normal resolution.
    final crossCache = CrossCache.fromEnv(
      environment: Platform.environment,
      run: _runProcess,
      logger: _logger,
    );
    final cacheSelectors = provider.cacheSelectors();
    if (crossCache != null && cacheSelectors.isNotEmpty) {
      await crossCache.pull(cacheSelectors);
    }

    final progress = _steps.start('Resolving ${provider.name} cross profile');
    final result = await provider.resolve();
    if (!result.ok) {
      progress.fail(result.message ?? 'resolve failed');
      return result.status == CrossResolveStatus.unavailable
          ? ExitCode.unavailable.code
          : ExitCode.software.code;
    }
    final profile = result.profile!;
    progress.complete('Resolved ${provider.name}');
    result.warnings.forEach(_logger.warn);
    _report(profile);

    // Reconcile emb.lock: pin the resolved toolchain/sysroot, or fail on drift
    // from a moved URL / changed derived-version. Only providers that capture
    // resolved facts populate lockEntry (arm-gnu today).
    if (result.lockEntry case final resolved?) {
      final isDir = FileSystemEntity.isDirectorySync(inputPath);
      final projectRoot = isDir ? inputPath : p.dirname(inputPath);
      if (!_lockSync.sync(
        projectRoot: projectRoot,
        target: lockKey(
          inputPath: inputPath,
          isDirectory: isDir,
          target: effectiveTarget,
        ),
        resolved: resolved,
        env: await _lockSync.selfPins(workspace),
        updateLock: args['update-lock'] == true,
        verify: args['no-verify'] != true,
      )) {
        return ExitCode.software.code;
      }
    }

    // --fetch-only: the closure (toolchain + sysroot + apt -dev set) is now
    // materialized in the store and pinned in emb.lock. Vendor cargo modules
    // too, then stop before any build so this can run online, after which the
    // build runs with --offline.
    if (args['fetch-only'] == true) {
      if (hasCargoModules(target)) {
        if ((await _preflight.missingTools(['cargo'])).isNotEmpty) {
          _logger.err('cargo not found on PATH — cannot vendor cargo modules.');
          await _preflight.logInstallHint(host, ['cargo']);
          return ExitCode.unavailable.code;
        }
        final err = await vendorTargetCargo(
          target: target,
          manifestDir: manifestDir,
          storeRoot: ensureCacheDir(),
          run: _runProcess,
          appDir: _appDir(appDirArg),
          onModule: (m) => _logger.info('  module $m: vendored cargo deps'),
        );
        if (err != null) {
          _logger.err('  $err');
          return ExitCode.software.code;
        }
      }
      // The rest of what `emb fetch` gets for an app: its pub packages, and
      // the engine for the mode it will be built in.
      if (_appDir(appDirArg) case final appDir?) {
        var rc = await prefetchAppPub(
          appDir,
          workspace,
          host: host,
          logger: _logger,
          run: _runProcess,
          preflight: _preflight,
          declared: declaredApp != null,
        );
        if (rc != ExitCode.success.code) return rc;
        rc = await fetchAppEngines(
          _engine(workspace),
          workspace,
          arch: archOfTriple(profile.targetTriple),
          modes: [args['mode'] as String],
          logger: _logger,
        );
        if (rc != ExitCode.success.code) return rc;
      }
      _logger.success('Fetched cross closure for $effectiveTarget.');
      return ExitCode.success.code;
    }

    // --dockerfile: emit an OCI build for the resolved toolchain+sysroot, then
    // stop (don't build). arm-gnu only — its platform dir holds toolchain/ +
    // sysroot/; the Yocto providers don't lay out a self-contained dir to bake.
    if (args['dockerfile'] == true) {
      return _emitDockerfile(profile, target);
    }

    // Resolve the optional compiler-cache launcher (ccache/sccache) once, for
    // both the augment overlay and the main build.
    final launcher = await _resolveLauncher(target);

    // --publish: emit, then build + push the toolchain image to a registry.
    if (args['publish'] == true) {
      final code = await _publishImage(
        profile,
        target,
        image: args['image'] as String?,
        tags: args['tag'] as List<String>,
        force: args['force'] == true,
        push: args['push'] == true,
        toolOverride: args['container-tool'] as String?,
      );
      // Publish the shared artifacts so consuming builds pull them instead of
      // re-resolving. Best-effort (see CrossCache) and only when a cache
      // registry is configured; the image is the primary artifact.
      if (code == ExitCode.success.code &&
          crossCache != null &&
          cacheSelectors.isNotEmpty) {
        await crossCache.push(cacheSelectors);
      }
      return code;
    }

    // Resolve offline enforcement and the embedder source directory once,
    // shared by both --prepare and --build.
    final doPrepare = args['prepare'] == true;
    final doBuild = args['build'] == true;

    // Validate flag combinations before any build work: --prepare now compiles
    // the embedder, so a usage error caught after it would cost a full build.
    if (doPrepare || doBuild) {
      final enforcement = await resolveOfflineEnforcement(
        _offlineMode,
        _runProcess,
      );
      final fatal = enforcement.fatal;
      if (fatal != null) {
        _logger.err(fatal);
        return ExitCode.unavailable.code;
      }
      final warning = enforcement.warning;
      if (warning != null) _logger.warn(warning);
      _offlineWrap = enforcement.wrap;
    }

    // Host-side `-dev` packages the manifest declares (host_dev_packages).
    // These feed a `host: true` augment — a codegen tool emb compiles with the
    // host toolchain — so they must be on the build machine, not the sysroot.
    // The Dockerfile emit bakes them into the cross image; a build running
    // straight on the host has to install them itself, or the host tool's
    // configure fails on a missing pkg-config module minutes into the build.
    if ((doPrepare || doBuild) && target.hostDevPackages.isNotEmpty) {
      final code = await _ensureHostDevPackages(
        host,
        target,
        installDeps: args['install-deps'] == true,
        interactiveOverride: args.wasParsed('interactive')
            ? args['interactive'] as bool
            : null,
      );
      if (code != null) return code;
    }

    // What CMake/Meson configures. `manifestDir` (resolved at the top, because
    // --clean needs it before any target work) stays what `icon:`, `files:`
    // and `modules[].path` resolve against; `cross.source:` makes the two
    // different directories.
    final source = _sourceOverride ?? manifestDir;

    _EmbedderResult? preparedEmbedder;
    if (doPrepare) {
      preparedEmbedder = await _buildEmbedder(
        profile,
        target,
        workspace,
        source,
        manifestDir: manifestDir,
        launcher: launcher,
        hostTools: target.hostTools || args['host-tools'] == true,
        selectedBackends: selectedBackends,
        // --build needs an embedder; --prepare alone does not. A declared
        // cross.source is a claim that there is one, so a checkout with
        // nothing to configure stays an error rather than a quiet skip.
        allowNoSource: !doBuild && _sourceOverride == null,
        flatpak: args['flatpak'] == true,
      );
      if (preparedEmbedder == null) return ExitCode.software.code;
      if (target.modules.isNotEmpty) {
        final libDir = Directory(
          p.join(preparedEmbedder.buildRoot.path, 'modules'),
        )..createSync(recursive: true);
        final ok = await _buildModules(
          preparedEmbedder.builder,
          profile,
          host,
          target,
          manifestDir,
          preparedEmbedder.buildRoot,
          libDir,
          appDir: _appDir(appDirArg),
        );
        if (!ok) return ExitCode.software.code;
      }
    }

    // --deploy/--run without --build: ship what is already built rather than
    // re-running the pipeline. The flags used to be parameters of _build only,
    // so without --build they were silently ignored and a redeploy after a
    // failed transfer cost a full AOT rebuild.
    if (!doBuild &&
        (args['deploy'] != null || args['run'] == true) &&
        !doPrepare) {
      return _deployRunExisting(
        profile,
        target,
        workspace,
        manifestDir: manifestDir,
        source: source,
        selectedBackends: selectedBackends,
        deployHost: args['deploy'] as String?,
        deployDir: args['deploy-dir'] as String,
        run: args['run'] == true,
      );
    }

    if (doBuild) {
      return _build(
        profile,
        target,
        workspace,
        source,
        manifestDir: manifestDir,
        launcher: launcher,
        preparedEmbedder: preparedEmbedder,
        host: host,
        deb: args['deb'] == true,
        ipk: args['ipk'] == true,
        targz: args['targz'] == true,
        rpm: args['rpm'] == true,
        flatpak: args['flatpak'] == true,
        defaultName: project.id,
        selectedBackends: selectedBackends,
        appPath: appDirArg,
        mode: args['mode'] as String,
        obfuscate: args.wasParsed('obfuscate')
            ? args['obfuscate'] as bool
            : target.aotObfuscate,
        strip: args.wasParsed('strip')
            ? args['strip'] as bool
            : target.aotStrip ?? true,
        tar: args['tar'] == true,
        deployHost: args['deploy'] as String?,
        deployDir: args['deploy-dir'] as String,
        run: args['run'] == true,
        hostTools: target.hostTools || args['host-tools'] == true,
      );
    }
    return ExitCode.success.code;
  }

  /// Ensure the manifest's `host_dev_packages` are installed on the build
  /// machine, returning an exit code to stop on, or null to continue.
  ///
  /// The backend answers by package name (a `-dev` package ships no
  /// executable, so `which` cannot see it). A name the backend does not
  /// recognize counts as missing, so a host whose distro spells it differently
  /// stops here naming the package it wants — which beats failing minutes
  /// later inside the host tool's configure. Only when no backend is reachable
  /// at all does this continue, since then nothing can be verified either way.
  Future<int?> _ensureHostDevPackages(
    HostInfo host,
    CrossTarget target, {
    required bool installDeps,
    required bool? interactiveOverride,
  }) async {
    final pkgs = target.hostDevPackages;
    final status = await _preflight.missingPackages(host, pkgs);
    if (status == null) {
      _logger.detail(
        '  host dev pkgs : cannot verify ${pkgs.join(", ")} '
        '(no package backend) — assuming present',
      );
      return null;
    }
    // Names this host's backend has never heard of are almost always the same
    // package under another distro's spelling (libpugixml-dev vs
    // pugixml-devel). Say so and carry on rather than blocking a build we
    // cannot actually prove is broken.
    if (status.unresolved.isNotEmpty) {
      _logger.warn(
        "host dev packages unknown to this host's package backend: "
        '${status.unresolved.join(", ")} — these are the names the cross image '
        'bakes; install the local equivalents if the build fails',
      );
    }
    final missing = status.missing;
    if (missing.isEmpty) {
      _logger.detail('  host dev pkgs : ${pkgs.join(", ")} ok');
      return null;
    }
    if (!installDeps) {
      _logger.err(
        'Missing host dev packages: ${missing.join(", ")}\n'
        'These are build-machine deps of a host: true augment. Re-run with '
        '--install-deps, or install them yourself:',
      );
      await _preflight.logInstallHint(host, missing);
      return ExitCode.unavailable.code;
    }
    final interactivity = Interactivity.resolve(
      explicit: interactiveOverride,
      environment: _environment,
    );
    final ok = await _preflight.install(
      host,
      name,
      missing,
      interactive: interactivity.interactive,
      what: 'host dev packages',
      verifyOnPath: false,
    );
    return ok ? null : ExitCode.unavailable.code;
  }

  /// The project at [inputPath] with unresolvable targets set aside, or null
  /// after reporting why there is none.
  CrossProject? _resolveProject(
    String inputPath, {
    Map<String, String> sourceDirs = const {},
  }) {
    try {
      final resolved = _project.resolve(
        inputPath,
        deferExtends: true,
        sourceDirs: sourceDirs,
      );
      if (resolved == null) _logger.err('No emb manifest at $inputPath.');
      return resolved;
    } on CrossProjectException catch (e) {
      _logger.err(e.message);
      return null;
    }
  }

  /// The checkout of [repo], the `cross.source` of a target whose `extends:`
  /// needs it to resolve; null after reporting why it could not be had.
  ///
  /// Reporting and cleaning modes touch no network, so they use a checkout
  /// that is already there and do not make one.
  Future<Directory?> _sourceForExtends(
    SourceRepo repo,
    UnresolvedTarget pending,
    Workspace workspace,
  ) async {
    final args = argResults!;
    final offline = args['offline'] == true || args['offline-strict'] == true;
    final inspecting =
        args['dry-run'] == true ||
        args['json'] == true ||
        args['clean'] == true ||
        args['clean-all'] == true;
    if (inspecting && !offline) {
      final dest = sourceCheckoutDir(repo, workspace);
      if (dest.existsSync()) return dest;
      _logger.err(
        'Target "${pending.name}" extends a target in cross.source '
        '(${repo.uri}), which is not fetched yet, and this mode fetches '
        'nothing. Run `emb fetch`, or `emb cross --prepare` or `--build`, '
        'once, or clone it to ${dest.path}.',
      );
      return null;
    }
    return _syncRepo(
      repo,
      workspace,
      what: 'embedder source',
      sourcePath: pending.sourcePath,
      offline: offline,
    );
  }

  /// Print the project's selectable targets (grouped by their family file when
  /// they came from a `cross.targets` block), plus the built-in native build.
  void _listTargets(CrossProject project) {
    if (project.targets.isEmpty && project.unresolved.isEmpty) {
      _logger.info('Targets: (none)  (plus the built-in: local)');
      return;
    }
    _logger.info(styleBold.wrap('Targets'));
    for (final ref in project.targets.values) {
      final cross = ref.cross;
      final provider = (cross['provider'] ?? '?').toString();
      final arch = ref.arch ?? '?';
      final backends = cross['backends'];
      final be = backends is Map && backends.isNotEmpty
          ? backends.keys.join(',')
          : '(plain)';
      final group = ref.family != null ? '  [${ref.family}]' : '';
      final desc = ref.platform['description'];
      _logger.info(
        '  ${ref.name.padRight(16)} ${arch.padRight(8)} '
        '${provider.padRight(13)} $be$group'
        '${desc != null ? '  — $desc' : ''}',
      );
    }
    for (final t in project.unresolved.values) {
      final ext = t.block['extends'];
      _logger.info(
        '  ${t.name.padRight(16)} ${'?'.padRight(8)} '
        '(extends $ext, not resolved)',
      );
    }
    _logger.info(
      '  ${'local'.padRight(16)} ${'host'.padRight(8)} '
      '(native build)',
    ); // Why, after the table: the reason can run to several lines.
    for (final t in project.unresolved.values) {
      _logger.warn('${t.name}: ${t.message}');
    }
  }

  /// Build augment libraries and the embedder, returning everything the
  /// downstream app-bundle / packaging steps need. When [skipIfBuilt] is true
  /// and every backend already has an embedder binary in its build dir, the
  /// cmake/meson step is skipped — this is the fast path when `--prepare` ran
  /// earlier.
  ///
  /// Returns null on any build failure (error is logged).
  Future<_EmbedderResult?> _buildEmbedder(
    CrossProfile profile,
    CrossTarget target,
    Workspace workspace,
    Directory source, {
    required Directory manifestDir,
    required String? launcher,
    required bool hostTools,
    List<String> selectedBackends = const [],
    bool skipIfBuilt = false,
    bool allowNoSource = false,
    bool flatpak = false,
  }) async {
    // --backend filters the matrix (validated in run()); merge shared
    // cross.defines into each backend (a backend define wins on a clash), over
    // the bundle-relative rpath defaults.
    final backends = {
      for (final e in target.backends.entries)
        if (selectedBackends.isEmpty || selectedBackends.contains(e.key))
          e.key: mergeBackendDefines(target.defines, e.value),
    };

    // Build any augment libraries the sysroot doesn't already satisfy (e.g.
    // libdisplay-info >= 0.2.0) into a per-workspace overlay prefix — kept out
    // of the sysroot so the sysroot can be a shared read-only store tree — and
    // layer its include/lib/pkg-config search paths onto the embedder build.
    // Native builds stage the same way, into a separate per-workspace overlay
    // (there is no sysroot to stage into); host-satisfied augments are skipped.
    var hostToolBins = const <String>[];
    OverlayPaths? overlayPaths;
    final augments = target.gatedAugments();
    for (final a in target.skippedAugments()) {
      _logger.detail(
        '  augment       : ${a.pkg} skipped (requires_define: '
        '${a.requiresDefine})',
      );
    }
    if (augments.isNotEmpty) {
      final sw = Stopwatch()..start();
      final overlay = OverlayBuilder(
        workspace,
        profile,
        runProcess: _runProcess,
        launcher: launcher,
        sourceCacheDir: manifestDir,
        logger: _logger,
      );
      try {
        // Cross: stage into the sysroot itself (not a separate overlay) so the
        // headers/libs/pkg-config are found by the backend build's normal
        // sysroot search and ship in the container image; the provider made the
        // sysroot a private, writable clone. Native: there is no sysroot
        // (targetSysroot is empty, so staging would land in the host /), so
        // build into a separate per-workspace overlay; the embedder configure
        // wires it via CMAKE_FIND_ROOT_PATH/CMAKE_PREFIX_PATH so a
        // find_package(CONFIG) augment (e.g. sentry-native for the crash
        // handler) resolves without touching the host root.
        overlayPaths = await overlay.build(
          augments,
          stageInto: profile.separateOverlay
              ? null
              : Directory(profile.targetSysroot),
          // A flatpak runs against its runtime, not this host: a host
          // package an augment finds here is missing there (#335).
          confinePackages: profile.hostToolchain && flatpak,
        );
        hostToolBins = overlayPaths.binDirs;
      } on OverlayBuildException catch (e) {
        _logger.err('augment: ${e.message}');
        return null;
      } finally {
        overlay.close();
      }
      final summary = augmentSummary([
        for (final a in augments) a.pkg,
      ], overlayPaths.cached);
      _logger.info('  augment       : $summary (${_secs(sw)})');
    }

    // Where a staged dependency goes: the same rule the augments above follow,
    // named once so embedder_exports lands beside them rather than guessing.
    final stageDir = profile.separateOverlay
        ? workspace.ensurePlatformDir('overlay-${profile.targetTriple}')
        : Directory(profile.targetSysroot);

    // Qualified by the checkout, not the configuration alone: two trees of the
    // same project (a worktree, a second clone, a bisect tree) resolve one
    // buildKey and would otherwise share a CMake cache naming the first one's
    // source dir. See projectKey.
    //
    // Keyed on the manifest rather than on [source], because --clean clones
    // nothing and has only the manifest to match against. Which embedder
    // source was configured is in buildKey (see cross_keys: `src:`), so two
    // `cross.source:` URIs under one manifest still get their own trees.
    final buildRoot = workspace.ensurePlatformDir(
      _buildRootName(profile, target, manifestDir),
    );

    // Native keeps the host compiler env; cross neutralizes it.
    final builder = CrossBuilder(
      profile,
      // Under --offline-strict (with isolation available) the whole build tree
      // — cmake/ninja and any child a build script spawns — runs in a network
      // namespace, not just the cargo modules.
      runProcess: _offlineWrap ? netnsRunner(_runProcess) : _runProcess,
      neutralizeHostEnv: !profile.hostToolchain,
      hostTools: hostTools,
      hostToolBins: hostToolBins,
      launcher: launcher,
      ccacheBaseDir: workspace.root.path,
      overlay: overlayPaths,
    );

    // A manifest with augments and no embedder beside it: an app manifest
    // prepared on its own, whose embedder comes from the project it is later
    // composed into with --app. The augments above are everything --prepare
    // can do for it, so stop here rather than fail a configure that has
    // nothing to read. --build still fails, because it has nothing to bundle.
    //
    // Before the fingerprint, which hashes every file under the source and
    // would be thrown away.
    if (allowNoSource && !_hasBuildFile(source, target.generator)) {
      _logger.info(
        '  embedder      : nothing to configure in '
        '${p.normalize(source.path)} (skipped)',
      );
      return _EmbedderResult(
        results: const [],
        buildRoot: buildRoot,
        builder: builder,
        stageDir: stageDir,
        overlayPaths: overlayPaths,
      );
    }

    // Fingerprint the embedder source tree so a subsequent --build detects
    // edits. Computed unconditionally: the skip check reads it, and a
    // successful build writes it.
    final fingerprint = await _sourceFingerprint(source);

    // When the caller says skip-if-built, check that every selected backend
    // (a) was itself built from this source and (b) has an embedder binary.
    // The stamp is kept in each backend's build directory. One stamp for the
    // whole build root let a rebuild of one backend vouch for the others:
    // their old binaries were then handed back as up to date. The build root
    // name encodes buildKey(target), so a config change yields a new dir and
    // the check naturally misses.
    if (skipIfBuilt) {
      final existing = <CrossBuildResult>[];
      var allCurrent = true;
      final selected = backends.isEmpty
          ? const <String?>[null]
          : backends.keys.toList();
      for (final name in selected) {
        final dir = Directory(
          p.join(buildRoot.path, name == null ? 'build' : 'build-$name'),
        );
        if (dir.existsSync() &&
            _sourceStampMatches(dir.path, fingerprint) &&
            _artifactFor(dir.path, target.package?.bin) != null) {
          existing.add(
            CrossBuildResult(success: true, buildDir: dir.path, backend: name),
          );
        } else {
          allCurrent = false;
          break;
        }
      }
      if (allCurrent && existing.isNotEmpty) {
        _logger.info('  embedder      : up-to-date (skipped)');
        return _EmbedderResult(
          results: existing,
          buildRoot: buildRoot,
          builder: builder,
          stageDir: stageDir,
          overlayPaths: overlayPaths,
        );
      }
    }

    final buildSw = Stopwatch()..start();
    final results = backends.isEmpty
        ? [
            await builder.build(
              sourceDir: source,
              buildDir: Directory('${buildRoot.path}/build'),
              generator: target.generator,
              defines: target.defines,
              cmakeArgs: target.cmakeArgs,
            ),
          ]
        : await builder.buildBackends(
            sourceDir: source,
            buildRoot: buildRoot,
            generator: target.generator,
            backends: backends,
            cmakeArgs: target.cmakeArgs,
          );
    buildSw.stop();

    for (final r in results) {
      final tag = r.backend != null ? '${r.backend}: ' : '';
      if (r.success) {
        _logger.info('  ${tag}built → ${r.buildDir}');
      } else {
        _logger.err('  $tag${r.message ?? "build failed"}');
      }
    }
    final okCount = results.where((r) => r.success).length;
    if (okCount > 0) {
      _logger.info(
        '  build         : $okCount backend(s) in ${_secs(buildSw)}',
      );
    }
    // Stamp what was built, and only that: a backend this run did not build
    // keeps the stamp of the source it was built from. A failed backend loses
    // its stamp, so that whatever binary it left is not taken for current.
    for (final r in results) {
      final stamp = _sourceStampFile(r.buildDir);
      if (r.success) {
        stamp.parent.createSync(recursive: true);
        stamp.writeAsStringSync(fingerprint);
      } else if (stamp.existsSync()) {
        stamp.deleteSync();
      }
    }
    // The one stamp per build root that older versions wrote says nothing
    // about any one backend.
    final rootStamp = _sourceStampFile(buildRoot.path);
    if (rootStamp.existsSync()) rootStamp.deleteSync();

    if (!results.every((r) => r.success)) return null;

    return _EmbedderResult(
      results: results,
      buildRoot: buildRoot,
      builder: builder,
      stageDir: stageDir,
      overlayPaths: overlayPaths,
    );
  }

  /// Whether [source] has the top-level file [generator] configures from.
  static bool _hasBuildFile(Directory source, CrossGenerator generator) => File(
    p.join(source.path, switch (generator) {
      CrossGenerator.cmake => 'CMakeLists.txt',
      CrossGenerator.meson => 'meson.build',
    }),
  ).existsSync();

  /// Build the app bundle and assemble runnable output. Delegates augment +
  /// embedder compilation to [_buildEmbedder] (which skips the cmake/meson
  /// step when a prior `--prepare` already produced the binary), then proceeds
  /// to Flutter app compilation, packaging, and deploy.
  ///
  /// When [preparedEmbedder] is supplied (from a `--prepare` in the same
  /// invocation) the embedder step is skipped entirely.
  Future<int> _build(
    CrossProfile profile,
    CrossTarget target,
    Workspace workspace,
    Directory source, {
    required Directory manifestDir,
    required String? launcher,
    required HostInfo host,
    _EmbedderResult? preparedEmbedder,
    bool deb = false,
    bool ipk = false,
    bool targz = false,
    bool rpm = false,
    bool flatpak = false,
    String defaultName = 'app',
    List<String> selectedBackends = const [],
    String? appPath,
    String mode = 'release',
    bool? obfuscate,
    bool strip = true,
    bool tar = false,
    String? deployHost,
    String deployDir = 'ivi-homescreen',
    bool run = false,
    bool hostTools = false,
  }) async {
    final emb =
        preparedEmbedder ??
        await _buildEmbedder(
          profile,
          target,
          workspace,
          source,
          manifestDir: manifestDir,
          launcher: launcher,
          hostTools: hostTools,
          selectedBackends: selectedBackends,
          skipIfBuilt: true,
          flatpak: flatpak,
        );
    if (emb == null) return ExitCode.software.code;

    final built = emb.results;
    final buildRoot = emb.buildRoot;
    final builder = emb.builder;
    final overlayPaths = emb.overlayPaths;

    // Stage the parts of the embedder that app modules link against, before
    // any module is built. See CrossTarget.embedderExports: without this a
    // module links an augment's copy of a library the embedder also builds,
    // and the two are not the same binary.
    if (target.embedderExports.isNotEmpty && built.isNotEmpty) {
      if (!await _exportFromEmbedder(
        target: target,
        profile: profile,
        overlay: emb.stageDir,
        results: built,
      )) {
        return ExitCode.software.code;
      }
    }

    // Assemble a runnable bundle (embedder + engine + assets + libapp).
    // --deploy targets either an --app bundle (rsync) or a --deb (scp+install).
    if (deployHost != null && appPath == null && !deb) {
      _logger.err('--deploy needs --app or --deb (nothing to send).');
      return ExitCode.usage.code;
    }
    // `--deb --deploy` is scp + `apt-get install` on the board; adb reaches
    // boards that have neither. Fail here rather than after a full build.
    if (deployHost != null &&
        deb &&
        _deployTarget(deployHost, target.sysroot).transport ==
            DeviceTransport.adb) {
      _logger.err(
        '--deb --deploy needs the ssh transport (it installs with apt-get on '
        'the board). Use --app to push a runnable bundle over adb.',
      );
      return ExitCode.usage.code;
    }
    // Build modules standalone when no app bundle is being assembled.
    // Skipped when preparedEmbedder is non-null: --prepare already built them
    // into <buildRoot>/modules/ in this invocation.
    if (appPath == null &&
        target.modules.isNotEmpty &&
        preparedEmbedder == null) {
      final libDir = Directory(p.join(buildRoot.path, 'modules'))
        ..createSync(recursive: true);
      final ok = await _buildModules(
        builder,
        profile,
        host,
        target,
        manifestDir,
        buildRoot,
        libDir,
      );
      if (!ok) return ExitCode.software.code;
    }
    if (appPath != null) {
      final rc = await _runnable(
        profile,
        target,
        buildRoot,
        built,
        builder: builder,
        host: host,
        workspace: workspace,
        appPath: appPath,
        mode: mode,
        obfuscate: obfuscate,
        strip: strip,
        tar: tar,
        deployHost: deployHost,
        deployDir: deployDir,
        run: run,
        flatpak: flatpak,
        defaultName: defaultName,
        manifestDir: manifestDir,
        overlayPrefix: overlayPaths?.prefix,
      );
      if (rc != ExitCode.success.code) return rc;
    }

    if (deb) {
      final rc = await _packageDebs(
        profile,
        target,
        buildRoot,
        built,
        defaultName,
        manifestDir,
        overlayPaths?.prefix,
        deployHost: deployHost,
        appPath: appPath,
      );
      if (rc != ExitCode.success.code) return rc;
    }
    if (ipk) {
      final rc = await _packageIpks(
        profile,
        target,
        buildRoot,
        built,
        defaultName,
        manifestDir,
        overlayPaths?.prefix,
        appPath: appPath,
      );
      if (rc != ExitCode.success.code) return rc;
    }
    if (rpm) {
      final rc = await _packageRpms(
        profile,
        target,
        buildRoot,
        built,
        defaultName,
        manifestDir,
        overlayPaths?.prefix,
        appPath: appPath,
      );
      if (rc != ExitCode.success.code) return rc;
    }
    if (targz) {
      final rc = await _packageTarballs(
        profile,
        target,
        buildRoot,
        built,
        defaultName,
        manifestDir,
        overlayPaths?.prefix,
        appPath: appPath,
      );
      if (rc != ExitCode.success.code) return rc;
    }
    return ExitCode.success.code;
  }

  /// Every build dir this checkout owns for [triple], whatever configuration
  /// produced it.
  ///
  /// `--clean` used to derive one build key from the flags it happened to be
  /// given, so a clean without the `--backend`/`--app`/`--mode` the build uses
  /// removed a different directory, reported the bytes it freed, and left the
  /// wedged one in place -- the next build then failed as though the clean had
  /// not run. Cleaning a target means cleaning what that target built here, so
  /// match on the [projectKey] suffix and take every key in front of it. Other
  /// checkouts keep their trees; that is the point of the suffix.
  Iterable<Directory> _projectBuildDirs(
    Workspace workspace,
    String triple,
    Directory source,
    CrossTarget target,
  ) {
    final parent = workspace.platformDir('cross-build').parent;
    if (!parent.existsSync()) return const [];
    final prefix = 'cross-build-$triple-';
    final suffix = '-${projectKey(source.path)}';
    return [
      for (final d in parent.listSync().whereType<Directory>())
        if (p.basename(d.path).startsWith(prefix) &&
            p.basename(d.path).endsWith(suffix))
          d,
      // A tree built before build dirs carried the checkout suffix. Nothing
      // records whose it was -- it was shared -- so clean it on the terms that
      // applied then, or upgrading strands it where no clean can reach it.
      Directory(p.join(parent.path, '$prefix${buildKey(target)}')),
    ];
  }

  /// Remove the selected target's cross working dirs and report freed space.
  /// `--clean` keeps the expensive toolchain + sysroot (the keyed
  /// `cross-<triple>-<key>` dir); `--clean-all` ([all]) removes those plus the
  /// shared overlay sources too.
  Future<int> _clean(
    CrossProvider provider,
    CrossTarget target,
    Workspace workspace,
    Directory source, {
    required bool all,
    Directory? sourceDir,
  }) async {
    final triple = provider.triple;
    final sk = sysrootKey(target);
    final dirs = <Directory>[
      ..._projectBuildDirs(workspace, triple, source, target),
      workspace.platformDir('overlay-$triple'),
      if (all) ...[
        workspace.platformDir('cross-$triple-$sk'),
        // Project-local augment source cache. Keep the legacy shared dir in
        // the list too, so a clean of an old layout still sweeps it.
        if (sourceDir != null)
          Directory(p.join(sourceDir.path, '.cache', 'overlay-src')),
        workspace.platformDir('overlay-src'),
        if (provider.name == 'yocto-sdk')
          workspace.platformDir('yocto-sdk-$sk'),
      ],
    ];

    var freed = 0;
    var removed = 0;
    for (final dir in dirs) {
      if (!dir.existsSync()) continue;
      final bytes = _dirSize(dir);
      dir.deleteSync(recursive: true);
      freed += bytes;
      removed++;
      _logger.info('  removed ${dir.path} (${_human(bytes)})');
    }
    if (removed == 0) {
      _logger.info('Nothing to clean for $triple.');
    } else {
      _logger.info('Freed ${_human(freed)}.');
      if (!all) {
        _logger.detail(
          'Kept the toolchain + sysroot; use --clean-all to remove those.',
        );
      }
    }
    return ExitCode.success.code;
  }

  /// Total size of [dir] in bytes, not following symlinks.
  int _dirSize(Directory dir) {
    var total = 0;
    for (final e in dir.listSync(recursive: true, followLinks: false)) {
      if (e is File) {
        try {
          total += e.lengthSync();
        } on FileSystemException {
          // Dangling entry mid-delete; ignore.
        }
      }
    }
    return total;
  }

  String _human(int bytes) {
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    var n = bytes.toDouble();
    var i = 0;
    while (n >= 1024 && i < units.length - 1) {
      n /= 1024;
      i++;
    }
    return '${n.toStringAsFixed(i == 0 || n >= 100 ? 0 : 1)}${units[i]}';
  }

  /// The environment that points code-asset build hooks at the cross
  /// toolchain.
  ///
  /// Two kinds of hook need telling, by different means:
  ///
  ///   * a hook that drives CMake itself (`flatpak_dart`, `appstream_dart`)
  ///     calls plain `cmake`, which since 3.21 reads `CMAKE_TOOLCHAIN_FILE`
  ///     from the environment. The profile's generated toolchain file already
  ///     names the compilers, `CMAKE_SYSROOT` and the cpu flags, and
  ///     `CMAKE_SYSROOT` is enough for `pkg_check_modules` to resolve against
  ///     the sysroot rather than the host — so that one variable is the whole
  ///     fix, with no wrapper on PATH.
  ///
  ///   * a hook built on `native_toolchain_c` takes its compiler from
  ///     `CCompilerConfig`, which the patched SDK builds from
  ///     `FLUTTER_HOOK_CC`/`_AR`/`_LD`. That config carries **only paths**,
  ///     with nowhere for `--target`, `--sysroot` or the profile's flags, so
  ///     those point at wrappers that bake them in.
  ///
  /// Write wrapper scripts naming the cross toolchain for code-asset build
  /// hooks, and return the environment that points the SDK at them.
  ///
  /// A hook's compiler comes from `CCompilerConfig`, which carries **only
  /// paths** — there is nowhere in it for `--target`, `--sysroot`, or the rest
  /// of a cross profile's flags. So the flags go into wrappers, the same trick
  /// the CMake toolchain file uses for the embedder half.
  ///
  /// Needs an SDK that reads `FLUTTER_HOOK_CC`/`_AR`/`_LD` (meta-flutter's
  /// `0001-flutter_tools-let-a-caller-supply-the-code-asset-tool.patch`).
  /// Without it these are ignored, a hook resolves a *host* compiler, and
  /// `auditBundleLib` later rejects the wrong-architecture library — so
  /// [_warnIfSdkIgnoresHookToolchain] says so up front instead.
  /// A `cmake` wrapper for native builds, naming the overlay augments were
  /// installed into.
  ///
  /// Cross builds get this implicitly: their toolchain file sets
  /// `CMAKE_SYSROOT`, and `find_package` searches it. A native build has no
  /// toolchain file, so without this a hook that calls
  /// `find_package(<pkg> CONFIG)` misses an augment `emb` installed moments
  /// earlier — silently, since a hook that degrades rather than fails then
  /// produces a library with the augment's contribution simply absent.
  ///
  /// A wrapper on PATH rather than an exported variable, for the same reason
  /// [_writeHookToolchain] uses one: the hook runner replaces the environment,
  /// so an exported `CMAKE_PREFIX_PATH` never arrives. PATH does.
  ///
  /// Injected before the caller's own arguments, so a hook passing its own
  /// `-DCMAKE_PREFIX_PATH` still wins — CMake takes the last definition.
  ///
  /// Returns null when there is nothing to say: no overlay, or no `cmake`.
  Map<String, String>? _writeHookOverlayPrefix(
    CrossProfile profile,
    Directory buildRoot,
    Workspace workspace,
  ) {
    final realCmake = _which('cmake');
    if (realCmake == null) return null;

    // Augments install with CMAKE_INSTALL_PREFIX=/usr inside the overlay, so
    // the prefix to search is <overlay>/usr.
    final overlay = workspace.platformDir('overlay-${profile.targetTriple}');
    final prefix = Directory(p.join(overlay.path, 'usr'));
    if (!prefix.existsSync()) return null;

    final dir = Directory(p.join(buildRoot.path, 'hook-toolchain'))
      ..createSync(recursive: true);

    String q(String s) => "'${s.replaceAll("'", r"'\''")}'";

    File(p.join(dir.path, 'cmake')).writeAsStringSync(
      '#!/bin/sh\n'
      'configuring=true\n'
      'for arg in "\$@"; do\n'
      '    if [ "\$arg" = "--build" ]; then configuring=false; fi\n'
      'done\n'
      'ARGS=""\n'
      'if [ "\$configuring" = "true" ]; then\n'
      '    ARGS=${q('-DCMAKE_PREFIX_PATH=${prefix.path}')}\n'
      'fi\n'
      'exec ${q(realCmake)} \$ARGS "\$@"\n',
    );
    Process.runSync('chmod', ['+x', p.join(dir.path, 'cmake')]);

    final path = Platform.environment['PATH'];
    return {'PATH': path == null ? dir.path : '${dir.path}:$path'};
  }

  Map<String, String> _writeHookToolchain(
    CrossProfile profile,
    Directory buildRoot, {
    String? overlayPrefix,
  }) {
    final dir = Directory(p.join(buildRoot.path, 'hook-toolchain'))
      ..createSync(recursive: true);

    String q(String s) => "'${s.replaceAll("'", r"'\''")}'";
    String flags(List<String> f) => f.map(q).join(' ');

    // --sysroot explicitly: profile.cFlags carries -B/-L/-I and rpath-link but
    // not this, and without it the linker cannot rebase the absolute paths
    // inside the sysroot's own libc.so linker script —
    // "cannot find /lib/aarch64-linux-gnu/libm.so.6". The CMake toolchain file
    // gets this for free from CMAKE_SYSROOT; a wrapper has to say it.
    final sysroot = profile.targetSysroot.isEmpty
        ? ''
        : '${q('--sysroot=${profile.targetSysroot}')} ';
    final cf = sysroot + flags(profile.cFlags);
    final lf = flags(profile.ldFlags);

    // Named `-gcc`/`-g++` rather than `cc`/`cxx` on purpose. CCompilerConfig
    // carries a C compiler, an archiver and a linker — no C++ driver — so a
    // hook that drives a CMake project (which needs CMAKE_CXX_COMPILER) has to
    // derive one, and the only handle it has is the compiler's own name. The
    // gcc→g++ substitution is the same inference flutter_tools makes in
    // reverse when it reads CMAKE_CXX_COMPILER out of a CMake cache.
    File wrapper(String name, String tool, String extraFlags) {
      final f = File(p.join(dir.path, name))
        ..writeAsStringSync(
          '#!/bin/sh\n'
          'for arg in "\$@"; do\n'
          '    if [ "\$arg" = "-c" ]; then\n'
          '        exec ${q(tool)} $cf "\$@"\n'
          '    fi\n'
          'done\n'
          'exec ${q(tool)} $cf $extraFlags "\$@"\n',
        );
      return f;
    }

    // native_toolchain_c compiles *and* links through the compiler and never
    // execs a linker, so both flag sets have to reach this one wrapper. Link
    // flags on a compile-only call make clang emit "linker input unused",
    // fatal for a hook built with -Werror — so add ldFlags only when this is
    // not a `-c` invocation.
    final ccFile = wrapper('emb-hook-gcc', profile.cc, lf);
    final cxxFile = wrapper('emb-hook-g++', profile.cxx, lf);

    // Invoked directly as `ar rc <lib> <objects>`.
    final arFile = File(p.join(dir.path, 'emb-hook-ar'))
      ..writeAsStringSync('#!/bin/sh\nexec ${q(profile.ar)} "\$@"\n');

    // CCompilerConfig requires a linker even though the C builder links
    // through the compiler driver. Give it the real one rather than a stub.
    final ldFile = File(p.join(dir.path, 'emb-hook-ld'))
      ..writeAsStringSync('#!/bin/sh\nexec ${q(_linkerFor(profile))} "\$@"\n');

    // A `cmake` wrapper on PATH, the same shape meta-flutter's
    // flutter-app-native.bbclass uses. A hook that drives a CMake project
    // (appstream_dart, flatpak_dart) calls plain `cmake`, and the toolchain
    // cannot reach it any other way: a hook runs with an environment the runner
    // controls, so an exported CMAKE_TOOLCHAIN_FILE is dropped — but PATH
    // survives, which is what makes wrapping the tool work.
    //
    // Injected on configure only. `cmake --build` must not be given -D
    // arguments, and the bbclass draws the same distinction.
    final realCmake = _which('cmake');
    final toolchain = profile.cmakeToolchainFile;
    if (realCmake != null && toolchain != null) {
      File(p.join(dir.path, 'cmake')).writeAsStringSync(
        hookCmakeScript(
          realCmake: realCmake,
          toolchain: toolchain,
          profile: profile,
          overlayPrefix: overlayPrefix,
        ),
      );
      Process.runSync('chmod', ['+x', p.join(dir.path, 'cmake')]);
    }

    // A `cargo` wrapper, for a hook that builds a Rust crate itself: the same
    // env a `build: cargo` module gets, which the runner would otherwise drop.
    final realCargo = _which('cargo');
    if (realCargo != null) {
      var linker = profile.cc;
      if (hookCargoLinkerScript(profile) case final script?) {
        final f = File(p.join(dir.path, 'emb-hook-cargo-linker'))
          ..writeAsStringSync(script);
        Process.runSync('chmod', ['+x', f.path]);
        linker = f.path;
      }
      final f = File(p.join(dir.path, 'cargo'))
        ..writeAsStringSync(
          hookCargoScript(
            profile: profile,
            linker: linker,
            realCargo: realCargo,
            overlayPkgConfigDirs: overlayPrefix == null
                ? const []
                : [
                    p.join(overlayPrefix, 'usr', 'lib', 'pkgconfig'),
                    p.join(overlayPrefix, 'usr', 'share', 'pkgconfig'),
                  ],
            addTarget: _offlineMode == OfflineMode.off,
          ),
        );
      Process.runSync('chmod', ['+x', f.path]);
    }

    for (final f in [ccFile, cxxFile, arFile, ldFile]) {
      Process.runSync('chmod', ['+x', f.path]);
    }
    // Only the FLUTTER_HOOK_* trio. Anything else set here would not reach a
    // hook: the runner gives hooks an environment it controls, so a
    // CMAKE_TOOLCHAIN_FILE or PKG_CONFIG_* exported here is silently dropped —
    // measured, not assumed. What survives is what the SDK reads itself and
    // passes on through the hook's config file.
    // PATH, so the cmake wrapper is found; arbitrary variables would not
    // survive, but PATH does.
    final path = Platform.environment['PATH'];
    return {
      'FLUTTER_HOOK_CC': ccFile.path,
      'FLUTTER_HOOK_AR': arFile.path,
      'FLUTTER_HOOK_LD': ldFile.path,
      'PATH': path == null ? dir.path : '${dir.path}:$path',
    };
  }

  /// Bare filenames of the code assets `flutter build bundle` produced for
  /// this bundle — the set the bundler flattens into `lib/`.
  static List<String> _stagedCodeAssetNames(Directory appBundle) {
    final dir = Directory(
      p.join(appBundle.path, 'data', 'flutter_assets', 'native_assets'),
    );
    if (!dir.existsSync()) return const [];
    try {
      return [
        for (final e in dir.listSync(recursive: true, followLinks: false))
          if (e is File) p.basename(e.path),
      ];
    } on FileSystemException {
      return const [];
    }
  }

  Future<bool> _ensureFlutterSdk(
    CrossProject project,
    Workspace workspace,
    HostInfo host,
    bool offline,
  ) => ensureFlutterSdk(
    project.flutterVersion,
    workspace,
    host: host,
    logger: _logger,
    run: _runProcess,
    offline: offline,
  );

  /// `flutter pub get` the app when its `.dart_tool/package_config.json` is
  /// missing or older than its pubspec, which the AOT step would otherwise
  /// fail on much later.
  Future<bool> _ensureAppResolved(
    Directory appDir,
    Workspace workspace,
    bool offline,
  ) async {
    if (!appDir.existsSync()) {
      _logger.err('  app directory does not exist: ${appDir.path}');
      return false;
    }
    final config = File(
      p.join(appDir.path, '.dart_tool', 'package_config.json'),
    );
    if (config.existsSync()) {
      final resolvedAt = config.lastModifiedSync();
      final stale = ['pubspec.yaml', 'pubspec.lock']
          .map((n) => File(p.join(appDir.path, n)))
          .any(
            (f) => f.existsSync() && f.lastModifiedSync().isAfter(resolvedAt),
          );
      if (!stale) return true;
    }
    final flutter = FlutterSdk(workspace).flutterBin;
    if (!File(flutter).existsSync()) {
      _logger.err(
        '  ${appDir.path} has no .dart_tool/package_config.json and there is '
        'no Flutter SDK in ${workspace.root.path} to resolve it — declare '
        'flutter_version: or run "emb flutter" first.',
      );
      return false;
    }
    final progress = _steps.start('Resolving app packages');
    final r = await _runProcess(flutter, [
      'pub',
      'get',
      if (offline) '--offline',
      '--directory',
      appDir.path,
    ], output: ProcessOutputMode.stream);
    if (r.exitCode != 0) {
      progress.fail('flutter pub get failed in ${appDir.path}');
      return false;
    }
    progress.complete('App packages resolved');
    return true;
  }

  /// [syncSourceRepo] with this command's logger.
  Future<Directory?> _syncRepo(
    SourceRepo repo,
    Workspace workspace, {
    required String what,
    required String? sourcePath,
    required bool offline,
  }) => syncSourceRepo(
    repo,
    workspace,
    logger: _logger,
    what: what,
    sourcePath: sourcePath,
    offline: offline,
  );

  /// [resolveBuildWorkspace] with this command's environment.
  Workspace _resolveWorkspace(CrossProject project, String? override) =>
      resolveBuildWorkspace(
        project,
        override: override,
        environment: _environment,
        logger: _logger,
      );

  /// First [name] on PATH, or null.
  static String? _which(String name) {
    final r = Process.runSync('sh', ['-c', 'command -v $name']);
    if (r.exitCode != 0) return null;
    final out = (r.stdout as String).trim();
    return out.isEmpty ? null : out;
  }

  /// The cross linker. A profile names a compiler and an archiver but no
  /// linker; every toolchain that ships one puts it beside the compiler.
  /// Falls back to the compiler driver, which links correctly anyway.
  static String _linkerFor(CrossProfile profile) {
    final base = p
        .basename(profile.cc)
        .replaceAll(RegExp(r'-(gcc|clang)$'), '');
    final ld = p.join(p.dirname(profile.cc), '$base-ld');
    return File(ld).existsSync() ? ld : profile.cc;
  }

  /// Warn when the SDK predates the hook-toolchain patch, naming the cause up
  /// front rather than letting it surface later as an arch mismatch.
  void _warnIfSdkIgnoresHookToolchain(Workspace workspace) {
    final f = File(
      p.join(
        workspace.flutterDir.path,
        'packages/flutter_tools/lib/src/isolated/native_assets/linux/'
        'native_assets.dart',
      ),
    );
    if (!f.existsSync()) return;
    try {
      if (f.readAsStringSync().contains('FLUTTER_HOOK_CC')) return;
    } on FileSystemException {
      return;
    }
    _logger.warn(
      '  hook toolchain: this Flutter SDK does not read FLUTTER_HOOK_CC, so '
      'code-asset hooks will resolve a host compiler and produce '
      "wrong-architecture libraries. Apply meta-flutter's "
      '0001-flutter_tools-let-a-caller-supply-the-code-asset-tool.patch.',
    );
  }

  /// Build [appPath] for the target arch, then assemble a runnable bundle per
  /// built backend — the embedder binary beside the engine + flutter_assets +
  /// icudtl + libapp — under `<buildRoot>/runnable[-<backend>]`.
  Future<int> _runnable(
    CrossProfile profile,
    CrossTarget target,
    Directory buildRoot,
    List<CrossBuildResult> built, {
    required CrossBuilder builder,
    required HostInfo host,
    required Workspace workspace,
    required String appPath,
    required String mode,
    required bool tar,
    required Directory manifestDir,
    bool? obfuscate,
    bool strip = true,
    String? overlayPrefix,
    String? deployHost,
    String deployDir = 'ivi-homescreen',
    bool run = false,
    bool flatpak = false,
    String defaultName = 'app',
  }) async {
    final arch = EngineArtifacts.engineArch(archOfTriple(profile.targetTriple));

    // Build the app bundle once (engine fetch + AOT + assemble).
    final appBundle = Directory(
      p.join(buildRoot.path, 'app-bundle-$mode-$arch'),
    );
    // Offline: build the app against the store-rooted PUB_CACHE (populated by
    // `emb fetch --app`), and — under strict — inside the network namespace,
    // so `flutter build bundle` never reaches pub.dev.
    var appRunner = _runProcess;
    // Point code-asset build hooks at the cross toolchain. Without this a hook
    // compiles for the build host and the bundle audit below rejects it.
    //
    // A native build wants the host compiler, so it gets no compiler wrappers.
    // It still needs to be told where augments were installed, though: that
    // travels in the same `cmake` wrapper, and dropping the whole thing left a
    // hook's find_package() unable to see an overlay emb had just built for it.
    if (!profile.hostToolchain) {
      _warnIfSdkIgnoresHookToolchain(workspace);
      appRunner = withEnv(
        appRunner,
        _writeHookToolchain(profile, buildRoot, overlayPrefix: overlayPrefix),
      );
    } else {
      final overlayEnv = _writeHookOverlayPrefix(profile, buildRoot, workspace);
      if (overlayEnv != null) appRunner = withEnv(appRunner, overlayEnv);
    }
    if (_offlineMode != OfflineMode.off) {
      appRunner = withEnv(appRunner, {
        'PUB_CACHE': storePubCacheDir(ensureCacheDir()).path,
      });
    }
    if (_offlineWrap) appRunner = netnsRunner(appRunner);

    final progress = _steps.start('Building app bundle ($mode/$arch)');
    final res = await buildAndAssemble(
      workspace: workspace,
      aot: _makeAot(workspace, host, runProcess: appRunner),
      bundle: _bundleFactory(workspace),
      engine: _engine(workspace),
      appPath: appPath,
      arch: arch,
      mode: mode,
      outputDir: appBundle.path,
      build: true,
      obfuscate: obfuscate,
      strip: strip,
      onStep: progress.update,
    );
    if (!res.success) {
      progress.fail(res.message ?? 'app bundle build failed');
      return ExitCode.software.code;
    }
    progress.complete('App bundle ready → ${res.outputDir}');

    // Build any app-owned native modules once and stage their declared `.so`
    // artifacts into the bundle's lib/ (next to libapp.so). Done before the
    // per-backend copy below, so the copy propagates them to every runnable
    // dir, tarball, flatpak, and deploy.
    if (target.modules.isNotEmpty) {
      final libDir = Directory(p.join(appBundle.path, 'lib'))
        ..createSync(recursive: true);
      final ok = await _buildModules(
        builder,
        profile,
        host,
        target,
        manifestDir,
        buildRoot,
        libDir,
        appDir: _appDir(appPath),
      );
      if (!ok) return ExitCode.software.code;
    }

    // Verify the assembled bundle's lib/ holds only the engine, the app image,
    // and the declared module artifacts, each built for the target — before it
    // is copied to every runnable dir, tarball, flatpak, and deploy target.
    final audit = auditBundleLib(
      Directory(p.join(appBundle.path, 'lib')),
      triple: profile.targetTriple,
      moduleArtifacts: target.modules.expand((m) => m.artifacts),
      // What the stager copied in, read back from the same place it copied
      // from, so the two cannot drift.
      codeAssets: _stagedCodeAssetNames(appBundle),
    );
    if (!audit.ok) {
      // One line per file, not one per kind of fault: a host-built native asset
      // is usually both an arch mismatch and something emb never placed, and
      // reporting it twice reads as two unrelated nits rather than one broken
      // bundle.
      _logger.err(
        'App bundle is not usable on ${profile.targetTriple} — '
        '${audit.problems.length} file(s) in lib/ must be fixed:',
      );
      for (final problem in audit.problems) {
        _logger.err('  ${problem.describe()}');
      }
      _logger.err(
        'Rebuild these for ${profile.targetTriple}, or keep them out of the '
        'bundle. A native library the app genuinely needs belongs in '
        'cross.modules so emb cross-builds and audits it; one produced by a '
        'Dart build hook needs the hook to honor the cross toolchain.',
      );
      return ExitCode.software.code;
    }

    final runnable = RunnableBundle();
    for (final r in built) {
      final binary = _artifactFor(r.buildDir, target.package?.bin);
      if (binary == null) {
        _logger.err(_noArtifact(r.backend, r.buildDir, target.package?.bin));
        return ExitCode.software.code;
      }
      final binArchErr = verifyElfForTriple(binary, profile.targetTriple);
      if (binArchErr != null) {
        _logger.err('  ${r.backend ?? ""}: embedder binary $binArchErr');
        return ExitCode.software.code;
      }
      final multi = built.length > 1 && r.backend != null;
      final outDir = Directory(
        p.join(buildRoot.path, multi ? 'runnable-${r.backend}' : 'runnable'),
      );
      try {
        await runnable.stage(appBundle, outDir);
        final bin = await runnable.install(binary, outDir);
        // Ride-along project libraries: copy the embedder's DT_NEEDED shared
        // objects that resolve inside the backend's build tree (e.g.
        // libihs_shared) into the runnable's lib/. These are libraries the
        // embedder links but that no target package provides, so the loader
        // would not find them on the device. System/sysroot libraries do not
        // resolve in the build tree and are left to the target's own loader.
        final staged = await _stageLinkedLibs(
          binary: bin,
          buildDir: Directory(r.buildDir),
          profile: profile,
          libDir: Directory(p.join(outDir.path, 'lib')),
        );
        for (final err in staged.errors) {
          _logger.err('  ${r.backend ?? ""}: staged lib $err');
        }
        if (staged.errors.isNotEmpty) return ExitCode.software.code;
        for (final soname in staged.staged) {
          _logger.detail('  ${r.backend ?? ""}: staged lib/$soname');
        }
        final hintUnknowns = <String>{};
        final runHint = runCmdString(
          applyRunVars(target.runCommand ?? defaultRunTemplate, {
            'embedder': p.basename(bin.path),
            'deploy_dir': '.',
          }, unknowns: hintUnknowns),
          env: target.runEnv,
        );
        if (hintUnknowns.isNotEmpty) {
          _logger.warn(
            'run.command: unknown variable(s) '
            '${hintUnknowns.map((v) => '\${$v}').join(', ')} '
            '(left verbatim)',
          );
        }
        _logger.info(
          '  ${r.backend ?? ""}: runnable → ${outDir.path}  '
          '(run: $runHint)',
        );
        // Flatpak runs before the staging below, against the bundle as
        // assembled: it applies `package.files` itself, at their real `/app`
        // paths, so a bundle already carrying them at bundle-relative paths
        // would ship each one twice.
        if (flatpak) {
          final rc = await _packageFlatpak(
            profile,
            target,
            buildRoot,
            outDir,
            embedder: p.basename(bin.path),
            backend: r.backend,
            multi: multi,
            defaultName: defaultName,
            manifestDir: manifestDir,
            overlayPrefix: overlayPrefix,
            appPath: appPath,
          );
          if (rc != ExitCode.success.code) return rc;
        }
        final spec = target.package ?? const PackageSpec();
        if (spec.files.isNotEmpty) {
          final staged = await _stageRunnableFiles(
            outDir,
            _extraFiles(
              spec,
              manifestDir,
              overlayPrefix: overlayPrefix,
              defines: target.defines,
              vars: _manifestVars(
                manifestDir: manifestDir,
                appDir: _appDir(appPath),
                buildRoot: buildRoot,
                multi: multi,
                backend: r.backend,
              ),
            ),
          );
          if (!staged) return ExitCode.software.code;
        }
        if (tar) {
          final archive = await runnable.tar(outDir);
          _logger.info('  ${r.backend ?? ""}: ${archive.path}');
        }
        final rc = await _deployOrRun(
          outDir: outDir,
          bin: bin,
          target: target,
          profile: profile,
          backend: r.backend,
          multi: multi,
          deployDir: deployDir,
          deployHost: deployHost,
          run: run,
          single: built.length == 1,
        );
        if (rc != ExitCode.success.code) return rc;
      } on RunnableBundleException catch (e) {
        _logger.err('  ${r.backend ?? ""}: ${e.message}');
        return ExitCode.software.code;
      }
    }
    return ExitCode.success.code;
  }

  /// `--deploy`/`--run` with no `--build`: find the runnable directories a
  /// previous build left under this target's build root and ship those.
  ///
  /// The build root is named by [_buildRootName], so this finds exactly what a
  /// build wrote — a config change yields a different root and so misses here,
  /// which is the honest answer: that bundle was never built.
  Future<int> _deployRunExisting(
    CrossProfile profile,
    CrossTarget target,
    Workspace workspace, {
    required Directory manifestDir,
    required Directory source,
    required List<String> selectedBackends,
    required String? deployHost,
    required String deployDir,
    required bool run,
  }) async {
    // platformDir, not ensurePlatformDir: this path must not create the root it
    // is looking for, or "nothing to deploy" would read as an empty build.
    final buildRoot = workspace.platformDir(
      _buildRootName(profile, target, manifestDir),
    );
    final backends = selectedBackends.isEmpty
        ? target.backends.keys.toList()
        : selectedBackends;

    // Single-backend builds assemble `runnable/`; a multi-backend build
    // assembles `runnable-<backend>` each. Take whichever exists rather than
    // inferring from the manifest, so a build of one backend out of several is
    // still deployable.
    final found = <({Directory dir, String? backend})>[];
    final single = Directory(p.join(buildRoot.path, 'runnable'));
    if (single.existsSync()) found.add((dir: single, backend: null));
    for (final b in backends) {
      final dir = Directory(p.join(buildRoot.path, 'runnable-$b'));
      if (dir.existsSync()) found.add((dir: dir, backend: b));
    }

    if (found.isEmpty) {
      _logger
        ..err(
          'nothing to ${deployHost != null ? "deploy" : "run"}: no assembled '
          'bundle for ${profile.targetTriple} under ${buildRoot.path}',
        )
        ..info(
          'Run `emb cross --build --app <dir>` first; '
          '--deploy/--run on their own ship what that left behind.',
        );
      return ExitCode.noInput.code;
    }

    // The bundle may predate edits to the embedder source. Say so rather than
    // refusing: deploying a known-older build is a legitimate thing to do, and
    // the stamp cannot see app-side changes at all.
    // Each backend carries the stamp of the source it was built from; a build
    // by an older emb has one stamp for the whole build root.
    final fingerprint = await _sourceFingerprint(source);
    final older = <String?>[];
    for (final r in found) {
      final own = _sourceStampFile(
        p.join(
          buildRoot.path,
          r.backend == null ? 'build' : 'build-${r.backend}',
        ),
      );
      final stamp = own.existsSync() ? own : _sourceStampFile(buildRoot.path);
      if (stamp.existsSync() &&
          stamp.readAsStringSync().trim() != fingerprint) {
        older.add(r.backend);
      }
    }
    if (older.isNotEmpty) {
      final which = older.whereType<String>().join(', ');
      _logger.warn(
        'the embedder source has changed since '
        '${which.isEmpty ? "this bundle was" : "$which was"} built — '
        'shipping the older build; --build to refresh it',
      );
    }

    for (final r in found) {
      final bin = _artifactFor(r.dir.path, target.package?.bin);
      if (bin == null) {
        _logger.err(_noArtifact(r.backend, r.dir.path, target.package?.bin));
        return ExitCode.software.code;
      }
      _logger.info(
        '  ${r.backend ?? ""}: ${deployHost != null ? "deploying" : "running"} '
        '${r.dir.path}',
      );
      final rc = await _deployOrRun(
        outDir: r.dir,
        bin: bin,
        target: target,
        profile: profile,
        backend: r.backend,
        multi: r.backend != null,
        deployDir: deployDir,
        deployHost: deployHost,
        run: run,
        single: found.length == 1,
      );
      if (rc != ExitCode.success.code) return rc;
    }
    return ExitCode.success.code;
  }

  /// Deploy and/or run one assembled runnable directory.
  ///
  /// Shared by the `--build` pipeline and by `--deploy`/`--run` on their own, so
  /// a redeploy behaves exactly like the deploy at the end of a build.
  Future<int> _deployOrRun({
    required Directory outDir,
    required File bin,
    required CrossTarget target,
    required CrossProfile profile,
    required String? backend,
    required bool multi,
    required String deployDir,
    required String? deployHost,
    required bool run,
    required bool single,
  }) async {
    if (deployHost != null) {
      final dest = multi ? '$deployDir/$backend' : deployDir;
      return _deploy(
        outDir,
        binName: p.basename(bin.path),
        device: _deployTarget(deployHost, target.sysroot),
        destDir: dest,
        bundleArch: archOfTriple(profile.targetTriple),
        // Auto-run only makes sense for a single embedder.
        run: run && single,
        runTemplate: target.runCommand,
        runEnv: target.runEnv,
      );
    }
    if (run && single) {
      // No --deploy: launch the embedder against the app bundle on this host.
      // Only a host-runnable build; a cross-build would hit
      // `Exec format error`.
      if (profile.hostRunnable) {
        // The assembled bundle's copy, not the build tree's: the embedder's
        // RUNPATH is $ORIGIN/lib, which only resolves from here. See #185.
        return _runLocal(
          bin,
          outDir,
          runTemplate: target.runCommand,
          runEnv: target.runEnv,
        );
      }
      _logger.warn(
        '  --run without --deploy only runs a native (--target local) '
        'build; skipping this ${archOfTriple(profile.targetTriple)} '
        'cross-build.',
      );
    }
    return ExitCode.success.code;
  }

  /// The per-target build root's directory name.
  ///
  /// One definition, because `--deploy`/`--run` without `--build` has to find
  /// the same directory the build wrote. Keyed on the manifest rather than on
  /// the embedder source, because `--clean` clones nothing and has only the
  /// manifest to match against; which embedder source was configured is in
  /// buildKey.
  String _buildRootName(
    CrossProfile profile,
    CrossTarget target,
    Directory manifestDir,
  ) =>
      'cross-build-${profile.targetTriple}-${buildKey(target)}'
      '-${projectKey(manifestDir.path)}';

  /// Resolve the `--deploy` value plus the manifest device block into a
  /// [DeployTarget].
  ///
  /// SSH port/opts stay gated on `source: device` (they describe the rsync
  /// that scrapes the sysroot, and that is where they have always applied);
  /// the transport and adb serial are read whatever the source is, since
  /// pushing a bundle is a separate concern from sysroot provenance.
  DeployTarget _deployTarget(String value, SysrootSpec? spec) {
    final fromDevice = spec?.source == SysrootProvenance.device;
    return DeployTarget.parse(
      value,
      transport: spec?.transport ?? DeviceTransport.ssh,
      serial: spec?.adbSerial,
      port: fromDevice ? spec!.sshPort : 22,
      opts: fromDevice ? spec!.sshOpts : null,
    );
  }

  /// scp a built `.deb` to [host] and install it with `apt-get`, which
  /// resolves the package's `Depends:` from the device's own repos. The path
  /// for `--deb --deploy`. Assumes key-based SSH and non-interactive sudo (or a
  /// root login) on the target — the test-lab deploy path, not a hardened one.
  Future<int> _deployDeb(
    File deb, {
    required String host,
    required String bundleArch,
  }) async {
    final deployer = Deployer(runProcess: _runProcess);
    final boardArch = await deployer.remoteArch(DeployTarget.ssh(host));
    if (boardArch != null && !archMatches(bundleArch, boardArch)) {
      _logger.warn(
        'package arch is $bundleArch but $host reports $boardArch — apt will '
        'refuse it. Re-build with a matching --target for this board.',
      );
    }
    final remote = '/tmp/${p.basename(deb.path)}';
    final progress = _steps.start('Deploying → $host');
    final scp = await _runProcess('scp', [
      deb.path,
      '$host:$remote',
    ], output: ProcessOutputMode.stream);
    if (scp.exitCode != 0) {
      progress.fail('scp failed: ${scp.stderr}');
      return ExitCode.software.code;
    }
    // `apt-get install` of a local path (contains '/') installs the file and
    // pulls its Depends; clean up the staged copy afterwards.
    final install = await _runProcess('ssh', [
      host,
      'sudo apt-get install -y $remote; rc=\$?; rm -f $remote; exit \$rc',
    ], output: ProcessOutputMode.stream);
    if (install.exitCode != 0) {
      progress.fail('apt-get install failed: ${install.stderr}');
      return ExitCode.software.code;
    }
    progress.complete('Installed ${p.basename(deb.path)} on $host');
    return ExitCode.success.code;
  }

  /// Push [outDir] to [device]:[destDir] over its transport, then optionally
  /// run the embedder there.
  Future<int> _deploy(
    Directory outDir, {
    required String binName,
    required DeployTarget device,
    required String destDir,
    required String bundleArch,
    required bool run,
    List<String>? runTemplate,
    Map<String, String> runEnv = const {},
  }) async {
    final deployer = Deployer(runProcess: _runProcess);
    final label = device.label;

    // Catch the common footgun: pushing a wrong-arch bundle (e.g. a native
    // `--target local` build) to the board, which only fails at run time with
    // a cryptic `Exec format error`.
    final boardArch = await deployer.remoteArch(device);
    if (boardArch != null && !archMatches(bundleArch, boardArch)) {
      _logger.warn(
        'bundle arch is $bundleArch but $label reports $boardArch — '
        'the embedder will not run there. Re-build with a matching '
        '--target (cross sysroot) for this board.',
      );
    }

    final progress = _steps.start('Deploying → $label:$destDir');
    final res = await deployer.push(outDir, device: device, destDir: destDir);
    if (!res.success) {
      progress.fail(res.message ?? 'deploy failed');
      return ExitCode.software.code;
    }
    progress.complete('Deployed → $label:$destDir (via ${res.method})');
    if (device.transport == DeviceTransport.adb) {
      // adb has no rsync --delete, so a file dropped from the bundle since the
      // last deploy survives on the board. Say so rather than let it surface as
      // a stale asset at run time.
      _logger.detail(
        '  adb deploy overlays the destination (no --delete): use a fresh '
        '--deploy-dir if a removed file must not linger.',
      );
    }
    final template = runTemplate ?? defaultRunTemplate;
    final unknowns = <String>{};
    final expanded = applyRunVars(template, {
      'embedder': binName,
      'deploy_dir': '.',
    }, unknowns: unknowns);
    if (unknowns.isNotEmpty) {
      _logger.warn(
        'run.command: unknown variable(s) '
        '${unknowns.map((v) => '\${$v}').join(', ')} '
        '(left verbatim)',
      );
    }
    final runCmd = runCmdString(expanded, env: runEnv);
    if (!run) {
      final argv = deployer.runArgv(device, destDir, runCmd);
      _logger.info('  run on target: ${argv.join(' ')}');
      return ExitCode.success.code;
    }
    _logger.info('  running on $label …');
    final argv = deployer.runArgv(device, destDir, runCmd);
    try {
      final proc = await Process.start(
        argv.first,
        argv.sublist(1),
        mode: ProcessStartMode.inheritStdio,
      );
      return await proc.exitCode;
    } on ProcessException catch (e) {
      _logger.err('run failed on $label: ${e.message}');
      return ExitCode.software.code;
    }
  }

  /// Launch the native [embedder] from inside [bundle] on this host,
  /// inheriting stdio. Uses the manifest's `cross.run` template when set,
  /// otherwise `./${embedder} -b .`.
  Future<int> _runLocal(
    File embedder,
    Directory bundle, {
    List<String>? runTemplate,
    Map<String, String> runEnv = const {},
  }) async {
    final template = runTemplate ?? defaultRunTemplate;
    final unknowns = <String>{};
    final expanded = applyRunVars(template, {
      'embedder': p.basename(embedder.path),
      'deploy_dir': '.',
    }, unknowns: unknowns);
    if (unknowns.isNotEmpty) {
      _logger.warn(
        'run.command: unknown variable(s) '
        '${unknowns.map((v) => '\${$v}').join(', ')} '
        '(left verbatim)',
      );
    }
    _logger.info('  running ${expanded.join(' ')} in ${bundle.path} …');
    try {
      final proc = await Process.start(
        expanded.first,
        expanded.sublist(1),
        workingDirectory: bundle.path,
        environment: runEnv.isNotEmpty
            ? {...Platform.environment, ...runEnv}
            : null,
        mode: ProcessStartMode.inheritStdio,
      );
      return await proc.exitCode;
    } on ProcessException catch (e) {
      _logger.err('run failed: ${e.message}');
      return ExitCode.software.code;
    }
  }

  /// Copy [binary]'s `DT_NEEDED` shared libraries that are provided by the
  /// project's own [buildDir] (rather than the target sysroot) into [libDir],
  /// following each staged library's own `DT_NEEDED` transitively.
  ///
  /// A soname that does not resolve to a file under [buildDir] is a system /
  /// sysroot library the target's loader already provides, and is skipped. Each
  /// staged object is verified to match the target triple so a stray host-arch
  /// build cannot ride along. Returns the staged sonames and any per-lib
  /// errors.
  Future<_StagedLibs> _stageLinkedLibs({
    required File binary,
    required Directory buildDir,
    required CrossProfile profile,
    required Directory libDir,
  }) async {
    // Index every *.so* in the build tree by soname (basename); following
    // symlinks so a soname link (libfoo.so.1) resolves to its real object.
    final byName = <String, File>{};
    if (buildDir.existsSync()) {
      try {
        for (final e in buildDir.listSync(recursive: true)) {
          if (e is! File) continue;
          final base = p.basename(e.path);
          if (base.contains('.so')) byName.putIfAbsent(base, () => e);
        }
      } on FileSystemException {
        // Broken symlink or unreadable entry mid-walk: index what we can.
      }
    }

    final readelf = _readelfFor(profile);
    final staged = <String>[];
    final errors = <String>[];
    final seen = <String>{};
    final queue = <File>[binary];
    while (queue.isNotEmpty) {
      final elf = queue.removeLast();
      final r = await _runProcess(readelf, [
        '-d',
        elf.path,
      ], environment: profile.buildEnv());
      if (r.exitCode != 0) continue;
      for (final soname in parseNeededSonames(r.stdout)) {
        if (!seen.add(soname)) continue;
        final src = byName[soname];
        if (src == null) continue; // system/sysroot lib — loader handles it
        final archErr = verifyElfForTriple(src, profile.targetTriple);
        if (archErr != null) {
          errors.add('$soname: $archErr');
          continue;
        }
        libDir.createSync(recursive: true);
        final dest = File(p.join(libDir.path, soname));
        src.copySync(dest.path); // copySync follows the symlink to real content
        staged.add(soname);
        queue.add(dest); // a staged lib may pull in more in-tree libraries
      }
    }
    return _StagedLibs(staged, errors);
  }

  /// Package each successfully-built backend binary into a `.deb` under
  /// `<buildRoot>/dist`. Multiple backends get a `-<backend>` name suffix.
  Future<int> _packageDebs(
    CrossProfile profile,
    CrossTarget target,
    Directory buildRoot,
    List<CrossBuildResult> built,
    String defaultName,
    Directory manifestDir,
    String? overlayPrefix, {
    String? deployHost,
    String? appPath,
  }) async {
    final spec = target.package ?? const PackageSpec();
    final arch = debianArch(profile.targetTriple);
    final baseName = spec.name ?? defaultName;
    final outDir = Directory(p.join(buildRoot.path, 'dist'));
    // The resolver's downloaded `.deb`s sit beside the sysroot, in `debs/`.
    final debDirs = [
      Directory(p.join(p.dirname(profile.targetSysroot), 'debs')),
    ];
    final appDir = _appDir(appPath);
    final packager = DebPackager(
      readelf: _readelfFor(profile),
      runProcess: withEnv(_runProcess, profile.buildEnv()),
    );

    for (final r in built) {
      final binary = _artifactFor(r.buildDir, spec.bin);
      if (binary == null) {
        _logger.err(_noArtifact(r.backend, r.buildDir, spec.bin));
        return ExitCode.software.code;
      }
      final multi = built.length > 1 && r.backend != null;
      final name = multi ? '$baseName-${r.backend}' : baseName;
      final vars = _manifestVars(
        manifestDir: manifestDir,
        appDir: appDir,
        buildRoot: buildRoot,
        multi: multi,
        backend: r.backend,
      );
      // Extra files resolved against the manifest dir → absolute target paths.
      final ef = _extraFiles(
        spec,
        manifestDir,
        overlayPrefix: overlayPrefix,
        defines: target.defines,
        vars: vars,
      );
      // Maintainer scripts (preinst/postinst/prerm/postrm) → DEBIAN/<name>.
      final maintainerScripts = {
        for (final e in spec.scripts.entries)
          e.key: p.join(manifestDir.path, expandManifestVars(e.value, vars)),
      };

      // bundle_libs: stage the binary's in-tree .so closure into the package
      // under /usr/lib/<multiarch>/ (a default loader path, so no rpath needed).
      // Sysroot/system libs are skipped by _stageLinkedLibs and must be covered
      // by depends:.
      final extraFiles = {...ef.files};
      final extraModes = {...ef.modes};
      if (spec.bundleLibs) {
        final libStage = Directory(p.join(buildRoot.path, 'deb-libs', name));
        if (libStage.existsSync()) libStage.deleteSync(recursive: true);
        libStage.createSync(recursive: true);
        final staged = await _stageLinkedLibs(
          binary: binary,
          buildDir: Directory(r.buildDir),
          profile: profile,
          libDir: libStage,
        );
        for (final e in staged.errors) {
          _logger.warn('  bundle_libs: $e');
        }
        final mad = debianMultiarch(profile.targetTriple);
        for (final soname in staged.staged) {
          extraFiles[p.join(libStage.path, soname)] = '/usr/lib/$mad/$soname';
        }
        if (staged.staged.isNotEmpty) {
          _logger.info(
            '  bundled libs  : ${staged.staged.join(", ")} → /usr/lib/$mad',
          );
        }
      }

      final meta = DebMetadata(
        name: name,
        version: spec.version,
        architecture: arch,
        maintainer: spec.maintainer,
        description: spec.description ?? '$name (cross-built by emb for $arch)',
        section: spec.section,
        priority: spec.priority,
        dependsExtra: spec.depends,
        autoDepends: spec.autoDepends,
      );
      try {
        final out = await packager.build(
          binary: binary,
          installPath: p.join(spec.installDir, p.basename(binary.path)),
          meta: meta,
          outDir: outDir,
          sysroot: Directory(profile.targetSysroot),
          debDirs: debDirs,
          extraFiles: extraFiles,
          fileModes: extraModes,
          maintainerScripts: maintainerScripts,
        );
        _logger.info('  ${r.backend ?? ""}: packaged → ${out.path}');
        if (deployHost != null) {
          final rc = await _deployDeb(out, host: deployHost, bundleArch: arch);
          if (rc != ExitCode.success.code) return rc;
        }
      } on DebPackageException catch (e) {
        _logger.err('  ${r.backend ?? ""}: ${e.message}');
        return ExitCode.software.code;
      }
    }
    return ExitCode.success.code;
  }

  /// Package each successfully-built backend binary into an `.ipk` under
  /// `<buildRoot>/dist`, via opkg-build. Like `--deb` but for opkg/OE targets:
  /// `Depends` is explicit (`cross.package.depends`), and the opkg arch comes
  /// from `cross.package.ipk.arch` or a CPU-arch default. The shared
  /// `files:`/`scripts:` apply.
  Future<int> _packageIpks(
    CrossProfile profile,
    CrossTarget target,
    Directory buildRoot,
    List<CrossBuildResult> built,
    String defaultName,
    Directory manifestDir,
    String? overlayPrefix, {
    String? appPath,
  }) async {
    final spec = target.package ?? const PackageSpec();
    final arch = spec.ipk?.arch ?? opkgArch(profile.targetTriple);
    final baseName = spec.name ?? defaultName;
    final outDir = Directory(p.join(buildRoot.path, 'dist'));
    final appDir = _appDir(appPath);
    final packager = IpkPackager(runProcess: _runProcess);

    for (final r in built) {
      final binary = _artifactFor(r.buildDir, spec.bin);
      if (binary == null) {
        _logger.err(_noArtifact(r.backend, r.buildDir, spec.bin));
        return ExitCode.software.code;
      }
      final multi = built.length > 1 && r.backend != null;
      final name = multi ? '$baseName-${r.backend}' : baseName;
      final vars = _manifestVars(
        manifestDir: manifestDir,
        appDir: appDir,
        buildRoot: buildRoot,
        multi: multi,
        backend: r.backend,
      );
      final ef = _extraFiles(
        spec,
        manifestDir,
        overlayPrefix: overlayPrefix,
        defines: target.defines,
        vars: vars,
      );
      final maintainerScripts = {
        for (final e in spec.scripts.entries)
          e.key: p.join(manifestDir.path, expandManifestVars(e.value, vars)),
      };
      final meta = IpkMetadata(
        name: name,
        version: spec.version,
        architecture: arch,
        maintainer: spec.maintainer,
        description: spec.description ?? '$name (cross-built by emb for $arch)',
        section: spec.section,
        priority: spec.priority,
        depends: spec.depends,
      );
      try {
        final out = await packager.build(
          binary: binary,
          installPath: p.join(spec.installDir, p.basename(binary.path)),
          meta: meta,
          outDir: outDir,
          extraFiles: ef.files,
          fileModes: ef.modes,
          maintainerScripts: maintainerScripts,
        );
        _logger.info('  ${r.backend ?? ""}: packaged → ${out.path}');
      } on IpkPackageException catch (e) {
        _logger.err('  ${r.backend ?? ""}: ${e.message}');
        return ExitCode.software.code;
      }
    }
    return ExitCode.success.code;
  }

  /// Package each successfully-built backend binary into an `.rpm` under
  /// `<buildRoot>/dist`, via rpmbuild. `License` (required) and `release`/`group`
  /// come from `cross.package.rpm`; `Requires` is explicit (`depends`) plus
  /// rpm's automatic soname deps. The shared `files:`/`scripts:` apply.
  Future<int> _packageRpms(
    CrossProfile profile,
    CrossTarget target,
    Directory buildRoot,
    List<CrossBuildResult> built,
    String defaultName,
    Directory manifestDir,
    String? overlayPrefix, {
    String? appPath,
  }) async {
    final spec = target.package ?? const PackageSpec();
    final rpmSpec = spec.rpm;
    if (rpmSpec?.license == null) {
      _logger.err(
        '  --rpm needs cross.package.rpm.license (rpm refuses to build '
        'without a License tag).',
      );
      return ExitCode.usage.code;
    }
    final arch = rpmArch(profile.targetTriple);
    final baseName = spec.name ?? defaultName;
    final outDir = Directory(p.join(buildRoot.path, 'dist'));
    final appDir = _appDir(appPath);
    final packager = RpmPackager(runProcess: _runProcess);

    for (final r in built) {
      final binary = _artifactFor(r.buildDir, spec.bin);
      if (binary == null) {
        _logger.err(_noArtifact(r.backend, r.buildDir, spec.bin));
        return ExitCode.software.code;
      }
      final multi = built.length > 1 && r.backend != null;
      final name = multi ? '$baseName-${r.backend}' : baseName;
      final vars = _manifestVars(
        manifestDir: manifestDir,
        appDir: appDir,
        buildRoot: buildRoot,
        multi: multi,
        backend: r.backend,
      );
      final ef = _extraFiles(
        spec,
        manifestDir,
        overlayPrefix: overlayPrefix,
        defines: target.defines,
        vars: vars,
      );
      final scriptlets = {
        for (final e in spec.scripts.entries)
          e.key: p.join(manifestDir.path, expandManifestVars(e.value, vars)),
      };
      final meta = RpmMetadata(
        name: name,
        version: spec.version,
        architecture: arch,
        license: rpmSpec!.license!,
        summary: spec.description ?? '$name (cross-built by emb for $arch)',
        release: rpmSpec.release,
        group: rpmSpec.group,
        requires: spec.depends,
        scriptlets: scriptlets,
      );
      try {
        final out = await packager.build(
          binary: binary,
          installPath: p.join(spec.installDir, p.basename(binary.path)),
          meta: meta,
          outDir: outDir,
          extraFiles: ef.files,
          fileModes: ef.modes,
        );
        _logger.info('  ${r.backend ?? ""}: packaged → ${out.path}');
      } on RpmPackageException catch (e) {
        _logger.err('  ${r.backend ?? ""}: ${e.message}');
        return ExitCode.software.code;
      }
    }
    return ExitCode.success.code;
  }

  /// Package each successfully-built backend binary into a relocatable
  /// `.tar.gz` under `<buildRoot>/dist`. Honours the shared `files:` map;
  /// `scripts:` do not apply (nothing runs them on extraction) and are warned.
  Future<int> _packageTarballs(
    CrossProfile profile,
    CrossTarget target,
    Directory buildRoot,
    List<CrossBuildResult> built,
    String defaultName,
    Directory manifestDir,
    String? overlayPrefix, {
    String? appPath,
  }) async {
    final spec = target.package ?? const PackageSpec();
    if (spec.scripts.isNotEmpty) {
      _logger.warn(
        '  --targz: cross.package.scripts is ignored (a tarball has no '
        'installer to run maintainer scripts).',
      );
    }
    final arch = archOfTriple(profile.targetTriple);
    final baseName = spec.name ?? defaultName;
    final outDir = Directory(p.join(buildRoot.path, 'dist'));
    final appDir = _appDir(appPath);
    final packager = TarballPackager(runProcess: _runProcess);

    for (final r in built) {
      final binary = _artifactFor(r.buildDir, spec.bin);
      if (binary == null) {
        _logger.err(_noArtifact(r.backend, r.buildDir, spec.bin));
        return ExitCode.software.code;
      }
      final multi = built.length > 1 && r.backend != null;
      final name = multi ? '$baseName-${r.backend}' : baseName;
      final vars = _manifestVars(
        manifestDir: manifestDir,
        appDir: appDir,
        buildRoot: buildRoot,
        multi: multi,
        backend: r.backend,
      );
      final ef = _extraFiles(
        spec,
        manifestDir,
        overlayPrefix: overlayPrefix,
        defines: target.defines,
        vars: vars,
      );
      final meta = TarballMetadata(
        name: name,
        version: spec.version,
        architecture: arch,
      );
      try {
        final out = await packager.build(
          binary: binary,
          installPath: p.join(spec.installDir, p.basename(binary.path)),
          meta: meta,
          outDir: outDir,
          extraFiles: ef.files,
          fileModes: ef.modes,
        );
        _logger.info('  ${r.backend ?? ""}: packaged → ${out.path}');
      } on TarballPackageException catch (e) {
        _logger.err('  ${r.backend ?? ""}: ${e.message}');
        return ExitCode.software.code;
      }
    }
    return ExitCode.success.code;
  }

  /// Stage `cross.package.files` into an assembled runnable [outDir], so what
  /// `--tar` archives and `--deploy` ships carries the same payload the package
  /// formats place. They were dropped here: the runnable was the app bundle
  /// plus the embedder binary plus its linked libs, and nothing read
  /// `spec.files` —
  /// so a config file or a systemd unit declared in the manifest reached a
  /// `.deb` but never a deployed board, with no warning either way.
  ///
  /// The bundle root stands in for the target's `/`, so an absolute `to:` loses
  /// its leading separator (`/etc/app.conf` → `<runnable>/etc/app.conf`) and a
  /// relative one lands as-is. This is a layout, not an install: `--deploy`
  /// copies the bundle to the deploy directory, so these files sit under it
  /// rather than at `/etc`. Installing them at their real paths is what the
  /// package formats are for, and what the two-package model in #216 is about.
  ///
  /// A source already inside [outDir] is skipped. The documented
  /// `${runnable}/lib/libfoo.so` pattern names a file the bundle already
  /// carries, and copying it to a second path inside the same bundle only
  /// doubles what goes over the wire.
  Future<bool> _stageRunnableFiles(
    Directory outDir,
    ({Map<String, String> files, Map<String, String> modes}) ef,
  ) async {
    final files = filesNotAlreadyIn(outDir, ef.files);
    for (final dropped in ef.files.keys.where((k) => !files.containsKey(k))) {
      _logger.detail('  package.files: $dropped already in the bundle');
    }
    if (files.isEmpty) return true;
    try {
      await stageExtraFiles(
        root: outDir,
        files: files,
        fileModes: ef.modes,
        run: _runProcess,
        fail: (m) => throw RunnableBundleException(m),
      );
    } on RunnableBundleException catch (e) {
      _logger.err('  package.files: ${e.message}');
      return false;
    }
    _logger.detail(
      '  package.files: staged ${files.length} into ${outDir.path}',
    );
    return true;
  }

  /// Package an assembled runnable [bundleDir] into a single-file `.flatpak`
  /// under `<buildRoot>/dist`, via flatpak-builder. The app id comes from
  /// `cross.package.flatpak.app_id` (required); sandbox perms, runtime, and the
  /// shared `files:` map come from the same `package:` block.
  Future<int> _packageFlatpak(
    CrossProfile profile,
    CrossTarget target,
    Directory buildRoot,
    Directory bundleDir, {
    required String embedder,
    required String? backend,
    required bool multi,
    required String defaultName,
    required Directory manifestDir,
    String? overlayPrefix,
    String? appPath,
  }) async {
    final tag = backend != null ? '$backend: ' : '';
    final spec = target.package ?? const PackageSpec();
    final fp = spec.flatpak;
    if (fp?.appId == null) {
      _logger.err(
        '  $tag--flatpak needs cross.package.flatpak.app_id '
        '(reverse-DNS, e.g. com.example.App).',
      );
      return ExitCode.usage.code;
    }
    // Distinct app ids per backend so multi-backend bundles do not collide.
    final baseId = fp!.appId!;
    final appId = multi ? '$baseId.$backend' : baseId;
    final fpArch = flatpakArch(profile.targetTriple);
    // For flatpak, bundleDir IS the runnable directory already assembled by
    // _runnable, so ${runnable} maps directly to it.
    final vars = _manifestVars(
      manifestDir: manifestDir,
      appDir: _appDir(appPath),
      buildRoot: buildRoot,
      multi: multi,
      backend: backend,
    );
    final iconRel = fp.icon;
    final icon = iconRel != null
        ? File(p.join(manifestDir.path, expandManifestVars(iconRel, vars)))
        : null;
    final ef = _extraFiles(
      spec,
      manifestDir,
      overlayPrefix: overlayPrefix,
      defines: target.defines,
      vars: vars,
    );
    final entry = flatpakLauncherText(spec, defaultName);
    final meta = FlatpakMetadata(
      appId: appId,
      command: embedder,
      branch: fp.branch,
      runtime: fp.runtime,
      runtimeVersion: fp.runtimeVersion,
      sdk: fp.sdk,
      arch: fpArch,
      finishArgs: fp.finishArgs.isNotEmpty
          ? fp.finishArgs
          : FlatpakMetadata.defaultFinishArgs,
      appName: entry.name,
      comment: entry.comment,
      icon: icon,
      categories: fp.categories,
      env: fp.env,
      args: fp.args,
      libDirOnPath: fp.vendorLibs,
      // So the launcher's bundle flag matches what `--run` uses, instead of
      // `-b` written a second time inside the packager.
      runCommand: target.runCommand,
    );
    // Resolved up front so a missing runtime fails before any work, but
    // applied only to the packager's staged copy: the runnable is shared with
    // --tar, --deploy and --run.
    final plan = fp.vendorLibs
        ? await _flatpakVendorPlan(profile, meta: fp, arch: fpArch)
        : null;
    if (fp.vendorLibs && plan == null) return ExitCode.software.code;

    final outDir = Directory(p.join(buildRoot.path, 'dist'));
    final label = '${tag}Packaging flatpak ($appId)';
    final progress = _steps.start(label);
    // Vendoring runs inside build(), already under the step above, so it
    // revises that label rather than starting a second spinner. Diagnostics
    // wait until the step settles; warning over a live spinner overwrites it.
    VendorReport? report;
    try {
      final out = await FlatpakPackager(runProcess: _runProcess).build(
        bundleDir: bundleDir,
        meta: meta,
        outDir: outDir,
        // Not under outDir: that is already some 100 characters below the
        // workspace, and appstreamcli fails on a path of 256.
        contextRoot: Directory(
          p.join(resolveCacheDir(environment: _environment).path, 'tmp'),
        ),
        extraFiles: ef.files,
        fileModes: ef.modes,
        onStaged: plan == null
            ? null
            : (stagedBundle) async {
                progress.update('${tag}Vendoring libs not in the runtime');
                try {
                  report = await plan.run(
                    bundleDir: stagedBundle,
                    command: embedder,
                  );
                } finally {
                  // Restore the caller's label, succeed or throw.
                  progress.update(label);
                }
              },
      );
      progress.complete('${tag}flatpak → ${out.path}');
      return ExitCode.success.code;
    } on FlatpakPackageException catch (e) {
      progress.fail('$tag${e.message}');
      return ExitCode.software.code;
    } on FlatpakVendorException catch (e) {
      progress.fail('$tag${e.message}');
      return ExitCode.software.code;
    } finally {
      _logVendorReport(report, tag);
    }
  }

  /// Resolve what `vendor_libs` needs, or null when the runtime is not
  /// installed — without it there is nothing to subtract the closure against.
  Future<FlatpakVendorPlan?> _flatpakVendorPlan(
    CrossProfile profile, {
    required FlatpakPackageSpec meta,
    required String arch,
  }) async {
    final ref = '${meta.runtime}/$arch/${meta.runtimeVersion}';
    final loc = await _runProcess('flatpak', ['info', '--show-location', ref]);
    if (loc.exitCode != 0) {
      _logger.err(
        '  vendor_libs needs the runtime installed to know what it already '
        'provides — install it with:\n'
        '    flatpak install $ref',
      );
      return null;
    }
    // The location is the last thing printed: a runtime installed from a
    // remote that prints a note first would otherwise become part of the path.
    final where = loc.stdout
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .lastOrNull;
    if (where == null) {
      _logger.err('  flatpak info --show-location $ref printed nothing');
      return null;
    }
    final runtimeFiles = Directory(p.join(where, 'files'));
    if (!runtimeFiles.existsSync()) {
      _logger.err('  runtime tree has no files/: ${runtimeFiles.path}');
      return null;
    }

    // A missing soname is looked up in the sysroot, which holds the libraries
    // the embedder linked against. `--target local` leaves it empty, meaning
    // the host root; joining onto '' would yield cwd-relative paths.
    final sysroot = profile.targetSysroot.isEmpty ? '/' : profile.targetSysroot;
    return FlatpakVendorPlan(
      vendor: FlatpakLibVendor(
        readelf: _readelfFor(profile),
        triple: profile.targetTriple,
        runProcess: _runProcess,
        environment: profile.buildEnv(),
      ),
      runtimeFiles: runtimeFiles,
      searchPaths: [
        for (final rel in ['lib', 'lib64', 'usr/lib', 'usr/lib64'])
          Directory(p.join(sysroot, rel)),
      ].where((d) => d.existsSync()).toList(),
    );
  }

  /// Report a finished vendoring pass, once the step spinner has settled.
  void _logVendorReport(VendorReport? report, String tag) {
    if (report == null) return;
    _logger.info(
      '  ${tag}Vendored ${report.staged.length} lib(s); '
      '${report.provided.length} from the runtime',
    );
    for (final soname in report.staged) {
      _logger.detail('  vendored lib/$soname');
    }
    // Not fatal: a dlopen-only plugin has no DT_NEEDED entry either way. But
    // each is a candidate startup failure, so warn rather than --verbose.
    for (final soname in report.unresolved) {
      _logger.warn(
        '  $tag$soname: not in the runtime and not on the sysroot — the app '
        'will fail to start if it is really needed',
      );
    }
    // Same failure class one layer down: the library is present and the right
    // arch, and the loader still refuses it because a versioned symbol it
    // wants is missing. Grouped per staged lib so a glibc-too-new library
    // reports once with its versions, not once per symbol version.
    final byLib = <String, List<SymbolVersionGap>>{};
    for (final gap in report.symbolGaps) {
      byLib.putIfAbsent(gap.staged, () => []).add(gap);
    }
    for (final entry in byLib.entries) {
      final versions = entry.value.map((g) => g.version).toSet().toList()
        ..sort();
      final from = entry.value.map((g) => g.from).toSet().toList()..sort();
      _logger.warn(
        '  $tag${entry.key}: needs ${versions.join(", ")} from '
        '${from.join(", ")}, which the runtime does not provide — the app will '
        'fail to start with "version not found". Build it against the '
        'runtime, or pick a runtime version that has it',
      );
    }
  }

  /// Resolve [spec]'s `files:` against [manifestDir] into a (host source →
  /// dest) map and a (host source → octal mode) map. The mode is the entry's
  /// explicit `mode:`, else the source file's own mode (so an executable stays
  /// executable and a shared object stays 0644 without spelling it out).
  ///
  /// A source naming a directory contributes every file beneath it; see
  /// [expandPackageFiles].
  ///
  /// [vars] tokens (`${embedder_root}`, `${app_root}`, `${runnable}`) are
  /// expanded in each source key before path resolution.
  ({Map<String, String> files, Map<String, String> modes}) _extraFiles(
    PackageSpec spec,
    Directory manifestDir, {
    String? overlayPrefix,
    Map<String, String> defines = const {},
    Map<String, String> vars = const {},
  }) {
    final entries = <PackageFileEntry>[];
    for (final e in spec.files.entries) {
      // Skip a file gated on an embedder define that isn't satisfied (e.g.
      // crashpad_handler unless BUILD_CRASH_HANDLER=ON) -- its source may not
      // even exist because the gated augment that stages it was skipped.
      if (!CrossTarget.defineSatisfied(spec.fileRequires[e.key], defines)) {
        continue;
      }
      final rawKey = expandManifestVars(e.key, vars);
      // A source under `overlay/` names an augment-staged artifact (e.g.
      // `overlay/usr/bin/crashpad_handler`) and resolves against the overlay
      // prefix; everything else is manifest-relative. The overlay stages into
      // `<prefix>/usr/...`, so strip the leading `overlay/` segment.
      final String src;
      if (rawKey == 'overlay' || rawKey.startsWith('overlay/')) {
        if (overlayPrefix == null) {
          _logger.err(
            '  package.files: "${e.key}" references the augment overlay, but '
            'none was built for this target (add an augment or drop the entry)',
          );
          continue;
        }
        src = p.join(overlayPrefix, rawKey.substring('overlay/'.length));
      } else {
        src = p.join(manifestDir.path, rawKey);
      }
      entries.add((src: src, dest: e.value, mode: spec.fileModes[e.key]));
    }
    final expanded = expandPackageFiles(entries, modeOf: _octal);
    for (final w in expanded.warnings) {
      _logger.warn('  package.files: $w');
    }
    return (files: expanded.files, modes: expanded.modes);
  }

  /// Build the variable map for manifest path expansion in a given backend.
  Map<String, String> _manifestVars({
    required Directory manifestDir,
    required String? appDir,
    required Directory buildRoot,
    required bool multi,
    required String? backend,
  }) => {
    'embedder_root': p.normalize(manifestDir.path),
    'app_root': ?appDir,
    if (appDir != null)
      'runnable': p.join(
        buildRoot.path,
        multi ? 'runnable-$backend' : 'runnable',
      ),
  };

  /// Derive the app project directory from the `--app` argument, which may be
  /// a directory path or a manifest file path. Always returns an absolute path.
  static String? _appDir(String? appPath) {
    if (appPath == null) return null;
    return FileSystemEntity.typeSync(appPath) == FileSystemEntityType.file
        ? File(appPath).absolute.parent.path
        : Directory(appPath).absolute.path;
  }

  /// The file's permission bits as a 4-digit octal string (e.g. `0755`).
  String _octal(File f) =>
      '0${(f.statSync().mode & 0x1FF).toRadixString(8).padLeft(3, '0')}';

  static Future<String> _sourceFingerprint(Directory dir) =>
      sourceFingerprint(dir);

  /// The file in an embedder build directory ([buildDir]: `build`, or
  /// `build-<backend>`) that records the fingerprint of the source it was last
  /// built from.
  static File _sourceStampFile(String buildDir) =>
      File(p.join(buildDir, sourceStampName));

  static bool _sourceStampMatches(String buildDir, String fingerprint) {
    final stamp = _sourceStampFile(buildDir);
    return stamp.existsSync() && stamp.readAsStringSync().trim() == fingerprint;
  }

  /// The binary to package: [bin] resolved under [buildDir], else the one
  /// executable there. Null when there is none, or more than one and no [bin]
  /// to choose by; [_noArtifact] says which.
  File? _artifactFor(String buildDir, String? bin) =>
      findEmbedderBinary(buildDir, bin).file;

  /// Why [_artifactFor] found nothing in [buildDir], for the user.
  String _noArtifact(String? backend, String buildDir, String? bin) =>
      describeMissingEmbedder(backend: backend, buildDir: buildDir, bin: bin);

  /// Stage [CrossTarget.embedderExports] out of the embedder build and into
  /// the overlay, so a module that links one of them gets the embedder's own
  /// binary rather than a second build of the same source.
  ///
  /// Installed the way an augment is (see OverlayBuilder): `--prefix /usr`
  /// with DESTDIR pointing at the overlay, which keeps the layout identical
  /// whether a library arrived here or through an augment, and writes nothing
  /// outside the workspace. Cross stages into the sysroot for the same reason
  /// augments do -- it is what the backend build already searches.
  ///
  /// Each entry names a subdirectory of the build tree rather than a target,
  /// because `cmake --install <dir>` runs that directory's install script and
  /// nothing else. A path that is not a directory, or holds no install script,
  /// is an error: it means the manifest names something the embedder does not
  /// build, and silently exporting nothing is how a module ends up linking the
  /// copy this exists to replace.
  ///
  /// Backends build the same sources, so the first result is representative;
  /// installing from each would write the same files repeatedly.
  Future<bool> _exportFromEmbedder({
    required CrossTarget target,
    required CrossProfile profile,
    required Directory overlay,
    required List<CrossBuildResult> results,
  }) async {
    final from = results.first.buildDir;

    for (final sub in target.embedderExports) {
      final dir = Directory(p.join(from, sub));
      if (!dir.existsSync()) {
        _logger.err(
          'embedder_exports: "$sub" is not in the embedder build '
          '(${dir.path}). It names a subdirectory of the build tree, not a '
          'target.',
        );
        return false;
      }
      if (!File(p.join(dir.path, 'cmake_install.cmake')).existsSync()) {
        _logger.err(
          'embedder_exports: "$sub" has no install script, so it would '
          'export nothing. Does that directory call install()?',
        );
        return false;
      }

      final res = await _runProcess(
        'cmake',
        ['--install', dir.path, '--prefix', '/usr'],
        environment: {...profile.buildEnv(), 'DESTDIR': overlay.path},
      );
      if (res.exitCode != 0) {
        _logger.err('embedder_exports: installing "$sub" failed');
        return false;
      }
      _logger.info('  export        : $sub → ${overlay.path}/usr');
    }
    return true;
  }

  /// Build each [CrossTarget.modules] entry against the embedder's cross
  /// toolchain ([builder]) and stage its declared `.so` artifacts into
  /// [libDir]. Skips the compile step when the module source is unchanged
  /// since the last successful build (stamp file matches source fingerprint).
  /// Returns false — with an error logged — on any build failure or missing
  /// declared artifact.
  Future<bool> _buildModules(
    CrossBuilder builder,
    CrossProfile profile,
    HostInfo host,
    CrossTarget target,
    Directory manifestDir,
    Directory buildRoot,
    Directory libDir, {
    String? appDir,
  }) async {
    final moduleVars = {
      'embedder_root': p.normalize(manifestDir.path),
      'app_root': ?appDir,
    };
    for (final m in target.modules) {
      final expanded = expandManifestVars(m.path, moduleVars);
      if (appDir == null && hasUnresolvedVars(expanded)) {
        _logger.info(
          '  module ${m.name}: skipped'
          r' (path has ${app_root} — pass --app to include)',
        );
        continue;
      }
      final src = Directory(p.join(manifestDir.path, expanded));
      if (!src.existsSync()) {
        _logger.err('  module ${m.name}: source dir not found: ${src.path}');
        return false;
      }
      final buildDir = Directory(p.join(buildRoot.path, 'module-${m.name}'));
      final sw = Stopwatch()..start();

      final gen = m.build.generator;

      // Artifact dir a prior build would have produced — computed without
      // running the build so we can short-circuit when source is unchanged.
      final cachedArtifactDir = gen != null
          ? buildDir
          : Directory(
              p.join(
                buildDir.path,
                rustTriple(profile.targetTriple),
                'release',
              ),
            );

      final stampFile = File(p.join(buildDir.path, '.module-stamp'));
      final fingerprint = await _sourceFingerprint(src);
      final upToDate =
          stampFile.existsSync() &&
          stampFile.readAsStringSync().trim() == fingerprint &&
          cachedArtifactDir.existsSync();

      final Directory artifactDir;
      if (upToDate) {
        artifactDir = cachedArtifactDir;
      } else if (gen != null) {
        // cmake/meson: reuse the embedder's cross toolchain via CrossBuilder.
        final r = await builder.build(
          sourceDir: src,
          buildDir: buildDir,
          generator: gen,
          defines: m.defines,
        );
        if (!r.success) {
          _logger.err('  module ${m.name}: ${r.message ?? "build failed"}');
          return false;
        }
        artifactDir = Directory(r.buildDir);
        stampFile.writeAsStringSync(fingerprint);
      } else {
        // cargo: synthesize the cross env from the profile and run cargo.
        final dir = await _cargoModule(profile, host, m, src, buildDir);
        if (dir == null) return false;
        artifactDir = dir;
        stampFile.writeAsStringSync(fingerprint);
      }

      for (final soname in m.artifacts) {
        final staged = stageSharedLibrary(
          soname: soname,
          buildDir: artifactDir,
          libDir: libDir,
        );
        if (staged == null) {
          _logger.err(
            '  module ${m.name}: artifact "$soname" not found under '
            '${artifactDir.path}',
          );
          return false;
        }
        final archErr = verifyElfForTriple(staged, profile.targetTriple);
        if (archErr != null) {
          _logger.err('  module ${m.name}: artifact "$soname" $archErr');
          return false;
        }
      }
      _logger.info(
        upToDate
            ? '  module ${m.name}: up-to-date (cached)'
            : '  module ${m.name}: ${m.artifacts.join(", ")} '
                  '→ ${p.basename(libDir.path)}/ (${_secs(sw)})',
      );
    }
    return true;
  }

  /// Cross-compile a `build: cargo` module for the profile's Rust target and
  /// return the release dir holding its artifacts, or null (error logged) on a
  /// missing `cargo`, an uninstallable target, or a build failure.
  Future<Directory?> _cargoModule(
    CrossProfile profile,
    HostInfo host,
    ModuleSpec m,
    Directory src,
    Directory buildDir,
  ) async {
    if ((await _preflight.missingTools(['cargo'])).isNotEmpty) {
      _logger.err('  module ${m.name}: cargo not found on PATH');
      await _preflight.logInstallHint(host, ['cargo']);
      return null;
    }
    final triple = rustTriple(profile.targetTriple);
    final offline = _offlineMode != OfflineMode.off;
    // CARGO_TARGET_*_LINKER only accepts an executable path, not a command
    // with args. The Yocto GCC has no built-in sysroot
    // (--print-sysroot = /not/exist), so we generate a thin wrapper script
    // that injects --sysroot, mirroring how the SDK's CC variable carries the
    // sysroot for cmake/meson builds.
    final upperTriple = triple.replaceAll('-', '_').toUpperCase();
    String? linkerWrapper;
    if (profile.targetSysroot.isNotEmpty) {
      final script = File(p.join(buildDir.path, 'cargo-linker.sh'));
      script.parent.createSync(recursive: true);
      script.writeAsStringSync(
        '#!/bin/sh\nexec "${profile.cc}" --sysroot="${profile.targetSysroot}" "\$@"\n',
      );
      await _runProcess('chmod', ['+x', script.path]);
      linkerWrapper = script.path;
    }
    // Hermetic base: inherit the full parent environment but strip RUSTFLAGS
    // sources that sit above CARGO_TARGET_*_RUSTFLAGS in cargo's four-source
    // first-wins chain. CARGO_ENCODED_RUSTFLAGS (pos 1) and RUSTFLAGS (pos 2)
    // both block our target-scoped flags (pos 3) entirely, even when empty.
    final baseEnv = Map.of(Platform.environment)
      ..remove('RUSTFLAGS')
      ..remove('CARGO_ENCODED_RUSTFLAGS');
    final env = {
      ...baseEnv,
      // Yocto: override PATH with the SDK toolchain bin directory so the
      // linker wrapper can resolve the compiler. ARM GNU: no-op (extraEnv
      // is empty; parent PATH already carries the toolchain).
      if (profile.extraEnv['PATH'] case final String path) 'PATH': path,
      ...cargoEnv(profile, triple),
      // Linker: wrapper injects --sysroot when the sysroot is non-empty;
      // bare cc otherwise. cargoEnv does not set this key.
      'CARGO_TARGET_${upperTriple}_LINKER': linkerWrapper ?? profile.cc,
      'CARGO_TARGET_DIR': buildDir.path,
      // A fast-fail under an offline build: cargo errors immediately on a
      // needed registry/git fetch instead of hanging on a network timeout.
      if (offline) 'CARGO_NET_OFFLINE': '1',
    };
    // Offline: build against the crates vendored by `emb fetch`. A CARGO_HOME
    // holding only the vendor config redirects crates-io to the on-disk vendor
    // dir; without it, `cargo --offline` fails with its own missing crate.
    if (offline) {
      final home = CargoVendor(
        run: _runProcess,
      ).locate(moduleSrc: src, storeRoot: ensureCacheDir());
      if (home != null) env['CARGO_HOME'] = home.path;
    }
    // Best-effort: install the target's std (idempotent; no-op without rustup).
    // Skipped offline — it would reach rustup's dist server.
    if (!offline) {
      try {
        await _runProcess('rustup', ['target', 'add', triple]);
      } on ProcessException {
        // No rustup — assume the target std is present, else cargo will error.
      }
    }
    // Under --offline-strict (on a host with the capability) the build runs in
    // a network namespace, so a crate build script that tries the network is
    // denied rather than trusted to honor --offline. unshare inherits the cwd
    // and env, so CARGO_HOME/CARGO_NET_OFFLINE still reach cargo.
    final run = _offlineWrap ? netnsRunner(_runProcess) : _runProcess;
    final r = await run(
      'cargo',
      [
        'build',
        '--release',
        '--target',
        triple,
        if (offline) '--offline',
        if (m.features.isNotEmpty) ...['--features', m.features.join(',')],
      ],
      workingDirectory: src.path,
      environment: env,
      includeParentEnvironment: false,
      output: ProcessOutputMode.stream,
      label: 'cargo:${m.name}',
    );
    if (r.exitCode != 0) {
      _logger.err('  module ${m.name}: cargo build failed: ${r.stderr}');
      return null;
    }
    return Directory(p.join(buildDir.path, triple, 'release'));
  }

  /// Derive the cross `readelf` path from the profile's `gcc`.
  /// The readelf matching the profile's compiler: `<triple>-readelf` beside
  /// a cross gcc, `llvm-readelf` for clang, which reads any architecture.
  String _readelfFor(CrossProfile profile) =>
      p.basename(profile.cc).contains('clang')
      ? 'llvm-readelf'
      : profile.cc.replaceFirst(RegExp(r'gcc$'), 'readelf');

  void _report(CrossProfile p) {
    _logger
      ..info(styleBold.wrap('Cross profile (${p.providerName})'))
      ..info('  triple        : ${p.targetTriple}')
      ..info('  cc            : ${p.cc}')
      ..info('  target sysroot: ${p.targetSysroot}')
      ..info('  native sysroot: ${p.nativeSysroot ?? "-"}')
      ..info('  cmake tc file : ${p.cmakeToolchainFile ?? "(emit)"}')
      ..info('  meson cross   : ${p.mesonCrossFile ?? "(emit/none)"}')
      ..info('  cpu flags     : ${p.cFlags.join(" ")}');
  }

  /// Report the resolution plan with no download / mount / ssh side effects.
  Future<void> _plan(
    CrossProvider provider,
    CrossTarget target,
    HostInfo host,
  ) async {
    final missing = await _preflight.missingTools(provider.preflightTools);
    _logger
      ..info(styleBold.wrap('Cross plan (${provider.name})'))
      ..info('  triple        : ${target.triple ?? "(provider default)"}')
      ..info('  cpu flags     : ${target.cpuFlags.join(" ")}')
      ..info('  host          : ${host.os.name}/${host.machineArch}')
      ..info(
        '  preflight     : '
        '${missing.isEmpty ? "ok" : "MISSING ${missing.join(", ")}"}',
      );
    if (missing.isNotEmpty) await _preflight.logInstallHint(host, missing);
    switch (target.provider) {
      case CrossProviderKind.armGnu:
        final tc = target.versionPolicy == ToolchainVersionPolicy.pinned
            ? (target.toolchainVersion ?? '(unset!)')
            : 'derive from sysroot codename';
        final s = target.sysroot;
        final sysroot = switch (s?.source) {
          SysrootProvenance.image => 'image  ${s?.imageUrl}',
          SysrootProvenance.device =>
            'device ${s?.deviceHost} (ssh:${s?.sshPort})',
          null => '(none configured)',
        };
        _logger
          ..info('  toolchain     : $tc')
          ..info('  sysroot       : $sysroot');
        if (host.os != HostOs.linux) {
          _logger.info('  note          : resolve needs a Linux host + root');
        }
      case CrossProviderKind.yoctoRecipe:
        final build = target.yoctoBuild;
        final present = build != null && Directory(build).existsSync();
        _logger
          ..info(
            '  recipe        : ${target.recipe} @ ${build ?? "(unset!)"} '
            '${present ? "[present]" : "[absent]"}',
          )
          ..info('  machine tuple : ${target.machineTuple ?? "(unset!)"}');
      case CrossProviderKind.yoctoSdk:
        final loc = target.sdkEnvSetup ?? target.sdkPath ?? target.sdkUrl;
        final isUrl =
            target.sdkUrl != null &&
            target.sdkPath == null &&
            target.sdkEnvSetup == null;
        final present = target.sdkEnvSetup != null
            ? File(target.sdkEnvSetup!).existsSync()
            : target.sdkPath != null && Directory(target.sdkPath!).existsSync();
        final state = isUrl
            ? '[download]'
            : (present ? '[present]' : '[absent]');
        _logger.info('  sdk           : ${loc ?? "(none!)"} $state');
      case CrossProviderKind.flatpakSdk:
        if (provider case final FlatpakSdkCrossProvider f) {
          final from = f.repoSource == null
              ? 'located by flatpak info'
              : 'from ${f.repoSource}';
          _logger.info('  sdk           : ${f.sdkRef} ($from)');
        }
    }
    if (target.augment.isNotEmpty) {
      _logger.info(
        '  augment       : ${target.augment.map((a) => a.pkg).join(", ")}',
      );
    }
    if (target.backends.isNotEmpty) {
      _logger.info(
        '  backends      : ${target.backends.keys.join(", ")} '
        '(${target.generator.name})',
      );
    }
    if (target.launcher != Launcher.none) {
      final exe = target.launcher.exe!;
      final found = (await _preflight.missingTools([exe])).isEmpty;
      _logger.info('  launcher      : $exe${found ? "" : " (not found)"}');
    }
  }

  /// The dry-run plan as a JSON-serializable map — the same facts [_plan]
  /// renders as text, for `--json`.
  Future<Map<String, Object?>> _planData(
    CrossProvider provider,
    CrossTarget target,
    HostInfo host, {
    required bool isNative,
  }) async {
    if (isNative) {
      return {
        'native': true,
        'arch': host.machineArch,
        'backends': target.backends.keys.toList(),
        'generator': target.generator.name,
      };
    }
    final missing = await _preflight.missingTools(provider.preflightTools);
    final data = <String, Object?>{
      'provider': provider.name,
      'triple': target.triple,
      'cpuFlags': target.cpuFlags,
      'host': {'os': host.os.name, 'arch': host.machineArch},
      'preflight': {'ok': missing.isEmpty, 'missing': missing},
    };
    switch (target.provider) {
      case CrossProviderKind.armGnu:
        data['toolchain'] =
            target.versionPolicy == ToolchainVersionPolicy.pinned
            ? target.toolchainVersion
            : 'derive-from-sysroot';
        final s = target.sysroot;
        data['sysroot'] = switch (s?.source) {
          SysrootProvenance.image => {
            'source': 'image',
            'imageUrl': s?.imageUrl,
          },
          SysrootProvenance.device => {
            'source': 'device',
            'host': s?.deviceHost,
            'sshPort': s?.sshPort,
          },
          null => null,
        };
      case CrossProviderKind.yoctoRecipe:
        final build = target.yoctoBuild;
        data['recipe'] = target.recipe;
        data['build'] = build;
        data['buildPresent'] = build != null && Directory(build).existsSync();
        data['machineTuple'] = target.machineTuple;
      case CrossProviderKind.yoctoSdk:
        final isUrl =
            target.sdkUrl != null &&
            target.sdkPath == null &&
            target.sdkEnvSetup == null;
        final present = target.sdkEnvSetup != null
            ? File(target.sdkEnvSetup!).existsSync()
            : target.sdkPath != null && Directory(target.sdkPath!).existsSync();
        data['sdk'] = target.sdkEnvSetup ?? target.sdkPath ?? target.sdkUrl;
        data['sdkState'] = isUrl
            ? 'download'
            : (present ? 'present' : 'absent');
      case CrossProviderKind.flatpakSdk:
        if (provider case final FlatpakSdkCrossProvider f) {
          data['sdk'] = f.sdkRef;
          data['sdkRepo'] = f.repoSource;
        }
    }
    if (target.augment.isNotEmpty) {
      data['augment'] = target.augment.map((a) => a.pkg).toList();
    }
    if (target.backends.isNotEmpty) {
      data['backends'] = target.backends.keys.toList();
      data['generator'] = target.generator.name;
    }
    if (target.launcher != Launcher.none) {
      final exe = target.launcher.exe!;
      data['launcher'] = {
        'name': exe,
        'found': (await _preflight.missingTools([exe])).isEmpty,
      };
    }
    return data;
  }

  /// A stopwatch rendered as `X.Ys`, for the per-phase build timings.
  static String _secs(Stopwatch sw) =>
      '${(sw.elapsedMilliseconds / 1000).toStringAsFixed(1)}s';

  /// Emit a Dockerfile + .dockerignore that bake the resolved arm-gnu toolchain
  /// + sysroot into an OCI image (build context = the platform dir). Other
  /// providers don't lay out a self-contained dir to bake.
  int _emitDockerfile(CrossProfile profile, CrossTarget target) {
    if (!_canBakeImage(profile)) return ExitCode.usage.code;
    final (ctx, imageTag) = _writeImageBuildContext(profile, target);

    final tag = 'emb-cross-${profile.targetTriple}:$imageTag';
    _logger
      ..info('Wrote ${p.join(ctx.path, "Dockerfile")}')
      ..info('Build:  docker build -t $tag ${ctx.path}')
      ..info(
        'Use:    container: $tag  →  emb cross <manifest> --target '
        '<name> --build -w ${ToolchainImage.workspace}',
      );
    return ExitCode.success.code;
  }

  /// Guard: only arm-gnu lays out a self-contained platform dir (toolchain/ +
  /// sysroot/) that can be baked into an image.
  bool _canBakeImage(CrossProfile profile) {
    if (profile.providerName == 'arm-gnu') return true;
    _logger.err(
      'Toolchain images support the arm-gnu provider only '
      '(got ${profile.providerName}).',
    );
    return false;
  }

  /// Write `Dockerfile` + `.dockerignore` into the platform dir (the build
  /// context, sysroot's parent `cross-<triple>-<key>/`) and return it with the
  /// resolved sysroot key.
  (Directory, String) _writeImageBuildContext(
    CrossProfile profile,
    CrossTarget target,
  ) {
    final ctx = Directory(p.dirname(profile.targetSysroot));
    final key = sysrootKey(target);
    final dockerfile = ToolchainImage.dockerfile(
      triple: profile.targetTriple,
      sysrootKey: key,
      toolchainVersion: target.toolchainVersion,
      hostDevPackages: target.hostDevPackages,
    );
    final dockerignore = ToolchainImage.dockerignore();
    File(p.join(ctx.path, 'Dockerfile')).writeAsStringSync(dockerfile);
    File(p.join(ctx.path, '.dockerignore')).writeAsStringSync(dockerignore);
    // Content-address the image tag by the sysroot AND the baked toolset, so an
    // emitter/toolset change yields a new tag (publish re-builds instead of
    // serving a stale image). The baked paths stay keyed by sysrootKey, so a
    // consume build still hits cache.
    final imageTag = ToolchainImage.tagFor(key, dockerfile, dockerignore);
    return (ctx, imageTag);
  }

  /// Emit, then build + push the toolchain image to a registry. Registry-
  /// agnostic: the [image] prefix is free-form, auth is left to a prior
  /// `<tool> login`, and the existence probe is a plain `manifest inspect`.
  Future<int> _publishImage(
    CrossProfile profile,
    CrossTarget target, {
    required String? image,
    required List<String> tags,
    required bool force,
    required bool push,
    required String? toolOverride,
  }) async {
    if (!_canBakeImage(profile)) return ExitCode.usage.code;
    // --image presence is validated early in run(), before resolve.
    final imagePrefix = image!;

    final tool = await _resolveContainerTool(toolOverride);
    if (tool == null) {
      _logger.err(
        'No container tool found (looked for docker, podman). '
        'Install one or pass --container-tool.',
      );
      return ExitCode.unavailable.code;
    }

    final (ctx, imageTag) = _writeImageBuildContext(profile, target);
    final plan = ImagePublishPlan(
      tool: tool,
      contextDir: ctx.path,
      imagePrefix: imagePrefix,
      // Always publish (and skip-check) the content-addressed image tag
      // (sysroot + toolset) as the primary tag, so a changed manifest or
      // toolset is never masked by a moving alias; --tag values are pushed as
      // additional aliases on top.
      tags: [imageTag, ...tags.where((t) => t != imageTag)],
      push: push,
    );

    // skip-on-exists is handled before the resolve (see _publishedAlready); by
    // the time we are here the image is absent (or --force/--no-push), so build.

    if (!await _runStep('build', plan.build())) return ExitCode.software.code;
    for (final cmd in plan.pushes()) {
      if (!await _runStep('push', cmd)) return ExitCode.software.code;
    }

    _logger
      ..info(push ? 'Published ${plan.refs().join(", ")}' : 'Built (no push)')
      ..info(
        'Use:    container: ${plan.primaryRef}  →  emb cross <manifest> '
        '--target <name> --build -w ${ToolchainImage.workspace}',
      );
    return ExitCode.success.code;
  }

  /// First of [override], `docker`, `podman` that responds to `--version`.
  Future<String?> _resolveContainerTool(String? override) async {
    for (final tool in [?override, 'docker', 'podman']) {
      if (await _hasExecutable(tool)) return tool;
    }
    return null;
  }

  /// Whether [exe] is on PATH (responds to `--version`).
  Future<bool> _hasExecutable(String exe) async {
    try {
      final r = await _runProcess(exe, ['--version']);
      return r.exitCode == 0;
    } on ProcessException {
      return false;
    }
  }

  /// Whether the content-addressed toolchain image for [target] is already
  /// published — computed from the manifest alone (sysroot key + toolset hash),
  /// so `--publish` can skip the toolchain/sysroot resolve entirely. The tag
  /// matches the one [_writeImageBuildContext] would emit post-resolve.
  Future<bool> _publishedAlready(
    CrossTarget target, {
    required String triple,
    required String image,
    required String? toolOverride,
    required List<String> requestedTags,
  }) async {
    final tool = await _resolveContainerTool(toolOverride);
    if (tool == null) return false; // the full path reports the tool error
    // Use the provider's resolved triple, not `target.targetTriple ?? ''`: the
    // build tags with the resolved default (aarch64-none-linux-gnu) for a
    // manifest that omits `triple`, so probing the empty-triple tag would never
    // match and the skip-on-exists fast path would be dead.
    final imageTag = ToolchainImage.imageTag(
      triple: triple,
      sysrootKey: sysrootKey(target),
      toolchainVersion: target.toolchainVersion,
      hostDevPackages: target.hostDevPackages,
    );
    final plan = ImagePublishPlan(
      tool: tool,
      contextDir: '', // unused for the existence probe
      imagePrefix: image,
      tags: [imageTag],
    );
    final skopeo = await _hasExecutable('skopeo');
    if (!await _refExists(plan, skopeoAvailable: skopeo)) {
      return false;
    }

    // The content is published. That is not sufficient: every other tag the
    // caller asked for is mutable, and skipping here is what leaves one of
    // them pointing at an older image forever -- the content tag keeps
    // matching, so the skip keeps firing, and the stale name is never
    // corrected. Anything consuming the image by that name gets the old one.
    //
    // So compare digests rather than existence. A tag that is missing, points
    // elsewhere, or cannot be read means the publish still has work to do, and
    // the full path below applies every tag.
    final wanted = await _refDigest(
      plan,
      plan.primaryRef,
      skopeoAvailable: skopeo,
    );
    for (final tag in requestedTags.where((t) => t != imageTag)) {
      final ref = '$image:$tag';
      final actual = await _refDigest(plan, ref, skopeoAvailable: skopeo);
      if (wanted == null || actual != wanted) {
        _logger.info(
          '$ref does not point at ${plan.primaryRef} — '
          'republishing to move it.',
        );
        return false;
      }
    }

    _logger.info('${plan.primaryRef} already published — skipping resolve.');
    return true;
  }

  /// The digest [ref] resolves to, or null when it cannot be read.
  ///
  /// Null is deliberately not "they differ" at the call site: it is treated as
  /// a reason to republish, because a skip that cannot verify what it is
  /// skipping is the failure this exists to prevent.
  Future<String?> _refDigest(
    ImagePublishPlan plan,
    String ref, {
    required bool skopeoAvailable,
  }) async {
    final probe = plan.digestProbe(ref, skopeoAvailable: skopeoAvailable);
    try {
      final r = await _runProcess(probe.exe, probe.args);
      if (r.exitCode != 0) return null;
      final out = (r.stdout as String?) ?? '';
      // skopeo --format prints the digest alone; `manifest inspect --verbose`
      // embeds it in JSON, so take the first sha256 either way rather than
      // parsing two shapes.
      final match = RegExp('sha256:[0-9a-f]{64}').firstMatch(out);
      return match?.group(0);
    } on ProcessException {
      return null;
    }
  }

  /// Whether the plan's primary ref already exists in the registry (the probe
  /// exits 0).
  Future<bool> _refExists(
    ImagePublishPlan plan, {
    required bool skopeoAvailable,
  }) async {
    final probe = plan.existsProbe(skopeoAvailable: skopeoAvailable);
    try {
      final r = await _runProcess(probe.exe, probe.args);
      return r.exitCode == 0;
    } on ProcessException {
      return false;
    }
  }

  /// Run one publish step. At `-v` the container tool's output streams live;
  /// otherwise it is captured and its stderr surfaced on failure.
  Future<bool> _runStep(String label, ContainerCmd cmd) async {
    _logger.info('\$ $cmd');
    final RunResult r;
    try {
      r = await _runProcess(
        cmd.exe,
        cmd.args,
        output: ProcessOutputMode.stream,
      );
    } on ProcessException catch (e) {
      _logger.err('$label failed: ${e.message}');
      return false;
    }
    if (r.exitCode != 0) {
      final err = r.stderr.trim();
      final detail = err.isEmpty ? '' : ': $err';
      _logger.err('$label failed (exit ${r.exitCode})$detail');
      return false;
    }
    return true;
  }

  /// Resolve [CrossTarget.launcher] to a compiler-launcher executable, or null.
  ///
  /// Warns and disables (never fails a build) when the tool is absent on
  /// `PATH`. sccache is applied to CMake only; with a Meson generator it warns
  /// that it has no effect there.
  Future<String?> _resolveLauncher(CrossTarget target) async {
    final exe = target.launcher.exe;
    if (exe == null) return null;
    if ((await _preflight.missingTools([exe])).isNotEmpty) {
      _logger.warn('launcher $exe not found on PATH; building without it');
      return null;
    }
    if (target.launcher == Launcher.sccache &&
        target.generator == CrossGenerator.meson) {
      _logger.warn(
        'launcher sccache applies to CMake only; the Meson build will not '
        'use it',
      );
    }
    return exe;
  }
}

/// Outcome of [CrossCommand._buildEmbedder]: everything downstream (`_build`,
/// `_runnable`, packaging) needs to continue after the embedder build.
class _EmbedderResult {
  const _EmbedderResult({
    required this.results,
    required this.buildRoot,
    required this.builder,
    required this.stageDir,
    this.overlayPaths,
  });

  final List<CrossBuildResult> results;
  final Directory buildRoot;
  final CrossBuilder builder;

  /// Where a staged dependency goes for this build: the overlay for a native
  /// build, the sysroot for a cross one. The same place an augment lands, and
  /// where [CrossTarget.embedderExports] puts the embedder's own libraries.
  final Directory stageDir;

  final OverlayPaths? overlayPaths;
}

/// Result of staging an embedder's project-built `DT_NEEDED` libraries into a
/// runnable bundle: the staged sonames and any per-library errors (e.g. an
/// arch mismatch), collected so the caller can fail the build with all of them.
class _StagedLibs {
  const _StagedLibs(this.staged, this.errors);
  final List<String> staged;
  final List<String> errors;
}
