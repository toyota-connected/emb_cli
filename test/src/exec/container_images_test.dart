import 'dart:io';

import 'package:emb_cli/src/exec/container_images.dart';
import 'package:emb_cli/src/version.dart';
import 'package:test/test.dart';

void main() {
  test('a release names the image of its own version', () {
    expect(containerImageTag('0.10.0'), '0.10.0');
    expect(
      defaultBuilderImage('0.10.0'),
      'ghcr.io/toyota-connected/emb-engine-builder:0.10.0',
    );
    expect(
      defaultRuntimeImage('1.2.3'),
      'ghcr.io/toyota-connected/emb-engine-runtime:1.2.3',
    );
  });

  test('a -dev version takes the last release', () {
    expect(containerImageTag('1.5.0-dev'), 'latest');
    expect(
      defaultRuntimeImage('1.5.0-dev'),
      'ghcr.io/toyota-connected/emb-engine-runtime:latest',
    );
  });

  test('the defaults follow this build of emb', () {
    final tag = packageVersion.contains('-dev') ? 'latest' : packageVersion;
    expect(defaultBuilderImage(), endsWith('/emb-engine-builder:$tag'));
    expect(defaultRuntimeImage(), endsWith('/emb-engine-runtime:$tag'));
  });

  // The names are written three times: here, in the workflow that pushes
  // them and in the README. A rename has to reach all three.
  test('the release workflow pushes the names emb pulls', () {
    final workflow = File('.github/workflows/images.yaml').readAsStringSync();
    expect(workflow, contains('emb-engine-builder'));
    expect(workflow, contains('emb-engine-runtime'));
    expect(workflow, contains('ghcr.io'));
    final readme = File('README.md').readAsStringSync();
    expect(readme, contains('$containerRegistry/emb-engine-builder'));
    expect(readme, contains('$containerRegistry/emb-engine-runtime'));
  });
}
