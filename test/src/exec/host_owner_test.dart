import 'dart:io';

import 'package:emb_cli/src/exec/container_launcher.dart';
import 'package:emb_cli/src/exec/host_owner.dart';
import 'package:test/test.dart';

ProcessResult _ok(String out) => ProcessResult(1, 0, out, '');

void main() {
  group('hostOwner', () {
    SyncRunner id(String uid, String gid) =>
        (exe, args) => _ok(args.single == '-u' ? '$uid\n' : '$gid\n');

    test('is uid:gid on Linux', () {
      expect(hostOwner(isLinux: true, run: id('1000', '1001')), '1000:1001');
    });

    test('is null off Linux, without asking', () {
      expect(
        hostOwner(isLinux: false, run: (_, _) => fail('must not run id')),
        isNull,
      );
    });

    test('is null for root', () {
      expect(hostOwner(isLinux: true, run: id('0', '0')), isNull);
    });

    test('is null when id fails or is missing', () {
      expect(
        hostOwner(isLinux: true, run: (_, _) => ProcessResult(1, 1, '', '')),
        isNull,
      );
      expect(
        hostOwner(
          isLinux: true,
          run: (_, _) => throw const ProcessException('id', []),
        ),
        isNull,
      );
      expect(hostOwner(isLinux: true, run: id('joel', 'x')), isNull);
    });
  });

  group('mapsRootToRoot', () {
    test('Docker Engine: the whole range, unchanged', () {
      expect(mapsRootToRoot('         0          0 4294967295\n'), isTrue);
    });

    test('rootless: root is the user outside', () {
      expect(
        mapsRootToRoot(
          '         0       1000          1\n'
          '         1     524288      65536\n',
        ),
        isFalse,
      );
    });

    test('userns-remap: root is a sub-id outside', () {
      expect(mapsRootToRoot('         0     100000      65536\n'), isFalse);
    });

    test('nothing readable', () {
      expect(mapsRootToRoot(''), isFalse);
      expect(mapsRootToRoot('garbage\n'), isFalse);
    });
  });

  group('restoreHostOwner', () {
    const identity = '0 0 4294967295\n';
    late List<List<String>> ran;
    ProcessResult record(String exe, List<String> args) {
      ran.add([exe, ...args]);
      return _ok('');
    }

    setUp(() => ran = []);

    bool restore(
      Map<String, String> env, {
      String uidMap = identity,
      bool Function(String)? exists,
    }) => restoreHostOwner(
      environment: env,
      readUidMap: () => uidMap,
      run: record,
      exists: exists ?? (_) => true,
    );

    test('gives what root owns under the mounts to the host user', () {
      expect(
        restore({hostOwnerEnv: '1000:1001', hostOwnedEnv: '/ws:/home/u/app'}),
        isTrue,
      );
      expect(ran, [
        [
          'find',
          '/ws',
          '/home/u/app',
          '-xdev',
          '-uid',
          '0',
          '-exec',
          'chown',
          '-h',
          '1000:1001',
          '{}',
          '+',
        ],
      ]);
    });

    test('does nothing when the launcher did not ask', () {
      expect(restore({}), isFalse);
      expect(restore({hostOwnerEnv: '1000:1000'}), isFalse);
      expect(restore({hostOwnedEnv: '/ws'}), isFalse);
      expect(ran, isEmpty);
    });

    test('does nothing under a rootless runtime', () {
      expect(
        restore(
          {hostOwnerEnv: '1000:1000', hostOwnedEnv: '/ws'},
          uidMap: '0 1000 1\n1 524288 65536\n',
        ),
        isFalse,
      );
      expect(ran, isEmpty);
    });

    test('refuses an owner that is not uid:gid', () {
      for (final bad in ['root', '1000', '1000:', '-R:1', '1000:1000 /etc']) {
        expect(restore({hostOwnerEnv: bad, hostOwnedEnv: '/ws'}), isFalse);
      }
      expect(ran, isEmpty);
    });

    test('skips the root directory, relative and missing paths', () {
      expect(
        restore(
          {hostOwnerEnv: '1000:1000', hostOwnedEnv: '/:rel:/gone:/ws'},
          exists: (p) => p != '/gone',
        ),
        isTrue,
      );
      expect(ran.single.sublist(1, 3), ['/ws', '-xdev']);

      ran.clear();
      expect(
        restore({hostOwnerEnv: '1000:1000', hostOwnedEnv: '/:rel'}),
        isFalse,
      );
      expect(ran, isEmpty);
    });

    test('a missing find is not an error', () {
      expect(
        restoreHostOwner(
          environment: {hostOwnerEnv: '1000:1000', hostOwnedEnv: '/ws'},
          readUidMap: () => identity,
          run: (_, _) => throw const ProcessException('find', []),
          exists: (_) => true,
        ),
        isFalse,
      );
    });
  });

  group('ContainerLauncher', () {
    Future<List<String>> argsOf({
      required String? owner,
      List<Mount> mounts = const [],
    }) async {
      late List<String> seen;
      final launcher = ContainerLauncher(
        run: (exe, args) async {
          seen = args;
          return _ok('');
        },
        interactive: false,
        tty: false,
        owner: () => owner,
      );
      await launcher.run(image: 'img', embArgs: ['bundle'], mounts: mounts);
      return seen;
    }

    test('names the host user and the writable mounts', () async {
      final args = await argsOf(
        owner: '1000:1001',
        mounts: const [
          Mount('/ws'),
          Mount(
            '/home/u/.netrc',
            containerPath: '/root/.netrc',
            readOnly: true,
          ),
          Mount('/host/cache', containerPath: '/cache'),
        ],
      );
      expect(args, containsAllInOrder(['-e', '$hostOwnerEnv=1000:1001']));
      expect(args, containsAllInOrder(['-e', '$hostOwnedEnv=/ws:/cache']));
    });

    test('says nothing when there is no host user to hand back to', () async {
      final args = await argsOf(owner: null, mounts: const [Mount('/ws')]);
      expect(args.join(' '), isNot(contains('EMB_HOST_')));
    });

    test('does not ask who the user is when nothing is writable', () async {
      late List<String> seen;
      final launcher = ContainerLauncher(
        run: (exe, args) async {
          seen = args;
          return _ok('');
        },
        interactive: false,
        tty: false,
        owner: () => fail('must not ask'),
      );
      await launcher.run(
        image: 'img',
        embArgs: ['bundle'],
        mounts: const [Mount('/ro', readOnly: true)],
      );
      expect(seen.join(' '), isNot(contains('EMB_HOST_')));
    });
  });
}
