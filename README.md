# emb — Flutter Embedder CLI

[![style: very good analysis][very_good_analysis_badge]][very_good_analysis_link]
[![License: Apache-2.0][license_badge]][license_link]

`emb` provisions a Flutter **embedded-Linux** development workspace and builds
deployable app bundles for embedders such as
[ivi-homescreen](https://github.com/meta-flutter/ivi-homescreen). It's a Dart
port of [meta-flutter/workspace-automation](https://github.com/meta-flutter/workspace-automation)
(`flutter_workspace.py` + `create_aot.py`).

The whole flow is a handful of commands:

```
deps → repos → Flutter SDK → engine → AOT → ivi-homescreen bundle
```

- **Host dependency install** in one transaction (PackageKit on Linux, Homebrew
  on macOS, WinGet on Windows), with `WhatProvides` resolution so `pkg-config`,
  `libjpeg-devel`, etc. just work.
- **Prebuilt Flutter engine** fetched from
  [meta-flutter/flutter-engine](https://github.com/meta-flutter/flutter-engine)
  releases (auto, keyed by the SDK's engine commit).
- **Cross-compile AOT** for `arm64` / `riscv64` from an `x86_64` host using the
  engine's simulator `gen_snapshot` — no qemu (the artifact is self-contained).
- **Self-describing packages**: a package declares its build in a manifest and
  `emb build <dir>` does the rest.

---

## Requirements

- **Dart SDK ≥ 3.10.1** to run/build `emb` — or none preinstalled: `bootstrap.sh`
  (Linux/macOS) or `bootstrap.ps1` (Windows) fetches the newest stable SDK (see
  [Install](#install)).
- **Python 3.6+** for the bootstrap script.
- **Linux**: PackageKit for host dependency install (dnf/apt/zypper).
- **macOS**: Homebrew for host dependency install.
- **Windows**: WinGet for host dependency install (Windows 10 1809+).
- `git` on `PATH`.
- Cross-compiling to a device arch is supported **from an x86_64 host**.

### Authorization

Installing host packages on Linux is gated by polkit. On a stock desktop the
relevant actions are `auth_admin_keep`, so a non-root `emb deps` must be
authorized before the daemon will act. By default `emb` asks the daemon to
prompt you, and on a normal desktop session that is all you need.

Where a prompt cannot be shown — no polkit agent, no logind session, or WSL
(see below) — the transaction fails immediately with a not-authorized error.
Two ways to fix that:

**Preferred: authorize the actions you need.** Keeps `emb` unprivileged, which
is the arrangement PackageKit exists to make possible.

```javascript
// /etc/polkit-1/rules.d/49-emb-packagekit.rules
//
// Scoped to three named actions on purpose. A blanket grant on
// org.freedesktop.packagekit.* would also cover repository reconfiguration
// and untrusted-package installs, which is a considerably larger grant.
polkit.addRule(function(action, subject) {
    var allowed = [
        "org.freedesktop.packagekit.package-install",
        "org.freedesktop.packagekit.package-remove",
        "org.freedesktop.packagekit.system-update"
    ];
    // "wheel" on Fedora/RHEL/Arch, "sudo" on Debian/Ubuntu.
    if (allowed.indexOf(action.id) !== -1 &&
        (subject.isInGroup("wheel") || subject.isInGroup("sudo"))) {
        return polkit.Result.YES;
    }
});
```

The rule only applies if you are actually in one of those groups. Having
passwordless `sudo` is not the same thing — it is often granted through a
`sudoers` file with no group membership at all, in which case the rule looks
installed and changes nothing. Check with `id -nG`, and add yourself with
`sudo usermod -aG wheel "$(id -un)"` (or `sudo` on Debian/Ubuntu) if needed.

`id -nG` is the right check because it reports the groups your *processes*
carry. `usermod` only edits `/etc/group`; a running session keeps the groups it
was created with, so log out and back in afterwards — or prefix a single
command with `sg wheel -c '…'` to test without doing so.

This is a persistent change to system authorization policy: it grants
unattended install, remove, and update to every local administrator, with no
authentication. Decide whether that is acceptable for your machine. Remove it
with `sudo rm /etc/polkit-1/rules.d/49-emb-packagekit.rules`.

The three actions listed are what `emb deps` and `emb setup` need. Other
PackageKit operations map to their own actions with their own policies —
check any of them with `pkaction --action-id <id> --verbose`. Notably
`system-sources-refresh` (a cache refresh) needs no authorization at all from a
login session but does without one, so a rule that works interactively can
still leave an unattended run denied.

**Escape hatch: run as root.** Works anywhere, but `emb` keeps caches and
configuration under `$HOME`, and running as root leaves root-owned files there
that you can no longer modify. Prefer the rule for anything repeated. Note that
`sudo` resets `PATH`, so an `emb` installed under `~/.local` needs an absolute
path:

```sh
sudo "$(command -v emb)" deps --config ../configs --no-interactive
```

#### CI

Two separate things, and conflating them is the usual cause of a confusing CI
failure:

- **Suppress the prompt.** Pass `--no-interactive`, or set
  `EMB_NON_INTERACTIVE=1` once at the workflow `env:` level. Nothing is
  inferred from `CI`, `GITHUB_ACTIONS` or similar — the mode must be stated.
- **Be authorized.** Non-interactive suppresses the prompt; it does not grant
  anything. Without authorization the run still fails, just faster and with a
  clearer message.

On GitHub-hosted runners the steps run as a non-root user with passwordless
sudo and no logind session, so a prompt could never be answered. Install the
rule above in a setup step — that keeps the CI path identical to the developer
path. Running the whole job under `sudo` also works, but leaves root-owned
files in the runner's home.

In containers you are usually already root and there is often no polkit daemon
— frequently no PackageKit at all. Provisioning with the distro package
manager directly (`apt-get install …`) is the right thing there, and is what
this repository's own workflows do for their build dependencies.

#### WSL

polkit cannot reliably prompt under WSL. It needs a logind session owned by
the calling user, and WSL often supplies neither — shells started by tooling
belong to no session at all, and sessions created via `sudo` are owned by root
while running your uid. In both cases an authentication agent registers and is
then never consulted, so the install fails instantly with a not-authorized
error that looks exactly like a real denial.

Install the polkit rule above. It needs no agent, no session, and no password,
and it works from any shell. To check whether a session is the problem:

```sh
loginctl show-session $(loginctl session-status | head -1 | awk '{print $1}') \
    -p User -p Service -p Class
```

A usable session reports your own uid, `Service=login`, and `Class=user`. If
the command errors, the shell has no session and can never be prompted.

### Host packages (Linux)

`emb` shells out to a handful of host tools, and its Linux host-dependency
backend (PackageKit) is a **native bridge compiled at install time**. What you
need depends on which emb features you use — install by tier.

> Downloads inside emb use Dart's own HTTPS client (**not** `curl`/`wget`), and
> `bootstrap.sh` needs only `python3` (stdlib). The Dart SDK, Flutter SDK, and
> ARM GNU toolchain are fetched by emb — they are not distro packages.

**Tier 1 — install & run emb** (`setup`, `deps`, `sync`, `flutter`, `bundle`,
`build`). Installing the package pulls in the PackageKit native bridge
(`libpackagekit_nc.so`), which compiles vendored `sdbus-cpp` — so it needs
libsystemd headers, a C/C++ toolchain, `cmake`, and `ninja`. Without them
`emb deps`/`doctor` silently can't drive PackageKit. `git` clones repos and the
Flutter SDK; the **PackageKit daemon** must be running for host-dep install.

```sh
# Ubuntu / Debian  (add the PackageKit daemon: `packagekit`)
sudo apt-get install -y git python3 build-essential cmake ninja-build \
  pkg-config libsystemd-dev packagekit
# Fedora  (PackageKit is usually already present)
sudo dnf install -y git python3 gcc gcc-c++ make cmake ninja-build \
  pkgconfig systemd-devel PackageKit
```

> Already have Dart ≥ 3.10.1? Drop `python3` (it is only for `bootstrap.sh`).
> `git-lfs` is additionally needed only for repos that carry Git-LFS assets.

**Tier 2 — cross-compile the native embedder** (`emb cross`, `arm-gnu`
provider). Adds the embedder's C/C++ build tools plus the root-free sysroot
extraction + Debian `.deb` handling chain: `sfdisk`+`debugfs` keep sysroot
extraction rootless (else it falls back to `sudo losetup`), `dpkg-deb` extracts
the sysroot's `-dev` packages, and `hwdata` is needed to rebuild the
`libdisplay-info` augment.

```sh
# Ubuntu / Debian
sudo apt-get install -y meson pkg-config libwayland-bin \
  tar xz-utils rsync unzip dpkg fdisk e2fsprogs hwdata
# Fedora
sudo dnf install -y meson pkgconf-pkg-config wayland-devel \
  tar xz rsync unzip dpkg util-linux e2fsprogs hwdata
```

> Per-app graphics/build libraries (EGL, GLES, Wayland, DRM/GBM, …) are **not**
> listed here — a package's `emb.yaml` declares them and `emb deps` installs
> them for your distro. `libwayland-bin` / `wayland-devel` here is only for the
> `wayland-scanner` codegen the embedder build itself runs.

**Tier 3 — optional feature add-ons**

| Feature | Tool(s) | Ubuntu / Debian | Fedora |
|---|---|---|---|
| Rust (`build: cargo`) modules | `cargo`, `rustc`, `rustup` | `cargo rustc` (or rustup) | `cargo rust` (or rustup) |
| `.rpm` packaging (`--rpm`) | `rpmbuild` | `rpm` | `rpm-build` |
| `.ipk` packaging (`--ipk`) | `opkg-build` | `opkg-utils` † | `opkg-utils` † |
| `.flatpak` packaging (`--flatpak`) | `flatpak`, `flatpak-builder` | `flatpak flatpak-builder` | `flatpak flatpak-builder` |
| Deploy over SSH (`--deploy` / `--run`) | `ssh`, `scp`, `rsync` | `openssh-client rsync` | `openssh-clients rsync` |
| Deploy over adb (`--deploy adb`) | `adb` | `adb` | `android-tools` |
| Toolchain images (`--dockerfile` / `--publish`) | `docker` or `podman` (+ `skopeo`) | `docker.io` or `podman` | `podman` |
| Cache OCI (`cache push` / `pull`) | `oras` | download the static binary † | download the static binary † |
| `--offline-strict` sandbox | `unshare` | `util-linux` (preinstalled) | `util-linux-core` (preinstalled) |
| Build launchers (optional) | `ccache` / `sccache` | `ccache` | `ccache` |

† Not in the default distro repos: `opkg-utils` may need EPEL or a source build;
`oras` is a standalone release binary from [oras.land](https://oras.land).

---

## Install

Quickest path — **no preinstalled Dart or Flutter needed**. The bootstrap script
fetches the newest stable Dart SDK (`--version` names another) and activates `emb`; `--shellenv` prints the
shell-specific PATH update for the current session.

### Linux / macOS

```sh
git clone https://github.com/toyota-connected/emb_cli.git && cd emb_cli
eval "$(./bootstrap.sh --shellenv)"
emb --version
```

### Windows (PowerShell)

```powershell
git clone https://github.com/toyota-connected/emb_cli.git; cd emb_cli
Invoke-Expression (.\bootstrap.ps1 --shellenv)
emb --version
```

A `bootstrap.cmd` wrapper is also provided for CMD users (does not support
`--shellenv`; manually add the printed bin directories to `PATH`).

### From an existing Dart SDK

```sh
# From the package root:
dart pub get
dart install .   # puts `emb` on PATH

emb --help
```

Make sure the `dart install` bin dir (`~/.local/state/Dart/install/bin` on
Linux, `~/Library/Application Support/Dart/install/bin` on macOS,
`%LOCALAPPDATA%\Dart\install\bin` on Windows) is on `PATH`. You can also run
without installing:

```sh
dart run bin/emb.dart <command>     # from the package root
```

> The Linux backend loads `packagekit_dart`'s native bridge
> (`libpackagekit_nc.so`). `emb` locates it automatically — from the package's
> own build, or from the `package:hooks` build-hook output under
> `.dart_tool/`. Override with `PK_NC_LIB=/path/to/libpackagekit_nc.so`.

---

## Build ivi-homescreen locally

The native C/C++ embedder builds on **this host** — no Flutter, no cross
toolchain, just host dev libraries (EGL, GLES, Wayland, DRM/GBM, libinput,
xkbcommon, …; the [`example/ivi-homescreen`](example/ivi-homescreen/emb.yaml)
manifest declares the set per distro, and
[`examples/cross/`](examples/cross/) lists the full per-backend deps). It uses
the built-in **`local`** target (host compiler + system libraries).

```sh
# 1. Install host build deps (PackageKit on Linux, brew on macOS).
emb deps --packages example --yes            # or --dry-run to preview

# 2. Build the embedder natively. `emb cross <file>` uses the file's parent as
#    the CMake source, so drop the backend-matrix manifest next to the source.
git clone https://github.com/toyota-connected/ivi-homescreen.git
cp examples/cross/all-backends.emb.yaml ivi-homescreen/
emb cross ivi-homescreen/all-backends.emb.yaml --target local --build
#   one backend only:  --backend wayland-egl
```

Each backend lands at `build-<backend>/shell/homescreen`. Validated on Fedora —
all six backends build to distinct host (x86-64) ELF binaries:

| backend | | backend | |
|---|---|---|---|
| `wayland-egl` | ✅ | `drm-kms-vulkan` | ✅ |
| `wayland-vulkan` | ✅ | `software` | ✅ |
| `drm-kms-egl` | ✅ | `headless-egl` | ✅ |

(Vulkan backends additionally need the Vulkan loader/headers; DRM backends need
libdisplay-info ≥ 0.2.0, libseat, libxcursor.) Cross-compile the same backends
for a device with `--target <board>` — see [`examples/cross/`](examples/cross/).

---

## Quick start

```sh
# 0. Check host detection + package backend
emb doctor

# 1. Provision the workspace (host deps + repos + Flutter SDK + engine)
emb setup --config ../configs --yes

# 2. Load the environment it wrote (Flutter/Dart on PATH, FLUTTER_WORKSPACE, …)
. ./setup_env.sh

# 3. Build an ivi-homescreen bundle for a Raspberry Pi (arm64), release AOT
emb bundle --app-path ./app/my_app --arch arm64 --build

# 4. Run it on the target
#    ivi-homescreen -b <workspace>/bundle/my_app-release-arm64
```

`emb setup` runs every phase; you can also run them individually
(`emb deps`, `emb sync`, `emb flutter`, `emb engine`).

---

## Workspace & path resolution

Every command that touches the workspace resolves its root **in this order**:

1. `--workspace <dir>` (explicit flag), else
2. the `$FLUTTER_WORKSPACE` environment variable, else
3. the current working directory.

```
<workspace>/                              # the resolved root
  app/                                    # cloned source repositories
  flutter/                                # Flutter SDK
  bundle/                                 # built bundles (default output)
  setup_env.sh                            # generated environment script
  .config/flutter_workspace/
    flutter-engine/<commit>/...           # downloaded + extracted engine SDKs
    flutter-engine/bundle-<mode>-<arch>/  # staged engine halves (icudtl + .so)
```

---

## Command reference

```
emb <command> [arguments]
```

### Global options

| Option | Description |
|---|---|
| `-h`, `--help` | Print usage. Works at the top level and per command (`emb <cmd> --help`). |
| `--version` | Print the CLI version. |
| `-v`, `--verbose` | Stream toolchain output live, prefixed per step (`[cmake:…]`, `[ninja:…]`). |
| `-vv` | Everything `-v` does, plus diagnostic logging (every shell command, resolved env). |
| `-q`, `--quiet` | Errors only; suppress progress and info logging. |

Verbosity may also be set with `EMB_VERBOSITY=0\|1\|2` (used when no flag is
passed). Note `--version` is long-only — `-v` now means verbose.

`--workspace` (`-w`), shown on most commands, follows the resolution order
above. `--mode`/`--arch` defaults and value sets differ **per command** — see
each entry.

---

### `emb doctor`

Report host detection (os / arch / distro), package-manager backend
availability, and — when the backend can report it (PackageKit) — the count of
available package updates (from the backend's last cache refresh; `doctor` is
read-only and doesn't refresh). Exit code is non-zero if the backend is
unavailable; the update check never fails the command. `--json` emits a
machine-readable `{schema, command, ok, data}` envelope instead of text.

It also reports whether you are **authorized** to install host packages. A
reachable backend is not the same as a usable one: `doctor`'s other checks
exercise only read-only operations, which need no authorization, so a green
backend line previously said nothing about whether `emb deps` could actually
install anything. The authorization line distinguishes *already authorized*
(a polkit rule or cached authorization covers you), *needs authentication*
(you will be prompted — or cannot be, if this shell has no login session), and
*refused by policy*. The probe never prompts, so running `doctor` cannot pop an
authentication dialog as a side effect. When `pkcheck` is absent it reports
`unknown` rather than failing. See [Authorization](#authorization).

It also reports the **board library** `extends:` resolves against: which rung
it came from, the install path, how many boards loaded, and whether the version
stamp matches this emb. An emb with no board library looks entirely healthy
until a manifest uses `extends:`, so it is worth surfacing here rather than at
the point of failure. See
[Where the board library lives](#where-the-board-library-lives).

Under `--json` that lands in `data.boards` as `source`, `installed`, `count`,
`names` (qualified `<source>/<target>`), and `versions` — one
`{version, source, skewed}` per source that carries a stamp, `skewed` true when
the stamp is not this emb's version. The sources reported are the ones
`extends:` actually resolved against, whichever rung won — so an
`EMB_BOARDS_DIR` checkout is covered, not just an installed library. `versions`
is absent when no source carries a stamp: one is written by `emb boards sync`
and by the bootstrap installer, so a hand-maintained checkout legitimately has
none.

With `--target <name>` it instead reports a cross target's **provider
preflight** — the host tools that target's provider needs (e.g. `tar`/`xz`/
`rsync` for arm-gnu), each present or missing, with an install hint — resolving
the manifest at the positional path (default: the current directory). Exit code
is non-zero when a required tool is missing.

With `--offline-probe --target <name>` it **certifies the target's
[offline build closure](#offline-builds)** is materialized: it resolves the
toolchain + sysroot from the store with the network denied, confirms each cargo
module is vendored, and (under `--strict`) that network isolation is available.
No build runs — it checks inputs only, so it stays a seconds-scale gate for CI
to run after `emb fetch`. Exit code is non-zero (with the fix, `emb fetch`) when
anything is missing.

```sh
emb doctor
emb doctor --json | jq .data.backend
emb doctor --target rpi5-bookworm examples/cross/pi5.emb.yaml
emb doctor --target rpi5-bookworm . --json | jq .data.target.preflight
emb doctor --offline-probe --target rpi5 .          # is the closure ready for an offline build?
emb doctor --offline-probe --strict --target rpi5 . --json | jq .data.offline_probe
```

---

### `emb setup`

One-shot provision: **deps → repos → Flutter SDK → engine**, then writes
`setup_env.sh`. Each phase is individually skippable.

| Option | Default | Description |
|---|---|---|
| `-c`, `--config <dir>` | `configs` | Legacy JSON config directory. |
| `-p`, `--packages <dir>` | — | Directory to discover self-describing `emb` manifests. |
| `--enable <id>` | — | Force-load the config with this `id` (overrides `load: false`). Repeatable; unmatched ids ignored. |
| `--disable <id>` | — | Skip the config with this `id` (overrides `load: true`). Repeatable; unmatched ids ignored. |
| `-w`, `--workspace <dir>` | resolution order | Workspace root. |
| `--flutter-version <ref>` | `globals.json` `flutter_version` | Flutter version/tag/branch. |
| `--arch <arch>` | host arch | Engine arch to prefetch. |
| `-m`, `--mode <mode>` | `release` | Engine runtime modes to prefetch (repeatable): `release`, `profile`, `debug`. |
| `-y`, `--yes` | off | Skip the deps confirmation prompt. |
| `--[no-]interactive` | on | Allow the system package manager to prompt for authorization during the deps step. `--no-interactive` implies `--yes`. See [Authorization](#authorization). |
| `--skip-deps` | off | Skip host dependency install. |
| `--skip-sync` | off | Skip repository sync. |
| `--skip-flutter` | off | Skip Flutter SDK install. |
| `--skip-engine` | off | Skip engine artifact fetch. |

```sh
emb setup --config ../configs --yes
emb setup --config ../configs --skip-deps --skip-sync   # SDK + engine only
emb setup --config ../configs --enable weston --disable agl-compositor
```

> **Config selection** (applies to `setup`, `deps`, and `sync`): legacy
> `--config` components apply only when their `load` flag is logically true.
> `--enable <id>` / `--disable <id>` override that per component, matched by
> `id`; ids matching nothing are ignored, and load order is preserved.

---

### `emb deps`

Coalesce host dependencies across all selected manifests, filter to what's
**missing** on this host, and install the union in **one** transaction.

| Option | Default | Description |
|---|---|---|
| `-c`, `--config <dir>` | `configs` | Legacy JSON config directory. **Repeatable.** |
| `-p`, `--packages <dir>` | — | Directory to discover self-describing `emb` manifests. **Repeatable.** |
| `--enable <id>` | — | Force-load the config with this `id` (overrides `load: false`). Repeatable; unmatched ids ignored. |
| `--disable <id>` | — | Skip the config with this `id` (overrides `load: true`). Repeatable; unmatched ids ignored. |
| `--dry-run` | off | Resolve and print the install plan without changing the system. |
| `-y`, `--yes` | off | Skip the confirmation prompt. |
| `--[no-]interactive` | on | Allow the system package manager to prompt for authorization. `--no-interactive` implies `--yes`. |

```sh
emb deps --config ../configs --dry-run          # plan only
emb deps --config ../configs --yes              # install in one transaction
emb deps --config ../configs --no-interactive   # unattended; never prompts
```

`--yes` and `--interactive` are independent. `--yes` skips **emb's own**
confirmation; `--interactive` governs whether the *system package manager* may
prompt you to authenticate. `--no-interactive` implies `--yes` because nobody
is there to answer, but the converse does not hold — `--yes` still allows an
authorization prompt.

Interactive is the default in every context. Nothing about the environment
changes it: `CI`, `GITHUB_ACTIONS` and similar variables are deliberately not
consulted, because a mode that depends on ambient state is invisible in the
command you typed.

To opt out once — for a wrapper, or a workflow-level `env:` block — set either:

| Variable | Notes |
|---|---|
| `EMB_NON_INTERACTIVE=1` | emb's own; outranks the one below |
| `NONINTERACTIVE=1` | Homebrew's convention, honored for consistency |

An explicit `--interactive` overrides both, and `EMB_NON_INTERACTIVE=0`
re-enables prompting without disturbing a `NONINTERACTIVE` that other tools
read.

`DEBIAN_FRONTEND=noninteractive` is *not* consulted. It suppresses the debconf
package-configuration prompts rather than authorization, and container images
commonly set it globally for that unrelated reason.

Non-interactive is not an authorization mechanism. It suppresses the prompt; it
does not grant anything. See [Authorization](#authorization) for how to
actually be authorized.

---

### `emb sync`

Clone/update source repositories into `<workspace>/app` (bounded concurrency).

| Option | Default | Description |
|---|---|---|
| `-c`, `--config <dir>` | `configs` | Legacy JSON config directory. **Repeatable.** |
| `-p`, `--packages <dir>` | — | Directory to discover self-describing `emb` manifests. |
| `--enable <id>` | — | Force-load the config with this `id` (overrides `load: false`). Repeatable; unmatched ids ignored. |
| `--disable <id>` | — | Skip the config with this `id` (overrides `load: true`). Repeatable; unmatched ids ignored. |
| `--repos <file>` | — | A JSON file containing a bare array of repo entries. **Repeatable.** |
| `-w`, `--workspace <dir>` | resolution order | Workspace root. |
| `-j`, `--concurrency <n>` | `4` | Maximum concurrent git operations. |

```sh
emb sync --config ../configs -j 8
```

---

### `emb flutter`

Install the Flutter SDK into `<workspace>/flutter`, then emit
`<workspace>/setup_env.sh` so `FLUTTER_WORKSPACE` (and the SDK's Flutter/Dart on
`PATH`) match the workspace just provisioned — i.e. the `-w` target.

| Option | Default | Description |
|---|---|---|
| `-w`, `--workspace <dir>` | resolution order | Workspace root. Also becomes `FLUTTER_WORKSPACE` in the emitted `setup_env.sh`. |
| `--flutter-version <ref>` | `globals.json` `flutter_version` | Version/tag/branch to check out. |
| `-c`, `--config <dir>` | `configs` | Directory to read `globals.json` from. |
| `--configure` | off | Run `flutter config` (desktop + custom devices) and `flutter doctor` after install. |

```sh
emb flutter -w /tmp/ws1 --flutter-version 3.47.7
. /tmp/ws1/setup_env.sh                   # FLUTTER_WORKSPACE=/tmp/ws1
```

---

### `emb engine`

Fetch prebuilt Flutter engine artifacts (auto fetch-else-build). Modes you don't
fetch here are auto-fetched on demand by `emb bundle`/`emb build`.

| Option | Default | Description |
|---|---|---|
| `-w`, `--workspace <dir>` | resolution order | Workspace root. |
| `--commit <sha>` | `<workspace>/flutter/bin/internal/engine.version` | Engine commit to fetch. |
| `--arch <arch>` | host arch | Engine arch token (see [Architectures](#architectures--cross-compiling)). |
| `-m`, `--mode <mode>` | `release` | Runtime modes to fetch (repeatable): `release`, `profile`, `debug`. |
| `--clean` | off | Re-stage bundles even when already present. |
| `--check` | off | Only check prebuilt availability; do not download. |

```sh
emb engine --arch arm64 --mode release --mode profile
emb engine --arch riscv64 --check       # is a prebuilt available?
```

#### Building the engine from source

When no prebuilt is published for a commit and arch, `--build-engine` builds
one and adopts it into the shared store, where `emb bundle` and `emb build`
find it.

| Option | Description |
|---|---|
| `--build-engine` | Build from source when no prebuilt is published. Fetches the source first if it is not in the store. Slow. |
| `--fetch-source` | Fetch the source for the commit into the store and stop (tens of GB). |
| `--offline` | Build from the fetched source with the network denied. `EMB_OFFLINE=1` in the environment means the same. |
| `--offline-strict` | As `--offline`, inside a network namespace; refused when that isolation is not available. |
| `--libc <glibc\|musl>`, `--sysroot-id <id>` | Target C library, and the sysroot flavor for musl. |
| `--no-verify-abi` | Skip the ABI check of the built `libflutter_engine.so`. |

```sh
emb engine --arch arm64 --fetch-source             # once, with a network
emb engine --arch arm64 --build-engine --offline   # later, without one
```

`EMB_JOBS=<n>` limits the build's parallel jobs.

#### On a host that is not Linux x86_64

The engine's compiler and `gen_snapshot` are Linux x86_64 programs. On any
other host (macOS, Windows, arm64 Linux) emb runs the work in a container and
starts itself again inside it; the workspace, the app and the emb cache are
mounted at their host paths, so results land where a native run puts them.

| Command | Image | Recipe |
|---|---|---|
| `emb engine --build-engine`, `--fetch-source` | `EMB_ENGINE_BUILDER_IMAGE` | `tool/engine/Dockerfile.builder` |
| `emb aot`, `emb bundle`, `emb build` | `EMB_RUNTIME_IMAGE` | `tool/engine/Dockerfile.runtime` |

| Variable | Default | Meaning |
|---|---|---|
| `EMB_CONTAINER_TOOL` | `docker` | The container program; `podman` works. |
| `EMB_ENGINE_BUILDER_IMAGE` | `ghcr.io/toyota-connected/emb-engine-builder:<emb version>` | Image for engine source builds. |
| `EMB_RUNTIME_IMAGE` | `ghcr.io/toyota-connected/emb-engine-runtime:<emb version>` | Image for AOT and bundles. |
| `EMB_FORCE_CONTAINER` | unset | `1` routes a Linux x86_64 host through the container too, to try the path or an image. |

`--exec-native` on any of these commands runs it on the host as it is.

Each image carries emb itself, built from this repository at `EMB_REF`, so an
image is as old as the emb it was built from. Every release pushes both,
tagged with its version and `latest`, and a released emb pulls the image of
its own version. An emb built from `main` (a `-dev` version) has no image of
its own and takes `latest`, the last release's. To build your own:

```sh
docker build -f tool/engine/Dockerfile.runtime \
  --build-arg FLUTTER_VERSION=3.50.2 -t emb-engine-runtime .
EMB_RUNTIME_IMAGE=emb-engine-runtime emb bundle --app-path ./app --arch arm64 --build
```

A bundle built through the runtime image is built with the Flutter SDK baked
into it. A published image takes the newest stable Flutter and Dart on the day
it is built, so its tag does not say which; its labels do:

```sh
docker image inspect ghcr.io/toyota-connected/emb-engine-runtime:latest \
  -f '{{index .Config.Labels "dev.emb.flutter-sdk"}}'
```

| Label | Image | Meaning |
|---|---|---|
| `dev.emb.flutter-sdk` | runtime | The Flutter SDK a bundle is built with. |
| `dev.emb.flutter-dart-sdk` | runtime | The Dart SDK inside that Flutter SDK, which compiles the app. |
| `dev.emb.dart-sdk` | both | The Dart SDK that runs emb itself. |

For another Flutter version, build the runtime image with
`--build-arg FLUTTER_VERSION=<version>`. `--build-arg DART_VERSION=<version>`
does the same for the Dart SDK that runs emb, in either recipe.

Both recipes pin `linux/amd64`. Building one moves the local
`debian:bookworm-slim` tag to that platform.

The files a run writes belong to you. With Docker Engine on Linux the
container runs as root, so before it exits emb gives what root owns in the
mounted folders (the workspace, the app, the output, the cache) back to you.
A run that is killed outright cannot; the next run through the container
makes up for it. The image has to be built from this version of emb or later.

---

### `emb aot`

Build the AOT image (`libapp.so`) for a Flutter app — the AOT primitive used by
`emb bundle --build`. **Debug is not AOT**, so only `release`/`profile` apply.

| Option | Default | Description |
|---|---|---|
| `-a`, `--app-path <dir>` | **mandatory** | Path to the Flutter application to build. |
| `-w`, `--workspace <dir>` | resolution order | Workspace root. |
| `-m`, `--mode <mode>` | `release` | Runtime modes to build (repeatable): `release`, `profile`. |
| `--arch <arch>` | host arch | Target arch for `gen_snapshot` (e.g. `arm64` for a Pi). |
| `--gen-snapshot <path>` | auto-resolved | Explicit `gen_snapshot` path (overrides resolution). |
| `--glibc-sysroot <dir>` | artifact's bundled `clang_x64/lib64` | Directory with `ld-linux` + libc to run `gen_snapshot` under. |
| `--[no-]obfuscate` | release on, profile off | Rename every identifier in the snapshot. |
| `--[no-]strip` | on | Strip the symbol table from the snapshot. |

```sh
emb aot --app-path ./app/my_app --arch arm64 --mode release --mode profile
```

#### Obfuscation and the map

`--obfuscate` renames every identifier, so a stack trace from the shipped image
is unreadable without the mapping. emb therefore always passes
`--save-obfuscation-map` alongside it, writing
`libapp.so.<mode>.obfuscation-map.json` next to the image, and prints the path.
**Keep that file with the build** — it is the only thing that can turn a crash
report from that binary back into identifiers, and it is not reproducible after
the fact. (`gen_snapshot` rejects the map flag on its own, so the two are never
separated.)

The default is on for release and off for profile. Profile exists to be
inspected — emb passes `--track-widget-creation` there so DevTools and the
widget inspector can name widgets, which obfuscating the same image undoes.

`--strip` drops the symbol table, so `perf`/`gdb` have nothing to resolve
against.

**Obfuscating without stripping is refused.** `gen_snapshot` leaves the DWARF
unobfuscated when it is not stripping, so the image would still carry the
identifiers obfuscation was asked to remove — while looking as though it did
not. Since release obfuscates by default, `--no-strip` on a release build needs
`--no-obfuscate` alongside it; the error says so. Profile takes `--no-strip`
on its own, because it does not obfuscate by default.

Both flags are available on `emb build`, `emb bundle` and `emb cross` too,
where they apply to the app's AOT image. In an `.emb` manifest, `aot_obfuscate`
and `aot_strip` set the same thing per target; a command-line flag wins over
the manifest, and the manifest wins over the per-mode default.

```yaml
cross:
  aot_obfuscate: false     # keep identifiers (this target ships debug builds)
  aot_strip: false         # and keep the symbol table for perf/gdb
```

---

### `emb bundle`

Assemble an ivi-homescreen bundle from app + engine artifacts. With `--build` it
runs `emb aot` first; the engine SDK for the `(mode, arch)` is fetched
implicitly if not already cached.

| Option | Default | Description |
|---|---|---|
| `-a`, `--app-path <dir>` | **mandatory** | Path to the Flutter application. |
| `-w`, `--workspace <dir>` | resolution order | Workspace root. |
| `-m`, `--mode <mode>` | `release` | Single mode: `debug` (JIT, no AOT), `profile`, or `release` (AOT). |
| `--arch <arch>` | host arch | Target arch (e.g. `arm64`). |
| `-o`, `--output <dir>` (alias `--out`) | `<workspace>/bundle/<app>-<mode>-<arch>` | Output bundle directory — any path. |
| `--build` | off | Run `emb aot` first to (re)build `flutter_assets` + `libapp.so`. |
| `--[no-]obfuscate` | release on, profile off | Passed to the AOT step; see [Obfuscation and the map](#obfuscation-and-the-map). |
| `--[no-]strip` | on | Passed to the AOT step. |

```sh
emb bundle --app-path ./app/my_app --arch arm64   --build                # release
emb bundle --app-path ./app/my_app --arch arm64   --build --mode debug   # JIT
emb bundle --app-path ./app/my_app --arch riscv64 --build --mode profile
emb bundle --app-path ./app/my_app --build                               # host
emb bundle --app-path ./app/my_app --arch arm64 --output /tmp/out        # custom path
```

---

### `emb build`

Build a **self-describing** package — a directory with an `emb.yaml` (or an
`emb:` key in `pubspec.yaml`) — into bundles, using the manifest's `build:`
matrix. The package directory is a **positional argument** (mandatory; omitting
it prints a usage error).

```
emb build <package-dir> [options]
```

| Option | Default | Description |
|---|---|---|
| `<package-dir>` | **mandatory (positional)** | Directory containing `emb.yaml` or a `pubspec.yaml` with an `emb:` key. |
| `-w`, `--workspace <dir>` | resolution order | Workspace root. |
| `--arch <arch>` | manifest's `archs` | Override target arch(es). **Repeatable.** |
| `-m`, `--mode <mode>` | manifest's `modes` | Override mode(s): `debug`, `profile`, `release`. **Repeatable.** |
| `--no-build` | off | Assemble from existing artifacts; skip compiling. |

```sh
emb build ./app/my_app                              # full manifest matrix
emb build ./app/my_app --arch arm64 --mode release  # override the matrix
emb build ./app/my_app --no-build                   # assemble only
```

#### Manifest (`emb.yaml`)

```yaml
id: my_app
type: app
build:
  app_path: .              # Flutter app dir, relative to this manifest (default ".")
  archs: [arm64, x86_64]   # target architectures (default: host)
  modes: [release, debug]  # default: [release]
  output: bundles          # optional output dir, relative to the workspace
deps:                      # optional host packages, by OS / distro
  linux:
    fedora: [pkg-config, freetype-devel]
    ubuntu: [pkg-config, libfreetype-dev]
  macos: [pkg-config, freetype]
  windows: [Kitware.CMake]
```

#### Host dependencies (`deps:`)

The `deps:` block declares host build packages, keyed by **OS**, then optionally
by **distro id** on Linux:

- A **list** directly under an OS (`macos: [...]`, `windows: [...]`, or
  `linux: [...]`) applies to **any** distro on that OS.
- A **map** under `linux` (`fedora: [...]`, `ubuntu: [...]`, …) selects by the
  host's distro id (from `/etc/os-release`, what `emb doctor` prints).

`emb deps` coalesces these across every selected manifest, filters to what's
**missing** on the current host, and installs the union in one transaction
(PackageKit on Linux, brew on macOS). Resolution is by package *name*, mapped to
the backend's real package via `WhatProvides`, so e.g. `pkg-config` resolves
even where the package is `pkgconf`.

A complete worked manifest (ivi-homescreen graphics deps for fedora/ubuntu/macOS)
is in [`example/ivi-homescreen/emb.yaml`](example/ivi-homescreen/emb.yaml).
Inspect the resolved/missing plan for your host without installing:

```sh
emb deps --packages example --dry-run
```

> Legacy `configs/*.json` declare deps differently — as inline
> `sudo … install` strings under `runtime.pre-requisites[arch][distro][version]`
> — from which `emb` extracts the package names. Both schemas normalize to the
> same per-host rule set.

---

### `emb cross`

Cross-compile a **native** embedder (e.g. ivi-homescreen) for an `arm64` /
`riscv64` target from an `x86_64` host, driven by the manifest's `cross:` block.
This is the C/C++ toolchain + sysroot path — distinct from the Dart AOT cross
used by `emb build` / `emb bundle`. Four providers: `arm-gnu` (a downloaded ARM
GNU toolchain plus a sysroot unpacked from a distro image or rsync'd from a
device), `yocto-recipe` (a located OE `recipe-sysroot`), `yocto-sdk` (a
`populate_sdk` install), and `flatpak-sdk` (an installed flatpak SDK, compiled
against with the host clang; see
[Building against the flatpak SDK](#building-against-the-flatpak-sdk)). The input is a **positional** project dir (with a
`.emb/` manifest directory or a top-level `emb.yaml`) or an explicit manifest
file.

```
emb cross <project-dir|manifest.yaml> [options]
```

| Option | Default | Description |
|---|---|---|
| `<project-dir\|manifest>` | **mandatory (positional)** | Project dir (a `.emb/` directory, else `emb.yaml`), or a manifest file. |
| `-w`, `--workspace <dir>` | resolution order | Workspace root. |
| `-t`, `--target <name>` | flat manifest's target, else `local` | Select a target (e.g. `rpi5`, `imx93-evk`): a `cross.targets` entry or a per-board `.emb/` file. `local`/`host` is a native build on this machine. With multiple targets, omitting `--target` defaults to `local`. |
| `--list-targets` | off | List the targets this project defines — `cross.targets` entries and `.emb/` files, grouped by family — plus the built-in `local`, then exit. |
| `--dry-run` | off | Report the resolution plan (provider, toolchain, sysroot, preflight, augment, backends) with no download / mount / ssh. |
| `--json` | off | Emit the plan as a machine-readable `{schema, command, ok, data}` envelope instead of text (implies `--dry-run`). Also on `emb doctor`. |
| `--prepare` | off | After resolving, build the `augment` libraries **and the embedder**, so a later `--build` is a no-op when nothing changed. See [Preparing ahead of a build](#preparing-ahead-of-a-build). |
| `--build` | off | Configure + build the embedder under the resolved profile, one build per `cross.backends` entry. Skipped when a prior `--prepare` already built it and the source is unchanged. |
| `--backend <name>` | all | Build only the named `cross.backends` entries. Repeatable. |
| `--deb` | off | With `--build`: package each backend binary into a root-free `.deb` (Depends auto-derived from the binary's needed libraries). |
| `--app <dir>` | — | With `--build`: also build this Flutter app for the target and assemble a **runnable bundle** (embedder + engine + flutter_assets + icudtl + libapp), runnable as `./<embedder> -b .` (or the manifest's `cross.run.command`). The app's own `.emb/` layer is merged over the target; a `--target` only that layer defines is built on the project's shared fields. |
| `-m`, `--mode <mode>` | `release` | Runtime mode for the `--app` bundle (`debug`/`profile`/`release`). |
| `--tar` | off | Also produce a `.tar.gz` of each runnable bundle. |
| `--deploy <target>` | — | With `--app`: send each runnable bundle to the board. `<user@host>` uses SSH — rsync when the target has it, else a tar-over-SSH fallback (port/opts reused from `cross.sysroot` when device-sourced). `adb` or `adb:<serial>` uses adb instead; so does any value when `cross.sysroot.transport: adb`. With `--deb`: SSH only. |
| `--deploy-dir <path>` | `ivi-homescreen` | Remote destination dir for `--deploy`. |
| `--run` | off | After `--deploy`, run the bundle on the target over its transport. Uses `cross.run.command` when set, otherwise `./<embedder> -b .`. Also runs locally (no deploy) for `--target local` builds. |
| `--clean` | off | Remove this target's build + overlay dirs (keeps the toolchain + sysroot), then exit. |
| `--clean-all` | off | Also remove the downloaded / extracted toolchain + sysroot and the apt / deb caches, then exit. |
| `--update-lock` | off | Regenerate this target's `emb.lock` entry from the resolved toolchain/sysroot (accepts an intentional URL / version change). See [Reproducible builds](#reproducible-builds-emblock). |
| `--no-verify` | off | Skip `emb.lock` verification for this resolve (don't fail on a drifted artifact sha or version). |
| `--fetch-only` | off | Resolve and materialize the toolchain + sysroot closure (and pin `emb.lock`), then stop before configuring or building — the online acquisition step. Same work as [`emb fetch`](#emb-fetch): clones a declared `cross.source` and `cross.app`, installs a pinned Flutter SDK, and for the app prefetches pub packages and fetches the engine SDK for `--mode`. `emb fetch` takes several modes at once. See [Offline builds](#offline-builds). |
| `--offline` | off | Deny all network access: reuse already-cached toolchain/sysroot inputs and fail on a miss (run `--fetch-only` online first). Cargo modules build against their vendored crates (`CARGO_HOME`/`CARGO_NET_OFFLINE`). See [Offline builds](#offline-builds). |
| `--offline-strict` | off | Like `--offline`, but also run build subprocesses inside a network namespace, and **refuse to build** when that isolation is unavailable instead of degrading to input-level denial. See [Offline builds](#offline-builds). |
| `--host-tools` | off | With `--build`: use the host's `cmake`/`meson` instead of the SDK's, for OE SDKs that pin an old one (e.g. AGL ships cmake 3.16.5). The OE env + toolchain/cross file are unchanged. Also set via `cross.host_build_tools`. |
| `--[no-]obfuscate` | release on, profile off | Applied to the `--app` AOT image; see [Obfuscation and the map](#obfuscation-and-the-map). |
| `--[no-]strip` | on | Applied to the `--app` AOT image. |
| `--install-deps` | off | Install the provider's missing preflight host tools via the host package backend (PackageKit/brew) instead of erroring. Opt-in; needs privileges. Falls back to printing the manual install command when no backend is reachable. |
| `--[no-]interactive` | on | Allow the system package manager to prompt for authorization when `--install-deps` is used. See [Authorization](#authorization). |
| `--dockerfile` | off | Resolve, then emit a `Dockerfile` + `.dockerignore` (into the platform dir) that bake the toolchain + sysroot into an OCI image so CI pulls instead of resolving. arm-gnu only; does not build. See [Toolchain images](#toolchain-images). |

`--deploy` and `--run` both work **without** `--build`, shipping the bundle a
previous build left behind — a redeploy after a failed transfer, a rerun to reproduce a crash,
or pushing one build to a second board, none of which should cost another AOT
pass. The bundle is found under this target's build root, so a manifest change
that moves that root reports nothing to deploy rather than shipping a stale
tree; `--build` first in that case. When the embedder source has changed since
the bundle was assembled it is still deployed, with a warning — it cannot see
app-side changes at all, so the warning is a hint, not a guarantee.

```sh
emb cross ./app/ivi-homescreen --dry-run      # plan only, no side effects
emb cross ./app/ivi-homescreen --build        # toolchain + sysroot + build
emb -v cross ./app/ivi-homescreen --build     # ...streaming the native build output
emb cross ./app/ivi-homescreen --build --deb  # ...and package a .deb
emb cross ./app/ivi-homescreen --clean        # drop build dirs (keep toolchain)
emb cross ./app/ivi-homescreen --clean-all    # drop everything for this target
```

> **Seeing the build.** By default `--build` prints step progress only. Add the
> global `-v` (`emb -v cross …`) to **stream the native toolchain output live** —
> the cmake configure and the ninja/meson compile, line-prefixed per step
> (`[cmake:…]`, `[ninja:…]`) — which is the fastest way to diagnose a failing
> embedder build. `-vv` additionally logs every shell command and the resolved
> cross environment (toolchain, sysroot, flags). Being a global flag, `-v` goes
> **before** `cross`.

#### Preparing ahead of a build

`--prepare` builds the `augment` libraries **and the embedder**, so the
expensive work can happen in one step and a later `--build` reuses it:

```sh
emb cross ./app/ivi-homescreen --prepare   # resolve, augments, embedder
emb cross ./app/ivi-homescreen --build     # reuses the above when unchanged
```

The second command re-runs the cmake/meson step only when it has to. `--prepare`
stamps the build root with a SHA-256 fingerprint of the embedder source tree,
and `--build` skips the step when that fingerprint still matches *and* every
selected backend already has its binary. Because the build root is keyed by the
target's build key, changing the manifest's toolchain, defines or backends
yields a different root and the check misses, so a config change always
rebuilds. The fingerprint is content-based, so `git checkout`, `cp -a`, and
filesystems with coarse timestamps do not produce false hits.

Combining them in one invocation (`--prepare --build`) builds the embedder once,
not twice.

A manifest with no embedder beside it — an app manifest that is later composed
into an embedder's project with `--app` — has nothing to configure. `--prepare`
on its own builds that manifest's augments and stops; `--build` still needs the
embedder. A manifest that declares `cross.source` is always configured, so a
checkout with no `CMakeLists.txt` or `meson.build` fails rather than being
skipped.

> **If you use `--prepare` as a container/CI cache layer**, note it now does the
> embedder build as well as the augments. That is the point — the layer carries
> more, and the build stage that consumes it does less — but the layer is bigger
> and invalidates whenever the embedder source changes, not just the augments.

Everything is **root-free**: the sysroot is extracted with `debugfs` /
`dpkg-deb`, and `-dev` packages are resolved against the image's own apt sources
— no `apt`, no `chroot`, no `sudo`. Validated end-to-end on Raspberry Pi
(arm-gnu, raspios bookworm): `--build --deb` produces an aarch64 ELF and an
installable `.deb`. See [`examples/cross/`](examples/cross/) for one manifest
per board (`pi5` is the validated end-to-end example) and the full schema.

#### Manifest (`cross:` block)

```yaml
cross:
  provider: arm-gnu               # arm-gnu | yocto-recipe | yocto-sdk | flatpak-sdk
  toolchain_version: 12.3.rel1    # pinned ARM GNU release (or version_policy: derive)
  image_url: https://.../raspios-bookworm-arm64-lite.img.xz
  cpu_flags: [-mcpu=cortex-a76]   # pi5; pi4=cortex-a72, pi-zero-2=cortex-a53
  sysroot:
    partition: 2                  # rootfs partition in the image (default 2)
    dev_packages: [libdrm-dev, libegl-dev, libgbm-dev, libinput-dev]
    snapshot: 2024-06-01          # pin apt resolution to a mirror snapshot (optional)
  augment:                        # libs built from source when the sysroot is too old
    - { pkg: libdisplay-info, min: "0.2.0", url: https://.../libdisplay-info-0.2.0.tar.gz, build: meson, static: true, sha256: 2f1c… }
  host_dev_packages: [libpugixml-dev]   # build-machine deps of a `host: true` augment
  aot_obfuscate: false            # app AOT: keep identifiers (default: release only)
  aot_strip: false                # app AOT: keep the symbol table (default: strip)
  defines:                        # -D<name>=<value> applied to every build
    CMAKE_INSTALL_PREFIX: /usr
  cmake_args: [-Wno-dev]          # raw cmake configure flags (cmake only)
  run:                            # custom --run config
    env:                          # env vars: shell assignments (remote) or Process.start env (local); not for secrets — visible in logs, custom_devices.config, and on the wire
      XDG_RUNTIME_DIR: /run/user/0
    command: ["./${embedder}", "-b", "."]  # argv template (default shown); ${embedder}, ${deploy_dir} substituted
  backends:                       # one build per entry; -D<key>=<value> each
    drm-kms-egl: { BUILD_BACKEND_DRM_KMS_EGL: 'ON', DISABLE_PLUGINS: 'ON' }
  package:                        # optional, consumed by --deb
    name: ivi-homescreen
    version: 1.0.0
    bin: shell/homescreen         # binary, relative to each backend build dir.
                                  # Unset: the one executable in the build
                                  # tree, and an error if there are several.
    install_dir: /usr/bin
    files:                        # extra payload; a source may be a directory
      ../runnable/data: { to: /usr/share/ivi-homescreen/data, mode: '0644' }
```

##### `augment` — sources built from source

A tarball is fetched to `<project>/.cache/overlay-src`, checked, unpacked and
built against the target toolchain. `url` accepts `.tar.gz`/`.tgz`, `.tar.xz`,
`.tar.bz2`, `.tar.zst`, plain `.tar` and `.zip` (including `.jar`/`.war`/`.apk`),
detected from the file's own bytes rather than its name — a zipball served as
`/tarball/<ref>` unpacks correctly. A format emb cannot unpack (7-zip, lz4,
rpm, …) is reported by name instead of retried.

`sha256` is optional but recommended, and emb warns when it is absent: without
it whoever answers the URL decides what gets compiled on the build machine. The
archive checks detect a truncated or substituted-for-garbage download, not a
substituted-for-working-code one. A plain `http` url draws the same warning.

`pkg` and `min` name the cache's files, so both are restricted to
`[A-Za-z0-9._+-]`. The unpacked tree is keyed on `url`, `sha256` and the patch
series: changing any of them re-unpacks rather than rebuilding the old tree.
Concurrent `emb` runs sharing one cache serialize per package.

##### `package.files` — extra payload

Each entry maps a host source (relative to the manifest) to an absolute target
path. The value is either a bare destination or a map taking `to`, `mode`, and
`requires_define` (alias `when`) to gate the file on an embedder define.

**`--tar` and `--deploy` carry these too**, laid out under the bundle root: an
absolute `to:` loses its leading separator, so `/etc/app.conf` lands at
`<runnable>/etc/app.conf`, and a relative one lands as-is. A bundle is not an
install — `--deploy` copies it to `--deploy-dir` on the board, so these files sit
under that directory rather than at `/etc`. Putting them at their real paths is
what `--deb`/`--ipk`/`--rpm`/`--targz` are for.

A source already inside the bundle is skipped, so the `${runnable}/lib/libfoo.so`
pattern below does not ship the library twice. The `--flatpak` path is unaffected:
it applies `files:` itself, at their `/app` paths.

**A source may name a directory**, in which case every file beneath it ships at
`<to>/<path relative to the source>`. That is what lets a Flutter app bundle go
into a `.deb`/`.ipk`/`.rpm`/`.tar.gz` at all: `data/flutter_assets` is hundreds
of files, regenerated on every build, so no hand-written list stays correct.

```yaml
files:
  ../runnable/data: { to: /usr/share/ivi-homescreen/data, mode: '0644' }
  ../runnable/lib/libapp.so: /usr/lib/ivi-homescreen/libapp.so
```

An entry's `mode` applies to every file it contributes; without one each file
keeps its own mode, so an executable stays executable. An **explicit file entry
wins over a directory entry covering the same destination**, so one file inside
a swept tree can still carry its own mode:

```yaml
files:
  ../runnable/data: { to: /usr/share/ivi-homescreen/data, mode: '0644' }
  ../runnable/data/secret.key: { to: /usr/share/ivi-homescreen/data/secret.key, mode: '0600' }
```

Symlinks to files are followed and shipped as regular files. A symlink to a
directory is skipped with a warning rather than descended into — name the real
directory, or the individual files, to include it.

##### Manifest path variables

Several path-bearing fields support `${variable}` substitution so manifests stay
relocatable even when they reference files across project boundaries.

| Variable | Expands to | Available when |
|---|---|---|
| `${embedder_root}` | Embedder project directory (where `.emb/` or the flat manifest lives) | Always |
| `${app_root}` | App project directory (`--app <dir>`) | `--app` is given |
| `${runnable}` | Assembled runnable output directory (`<buildRoot>/runnable`, or `<buildRoot>/runnable-<backend>` for multi-backend builds) | `--app` is given (packaging only) |

**Supported fields:**

| Field | Variables |
|---|---|
| `cross.package.files` source keys | all three |
| `cross.package.scripts` values (maintainer script paths) | all three |
| `cross.modules[*].path` | `${embedder_root}`, `${app_root}` |
| `cross.augment[*].path` | `${embedder_root}`, `${app_root}` |
| `cross.augment[*].patches` | `${embedder_root}`, `${app_root}` |

Unknown tokens are left verbatim — a typo like `${runnabel}` <!-- cspell:ignore runnabel --> surfaces as a
missing-file error rather than silently resolving to a wrong path.

> **Note:** `${app_root}` gives any manifest — including one inherited through
> `extends:` — a way to address the app tree. Paths are not confined; a value
> like `${app_root}/../../../etc/shadow` resolves normally. Review shared or
> board-library manifests that use `${app_root}` the same way you would review
> any file-path input from an external source.

**Common use cases:**

```yaml
# Package a module built by cross.modules into the .deb alongside the embedder
package:
  files:
    ${runnable}/lib/libmymodule.so: { to: /usr/lib/libmymodule.so }

# Reference a config file that lives in the app's source tree (app layer manifest)
package:
  files:
    ${app_root}/config/myapp.conf: { to: /etc/myapp.conf }

# A local augment library in the app's own source tree
augment:
  - pkg: libfoo
    path: ${app_root}/native/libfoo
    build: cmake
```

##### An augment that depends on another

Augments build in manifest order, and each one sees what the ones before it
produced:

- **`PATH`** carries the bin dirs of every `host: true` augment built so far, so
  a `find_program` in a later augment resolves a build-machine binary.
- **pkg-config** searches the overlay before the sysroot, so a later augment
  finds an earlier one's `.pc` file.
- **`defines:` values expand `${overlay}` and `${host_tools}`** —
  `<overlay>/usr` and the root holding one `<pkg>/usr` prefix per `host: true`
  augment. Compose the second: `${host_tools}/<pkg>/usr`.

The variables matter because `PATH` is not always the interface. A project that
imports a tool through a CMake export file rather than `find_program` has to be
*pointed* at where it landed:

```yaml
augment:
  # A code generator, compiled for the build machine.
  - { pkg: wayland-cxx-scanner, min: '1.0.0', url: https://.../scanner-1.0.0.tar.gz,
      build: cmake, host: true }
  # A library that runs it, told where it landed.
  - pkg: ivi-homescreen-shared
    min: '2.0.0'
    url: https://.../ivi-homescreen-2.0.0.tar.gz
    build: cmake
    subdir: shared
    defines:
      SCANNER_PREFIX: ${host_tools}/wayland-cxx-scanner/usr
```

When the two passes are of the **same** source tree, use `host_pass:` below
instead — two entries would duplicate `url`, `min` and the patch series, and then
collide on one unpacked tree.

##### `host_pass` — one source, a host pass and a target pass

Some trees have to be built twice: once natively, once for the target, with the
target pass consuming the host pass's output. Filament is the case — it generates
its materials and shaders with `matc`, `resgen` and `cmgen`, which it compiles
from its own source, so the build machine runs build-machine binaries while the
libraries they feed are target binaries.

`host_pass:` says so in one entry. Both passes take its `url`, `min`, `sha256`,
`subdir` and patch series; each gets its own build directory, and the host pass
installs under `host-tools/<pkg>/usr` exactly as a `host: true` entry does.

```yaml
augment:
  - pkg: filament
    min: '1.65.4'
    url: https://.../filament-1.65.4.tar.gz
    sha256: '…'
    build: cmake
    patches: [patches/filament/0001-cross.patch]
    defines:
      FILAMENT_SKIP_SDL2: 'ON'
      IMPORT_EXECUTABLES_DIR: ${host_build}
    host_pass:
      defines:
        FILAMENT_SKIP_SAMPLES: 'ON'
```

`host_pass.defines` are merged **over** `defines:`, so what both passes share is
written once and only the difference is repeated. Two more variables are
available in the target pass's `defines:`, both naming this entry's own host pass
so it need not repeat its `pkg`:

| Variable | Expands to |
|---|---|
| `${host_prefix}` | the host pass's install prefix, `<host-tools>/<pkg>/usr` |
| `${host_build}` | the host pass's **build** directory |

`${host_build}` is the one Filament needs: the file that imports `matc` and
friends is generated in the build tree and never installed, so neither `PATH` nor
the install prefix reaches it. Both are refused in an entry without a
`host_pass:` — they would otherwise expand to nothing and fail much later, inside
the generated import file, with no mention of the manifest.

The host pass runs inside the same sysroot check as the target pass: generators
that exist only to build this library are not built when the sysroot already
satisfies `min`. It is cached on the same stamp as a `host: true` augment, with
its build tree part of what the stamp vouches for — a hit that cannot produce the
tree `${host_build}` names falls through to a rebuild.

`host: true` and `host_pass:` on one entry is an error: `host: true` already *is*
the host pass.

##### `host_dev_packages` — build-machine deps

An `augment` entry marked `host: true` is a codegen tool emb compiles with the
**host** toolchain and puts on the cross build's `PATH` (e.g. a Wayland scanner
the project resolves via `find_program`). Its own build dependencies therefore
have to be on the build machine, not in the sysroot — `sysroot.dev_packages`
cannot satisfy them. `host_dev_packages` names those.

They are used in two places: the Dockerfile emit bakes them into the cross
image, and a build running straight on the host checks them during preflight.
When one is missing the build stops before configuring, rather than failing
minutes in on a missing pkg-config module; `--install-deps` installs them
through the host package backend.

The same list feeds the Debian-based cross image, so on a host of another
distro a name may not exist locally (`pugixml-devel` rather than
`libpugixml-dev`). A name the backend cannot resolve at all is reported as a
warning and the build continues — emb cannot prove that host is actually
missing the library. Only a name the backend recognizes *and* reports as not
installed stops the build. When no package backend is reachable the check
passes silently, since nothing can be verified either way.

#### Multiple platforms in one manifest (`cross.targets`)

To target several boards from a single manifest, put the shared config at the
`cross:` level and a per-board override under `cross.targets`, then pick one with
`--target`:

```yaml
cross:
  provider: arm-gnu               # shared by every target
  toolchain_version: 12.3.rel1
  sysroot: { dev_packages: [libdrm-dev, libegl-dev, libgbm-dev, libinput-dev] }
  backends: { drm-kms-egl: { BUILD_BACKEND_DRM_KMS_EGL: 'ON' } }
  targets:                        # per-board overrides
    rpi5:        { image_url: …raspios…, cpu_flags: [-mcpu=cortex-a76] }
    rpi4:        { image_url: …raspios…, cpu_flags: [-mcpu=cortex-a72] }
    rpi-zero-2w: { image_url: …raspios…, cpu_flags: [-mcpu=cortex-a53] }
    radxa-zero3: { image_url: …radxa…,   cpu_flags: [-mcpu=cortex-a55] }
```
```sh
emb cross . --list-targets
emb cross . --target rpi5 --build --deb
emb cross . --target radxa-zero3 --build
```

A target's fields shallow-merge over the shared block (a top-level `image_url`
folds into `sysroot`). Working dirs are content-hash-keyed, so boards that share
a sysroot (rpi4/rpi5/zero-2w — same image, only `-mcpu` differs) **extract it
once**, while a different image (radxa) gets its own. A manifest with no
`cross.targets` behaves exactly as before (one implicit target).

#### A `.emb/` directory of per-board manifests

When the boards diverge enough that one file gets unwieldy (e.g. a Yocto board
with its own provider, recipe, and augment list next to a Raspberry Pi family),
put a **`.emb/` directory** at the project root instead. `emb cross <project>`
prefers `<project>/.emb/` over a top-level `emb.yaml`:

```text
my-app/
  .emb/
    base.emb.yaml          # shared: provider defaults, defines, package, sysroot deps
    raspberry-pi.emb.yaml  # a family file: cross.targets → rpi4, rpi5, rpi-zero-2w
    imx93.emb.yaml         # a flat per-board file: platform.name → imx93-evk
```

Each file declares a `platform:` block, and the selectable target list is the
**union across every file**:

```yaml
# imx93.emb.yaml
platform:
  name: imx93-evk                 # the --target value
  description: NXP i.MX93 EVK (drm-kms-egl)
cross:
  provider: yocto-recipe          # overrides base.emb.yaml's provider
  triple: aarch64-poky-linux
  backends: { drm-kms-egl: { BUILD_BACKEND_DRM_KMS_EGL: 'ON' } }
```

```sh
emb cross my-app --list-targets        # imx93-evk, rpi4, rpi5 [raspberry-pi], … + local
emb cross my-app --target imx93-evk --build
emb cross my-app --target rpi5 --build --deb
```

Resolution merges three layers: `.emb/base.emb.yaml` (a **deep** merge — nested
maps like `cross.sysroot` combine, so base defaults survive what a board omits),
then the board file's `cross:`, then a `cross.targets[variant]` shallow override.
A flat file contributes one target (named by `platform.name`); a family file
contributes one per `cross.targets` key, grouped under its `platform.name`.
Duplicate target names across files are an error. Native `local` uses
`base.emb.yaml`'s shared block.

There's always a built-in **`local`** target (alias `host`): a native build on
this machine — no cross toolchain or sysroot, host compiler + system libraries
(install host dev deps via `emb deps`). It's the **default** when a manifest
defines `cross.targets` and you don't pass `--target`, so `emb cross . --build`
builds for the dev box while `--target rpi5` cross-builds.

```sh
emb cross . --build            # native local build (default with cross.targets)
emb cross . --target local     # …the same, explicit (or --target host)
emb cross . --target rpi5 --build
```

#### Layered manifests: `extends` (board → project → app)

emb ships a **board library** — hardware/OS definitions for known boards
(e.g. `rpi5-bookworm`: triple, toolchain version, sysroot image, partition, cpu
tuning, the base GUI stack). A manifest pulls one in with `cross.extends` so a
project never re-spells hardware facts:

```yaml
# ivi-homescreen/.emb/raspberry-pi.emb.yaml — the PROJECT layer
cross:
  targets:
    rpi5-bookworm:
      extends: rpi5-bookworm          # ← emb board (hardware/OS)
      backends: { drm-kms-egl: { BUILD_BACKEND_DRM_KMS_EGL: 'ON' } }
      augment:  [ { pkg: libdisplay-info, min: "0.2.0", build: meson } ]
      sysroot:  { dev_packages: [ libgstreamer1.0-dev ] }   # added to the board's
```

`extends` takes three forms:

| Form | Resolves to |
|---|---|
| `<board>` | a target in emb's board library (the **hardware** layer) |
| `<dir>#<target>` | a target in another emb project at `<dir>` (the **project** layer) |
| `source#<target>` | a target in the project this target's own `cross.source` clones |

The second form lets an **app** build on a project (e.g. ivi-homescreen) and add
only what is app-specific — typically **plugin configuration**, which depends on
the plugins the app ships, not on the embedder or the board:

```yaml
# my-flutter-app/.emb/app.emb.yaml — the APP layer
#   (ivi-homescreen checked out alongside the app)
cross:
  targets:
    rpi5-bookworm:
      extends: '../ivi-homescreen#rpi5-bookworm'   # ← project target (→ board)
      defines: { DISABLE_PLUGINS: 'OFF', PLUGINS_DIR: '../ivi-homescreen-plugins/plugins' }
      sysroot: { dev_packages: [ libnl-3-dev ] }
```

The chain collapses **app ⊕ project ⊕ board** with the same merge rules at every
layer: nested maps deep-merge; `cpu_flags` and `backends` **replace** (each is a
complete statement); `sysroot.dev_packages` and `augment` **union** (each layer
adds to the stack below it; an `augment` entry for a `pkg` already present
replaces it). `<dir>` is resolved relative to the extending manifest's project
root (the `.emb/` parent, else the file's directory); cross-project reference
cycles are rejected.

A manifest's shared fields sit over what a target extends, as its own do,
with one exception: `provider`. A shared `provider:` is often there only
because a manifest needs one to parse (`emb init` writes `arm-gnu`), so a
target that extends another takes the extended target's provider over it. A
`provider:` on the target itself still wins, and emb warns when it differs
from the one it extends.

The third form is for a manifest that clones its embedder. The project layer
is then inside the clone, and `source#<target>` names it without a path into
the workspace:

```yaml
cross:
  source:
    uri: https://github.com/toyota-connected/ivi-homescreen.git
  targets:
    rpi5-trixie:
      extends: 'source#rpi5-trixie'   # ← ivi-homescreen's own target (→ board)
```

`emb cross` clones `cross.source` first and resolves the target against the
checkout, wherever `-w` or `workspace:` put it. Three things follow from the
clone coming first:

- `--dry-run`, `--json`, `--clean` and `--list-targets` fetch nothing. They
  use a checkout that is already there; without one, `--list-targets` shows
  the target as not resolved and the others say to run `emb fetch`,
  `--prepare` or `--build` once.
- A target that does not resolve stops only itself. `--target local` and the
  other targets build, where a bad `extends:` used to fail every command.
- `emb fetch` clones `cross.source` the same way. `emb doctor --target`
  fetches nothing and resolves against a checkout that is already there, or
  says to fetch it.
- [`emb matrix`](#emb-matrix) downloads nothing by default. It emits the cell for a
  `source#` target when the checkout is in the workspace (`-w`, then the
  manifest's `workspace:`, `$FLUTTER_WORKSPACE`, cwd) and otherwise skips the
  target with a warning. `emb matrix --fetch` clones a missing `cross.source`
  first, which is what a CI job rendering the matrix from a fresh checkout
  wants; pair it with `-o` so nothing else lands on stdout.

A directory that is itself called `source` is written `./source#<target>`.

##### Where the board library lives

`emb` is installed as a standalone compiled binary, which carries no package
data files — so the board library is installed alongside it rather than
traveling inside it. It is looked up in this order, **first hit wins** (rungs
are never merged, so a stale installed board can't silently shadow a checkout
edit). Rungs 1, 2, and 3 all auto-detect the multi-source subdirectory layout
(`<source>/*.emb.yaml`); a flat directory of `*.emb.yaml` files also works.

| # | Location | Applies to |
|---|---|---|
| 1 | `$EMB_BOARDS_DIR` | your override — used even if absent, so a wrong path fails loudly |
| 2 | `$XDG_DATA_HOME/emb/boards`, else `~/.local/share/emb/boards` | an installed emb (Linux) |
| 2 | `~/Library/Application Support/emb/boards` | an installed emb (macOS) |
| 2 | `%LOCALAPPDATA%\emb\boards` | an installed emb (Windows) |
| 3 | the package's `boards/` | `dart run` from a checkout |

`./bootstrap.sh` (and `bootstrap.ps1`) install the library as part of
`--install .`. For any other install path — notably `dart install emb_cli` from
pub.dev, where nothing runs afterwards to stage files — fetch it explicitly:

```sh
emb boards sync              # the tag matching this emb; main for a -dev emb
emb boards sync --ref main   # or an explicit ref
emb boards list              # what's loaded, and which rung it came from
```

`emb boards list` also reports the version stamp written at install time. A
stamp from a different emb is reported, not enforced — a hand-maintained
`EMB_BOARDS_DIR` legitimately has none, and that path should never be blocked.

If `extends:` reports that the board library was not found, `emb boards list`
shows every path that was tried.

##### Multiple board sources

Board files can come from more than one repository. Each source is named and
installed into its own subdirectory, so board *files* never collide on disk.
Board *names* still can — that is what the qualified form below is for.

`extends:` takes an unqualified board name (`extends: my-board`) and resolves it
against every configured source. **Prefer that form in a manifest**: a source
name is a local choice recorded in `boards.yaml`, so a manifest that embeds one
only resolves for someone who happened to choose the same name. A name found in
more than one source is a hard error listing the qualified alternatives — reach
for `extends: <source>/<target>` there, and only there.

```sh
# Add a source (GitHub, HTTPS transport — uses the contents API + a PAT):
emb boards add github org/board-repo --name my-boards --token-env GITHUB_TOKEN

# Add a private source over SSH (uses git clone, no PAT needed):
emb boards add github org/private-boards --name priv --transport ssh

# Sync one source:
emb boards sync --source priv

# List configured sources:
emb boards list --sources

# Remove a source (also deletes its synced boards):
emb boards remove priv
```

Sources are stored in `~/.config/emb/boards.yaml` (or the platform equivalent).
A source entry looks like:

```yaml
sources:
  - name: priv
    type: github
    repo: org/private-boards
    path: boards           # subdirectory in the repo (default: boards)
    ref: main              # git ref (default: main; "auto" tracks emb version)
    transport: ssh         # https (default) or ssh
    token_env: GITHUB_TOKEN  # env var holding a PAT (https only)
```

| Field | Default | Description |
|---|---|---|
| `name` | — | Unique name: the install subdirectory, and the prefix in a qualified `extends: <name>/<target>`. Local to this machine, so prefer unqualified board names in manifests. |
| `repo` | — | GitHub `owner/repo`. |
| `path` | `boards` | Subdirectory containing `*.emb.yaml` board files. |
| `ref` | `main` | Git ref to fetch. `auto` resolves to the tag matching this emb (`v<version>`). |
| `transport` | `https` | `https` uses the GitHub contents API (needs a PAT for private repos via `token_env`). `ssh` uses `git clone` over SSH — works with SSH keys, no PAT required. |
| `token_env` | — | Name of an environment variable holding a GitHub PAT (https only). |

**Staleness.** Both transports check the remote commit SHA before fetching. If
the ref hasn't moved since the last sync, the clone/download is skipped entirely.
The SHA is stored alongside the boards in `.emb-boards-sha`. To force a
re-fetch, delete that file or the source's board directory and sync again.

#### Flutter custom devices (`flutter run` against a board)

A board target can register itself with Flutter as a **custom device**, so
`flutter run -d <id>` — and with it hot reload, breakpoints and DevTools —
drives the board directly. Declare the metadata on the target:

```yaml
cross:
  targets:
    rpi5-bookworm:
      sysroot:
        source: device
        host: pi@raspberrypi.local     # how emb reaches the board
      custom_device:
        id: rpi5                        # `flutter run -d rpi5`
        label: Raspberry Pi 5
```

Then register it:

```sh
emb boards custom-devices --target rpi5-bookworm   # writes the entry
emb boards custom-devices --dry-run                # print it, change nothing
flutter config --enable-custom-devices
flutter run -d rpi5
```

Only the metadata is declared. The five command arrays Flutter runs (`ping`,
`install`, `uninstall`, `runDebug`, `forwardPort`) are **derived** from the
target's deploy transport, so a registered device always describes the same
board `emb cross --deploy` pushes to — set `transport: adb` and the entry is
adb commands instead of ssh, with nothing else to change.

The division of labour matches how a build reaches the board: `emb cross
--deploy` puts the embedder, engine and `lib/` there once, and the device
entry's `install` then only refreshes `data/flutter_assets` on each run and hot
restart. So deploy first, and pass the same `--deploy-dir` to both:

```sh
emb cross . --build --app ../my_app --deploy pi@raspberrypi.local
emb boards custom-devices --target rpi5-bookworm
```

| Key | Default | Meaning |
|---|---|---|
| `id` | — | Required. What `flutter run -d <id>` names. |
| `label` | the `id` | Display name in `flutter devices`. |
| `sdk_name_and_version` | `<target> (<triple>)` | The `flutter devices` detail column. |
| `platform` | derived from the triple | `linux-arm64` / `linux-x64`; Flutter accepts nothing else, so an armv7 or riscv64 target omits it. |
| `enabled` | `true` | Register the device without offering it. |

**Hot reload needs a debug engine.** `flutter run` in its default debug mode
runs Dart from the JIT engine, so the bundle deployed to the board must have
been built against a debug engine, not a release/AOT one. A release bundle
registers and installs fine, and then fails to attach.

#### Reproducible builds (`emb.lock`)

A cross resolve pins what it actually used to **`emb.lock`** at the project root,
keyed by target — so a moved or changed URL fails loudly instead of silently
building against different bytes. It is written for real resolves only;
`--dry-run` never touches it.

On the **first** resolve of a target, `emb.lock` is created automatically
(pub-style). On **later** resolves the toolchain/sysroot is re-verified against
it and the build **fails on drift**; `--update-lock` accepts the change (and
rewrites the entry), `--no-verify` skips the check for one run. Commit `emb.lock`
so CI and teammates resolve the same inputs.

What each provider pins:

| Provider | Pinned facts |
|---|---|
| `arm-gnu` | sha256 of the toolchain tarball and the distro image (byte-exact); the resolved `-dev` package versions + digests; a device-sourced sysroot records provenance only — a live host can't be content-pinned. |
| `yocto-sdk` | `OECORE_SDK_VERSION`, plus the sha256 of the `populate_sdk` installer when fetched from `sdk_url`. |
| `yocto-recipe` | the located recipe version + the native gcc version (it downloads nothing, so there is no artifact to sha). |
| `flatpak-sdk` | the SDK ref and its commit (`org.freedesktop.Sdk/x86_64/25.08@<commit>`) + the SDK's gcc version. A `flatpak update`, or an `sdk_repo` publishing a new commit, is drift. |

The lock also records a root `env:` block — the host tool versions the resolve
ran with (`emb`, the engine and Flutter commits, `rustc`) — so a rebuild years
later can tell whether a difference came from a changed tool rather than a
changed input.

Drift is reported for: a changed artifact sha (moved URL), a changed `-dev`
package version, a changed resolved / derived version, or edited manifest inputs
(the content-addressed `sysroot_key` / `build_key`). An artifact not re-fetched
on a warm cache is skipped, so verification fires exactly when bytes are
re-materialized.

**Apt snapshots.** By default `dev_packages` resolve against the live mirror, so
the same names can pull different versions over time. Set `sysroot.snapshot:` to
a date (`2024-06-01`, or a full `YYYYMMDDTHHMMSSZ` stamp) to pin resolution to a
[snapshot.debian.org](https://snapshot.debian.org) / snapshot.raspbian.org
mirror, so a build resolves the same `-dev` versions for the life of the
product. The date folds into the sysroot store key, so changing it re-extracts;
a source with no known snapshot service warns and falls back to the live mirror.

```sh
emb cross . --target rpi5 --build                 # first run → writes emb.lock
emb cross . --target rpi5 --build                 # later → verifies, fails on drift
emb cross . --target rpi5 --build --update-lock    # accept an intentional change
```

> Note: `emb.lock` lives at the project root. A `.emb/` project keys its entries
> by target name (unique across the project). A **flat single-file manifest**
> keys its entry by `<manifest-stem>:<target>`, so several loosely co-located
> `*.emb.yaml` sharing one directory get independent entries in the shared
> `emb.lock` instead of clobbering one another.

#### Offline builds

Acquisition and building are separate: fetch every input once while online,
then build with the network denied. This is what a long-support-window product
needs — a build that never asks the network for anything it didn't already
archive.

- [`emb fetch <project> [--target <t>] [--app <dir>]`](#emb-fetch) (or
  `emb cross … --fetch-only`) resolves and materializes the toolchain + sysroot
  closure — including the apt `-dev` set — into the shared store and pins
  `emb.lock`. It also vendors each `build: cargo` module's crates
  (`cargo vendor --locked`, keyed by its `Cargo.lock`) into the store, clones a
  declared `cross.source` and `cross.app`, installs the Flutter SDK a manifest
  pins with `flutter_version:`, and for the app (declared, or passed with
  `--app`) runs `flutter pub get --enforce-lockfile` into a store-rooted
  `PUB_CACHE` and fetches the engine SDK for each `--mode` (default
  `release`). Then it stops. Everything now lives under the shared cache, so
  one [`emb cache export`](#emb-cache) escrows the whole closure.
- `emb cross … --build --offline` then builds with all network access denied:
  the content store serves a cached blob or fails closed rather than
  downloading (the engine SDK included: a mode `emb fetch` was not asked for
  stops the build), the apt path refuses to reach out, cargo modules build against
  the vendored crates (`CARGO_HOME` → vendor dir, `CARGO_NET_OFFLINE`,
  `--offline`), and the app's `flutter build bundle` reads from the same
  store-rooted `PUB_CACHE` — so nothing touches a registry. A miss names the
  missing artifact and points you back at the fetch step.

`--offline` denies emb's own egress and fast-fails cargo, but trusts a build
subprocess to honor it. `--offline-strict` additionally runs build subprocesses
inside a rootless network namespace (`unshare --net`, loopback only), so a build
script that reaches for the network is denied outright — and it **refuses to
build** when that isolation is unavailable (common on locked-down CI runners and
inside containers where unprivileged user namespaces are disabled) rather than
silently falling back to the weaker guarantee.

```sh
emb fetch . --target rpi5 --app ./app/my_app        # online: toolchain, sysroot, crates, pub
emb cross . --target rpi5 --build --offline          # offline: build, no network
emb cross . --target rpi5 --build --offline-strict    # ...and sandbox build subprocesses
```

Pin `dev_packages` with `sysroot.snapshot:` (above) so the offline build resolves
the same package versions every time. In CI, gate on
[`emb doctor --offline-probe`](#emb-doctor) after the fetch step to prove the
closure is complete before the network is cut. To keep the closure for the long
haul, [`emb cache export`](#emb-cache) writes it to a single self-verifying
`.tar.zst` that `emb cache import` restores on another machine or years later.

#### Toolchain images

Downloading + extracting an arm-gnu toolchain and sysroot is the slow part of a
cold build. `--dockerfile` resolves the target, then emits a `Dockerfile` +
`.dockerignore` into the platform dir that bake the toolchain + sysroot into an
OCI image (with the host build tools — cmake, ninja, wayland-scanner, …) — so CI
pulls a ready toolchain instead of re-resolving:

```sh
emb cross . --target rpi5 --dockerfile
# Wrote …/cross-aarch64-none-linux-gnu-<key>/Dockerfile
# Build:  docker build -t emb-cross-aarch64-none-linux-gnu:<key> …/cross-…-<key>
docker build -t emb-cross-aarch64-none-linux-gnu:<key> <that dir>
```

The image bakes them at a fixed workspace (`/emb`) under the same
`cross-<triple>-<key>` path emb computes, so consuming it needs **no special
flag** — a build in the image resolves as a cache hit:

```yaml
# CI: run the cross build against the prebuilt image
container: emb-cross-aarch64-none-linux-gnu:<key>
# → emb cross <manifest> --target rpi5 --build -w /emb   (skips download/extract)
```

To run the same build locally (no CI), mount your project, pub cache, and Dart
SDK into the image — only the toolchain + sysroot are baked, emb itself is not:

```sh
docker run --rm \
  --security-opt label=disable \    # Fedora/SELinux only; omit elsewhere
  -v "$PROJECT:$PROJECT" -v "$PUB_CACHE:$PUB_CACHE" -v "$DART_SDK:$DART_SDK:ro" \
  -e "PATH=$DART_SDK/bin:$PATH" -e "PUB_CACHE=$PUB_CACHE" -w "$PROJECT" \
  emb-cross-aarch64-none-linux-gnu:<key> \
  emb cross "$PROJECT" --target rpi5 --build --backend wayland-egl -w /emb
```

The `<key>` (the `sysroot_key`) must match the manifest; change the manifest and
you rebuild the image. Always (re)build the image from the **current** emitter —
it bakes the host build tools the embedder needs (cmake, ninja, meson,
`wayland-scanner`, git/curl); an older image is missing them. `augment`
libraries aren't baked — `--build` rebuilds them into the cached sysroot at
consume time (cheap). arm-gnu only for now.

The baked sysroot is slimmed to a cross-build sysroot via `.dockerignore`: the
device rootfs's runtime data, bundled apps, docs, kernel/firmware, and target
executables are dropped, keeping headers, libraries, pkgconfig/cmake metadata,
and the wayland protocol XMLs. (For the radxa zero3 image this took the sysroot
from 7.4 GB to 4.7 GB — image ~6 GB — with all three backends still building.)

---

### `emb init`

Generate a packaging repo. `flatpak` is the one format so far.

```sh
emb init flatpak my-app-flatpak --app-id com.example.MyApp \
  --app https://github.com/me/my_flutter_app.git
```

That writes a directory that is a manifest plus what surrounds it, and nothing
else: no checkout, no staging script.

| file | what it is |
|---|---|
| `<id>.emb.yaml` | a self-contained cross manifest: embedder (`cross.source`), app (`cross.app`), `workspace:`, `flutter_version:`, and the flatpak block |
| `README.md` | the commands that build and install it |
| `.gitignore` | the workspace |
| `metainfo.xml` | AppStream metadata, shipped into the flatpak |
| `icon.png` | a placeholder icon, 256×256 |
| `.github/workflows/flatpak.yml` | a plain one-job build (`--ci none` to skip) |

`emb cross <id>.emb.yaml --target local --build --flatpak` is the build; there
is no wrapper script.

| flag | default | |
|---|---|---|
| `--app-id` | required | reverse-DNS, checked by the rule `--flatpak` enforces |
| `--name <text>` | the pubspec name of `--app <dir>`, else the app id's last part | the app's name in AppStream and the launcher; becomes `package.flatpak.name`. The pubspec description, when there is one, becomes `package.flatpak.comment` |
| `--app <uri\|dir>` | none | a git URI becomes `cross.app`; a directory only supplies name, version and description from its `pubspec.yaml` |
| `--app-rev` | HEAD, resolved now | a commit; a branch or tag is written with a warning |
| `--embedder <uri>` | ivi-homescreen | becomes `cross.source`; `https://`, `http://`, `ssh://`, `git://`, `file://` or `git@host:path` |
| `--embedder-rev` | HEAD, resolved now | as `--app-rev` |
| `--embedder-bin` | `shell/homescreen` for ivi-homescreen | the embedder binary, relative to its build dir; becomes `package.bin` |
| `--provider` | `arm-gnu` | |
| `--target <name>` | none | a board target, by the name the embedder gives it in its `.emb/`; written as `extends: 'source#<name>'`. Repeatable. Not checked until the first build clones the embedder |
| `--backend <name>` | `wayland-egl` for ivi-homescreen | the backend a `--target` build is for; goes into the build command the README gives, not the manifest |
| `--sdk <x86_64\|aarch64>` | none | a `flatpak-sdk` target, `sdk-<arch>`, built against the flatpak SDK for that architecture rather than this machine. Repeatable. With the default embedder each extends ivi-homescreen's own `flatpak-sdk-<arch>` target, which builds its host tools. With `x86_64`, the CI workflow builds it and installs clang, lld, llvm and those tools' build deps instead of a `-dev` package TODO. With `aarch64`, it adds a job that builds that one on an arm64 runner, `ubuntu-24.04-arm`. See [Building against the flatpak SDK](#building-against-the-flatpak-sdk) |
| `--runtime-version` | newest on flathub, else `25.08` | `YY.MM`; always written, never left to emb's default |
| `--flutter-version` | `stable` | a branch or a tag |
| `--ci <none\|github>` | `github` | |
| `--force` | off | write into a non-empty directory |

What it decides for you, and why:

- **Commits, not branches.** `rev:` is the commit that HEAD was when the repo
  was generated, with the branch in a comment beside it. A branch floats and
  the build breaks at a distance; the comment is what you edit to update.
- **No license.** `metainfo.xml` carries `<project_license>TODO</project_license>`.
  A wrong license is worse than a missing one, and it cannot be inferred.
- **A placeholder icon and description.** flatpak-builder runs
  `appstreamcli`, which fails the build of a desktop application whose metadata
  has no icon or no description. Both are generated as placeholders so the repo
  builds as written; replace them before shipping.
- **A release dated the day it was generated.** `metainfo.xml` needs a date on
  its release: without one `appstreamcli` reports `release-time-missing` and
  flatpak drops the release on install. It is the generation date, in UTC, and
  a comment says to set the release's own.
- **A local `--app` is not written down.** A path is this machine's. The
  manifest then names no app, the build takes `--app <dir>`, and no workflow is
  generated, since a runner would have nothing to build.
- **Native, unless you name a board.** The one build is `--target local`.
  `--target <name>` adds a board target that extends the embedder's own target
  of that name, not the board alone; see
  [A flatpak for a Raspberry Pi](#a-flatpak-for-a-raspberry-pi). The workflow
  still builds `--target local` only.
- **What is known about ivi-homescreen, and about no other embedder.** Where
  its binary is, that `wayland-egl` is the backend for a compositor, and that
  its board layer turns plugins on and expects a checkout a generated repo
  does not have (`DISABLE_PLUGINS: 'ON'` is written into a board target). For
  another embedder none of this is assumed.
- **Nothing site-specific.** No `sysroot.host`, no ssh options, no board file,
  no `finish_args` beyond the packager's default sandbox.
- **Your files are yours.** A non-empty directory is refused without `--force`
  (`.git` alone counts as empty, so `git init` can come first). With it, a file
  is replaced only if it still opens with the `Generated by` line; delete that
  line to take a file over. `icon.png` is replaced only while it is still the
  placeholder. Nothing is written through a symbolic link.
- **A regenerated repo has one manifest.** `--force` with a different
  `--app-id`, or with `--ci none`, removes the manifest or workflow the earlier
  run generated, which would otherwise go on building what the earlier flags
  said. Only files that still open with the `Generated by` line are removed.
- **All or nothing.** Every path is checked before the first is written, so a
  file that cannot be created does not leave half a repo.
- **Flag values are checked, not trusted.** They end up in a manifest, in a
  workflow `run:` step and on a git command line, so each is held to its shape
  before the network is asked anything. The same goes for `name` and `version`
  from an app's `pubspec.yaml`.
- **The network is bounded.** `git ls-remote` gets one minute and cannot prompt
  for credentials; `flatpak remote-ls` gets 30 seconds and falls back to
  `25.08`.

The workflow builds natively on the runner and leaves one step as a `TODO`: the
`-dev` packages your embedder links against, which emb cannot know. It runs
with `permissions: contents: read` and a checkout that does not keep its
credentials, since the job builds code from three other places.

#### A flatpak for a Raspberry Pi

A generated repo builds for the machine you are on (`--target local`).
`--target` adds a board:

```sh
emb init flatpak my-app-flatpak --app-id com.example.MyApp \
  --app https://github.com/me/my_flutter_app.git --target rpi5-trixie
```

Three things differ from the native build.

**The embedder's own layer, not just the board.** A board (`rpi5-trixie`) is the
toolchain, the sysroot image and the CPU flags. An embedder usually needs more
to cross-build: ivi-homescreen needs a host-built `wayland-cxx-scanner`, its own
`-dev` packages in the sysroot, and its backend definitions, all of which it
ships in its `.emb/` directory as a project layer. A target that extends the
board alone stops in the configure step at
`Could not find ... wayland-cxx-scanner`. So the generated target extends the
embedder's:

```yaml
cross:
  # ...
  targets:
    rpi5-trixie:
      # ivi-homescreen's project layer for this board, which extends the board.
      extends: 'source#rpi5-trixie'
      defines:
        # The project layer turns plugins on and expects ivi-homescreen-plugins
        # checked out beside the embedder. Off, unless you add that checkout.
        DISABLE_PLUGINS: 'ON'
```

`source#` is the embedder `cross.source` names, at the commit it pins. `emb
cross` clones it before it resolves the target, so there is nothing to check
out by hand. `--target` takes the name on trust, since the embedder is not
cloned when the repo is generated: a name the embedder does not define is
reported by the first build, with the names it does.

**The runtime for the board's architecture, and a way to run it.**
flatpak-builder runs the runtime's own tools while it packages, so the build
machine needs the aarch64 runtime and `qemu-user` registered with binfmt_misc
(`qemu-user-static` on Fedora and Ubuntu):

```sh
flatpak install --user -y flathub \
  org.freedesktop.Platform/aarch64/25.08 org.freedesktop.Sdk/aarch64/25.08
```

Use the `runtime_version` the manifest names.

**One backend.** The project layer defines five. Built together, each is
packaged under its own app id (`<app_id>.<backend>`), which is not the id in
`metainfo.xml`. Name the one the flatpak is for; under a compositor on the
board that is `wayland-egl`:

```sh
emb cross my-app.emb.yaml --target rpi5-trixie --backend wayland-egl --build --flatpak
```

The first build downloads the Arm toolchain and the Raspberry Pi OS image the
sysroot is made from. The result is
`workspace/.config/flutter_workspace/cross-build-aarch64-*/dist/<app_id>_stable_aarch64.flatpak`.
Copy it to the board and install it there:

```sh
flatpak install --user ./com.example.MyApp_stable_aarch64.flatpak
flatpak run com.example.MyApp
```

The board needs the same `org.freedesktop.Platform` branch installed, and a
Wayland compositor running for `wayland-egl`.

If you edit a target after it has been built, the next build stops on
`emb.lock` drift; `--update-lock` accepts the change.

#### Building against the flatpak SDK

`--target local --flatpak` compiles with the host's compiler and libraries.
A host newer than the runtime can then build a flatpak that won't start: the
app needs a glibc symbol (`GLIBC_2.43`) or a library the runtime does not
have. The `flatpak-sdk` provider builds against the runtime's SDK instead:

```yaml
cross:
  package:
    flatpak:
      runtime_version: '25.08'   # the SDK branch too; sdk: defaults to org.freedesktop.Sdk
  targets:
    flatpak:
      provider: flatpak-sdk
```

```
flatpak install --user flathub org.freedesktop.Sdk//25.08
emb cross my-app.emb.yaml --target flatpak --build --flatpak
```

- **The SDK is the sysroot.** `resolve` finds the installed
  `<sdk>/<arch>/<runtime_version>` with `flatpak info --show-location` and
  links a sysroot to its `files/` under the workspace. The SDK is never
  written to; augments go to a separate overlay.
- **The compiler is the host clang.** The SDK's own gcc does not run outside
  the sandbox. Clang takes `--target=<the SDK's gcc triple>`, finds the SDK's
  gcc installation, and compiles against the SDK's glibc and libstdc++.
  Linking uses lld, because bfd does not rebase the SDK's `libc.so` linker
  script through a linked sysroot. The loader path comes from the SDK too,
  since a runtime with no `lib64` has no `/lib64/ld-linux-x86-64.so.2`. Needs
  `clang`, `lld` and `llvm` (for `llvm-ar`, `llvm-strip`, `llvm-readelf`) on
  the host.
- **Code that needs a newer glibc fails to compile, not to start.**
- **The architecture comes from `triple:`.** It defaults to the host's
  (`x86_64-flatpak-linux-gnu`); `triple: aarch64-flatpak-linux-gnu` builds
  against the aarch64 SDK, which `flatpak install --arch=aarch64` installs.
  The compiler's own triple is read from the SDK.
- **Other SDKs work too.** A Yocto-built SDK (`sdk: org.flatpak_minimal.Sdk`,
  `runtime: org.flatpak_minimal.Platform`) is read the same way: its library
  directory, gcc triple and loader are probed, not assumed.
- **Or from an OSTree repo, with no `flatpak install`.** `sdk_repo:` names a
  repo holding the SDK and its runtime, as a URL or a path relative to the
  manifest; a Yocto build's `repo-dev` is one. emb pulls both refs into its
  cache with OSTree and checks each commit out once, hard-linked, so this
  also reaches another architecture's SDK without `--arch` installs. Pin
  `sdk_repo_gpg_key:` (a key file) to require signed commits and a signed
  summary, the index that ties each ref to a commit; the repo may then not
  move a ref to an older commit than the cache has. `flatpak build-update-repo
  --gpg-sign` signs both. A URL without a key is pulled unverified, with a
  warning. `--offline` uses the cached commit; `emb fetch` pulls ahead. A
  pull that fails or runs past 30 minutes falls back to the commit this repo
  last served, with a warning, unless it failed verification; `emb.lock`
  still flags it if the lock pins a newer one. `emb cache gc` drops a ref no
  build has used for a week and the objects an SDK update left behind; the
  next build pulls what it needs again. A target's `package:` replaces
  the shared one, so give it the whole `flatpak:` block:

  ```yaml
  targets:
    flatpak-a64:
      provider: flatpak-sdk
      triple: aarch64-flatpak-linux-gnu
      package:
        name: my-app
        version: 1.0.0
        flatpak:
          app_id: com.example.MyApp
          sdk: org.flatpak_minimal.Sdk
          runtime: org.flatpak_minimal.Platform
          runtime_version: '1.0'
          sdk_repo: https://example.com/flatpak/repo-dev
          sdk_repo_gpg_key: keys/repo-dev.gpg
  ```

- **A code-asset build hook** needs the `FLUTTER_HOOK_CC` patch to be pointed
  at clang, as on every cross target. Without it the hook uses the host
  compiler and emb says so.

**An augment is skipped only when the runtime has it too.** The SDK ships
libraries its runtime does not: freedesktop's, only toolchain internals (the
linker's own libraries, pkgconf); a Yocto-built one, many more (curl, systemd,
util-linux's uuid). So an augment the SDK satisfies at `min` is still built
into the overlay, and ships with the app, when the runtime lacks one of its
libraries. The runtime is the one the SDK's `metadata` names; resolve fails
with the `flatpak install` line when it is not installed. Matching follows the
SDK's `lib<name>.so` to the soname the runtime ships (`libSDL2.so` →
`libSDL2-2.0.so.0`), and a header-only package always counts as provided.

[`examples/cross/init-flatpak/`](examples/cross/init-flatpak) is the output for
one fixed set of inputs, checked in. A test renders the same inputs and compares
byte for byte, so the example cannot drift from what the command writes.

### `emb fetch`

Materialize a cross target's toolchain + sysroot closure into the shared store
and pin `emb.lock`, then stop — the online acquisition step for an
[offline build](#offline-builds). It clones a declared `cross.source`,
installs a pinned Flutter SDK, resolves the toolchain + sysroot (no
configure/build), vendors each `build: cargo` module's crates, and with
`--app` prefetches the app's pub packages — so `emb cross … --build
--offline` afterwards needs no network.
Native (`local`/`host`) targets skip the toolchain resolve but still vendor
crates and prefetch pub.

A declared `cross.app` is cloned too, into `<workspace>/app`, and its pub
packages are prefetched as if it had been passed with `--app`, which replaces
it. Two things differ for an app the manifest named rather than the command
line: with no Flutter SDK to run, the clone is kept and a warning says the
packages are missing, and an app with no `pubspec.lock` is resolved unpinned,
with a warning, where `--app` fails. The SDK is the one in the workspace when
there is one (what the build runs), else `flutter` on `PATH`.

A manifest that pins `flutter_version:` gets that SDK installed into the
workspace, with `flutter precache` run, when the workspace has none, as
`emb cross --build` does, and the pub prefetch then runs it. An SDK already
there is left alone.

With an app, the engine SDK for the workspace SDK's engine commit, the
target's arch and each `--mode` is fetched into the shared store and staged in
the workspace. That is the one download `emb cross --build` makes for itself,
and an offline build refuses to make it. With no Flutter SDK in the workspace
there is no commit to fetch for, and a warning says so.

Whichever app is used, its own `.emb/` layer is merged into the target before
the closure is resolved, as the build merges it: a `-dev` package or a cargo
module that only the app declares is fetched with the rest.

```sh
emb fetch <project-dir|manifest.yaml> [options]
```

| Option | Default | Description |
|---|---|---|
| `<project-dir\|manifest>` | **mandatory (positional)** | Project dir or manifest file (same resolution as `emb cross`). |
| `-t`, `--target <name>` | manifest default | Target to fetch; a `cross.targets` entry or a per-board `.emb/` file. |
| `-w`, `--workspace <dir>` | manifest `workspace:`, then `$FLUTTER_WORKSPACE`, then cwd | Workspace root, resolved as `emb cross` does, so what is fetched is where the build looks. |
| `--app <dir>` | a declared `cross.app` | Prefetch this Flutter app's pub packages (`flutter pub get --enforce-lockfile`) into the store-rooted `PUB_CACHE`, so they are part of the offline closure the escrow archives. Replaces a declared `cross.app`. |
| `-m`, `--mode <mode>` | `release` | Runtime mode(s) the app will be built in (`debug`, `profile`, `release`; repeatable). The engine SDK for each is fetched, so match the `--mode` given to `emb cross`. |
| `--update-lock` | off | Regenerate this target's `emb.lock` entry from the resolved toolchain/sysroot. |
| `--no-verify` | off | Skip `emb.lock` verification for this resolve. |

```sh
emb fetch . --target rpi5 --app ./app/my_app  # toolchain + sysroot + crates + pub
emb cross . --target rpi5 --build --offline    # then build with no network
```

---

### `emb matrix`

Render a GitHub Actions build matrix from manifests' `cross:` blocks: one cell
per manifest × target × host, as `{"include":[...]}` JSON. It parses manifests
and plans providers, and downloads nothing unless `--fetch` asks, so it runs
on any host. Pair each cell with `emb cross <args> --dry-run` as a PR gate, or
`emb cross <args> --build` keyed on the cell's cache keys; this repository's
`cross` workflow does the first.

```sh
emb matrix <manifest|dir>... [options]
```

| Option | Default | Description |
|---|---|---|
| `<manifest\|dir>...` | **mandatory (positional)** | What to render. A manifest file, or a project directory with a `.emb/` (or that `.emb/` itself), is read as `emb cross` reads it. Any other directory contributes the `emb.yaml` and every `*.emb.yaml` directly inside it, sorted; subdirectories are not searched. |
| `--host <type>` | every supported host | Keep only these host types (repeatable), intersected with each manifest's `supported_host_types`. |
| `--target <name>` | all targets | Emit only this target's cells. |
| `-w`, `--workspace <dir>` | manifest `workspace:`, then `$FLUTTER_WORKSPACE`, then cwd | Where the checkout of a `cross.source` is looked for. |
| `--fetch` | off | Clone a `cross.source` that a `source#` target needs and the workspace does not have. |
| `-o`, `--output <file>` | stdout | Write the JSON here. Prefer it in CI: nothing else can land in a file. |
| `--pretty` | off | Indent the JSON (stdout only). |

What becomes a cell:

- **Targets.** The targets are the ones `emb cross <path> --list-targets`
  shows: each `cross.targets` entry with the shared fields merged under it,
  and in a `.emb/` project each board file's targets with `base.emb.yaml`
  merged under them. Their cells carry `--target <name>` in `args`. A flat
  `cross:` block is one target named `default`, whose `args` is the manifest
  alone. The native `local` build gets no cell.
- **`extends:`.** Board-library and `<dir>#<target>` references resolve as
  they do for `emb cross`. A `source#<target>` reference needs the checkout of
  `cross.source`; without one, and without `--fetch`, the target is skipped
  with a warning that says so.
- **Hosts.** The `supported_host_types` of the file that declares the target,
  or of `base.emb.yaml` when a board file names none; `ubuntu` when neither
  does. `ubuntu` and `debian` run on `ubuntu-latest`; `fedora` runs on
  `ubuntu-latest` inside a `fedora:41` container; `darwin`/`macos` and
  `windows` get their own runners.
- **Skips.** A target that does not resolve, or names a provider emb does not
  have, is left out with a warning. The rest are still emitted and the exit
  code is 0.

Each cell has:

| Field | Meaning |
|---|---|
| `id`, `manifest`, `target`, `host` | What the cell is. |
| `runs_on`, `container` | The runner, and the container image when the host has no runner of its own. |
| `provider`, `triple` | The resolved provider and target triple. |
| `preflight` | The host tools the provider needs, space-separated. |
| `sysroot_key`, `build_key` | Content-addressed keys for `actions/cache`: targets that differ only in CPU tuning share a `sysroot_key`. Both are left out when an augment or module path uses `${app_root}`, which only `--app` binds. |
| `args` | The `emb cross` arguments for this cell. |

```sh
emb matrix examples/cross examples/cross/project -o matrix.json   # what CI renders
emb matrix my-app.emb.yaml --fetch -o matrix.json                # source# targets, fresh checkout
```

---

### `emb env`

(Re)generate or print `setup_env.sh` (`PATH` for Flutter/Dart,
`FLUTTER_WORKSPACE`, `PUB_CACHE`, `XDG_CONFIG_HOME`, the engine version, …).

`emb setup` and `emb flutter` already emit this file, so the standalone command
is for what they don't cover: regenerating after the workspace has **moved**
(the baked-in `FLUTTER_WORKSPACE` is absolute), previewing the env on stdout, or
writing it to a custom path. It has no side effects beyond the one file — it
never clones or installs, and warns if `<workspace>/flutter` is absent (the env
would point at a missing SDK; run `emb flutter -w <root>` first).

| Option | Default | Description |
|---|---|---|
| `-w`, `--workspace <dir>` | resolution order | Workspace root (becomes `FLUTTER_WORKSPACE`). |
| `-o`, `--output <path>` | `<workspace>/setup_env.sh` | Output file path. |
| `--print` | off | Print to stdout instead of writing a file. |

```sh
emb env                 # (re)write <workspace>/setup_env.sh
emb env -w /tmp/ws1     # regenerate after moving the workspace
emb env --print         # preview on stdout
```

---

### `emb update`

Update the CLI itself (via `pub`). No options.

```sh
emb update
```

---

### `emb cache`

Inspect and reclaim the shared artifact cache — a content-addressed store of
toolchain and engine artifacts, downloaded once per machine and shared across
every workspace and target. Location resolves as `$EMB_CACHE_DIR`, else
`$XDG_CACHE_HOME/emb`, else `~/.cache/emb`.

| Subcommand | Description |
|---|---|
| `path` | Print the resolved cache directory. |
| `list [--json]` | List store entries (kind, key, size, live references). |
| `gc [--dry-run]` | Remove incomplete entries and unreferenced, stale ones; report space reclaimed. Also drops a `flatpak-sdk` SDK or runtime no build has checked out for a week, and the OSTree objects only older commits needed. |
| `migrate [-w <ws>] [--dry-run]` | Adopt a workspace's existing toolchain/engine trees into the store (moved in place of a re-download), leaving symlinks behind. |
| `push [<kind>/<key> …] --registry <r> [--repo <r>] [--force] [--dry-run] [--json]` | Upload store entries to an OCI registry as artifacts (via `oras`), so a team/CI shares prebuilt trees. Defaults to every complete entry; skips refs that already exist unless `--force`. |
| `pull <kind>/<key> … --registry <r> [--repo <r>] [--link <dir>] [--json]` | Download named entries from the registry into the store (extract-staged like a local build); `--link` also symlinks each into `<dir>`. |
| `export <archive.tar.zst> [--cas-only] [--image <ref>]` | Package the offline build closure (content-addressed blobs, extracted trees, apt `-dev` set, vendored crates, pub packages) into one deterministic `.tar.zst` escrow archive. `--cas-only` keeps just the blobs (~half the size; trees re-extract on an offline resolve). `--image` pins the build-environment image (from `emb cross --dockerfile`) in the manifest — use a digest ref. See [Offline builds](#offline-builds). |
| `import <archive.tar.zst> [--json]` | Restore an escrow archive into the cache, merging with what's there (content-addressed entries are identical, so overlap is safe); reports the pinned build-environment image, if any. |

The OCI registry (`push`/`pull`) is the *live* mirror under your control; an
escrow archive (`export`/`import`) is the *offline* copy — a single file you own
that reconstructs the closure years later, self-verifying on restore because its
blobs are content-addressed. The archive is *data*, though — years on it still
needs a runnable environment (emb, the Flutter SDK, a period-appropriate host).
Pin that with `--image <ref>@sha256:…`, a container image emb can emit via
[`emb cross --dockerfile`](#toolchain-images), so the escrow references the
environment that reconstructs the closure, not just the bytes.

`push`/`pull` speak to an OCI registry through `oras` (one static binary on
Linux/macOS/Windows, no daemon). Set the registry with `--registry` or
`$EMB_CACHE_REGISTRY` and authenticate beforehand with `oras login` (it reuses
`~/.docker/config.json`). The ref for an entry is
`<registry>/<repo>:<kind>-<key>` (repo defaults to `emb-cache`). Entry keys are
identity-based, so a puller must name the exact `<kind>/<key>` (from `emb cache
list` on the producer, or a prior resolve).

```sh
emb cache path
emb cache list --json | jq '.data.entries'
emb cache gc --dry-run
emb cache migrate --dry-run          # preview adoptions for the current workspace
oras login ghcr.io                   # once, to authenticate
emb cache push --registry ghcr.io/acme --dry-run   # preview refs
emb cache pull toolchain/arm-gnu-12.3.rel1-x86_64-aarch64-none-linux-gnu \
  --registry ghcr.io/acme
emb cache export product-lts-2024.tar.zst    # escrow the whole offline closure
emb cache import product-lts-2024.tar.zst    # ...restore it on another machine
```

---

## Modes

| `--mode`  | How it builds                         | Bundle contents | Valid in |
|-----------|---------------------------------------|-----------------|----------|
| `debug`   | JIT — `flutter build bundle --debug`  | `kernel_blob.bin`, **no** `libapp.so` | `bundle`, `build`, `engine`, `setup` |
| `profile` | AOT (`gen_snapshot`)                  | `libapp.so` (+ profile engine) | all |
| `release` | AOT (`gen_snapshot`)                  | `libapp.so` (+ release engine) | all |

`emb aot` only accepts `release`/`profile` (debug isn't AOT). Where a command
takes **multiple** modes (`aot`, `build`, `engine`, `setup`), repeat the flag:
`--mode release --mode profile`. `emb bundle` takes a **single** mode.

A bundle is the directory ivi-homescreen consumes:

```
<bundle>/
  data/flutter_assets/        # app code + assets
  data/icudtl.dat             # from the engine
  lib/libflutter_engine.so    # from the engine (per mode)
  lib/libapp.so               # AOT image (profile/release only)
```

---

## Architectures & cross-compiling

`--arch` accepts machine names or Flutter tokens; they normalize to one of four
**engine arch tokens** used in paths and bundle names:

| You pass | Normalized token |
|---|---|
| `x64`, `x86_64`, `amd64` | `x86_64` |
| `arm64`, `aarch64` | `arm64` |
| `arm`, `armv7`, `armv7hf`, `armhf` | `armv7hf` |
| `riscv64` | `riscv64` |

Cross-compile is **x86_64 host → target arch**. The meta-flutter engine SDK
ships a host-x86_64 **simulator** `gen_snapshot` that emits target code and
carries its own loader/libc in `clang_x64/lib64`, so it runs on any host glibc —
**no qemu required**. `emb` selects and runs it automatically; `--gen-snapshot`
/ `--glibc-sysroot` override if needed. Building **on** an arm64 host targets
arm64 natively.

---

## Development

```sh
dart pub get
dart analyze
dart test
```

All three host-package backends (PackageKit, Homebrew, WinGet) are compiled into
every build. Each package's native build hook no-ops on unsupported platforms.

### Releasing

1. Merge the release PR: `pubspec.yaml` at the release version, the changelog
   under that version's heading.
2. Wait for CI on `main` at the merge commit.
3. Tag that commit `v<version>` and push the tag.

The `publish` workflow takes it from the tag: it refuses a tag that does not
match `pubspec.yaml` or a `-dev` version, runs `dart pub publish --dry-run`,
and uploads to pub.dev. It stores no secret; pub.dev accepts the upload
because automated publishing is turned on for the package there, for this
repository and the tag pattern `v{{version}}`. The GitHub release is made by
hand. Run from the Actions page, the workflow validates and uploads nothing.

[license_badge]: https://img.shields.io/badge/license-Apache%202.0-blue.svg
[license_link]: https://opensource.org/licenses/Apache-2.0
[very_good_analysis_badge]: https://img.shields.io/badge/style-very_good_analysis-B22C89.svg
[very_good_analysis_link]: https://pub.dev/packages/very_good_analysis
