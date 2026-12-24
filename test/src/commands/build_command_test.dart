import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:emb_cli/src/commands/build_command.dart';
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
  test('a non-linux host routes `emb build` through the container', () async {
    final tmp = Directory.systemTemp.createTempSync('emb-build-route-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    // A self-describing package with a build matrix, plus its app dir.
    final pkg = Directory(p.join(tmp.path, 'my_app'))..createSync();
    File(p.join(pkg.path, 'emb.yaml')).writeAsStringSync('''
id: my_app
type: app
build:
  app_path: .
  archs: [arm64]
  modes: [release]
''');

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
        BuildCommand(
          logger: Logger(level: Level.quiet),
          host: _mac(),
          reentry: reentry,
        ),
      );

    final code = await runner.run(['build', pkg.path, '-w', tmp.path]);

    expect(code, ExitCode.success.code);
    // Re-entry carries the package dir (absolute) and the recursion guard.
    expect(seenArgs, contains(pkg.absolute.path));
    expect(seenArgs!.first, 'run'); // docker/podman argv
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
      final tmp = Directory.systemTemp.createTempSync('emb-build-flags-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final pkg = Directory(p.join(tmp.path, 'my_app'))..createSync();
      File(p.join(pkg.path, 'emb.yaml')).writeAsStringSync('''
id: my_app
type: app
build:
  app_path: .
  archs: [arm64]
  modes: [release]
''');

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
          BuildCommand(
            logger: Logger(level: Level.quiet),
            host: _mac(),
            reentry: reentry,
          ),
        );

      final code = await runner.run([
        'build',
        pkg.path,
        '-w',
        tmp.path,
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
}
