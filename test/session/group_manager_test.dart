import 'dart:io';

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
}
