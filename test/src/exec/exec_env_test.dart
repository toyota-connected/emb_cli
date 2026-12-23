import 'package:emb_cli/src/exec/exec_env.dart';
import 'package:emb_cli/src/host/host_info.dart';
import 'package:test/test.dart';

HostInfo _host(HostOs os, String arch) => HostInfo(
  os: os,
  machineArch: arch,
  archAliases: const {},
  hostType: os.name,
  versionId: '1',
);

void main() {
  const image = 'ghcr.io/acme/emb-engine-builder:latest';

  test('linux x86_64 host runs native', () {
    expect(
      resolveExecEnv(_host(HostOs.linux, 'x86_64'), image: image),
      isA<NativeExec>(),
    );
  });

  test('macOS host routes to the container', () {
    final env = resolveExecEnv(_host(HostOs.macos, 'arm64'), image: image);
    expect(env, isA<ContainerExec>());
    expect((env as ContainerExec).reason, contains('not linux'));
    expect(env.image, image);
  });

  test('linux non-x86_64 host routes to the container', () {
    final env = resolveExecEnv(_host(HostOs.linux, 'arm64'), image: image);
    expect(env, isA<ContainerExec>());
    expect((env as ContainerExec).reason, contains('not x86_64'));
  });

  test('inContainer guard forces native (no recursion)', () {
    expect(
      resolveExecEnv(
        _host(HostOs.macos, 'arm64'),
        image: image,
        inContainer: true,
      ),
      isA<NativeExec>(),
    );
  });

  test('forceNative overrides the routing', () {
    expect(
      resolveExecEnv(
        _host(HostOs.windows, 'x86_64'),
        image: image,
        forceNative: true,
      ),
      isA<NativeExec>(),
    );
  });

  group('EMB_FORCE_CONTAINER', () {
    final linux = _host(HostOs.linux, 'x86_64');

    test('routes a host that could run natively', () {
      final env = resolveExecEnv(
        linux,
        image: image,
        environment: const {'EMB_FORCE_CONTAINER': '1'},
      );
      expect(env, isA<ContainerExec>());
      expect((env as ContainerExec).reason, 'EMB_FORCE_CONTAINER is set');
      expect(env.image, image);
    });

    test('off when unset or set to an off value', () {
      for (final v in [null, '', '0', 'false', 'No', ' off ']) {
        expect(
          resolveExecEnv(
            linux,
            image: image,
            environment: {'EMB_FORCE_CONTAINER': ?v},
          ),
          isA<NativeExec>(),
          reason: 'value: $v',
        );
      }
    });

    // Or the inner emb would start a container of its own, without end.
    test('does not override the recursion guard or --exec-native', () {
      const on = {'EMB_FORCE_CONTAINER': '1'};
      expect(
        resolveExecEnv(linux, image: image, inContainer: true, environment: on),
        isA<NativeExec>(),
      );
      expect(
        resolveExecEnv(linux, image: image, forceNative: true, environment: on),
        isA<NativeExec>(),
      );
    });
  });

  test('envFlagIsOn', () {
    for (final v in ['1', 'true', 'YES', 'on', 'anything']) {
      expect(envFlagIsOn(v), isTrue, reason: v);
    }
    for (final v in [null, '', '0', 'FALSE', 'no', 'Off', '  ']) {
      expect(envFlagIsOn(v), isFalse, reason: '$v');
    }
  });
}
