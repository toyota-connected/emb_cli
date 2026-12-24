import 'dart:io';

/// Names the host user to the inner emb, as `uid:gid`.
///
/// Docker Engine on Linux runs the container as the host's root, so what the
/// inner emb writes to a mounted folder is `root:root` on the host and the
/// user cannot remove it. The launcher passes this and [hostOwnedEnv]; the
/// inner emb hands the files back before it exits ([restoreHostOwner]).
const hostOwnerEnv = 'EMB_HOST_OWNER';

/// The folders mounted writable, as the container sees them, joined by `:`.
const hostOwnedEnv = 'EMB_HOST_OWNED';

/// Runs a short command to completion. Replaceable for tests.
typedef SyncRunner =
    ProcessResult Function(String executable, List<String> arguments);

final _owner = RegExp(r'^[0-9]{1,10}:[0-9]{1,10}$');

/// The host user as `uid:gid`, or null when there is nothing to hand back:
/// the host is not Linux, the user is root, or `id` did not answer.
///
/// Only Linux: Docker Desktop maps ownership itself, and a uid of macOS means
/// nothing inside its VM.
String? hostOwner({bool? isLinux, SyncRunner run = Process.runSync}) {
  if (!(isLinux ?? Platform.isLinux)) return null;
  int? ask(String flag) {
    try {
      final r = run('id', [flag]);
      if (r.exitCode != 0) return null;
      return int.tryParse((r.stdout as String).trim());
    } on ProcessException {
      return null;
    }
  }

  final uid = ask('-u');
  final gid = ask('-g');
  if (uid == null || gid == null || uid == 0) return null;
  return '$uid:$gid';
}

/// Whether [uidMap] (`/proc/self/uid_map`) maps root in here to root outside.
///
/// That is Docker Engine as it comes. A rootless runtime maps root in here to
/// the user outside (`0 1000 1`): files are the user's already, and a chown to
/// the user's own uid would give them to a sub-id instead. With
/// `userns-remap` root is some other id outside and the user's uid may not be
/// mapped at all. Both are left alone.
bool mapsRootToRoot(String uidMap) {
  for (final line in uidMap.split('\n')) {
    final f = line.trim().split(RegExp(r'\s+'));
    if (f.length == 3 && f[0] == '0') return f[1] == '0';
  }
  return false;
}

String _readUidMap() {
  try {
    return File('/proc/self/uid_map').readAsStringSync();
  } on FileSystemException {
    return '';
  }
}

/// Inside the container: gives what root owns under the mounted folders to
/// the host user. Returns whether it ran.
///
/// Everything root owns there, not only what this run wrote: a run that was
/// killed could not do this, and the next one makes up for it. Links are not
/// followed and other filesystems are not entered. Failures are ignored; the
/// run's own result stands.
///
/// Does nothing unless the launcher asked ([hostOwnerEnv], [hostOwnedEnv]) and
/// root in here is root outside ([mapsRootToRoot]).
bool restoreHostOwner({
  Map<String, String>? environment,
  String Function() readUidMap = _readUidMap,
  SyncRunner run = Process.runSync,
  bool Function(String path) exists = _exists,
}) {
  final env = environment ?? Platform.environment;
  final owner = env[hostOwnerEnv];
  final owned = env[hostOwnedEnv];
  if (owner == null || owned == null || !_owner.hasMatch(owner)) return false;
  final paths = [
    for (final p in owned.split(':'))
      if (p.startsWith('/') && p != '/' && exists(p)) p,
  ];
  if (paths.isEmpty || !mapsRootToRoot(readUidMap())) return false;
  try {
    run('find', [
      ...paths,
      '-xdev',
      '-uid',
      '0',
      '-exec',
      'chown',
      '-h',
      owner,
      '{}',
      '+',
    ]);
  } on ProcessException {
    return false;
  }
  return true;
}

bool _exists(String path) =>
    FileSystemEntity.typeSync(path, followLinks: false) !=
    FileSystemEntityType.notFound;
