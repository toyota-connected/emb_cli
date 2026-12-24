import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:emb_cli/src/commands/bundle_command.dart';
import 'package:emb_cli/src/exec/container_launcher.dart';
import 'package:emb_cli/src/exec/container_reentry.dart';
import 'package:emb_cli/src/host/host_info.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

HostInfo _mac() => const HostInfo(
  os: HostOs.macos,
  machineArch: 'arm64',
  archAliases: <String>{},
  hostType: 'darwin',
  versionId: '14',
);

void main() {
  test('a non-linux host routes bundle through the container', () async {
    final tmp = Directory.systemTemp.createTempSync('emb-bundle-route-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final app = Directory(p.join(tmp.path, 'app'))..createSync();

    var launched = false;
    List<String>? seenArgs;
    final reentry = ContainerReentry(
      host: _mac(),
      image: 'ghcr.io/x/runtime:latest',
      launcher: ContainerLauncher(
        run: (exe, args) async {
          launched = true;
          seenArgs = args;
          return ProcessResult(0, 0, '', '');
        },
      ),
    );

    final runner = CommandRunner<int>('emb', 'test')
      ..addCommand(
        BundleCommand(
          logger: Logger(level: Level.quiet),
          host: _mac(),
          reentry: reentry,
          bundleFactory: (_) => throw StateError('must not build natively'),
          aotFactory: (_, _) => throw StateError('must not build natively'),
        ),
      );

    final code = await runner.run([
      'bundle',
      '--app-path',
      app.path,
      '-w',
      tmp.path,
      '--arch',
      'arm64',
      '--build',
    ]);

    expect(code, ExitCode.success.code);
    expect(
      launched,
      isTrue,
      reason: 'the build must be routed to the container',
    );
    // The re-entry carries the app path and the recursion guard.
    expect(
      seenArgs,
      containsAllInOrder(<String>['--app-path', app.absolute.path]),
    );
    expect(seenArgs, contains('--build'));
    expect(seenArgs!.last, '--exec-native');
    // EMB_CACHE_DIR must name a path a mount exposes, or the inner emb
    // fills a cache that dies with the container.
    final cacheDir = [
      for (var i = 0; i < seenArgs!.length - 1; i++)
        if (seenArgs![i] == '-e' &&
            seenArgs![i + 1].startsWith('EMB_CACHE_DIR='))
          seenArgs![i + 1].substring(14),
    ].single;
    expect(seenArgs, containsAllInOrder(['-v', '$cacheDir:$cacheDir']));
    // Must NOT forward -w: the container's $FLUTTER_WORKSPACE resolves the
    // Linux Flutter SDK; the host workspace would resolve macOS binaries.
    final embArgStart = seenArgs!.indexOf('emb');
    final embArgs = seenArgs!.sublist(embArgStart + 1);
    expect(embArgs, isNot(contains('-w')));
    // Neither obfuscate flag should appear when the user didn't pass one.
    expect(embArgs, isNot(contains('--obfuscate')));
    expect(embArgs, isNot(contains('--no-obfuscate')));
  });

  test(
    'container re-entry forwards --no-strip when explicitly passed',
    () async {
      final tmp = Directory.systemTemp.createTempSync('emb-bundle-flags-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final app = Directory(p.join(tmp.path, 'app'))..createSync();

      List<String>? seenArgs;
      final reentry = ContainerReentry(
        host: _mac(),
        image: 'ghcr.io/x/runtime:latest',
        launcher: ContainerLauncher(
          run: (exe, args) async {
            seenArgs = args;
            return ProcessResult(0, 0, '', '');
          },
        ),
      );

      final runner = CommandRunner<int>('emb', 'test')
        ..addCommand(
          BundleCommand(
            logger: Logger(level: Level.quiet),
            host: _mac(),
            reentry: reentry,
            bundleFactory: (_) => throw StateError('must not build natively'),
            aotFactory: (_, _) => throw StateError('must not build natively'),
          ),
        );

      final code = await runner.run([
        'bundle',
        '--app-path',
        app.path,
        '-w',
        tmp.path,
        '--arch',
        'arm64',
        '--build',
        '--no-strip',
        '--no-obfuscate',
      ]);

      expect(code, ExitCode.success.code);
      final embArgStart = seenArgs!.indexOf('emb');
      final embArgs = seenArgs!.sublist(embArgStart + 1);
      expect(embArgs, contains('--no-strip'));
      expect(embArgs, contains('--no-obfuscate'));
    },
  );

  // Only an existing directory is mounted. With the parent of --output absent
  // the inner emb wrote the bundle into the container and reported success.
  test('a routed bundle has its output parent created and mounted, and is '
      'told the host workspace', () async {
    final tmp = Directory.systemTemp.createTempSync('emb-bundle-out-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final app = Directory(p.join(tmp.path, 'app'))..createSync();
    final ws = Directory(p.join(tmp.path, 'ws'))..createSync();
    final outParent = p.join(tmp.path, 'not', 'there', 'yet');

    late List<String> seen;
    final reentry = ContainerReentry(
      host: _mac(),
      image: 'img',
      inContainer: false,
      launcher: ContainerLauncher(
        run: (exe, args) async {
          seen = args;
          return ProcessResult(0, 0, '', '');
        },
      ),
    );
    final runner = CommandRunner<int>('emb', 'test')
      ..addCommand(
        BundleCommand(
          logger: Logger(level: Level.quiet),
          host: _mac(),
          reentry: reentry,
        ),
      );

    final code = await runner.run([
      'bundle',
      '--app-path',
      app.path,
      '-w',
      ws.path,
      '--arch',
      'arm64',
      '-o',
      p.join(outParent, 'bun'),
    ]);

    expect(code, 0);
    expect(Directory(outParent).existsSync(), isTrue);
    final runtime = seen.sublist(0, seen.indexOf('img'));
    expect(runtime, containsAllInOrder(['-v', '$outParent:$outParent']));
    expect(
      runtime,
      containsAllInOrder(['-e', 'EMB_HOST_WORKSPACE=${ws.absolute.path}']),
    );
    final inner = seen.sublist(seen.indexOf('img'));
    expect(inner, containsAllInOrder(['--output', p.join(outParent, 'bun')]));
  });
}
