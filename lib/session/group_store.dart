import 'dart:convert';
import 'dart:io';

import '../platform/log_store.dart';
import 'group.dart';

/// Where the groups this phone belongs to are kept.
///
/// A sibling of `PeerStore` and deliberately the same shape, down to the
/// scrub-before-write: a group key opens everybody's positions to whoever holds
/// it, which makes it at least as worth destroying properly as a pairwise one.
///
/// ## Why groups are a list rather than one
///
/// The same reason pairings are. Somebody has a group for their flatmates and a
/// group for a festival, and being in the second should not end the first — a
/// store that held one would make joining a group a way of silently leaving
/// another.
///
/// Only one group is *live* in a session at a time, because the radio can only
/// be in one, but that is a session's choice and not this file's business.
class GroupStore {
  /// Resolves the directory to write into. Injectable so tests can point at a
  /// temporary directory instead of a method channel.
  final Future<String> Function() directory;

  GroupStore({Future<String> Function()? directory})
      : directory = directory ?? LogStore.secureDirectory;

  static const String fileName = 'groups.json';

  Future<File> _file() async =>
      File('${await directory()}${Platform.pathSeparator}$fileName');

  /// Every group this phone belongs to, newest first.
  ///
  /// Always a fresh growable list, including when empty — the mutators below
  /// read through this and edit what comes back, so a `const []` would turn
  /// making your first group into a runtime error.
  ///
  /// One unreadable group costs that group and not the list, and the file is
  /// rewritten without it. A group whose roster is partly unreadable survives
  /// with the members that parsed: the rest come back on the next gossip, which
  /// is the whole reason [Group.fromJson] is forgiving.
  Future<List<Group>> load() async {
    final file = await _file();
    if (!await file.exists()) return [];

    List<dynamic> raw;
    try {
      final json = jsonDecode(await file.readAsString());
      raw = (json as Map)['groups'] as List<dynamic>;
    } catch (_) {
      await _scrub(file);
      return [];
    }

    final groups = <Group>[];
    for (final entry in raw) {
      try {
        groups.add(Group.fromJson((entry as Map).cast<String, dynamic>()));
      } catch (_) {
        // One unreadable group. Skipping it drops it on the next write.
      }
    }
    if (groups.length != raw.length) await _write(groups);
    return groups;
  }

  /// Adds a group, or replaces the one with the same [Group.id].
  ///
  /// Replacing in place is what makes this the roster's save path as well as
  /// its create path: a group whose membership has changed is the same group,
  /// identified by the same key, and it must not land beside its former self.
  Future<List<Group>> save(Group group) async {
    final groups = await load();
    final at = groups.indexWhere((g) => g.id == group.id);
    if (at >= 0) {
      groups[at] = group;
    } else {
      groups.insert(0, group);
    }
    await _write(groups);
    return groups;
  }

  /// Forgets one group and destroys its key.
  ///
  /// Note this is *disbanding on this phone*, not leaving: leaving is
  /// [Group.remove] on yourself, which gossips a tombstone so the others stop
  /// drawing you. Doing only this leaves everybody else still expecting you,
  /// which is why the UI should do both and in that order — you cannot announce
  /// your departure with a key you have already destroyed.
  Future<List<Group>> forget(String id) async {
    final groups = await load();
    groups.removeWhere((g) => g.id == id);
    if (groups.isEmpty) {
      await clear();
      return [];
    }
    await _write(groups);
    return groups;
  }

  Future<void> clear() async => _scrub(await _file());

  /// Writes the whole list, scrubbing what was there first.
  ///
  /// The scrub matters on every write, not only on delete: removing one group
  /// of three rewrites the file shorter, and without the overwrite the tail of
  /// the old file — holding the key just deleted — stays on disk behind the new
  /// content. On flash this is best effort rather than a guarantee, for the
  /// reasons set out in `PeerStore`.
  Future<void> _write(List<Group> groups) async {
    final file = await _file();
    await file.parent.create(recursive: true);
    await _zero(file);
    await file.writeAsString(
      jsonEncode({'v': 1, 'groups': [for (final g in groups) g.toJson()]}),
      flush: true,
    );
  }

  Future<void> _zero(File file) async {
    try {
      if (!await file.exists()) return;
      await file.writeAsString('0' * await file.length(), flush: true);
    } catch (_) {
      // Best effort. A failure to overwrite must not stop the write or the
      // delete that follows it.
    }
  }

  Future<void> _scrub(File file) async {
    if (!await file.exists()) return;
    await _zero(file);
    try {
      await file.delete();
    } catch (_) {
      // Already gone, or read-only. Nothing further to try.
    }
  }
}
