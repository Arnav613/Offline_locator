import 'dart:io';
import 'dart:typed_data';

import 'package:offline_location/ble/ephemeral_id.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/session/group.dart';
import 'package:offline_location/session/group_manager.dart';
import 'package:offline_location/session/group_store.dart';

MemberId _m(int n) => MemberId(n.toRadixString(16).padLeft(16, '0'));

void main() {
  late Directory temp;
  late GroupManager manager;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('groupmgr');
    manager = GroupManager(store: GroupStore(directory: () async => temp.path));
    await manager.load();
  });

  tearDown(() async {
    manager.dispose();
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test('an install with no groups is loaded and empty, not merely empty', () {
    expect(manager.loaded, isTrue);
    expect(manager.groups, isEmpty);
  });

  test('a new group holds its creator and nobody else', () async {
    final g = await manager.create(name: 'the pub', creatorName: 'me');
    expect(g.name, 'the pub');
    expect(g.roster.map((m) => m.id.value), [g.self.value]);
    expect(g.others, isEmpty);
  });

  test('every change is persisted without anybody pressing Save', () async {
    final g = await manager.create(name: 'the pub');
    await manager.invite(g.id, _m(2), name: 'bob');

    final reloaded = GroupManager(
      store: GroupStore(directory: () async => temp.path),
    );
    await reloaded.load();
    expect(reloaded.byId(g.id)!.others.map((m) => m.name), ['bob']);
    reloaded.dispose();
  });

  test('two groups coexist', () async {
    await manager.create(name: 'flatmates');
    await manager.create(name: 'festival');
    expect(manager.groups.map((g) => g.name), containsAll(['flatmates', 'festival']));
  });

  test('a change notifies, so a screen watching it redraws', () async {
    var notifications = 0;
    manager.addListener(() => notifications++);
    await manager.create(name: 'the pub');
    expect(notifications, greaterThan(0));
  });

  group('leaving', () {
    /// Leaving is a tombstone for yourself; forgetting destroys the key. Doing
    /// only the first leaves a group on your phone you are not in; doing only
    /// the second leaves everybody else still expecting you.
    test('leaving writes a tombstone for us and keeps the group', () async {
      final g = await manager.create(name: 'the pub');
      await manager.invite(g.id, _m(2), name: 'bob');

      final left = await manager.leave(g.id);
      expect(left!.roster.map((m) => m.id.value), [_m(2).value]);
      // Still here, because the departure has to be gossiped before the key can
      // go — you cannot announce leaving with a key you have destroyed.
      expect(manager.byId(g.id), isNotNull);
    });

    test('forgetting destroys the group on this phone', () async {
      final g = await manager.create(name: 'the pub');
      await manager.forget(g.id);
      expect(manager.byId(g.id), isNull);
      expect(manager.groups, isEmpty);
    });
  });

  group('the roster', () {
    test('a re-invite outranks the tombstone that preceded it', () async {
      final g = await manager.create(name: 'the pub');
      await manager.invite(g.id, _m(2), name: 'bob');
      await manager.remove(g.id, _m(2));
      expect(manager.byId(g.id)!.others, isEmpty);

      await manager.invite(g.id, _m(2), name: 'bob');
      expect(manager.byId(g.id)!.others.map((m) => m.name), ['bob']);
    });

    test('gossip merges in', () async {
      final g = await manager.create(name: 'the pub');
      await manager.merge(g.id, [
        GroupMember(id: _m(2), name: 'bob', version: 1),
        GroupMember(id: _m(3), name: 'carol', version: 1),
      ]);
      expect(manager.byId(g.id)!.others, hasLength(2));
    });

    /// A gossip that taught us nothing must not rewrite the file — which would
    /// scrub and rewrite a set of keys on every exchange that told us what we
    /// already knew.
    test('gossip that changes nothing does not notify', () async {
      final g = await manager.create(name: 'the pub');
      await manager.invite(g.id, _m(2), name: 'bob');

      var notifications = 0;
      manager.addListener(() => notifications++);
      await manager.merge(g.id, [
        GroupMember(id: _m(2), name: 'bob', version: 1),
      ]);
      expect(notifications, 0);
    });

    test('an operation on a group that is gone returns null rather than throwing',
        () async {
      expect(await manager.invite('nosuchgroup', _m(2)), isNull);
      expect(await manager.leave('nosuchgroup'), isNull);
      expect(await manager.rename('nosuchgroup', 'x'), isNull);
    });
  });

  /// One friend can be in as many groups as you like, and the two facts about
  /// them are kept apart on purpose: the *pairing* is one thing, and their
  /// membership of each group is another, minted per group. A friend is never
  /// "in a group" globally, which is what makes the same person in three groups
  /// three independent rosters rather than one shared identity to keep in step.
  group('one friend in several groups', () {
    test('the same pairing can be invited into every one of them', () async {
      final pub = await manager.create(name: 'the pub');
      final work = await manager.create(name: 'work');

      // Different member ids for the same human, because each group mints its
      // own. Sharing one across groups would let anybody in either group
      // recognise them in the other.
      await manager.invite(pub.id, _m(2), name: 'bob');
      await manager.invite(work.id, _m(9), name: 'bob');

      expect(manager.byId(pub.id)!.others.map((m) => m.name), ['bob']);
      expect(manager.byId(work.id)!.others.map((m) => m.name), ['bob']);
    });

    test('an invitation to one group is not an invitation to the other',
        () async {
      final pub = await manager.create(name: 'the pub');
      final work = await manager.create(name: 'work');
      await manager.recordInvitation(pub.id, 'peer-1');

      expect(manager.byId(pub.id)!.pendingInvitations(), hasLength(1));
      expect(manager.byId(work.id)!.pendingInvitations(), isEmpty);
    });

    /// Leaving one group must not touch the others, and it must not touch the
    /// pairing either — the friend is still a friend.
    test('leaving one leaves the rest alone', () async {
      final pub = await manager.create(name: 'the pub');
      final work = await manager.create(name: 'work');
      await manager.invite(pub.id, _m(2), name: 'bob');
      await manager.invite(work.id, _m(9), name: 'bob');

      await manager.leave(pub.id);
      await manager.forget(pub.id);

      expect(manager.byId(pub.id), isNull);
      expect(manager.byId(work.id)!.others.map((m) => m.name), ['bob']);
    });

    test('all of it survives a reload', () async {
      final pub = await manager.create(name: 'the pub');
      final work = await manager.create(name: 'work');
      await manager.invite(pub.id, _m(2), name: 'bob');
      await manager.invite(work.id, _m(9), name: 'bob');

      final reloaded = GroupManager(
        store: GroupStore(directory: () async => temp.path),
      );
      await reloaded.load();
      expect(reloaded.groups, hasLength(2));
      expect(reloaded.byId(pub.id)!.others.map((m) => m.name), ['bob']);
      expect(reloaded.byId(work.id)!.others.map((m) => m.name), ['bob']);
      reloaded.dispose();
    });
  });

  group('joining and invitations', () {
    test('joining mints our own identity rather than taking one offered', () async {
      final key = SessionKey(Uint8List.fromList(List.generate(32, (i) => i)));
      final a = await manager.join(key: key, name: 'the pub', selfName: 'me');
      // A second phone joining the same group gets a different identity, which
      // is what stops two people sharing one dot.
      final other = GroupManager(
        store: GroupStore(directory: () async => temp.path),
      );
      await other.load();
      final b = Group.join(key: key, name: 'the pub', at: DateTime.now());
      other.dispose();

      expect(a.self.value, isNot(b.self.value));
      expect(a.roster.map((m) => m.name), ['me']);
    });

    /// This phone cannot mint an identity for somebody else, so a delivered
    /// invitation is a log entry and not a membership. Recording it as a member
    /// would put a person on the roster who may never have tapped accept.
    test('a delivered invitation is recorded without adding a member', () async {
      final g = await manager.create(name: 'the pub');
      await manager.recordInvitation(g.id, 'peer-1');

      final after = manager.byId(g.id)!;
      expect(after.others, isEmpty);
      expect(after.pendingInvitations().map((i) => i.peerId), ['peer-1']);
    });

    test('an invitation older than a day stops being news', () async {
      final g = await manager.create(name: 'the pub');
      await manager.recordInvitation(g.id, 'peer-1');

      final after = manager.byId(g.id)!;
      final later = DateTime.now().add(const Duration(days: 2));
      expect(after.pendingInvitations(now: later), isEmpty);
    });

    test('invitations survive a rename', () async {
      final g = await manager.create(name: 'the pub');
      await manager.recordInvitation(g.id, 'peer-1');
      await manager.rename(g.id, 'the other pub');

      final after = manager.byId(g.id)!;
      expect(after.name, 'the other pub');
      expect(after.pendingInvitations(), hasLength(1));
    });

    test('invitations survive being written and read back', () async {
      final g = await manager.create(name: 'the pub');
      await manager.recordInvitation(g.id, 'peer-1');

      final reloaded = GroupManager(
        store: GroupStore(directory: () async => temp.path),
      );
      await reloaded.load();
      expect(reloaded.byId(g.id)!.pendingInvitations(), hasLength(1));
      reloaded.dispose();
    });
  });
}
