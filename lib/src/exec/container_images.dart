import 'package:emb_cli/src/version.dart';

/// Where the release workflow (`.github/workflows/images.yaml`) pushes the
/// two images emb routes into.
const containerRegistry = 'ghcr.io/toyota-connected';

/// The image tag that goes with emb [version].
///
/// Each image carries the emb it was built from, and the two ends have to
/// agree on how a routed run is started, so a release names the image of its
/// own version. A `-dev` version is `main` between releases and has no image
/// of its own: it takes `latest`, the last release's.
String containerImageTag([String version = packageVersion]) =>
    version.contains('-dev') ? 'latest' : version;

/// The image for engine source builds (`tool/engine/Dockerfile.builder`).
String defaultBuilderImage([String version = packageVersion]) =>
    '$containerRegistry/emb-engine-builder:${containerImageTag(version)}';

/// The image for AOT and bundles (`tool/engine/Dockerfile.runtime`).
String defaultRuntimeImage([String version = packageVersion]) =>
    '$containerRegistry/emb-engine-runtime:${containerImageTag(version)}';
