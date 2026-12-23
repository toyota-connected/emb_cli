import 'dart:io';

import 'package:emb_cli/src/aot/aot_builder.dart';
import 'package:emb_cli/src/bundle/bundle_builder.dart';
import 'package:emb_cli/src/engine/engine_artifacts.dart';
import 'package:emb_cli/src/workspace/workspace.dart';
import 'package:path/path.dart' as p;

/// Build (optionally) + ensure engine + assemble one (arch, mode) bundle.
///
/// Shared by `emb bundle` and `emb build` so both behave identically:
///  * when [build], compile the app — `flutter build bundle --debug` (JIT) for
///    debug, or AOT (`gen_snapshot` → `libapp.so`) for profile/release;
///    [obfuscate] and [strip] are passed straight to [AotBuilder.build];
///  * **implicitly fetch the engine SDK** for (mode, arch) when it isn't
///    already staged (keyed by the SDK's engine commit), so you don't have to
///    run `emb engine` first;
///  * assemble the ivi-homescreen bundle into [outputDir].
Future<BundleResult> buildAndAssemble({
  required Workspace workspace,
  required AotBuilder aot,
  required BundleBuilder bundle,
  required String appPath,
  required String arch,
  required String mode,
  required String outputDir,
  required bool build,
  EngineArtifacts? engine,
  bool? obfuscate,
  bool strip = true,
  void Function(String step)? onStep,
}) async {
  // 1. Ensure the engine SDK for (mode, arch) is staged FIRST — it provides
  //    both the gen_snapshot the AOT step needs and the icudtl/engine the
  //    assembly needs. Fetch when the staged bundle is missing.
  if (engine != null) {
    final engineDir = bundle.engineBundleDir(mode, arch).path;
    final icu = File(p.join(engineDir, 'data', 'icudtl.dat'));
    final commit = workspace.engineCommit();
    // A staged bundle is current only when it came from the engine commit this
    // build resolves. Testing that the files merely exist lets a bundle staged
    // for an earlier commit survive an engine bump, while the engine SDK next
    // to it — and so gen_snapshot — moves on; the AOT snapshot and the engine
    // then disagree at launch rather than at build time.
    final stamp = File(p.join(engineDir, EngineArtifacts.bundleStampName));
    final want = commit == null
        ? null
        : EngineArtifacts.engineKey(mode, arch, commit);
    final have = stamp.existsSync() ? stamp.readAsStringSync().trim() : '';
    if (commit != null && (!icu.existsSync() || have != want)) {
      final token = EngineArtifacts.engineArch(arch);
      onStep?.call('fetching engine ($mode/$token)');
      final r = await engine.fetch(runtime: mode, arch: token, commit: commit);
      // An engine staged by hand (a local build) still serves when there is
      // no prebuilt to fetch. With nothing staged the build cannot go on,
      // and the fetch knows why.
      if (!r.ok && !icu.existsSync()) {
        return BundleResult(
          success: false,
          message: r.message ?? 'engine ($mode/$token) could not be fetched',
        );
      }
    }
  }

  // 2. Compile the app.
  if (build) {
    if (mode == 'debug') {
      onStep?.call('flutter build bundle --debug');
      if (!await aot.buildAssets(appPath: appPath, mode: mode, arch: arch)) {
        return const BundleResult(
          success: false,
          message: 'flutter build bundle --debug failed',
        );
      }
    } else {
      onStep?.call('AOT ($mode)');
      final r = await aot.build(
        appPath: appPath,
        modes: [mode],
        arch: arch,
        obfuscate: obfuscate,
        strip: strip,
      );
      if (!r.success) {
        final failed = r.modes.firstWhere((m) => !m.success);
        return BundleResult(success: false, message: failed.message);
      }
    }
  }

  // 3. Assemble.
  onStep?.call('assembling bundle');
  return bundle.assemble(
    appPath: appPath,
    mode: mode,
    arch: arch,
    outputDir: outputDir,
  );
}

/// The workspace root that bundles are written under.
///
/// [workspace]'s own, except inside the runtime container: there the workspace
/// is the image's, and a bundle under it is gone with the container. The outer
/// emb names the host's workspace root in `EMB_HOST_WORKSPACE` and mounts it.
String bundleOutputRoot(
  Workspace workspace, {
  Map<String, String>? environment,
}) {
  final env = environment ?? Platform.environment;
  final hostRoot = env['EMB_HOST_WORKSPACE'];
  if (env.containsKey('EMB_IN_CONTAINER') &&
      hostRoot != null &&
      hostRoot.isNotEmpty) {
    return hostRoot;
  }
  return workspace.root.path;
}

/// The default bundle output directory: `<workspace>/bundle/<app>-<mode>-<token>`.
String defaultBundleOutput(
  Workspace workspace,
  String appPath,
  String mode,
  String arch, {
  Map<String, String>? environment,
}) {
  final name = p.basename(p.absolute(appPath));
  final token = EngineArtifacts.engineArch(arch);
  return p.join(
    bundleOutputRoot(workspace, environment: environment),
    'bundle',
    '$name-$mode-$token',
  );
}
