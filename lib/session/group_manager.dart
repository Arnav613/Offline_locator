import 'package:flutter/foundation.dart';

import '../ble/ephemeral_id.dart';
import 'group.dart';
import 'group_store.dart';

/// The groups this phone belongs to, and everything a screen does to them.
///
/// Pulled out of the widgets for the same reason `RadarReadout` was: every
/// operation here has a rule attached that is easy to state and easy to lose in
/// a build method. Leaving is not disbanding. Re-inviting has to outrank a
/// tombstone. A full group still accepts a removal. As a plain object these can
/// be asserted; inside an `onPressed` they can only be reviewed.
///
/// Persists after every change rather than on the way out. There is no Save
/// button anywhere in this app, and a group whose membership survived only if
/// you left the screen the right way would be the first place that mattered.
class GroupManager extends ChangeNotifier {
  final GroupStore store;

  GroupManager({GroupStore? store}) : store = store ?? GroupStore();

  List<Group> _groups = [];
  bool _loaded = false;

  /// Every group this phone belongs to, newest first.
  List<Group> get groups => List.unmodifiable(_groups);

  /// Whether the file has been read yet.
  ///
  /// Screens wait for this before deciding they have no groups, so an install
  /// with three of them does not flash an empty state on every launch — the
  /// same reason the root waits before deciding whether to show onboarding.
  bool get loaded => _loaded;

  Future<void> load() async {
    _groups = await store.load();
    _loaded = true;
    notifyListeners();
  }

  Group? byId(String id) {
    for (final g in _groups) {
      if (g.id == id) return g;
    }
    return null;
  }

  /// Starts a group with nobody in it but you.
  ///
  /// Returns it, because the caller almost always wants to go straight to
  /// inviting somebody and would otherwise have to find it again by id.
  Future<Group> create({required String name, String creatorName = ''}) async {
    final group = Group.create(
      name: name.trim(),
      at: DateTime.now(),
      creatorName: creatorName.trim(),
    );
    await _save(group);
    return group;
  }

  /// Joins a group somebody invited us into.
  ///
  /// Our member id is minted here rather than taken from the invitation: it is
  /// ours, and an identity somebody else chose for us is one they can hand to a
  /// third party. See [Group.join].
  Future<Group> join({
    required SessionKey key,
    required String name,
    String selfName = '',
  }) async {
    final group = Group.join(
      key: key,
      name: name,
      at: DateTime.now(),
      selfName: selfName,
    );
    await _save(group);
    return group;
  }

  /// Records that an invitation was delivered to a paired friend.
  ///
  /// Not a membership — this phone cannot mint an identity for somebody else,
  /// so it genuinely does not know whether they joined. See
  /// [Group.invitations].
  Future<Group?> recordInvitation(String groupId, String pairedPeerId) =>
      _mutate(groupId, (g) => g.invitationSent(pairedPeerId, DateTime.now()));

  /// Adds somebody, or renames them if the roster already knows them.
  ///
  /// The member id comes from the invitation exchange rather than from here —
  /// this phone cannot mint an identity for somebody else. See `MemberId`.
  Future<Group?> invite(
    String groupId,
    MemberId member, {
    String name = '',
  }) =>
      _mutate(groupId, (g) => g.invite(member, name: name));

  /// Folds in a roster somebody gossiped to us.
  ///
  /// Order-independent and idempotent, so a page is applied the moment it
  /// arrives rather than held until the rest of the roster turns up.
  Future<Group?> merge(String groupId, Iterable<GroupMember> incoming) =>
      _mutate(groupId, (g) => g.merge(incoming));

  /// Writes somebody out of the group.
  Future<Group?> remove(String groupId, MemberId member) =>
      _mutate(groupId, (g) => g.remove(member));

  /// Leaves a group: a tombstone for yourself, so the others stop drawing you.
  ///
  /// **Leaving and forgetting are two steps and the order matters.** This is the
  /// announcement, and it needs the key to send it; [forget] destroys the key.
  /// Doing only this leaves a group on your phone you are no longer in; doing
  /// only [forget] leaves everybody else still expecting you. The screen does
  /// both, in this order, and cannot do them the other way round.
  Future<Group?> leave(String groupId) {
    final group = byId(groupId);
    if (group == null) return Future.value(null);
    return _mutate(groupId, (g) => g.remove(g.self));
  }

  /// Destroys a group's key on this phone.
  ///
  /// Not the same as [leave] — see the note there. Nothing is announced, which
  /// is the right behaviour for a group whose other members are long gone and
  /// the wrong behaviour for one you are walking away from.
  Future<void> forget(String groupId) async {
    _groups = await store.forget(groupId);
    notifyListeners();
  }

  Future<Group?> rename(String groupId, String name) async {
    final group = byId(groupId);
    if (group == null) return null;
    final renamed = Group(
      key: group.key,
      self: group.self,
      name: name.trim(),
      createdAt: group.createdAt,
      members: group.members,
      invitations: group.invitations,
    );
    await _save(renamed);
    return renamed;
  }

  Future<Group?> _mutate(String groupId, Group Function(Group) change) async {
    final group = byId(groupId);
    if (group == null) return null;
    final next = change(group);
    // Nothing changed — a merge that taught us nothing, or a removal of
    // somebody who was not there. Writing anyway would rewrite the file, and
    // scrub and rewrite a set of keys, on every gossip that told us what we
    // already knew.
    if (identical(next, group)) return group;
    await _save(next);
    return next;
  }

  Future<void> _save(Group group) async {
    _groups = await store.save(group);
    notifyListeners();
  }
}
