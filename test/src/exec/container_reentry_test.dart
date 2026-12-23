import 'dart:io';

import 'package:emb_cli/src/cache/cache_dir.dart';
import 'package:emb_cli/src/exec/container_launcher.dart';
import 'package:emb_cli/src/exec/container_reentry.dart';
import 'package:emb_cli/src/host/host_info.dart';
import 'package:emb_cli/src/verbosity.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

HostInfo _host(HostOs os, String arch) => HostInfo(
  os: os,
  machineArch: arch,
  archAliases: const {},
  hostType: os.name,
  versionId: '1',
);

ContainerLauncher _fakeLauncher(void Function(String, List<String>) capture) =>
    ContainerLauncher(
      run: (exe, args) async {
        capture(exe, args);
        return ProcessResult(0, 0, '', '');
      },
    );

void main() {
  test('linux x86_64 host runs native (null)', () async {
    var launched = false;
    final r = ContainerReentry(
      host: _host(HostOs.linux, 'x86_64'),
      launcher: _fakeLauncher((_, _) => launched = true),
      image: 'img',
    );
    final code = await r.maybeRun(embArgs: const ['aot'], mounts: const []);
    expect(code, isNull);
    expect(launched, isFalse);
  });

  test('macOS host routes and returns the inner exit code', () async {
    String? seenTool;
    List<String>? seenArgs;
    final r = ContainerReentry(
      host: _host(HostOs.macos, 'arm64'),
      launcher: ContainerLauncher(
        tool: 'podman',
        run: (exe, args) async {
          seenTool = exe;
          seenArgs = args;
          return ProcessResult(0, 3, '', '');
        },
      ),
      image: 'ghcr.io/x/runtime:latest',
    );
    final code = await r.maybeRun(
      embArgs: const ['bundle', '--app-path', '/w/app'],
      mounts: const [Mount('/w')],
      workdir: '/w',
    );
    expect(code, 3);
    expect(seenTool, 'podman');
    expect(seenArgs, contains('ghcr.io/x/runtime:latest'));
    expect(seenArgs!.last, '--exec-native');
  });

  // Without it the inner emb resolves its own $HOME/.cache/emb, which no
  // mount exposes: every run starts from a cold cache and what it writes is
  // discarded with the container.
  test('maybeRun forwards the host cache path as EMB_CACHE_DIR', () async {
    List<String>? seenArgs;
    final r = ContainerReentry(
      host: _host(HostOs.macos, 'arm64'),
      launcher: _fakeLauncher((_, args) => seenArgs = args),
      image: 'img',
      inContainer: false,
    );
    await r.maybeRun(embArgs: const ['aot'], mounts: const []);

    final runtime = seenArgs!.sublist(0, seenArgs!.indexOf('img'));
    expect(
      runtime,
      containsAllInOrder(['-e', 'EMB_CACHE_DIR=${resolveCacheDir().path}']),
    );
  });

  group('what the inner emb is given', () {
    Future<List<String>> runtimeArgs({String? hostWorkspace}) async {
      late List<String> seen;
      final r = ContainerReentry(
        host: _host(HostOs.macos, 'arm64'),
        launcher: _fakeLauncher((_, args) => seen = args),
        image: 'img',
        inContainer: false,
      );
      await r.maybeRun(
        embArgs: const ['bundle'],
        mounts: const [],
        hostWorkspace: hostWorkspace,
      );
      return seen.sublist(0, seen.indexOf('img'));
    }

    // The container's own pub cache goes with the container, while the app's
    // package config stays and points into it.
    test('a pub cache inside the mounted emb cache', () async {
      final cache = storePubCacheDir(resolveCacheDir()).path;
      expect(
        await runtimeArgs(),
        containsAllInOrder(['-e', 'PUB_CACHE=$cache']),
      );
      expect(p.isWithin(resolveCacheDir().path, cache), isTrue);
    });

    // Rootless podman: tar as root restores owners that are not mapped.
    test('tar told not to restore owners', () async {
      expect(
        await runtimeArgs(),
        containsAllInOrder(['-e', 'TAR_OPTIONS=--no-same-owner']),
      );
    });

    test('the host workspace, when the caller names one', () async {
      expect(
        await runtimeArgs(hostWorkspace: '/host/ws'),
        containsAllInOrder(['-e', 'EMB_HOST_WORKSPACE=/host/ws']),
      );
      expect(
        (await runtimeArgs()).where((a) => a.startsWith('EMB_HOST_WORKSPACE')),
        isEmpty,
      );
    });
  });

  test('routes says whether maybeRun would start the container', () {
    ContainerReentry on(HostOs os, String arch, {bool inContainer = false}) =>
        ContainerReentry(
          host: _host(os, arch),
          image: 'img',
          inContainer: inContainer,
        );
    expect(on(HostOs.linux, 'x86_64').routes(), isFalse);
    expect(on(HostOs.macos, 'arm64').routes(), isTrue);
    expect(on(HostOs.linux, 'aarch64').routes(), isTrue);
    expect(on(HostOs.macos, 'arm64').routes(forceNative: true), isFalse);
    expect(on(HostOs.macos, 'arm64', inContainer: true).routes(), isFalse);
  });

  test(
    'maybeRun calls onError for tool-not-found (ProcessException)',
    () async {
      String? errorMsg;
      final r = ContainerReentry(
        host: _host(HostOs.macos, 'arm64'),
        launcher: ContainerLauncher(
          run: (exe, args) async =>
              throw ProcessException(exe, args, 'No such file or directory', 2),
        ),
        image: 'img',
      );
      final code = await r.maybeRun(
        embArgs: const ['aot'],
        mounts: const [],
        onError: (msg) => errorMsg = msg,
      );
      expect(code, 127);
      expect(errorMsg, contains('Container tool not found'));
    },
  );

  test('maybeRun reports generic message for container exit 127', () async {
    String? errorMsg;
    final r = ContainerReentry(
      host: _host(HostOs.macos, 'arm64'),
      launcher: ContainerLauncher(
        run: (exe, args) async => ProcessResult(0, 127, '', ''),
      ),
      image: 'img',
    );
    final code = await r.maybeRun(
      embArgs: const ['aot'],
      mounts: const [],
      onError: (msg) => errorMsg = msg,
    );
    expect(code, 127);
    expect(errorMsg, contains('exited with code 127'));
  });

  test('maybeRun calls onError for non-zero exit', () async {
    String? errorMsg;
    final r = ContainerReentry(
      host: _host(HostOs.macos, 'arm64'),
      launcher: ContainerLauncher(
        run: (exe, args) async => ProcessResult(0, 42, '', ''),
      ),
      image: 'img',
    );
    final code = await r.maybeRun(
      embArgs: const ['aot'],
      mounts: const [],
      onError: (msg) => errorMsg = msg,
    );
    expect(code, 42);
    expect(errorMsg, contains('42'));
  });

  test('maybeRun does not call onError for exit 0', () async {
    String? errorMsg;
    final r = ContainerReentry(
      host: _host(HostOs.macos, 'arm64'),
      launcher: ContainerLauncher(
        run: (exe, args) async => ProcessResult(0, 0, '', ''),
      ),
      image: 'img',
    );
    final code = await r.maybeRun(
      embArgs: const ['aot'],
      mounts: const [],
      onError: (msg) => errorMsg = msg,
    );
    expect(code, 0);
    expect(errorMsg, isNull);
  });

  test('forceNative and inContainer short-circuit to native', () async {
    final mac = ContainerReentry(
      host: _host(HostOs.macos, 'arm64'),
      launcher: _fakeLauncher((_, _) {}),
      image: 'img',
    );
    expect(
      await mac.maybeRun(
        embArgs: const ['aot'],
        mounts: const [],
        forceNative: true,
      ),
      isNull,
    );

    final inContainer = ContainerReentry(
      host: _host(HostOs.macos, 'arm64'),
      launcher: _fakeLauncher((_, _) {}),
      image: 'img',
      inContainer: true,
    );
    expect(
      await inContainer.maybeRun(embArgs: const ['aot'], mounts: const []),
      isNull,
    );
  });

  group('containerAuthContext', () {
    late Verbosity savedVerbosity;

    setUp(() => savedVerbosity = embVerbosity);
    tearDown(() => embVerbosity = savedVerbosity);

    test('forwards GH_TOKEN as git config env vars', () {
      final auth = ContainerReentry.containerAuthContext(
        hostEnv: {'GH_TOKEN': 'ghp_secret123'},
        isMacOrWin: false,
      );
      expect(auth.env['GIT_CONFIG_COUNT'], '1');
      expect(
        auth.env['GIT_CONFIG_KEY_0'],
        'url.https://x-access-token:ghp_secret123@github.com/.insteadOf',
      );
      expect(auth.env['GIT_CONFIG_VALUE_0'], 'https://github.com/');
      expect(auth.mounts, isEmpty);
    });

    test('prefers GH_TOKEN over GITHUB_TOKEN', () {
      final auth = ContainerReentry.containerAuthContext(
        hostEnv: {'GH_TOKEN': 'preferred', 'GITHUB_TOKEN': 'fallback'},
        isMacOrWin: false,
      );
      expect(auth.env['GIT_CONFIG_KEY_0'], contains('preferred'));
    });

    test('falls back to GITHUB_TOKEN', () {
      final auth = ContainerReentry.containerAuthContext(
        hostEnv: {'GITHUB_TOKEN': 'fallback'},
        isMacOrWin: false,
      );
      expect(auth.env['GIT_CONFIG_KEY_0'], contains('fallback'));
    });

    test('omits git config when no token present', () {
      final auth = ContainerReentry.containerAuthContext(
        hostEnv: {},
        isMacOrWin: false,
      );
      expect(auth.env, isNot(contains('GIT_CONFIG_COUNT')));
    });

    test('EMB_FORWARD_TOKEN=0 suppresses git config env vars', () {
      final auth = ContainerReentry.containerAuthContext(
        hostEnv: {'GH_TOKEN': 'ghp_secret', 'EMB_FORWARD_TOKEN': '0'},
        isMacOrWin: false,
      );
      expect(auth.env, isNot(contains('GIT_CONFIG_COUNT')));
    });

    test('on Linux, omits SSH when socket does not exist', () {
      final auth = ContainerReentry.containerAuthContext(
        hostEnv: {'SSH_AUTH_SOCK': '/tmp/no-such-socket-ever'},
        isMacOrWin: false,
      );
      expect(auth.env, isNot(contains('SSH_AUTH_SOCK')));
      expect(auth.mounts, isEmpty);
    });

    test('on Linux, includes SSH mount and env when socket exists', () {
      final tmp = File(
        '${Directory.systemTemp.path}/emb-test-ssh-sock-${DateTime.now().millisecondsSinceEpoch}',
      )..writeAsStringSync('');
      addTearDown(tmp.deleteSync);

      final auth = ContainerReentry.containerAuthContext(
        hostEnv: {'SSH_AUTH_SOCK': tmp.path},
        isMacOrWin: false,
      );
      expect(auth.env['SSH_AUTH_SOCK'], tmp.path);
      expect(auth.mounts, hasLength(1));
      expect(auth.mounts.first.path, tmp.path);
      expect(auth.mounts.first.containerPath, isNull);
    });

    test('on macOS with docker, uses Docker Desktop magic socket path', () {
      final auth = ContainerReentry.containerAuthContext(
        hostEnv: {'SSH_AUTH_SOCK': '/some/mac/agent.sock'},
        isMacOrWin: true,
      );
      const magic = '/run/host-services/ssh-auth.sock';
      expect(auth.env['SSH_AUTH_SOCK'], magic);
      expect(auth.mounts, hasLength(1));
      expect(auth.mounts.first.path, magic);
      expect(auth.mounts.first.containerPath, isNull);
    });

    test('on macOS with podman, falls back to direct socket mount', () {
      final tmp = File(
        '${Directory.systemTemp.path}/emb-test-podman-ssh-${DateTime.now().millisecondsSinceEpoch}',
      )..writeAsStringSync('');
      addTearDown(tmp.deleteSync);

      final auth = ContainerReentry.containerAuthContext(
        hostEnv: {'SSH_AUTH_SOCK': tmp.path},
        isMacOrWin: true,
        tool: 'podman',
      );
      expect(auth.env['SSH_AUTH_SOCK'], tmp.path);
      expect(auth.mounts, hasLength(1));
      expect(auth.mounts.first.path, tmp.path);
      expect(auth.mounts.first.containerPath, isNull);
    });

    test('on macOS, omits SSH when SSH_AUTH_SOCK unset', () {
      final auth = ContainerReentry.containerAuthContext(
        hostEnv: {},
        isMacOrWin: true,
      );
      expect(auth.env, isNot(contains('SSH_AUTH_SOCK')));
      expect(auth.mounts, isEmpty);
    });

    test('forwards verbosity when above normal', () {
      embVerbosity = Verbosity.verbose;
      final auth = ContainerReentry.containerAuthContext(
        hostEnv: {},
        isMacOrWin: false,
      );
      expect(auth.env['EMB_VERBOSITY'], '${Verbosity.verbose.index}');
    });

    test('omits verbosity at normal level', () {
      embVerbosity = Verbosity.normal;
      final auth = ContainerReentry.containerAuthContext(
        hostEnv: {},
        isMacOrWin: false,
      );
      expect(auth.env, isNot(contains('EMB_VERBOSITY')));
    });

    test('mounts ~/.netrc read-only and skips GIT_CONFIG env vars', () {
      final tmpHome = Directory.systemTemp.createTempSync('emb-test-home-');
      addTearDown(() => tmpHome.deleteSync(recursive: true));
      File('${tmpHome.path}/.netrc').writeAsStringSync(
        'machine github.com login x-access-token password ghp_test\n',
      );

      final auth = ContainerReentry.containerAuthContext(
        hostEnv: {'HOME': tmpHome.path, 'GH_TOKEN': 'ghp_ignored'},
        isMacOrWin: false,
      );
      // .netrc mounted read-only at /root/.netrc
      final netrcMount = auth.mounts.where(
        (m) => m.containerPath == '/root/.netrc',
      );
      expect(netrcMount, hasLength(1));
      expect(netrcMount.first.path, '${tmpHome.path}/.netrc');
      expect(netrcMount.first.readOnly, isTrue);
      // GIT_CONFIG env vars suppressed
      expect(auth.env, isNot(contains('GIT_CONFIG_COUNT')));
    });

    test('falls back to GIT_CONFIG env vars when no ~/.netrc', () {
      final tmpHome = Directory.systemTemp.createTempSync('emb-test-home-');
      addTearDown(() => tmpHome.deleteSync(recursive: true));
      // No .netrc created

      final auth = ContainerReentry.containerAuthContext(
        hostEnv: {'HOME': tmpHome.path, 'GH_TOKEN': 'ghp_used'},
        isMacOrWin: false,
      );
      expect(auth.env['GIT_CONFIG_COUNT'], '1');
      expect(auth.env['GIT_CONFIG_KEY_0'], contains('ghp_used'));
      expect(
        auth.mounts.where((m) => m.containerPath == '/root/.netrc'),
        isEmpty,
      );
    });
  });

  test('mountsFor keeps existing dirs, dedups, drops nulls/missing', () {
    final tmp = Directory.systemTemp.createTempSync('emb-reentry-mounts-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final a = Directory(p.join(tmp.path, 'a'))..createSync();
    final missing = p.join(tmp.path, 'nope');
    final mounts = ContainerReentry.mountsFor([
      a.path,
      a.path, // dup
      missing, // does not exist
      null,
    ]);
    expect(mounts.map((m) => m.path), [a.absolute.path]);
  });
}
