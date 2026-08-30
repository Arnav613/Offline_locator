import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/ephemeral_id.dart';
import 'package:offline_location/session/group.dart';

/// A fixed key, so a group's id is stable across runs.
final _key = SessionKey(Uint8List.fromList(List.generate(32, (i) => i)));

MemberId _id(int n) => MemberId(n.toRadixString(16).padLeft(16, '0'));

Group _group() => Group(
      key: _key,
      self: _id(1),
      createdAt: DateTime.utc(2026, 8, 30),
      name: 'the pub',
      members: {_id(1): GroupMember(id: _id(1), name: 'me')},
    );

void main() {
  group('member ids', () {
    test('two freshly minted ids differ', () {
      expect(MemberId.generate().value, isNot(MemberId.generate().value));
    });

    test('an id survives a round trip through its bytes', () {
      final id = MemberId.generate();
      expect(MemberId.fromBytes(id.toBytes()).value, id.value);
    });

    test('an id of the wrong length is refused rather than padded', () {
      expect(() => MemberId.fromBytes([1, 2, 3]), throwsArgumentError);
    });
  });

  group('the roster converges without anybody being in charge', () {
    test('an invite adds somebody', () {
      final g = _group().invite(_id(2), name: 'bob');
      expect(g.others.map((m) => m.name), ['bob']);
    });

    test('a removal is a tombstone, not a deletion', () {
      final g = _group().invite(_id(2), name: 'bob').remove(_id(2));
      expect(g.others, isEmpty);
      // Still present, so the removal can be gossiped onward. A group that
      // forgot its removals would have them undone by the next member who had
      // not heard yet.
      expect(g.members.containsKey(_id(2)), isTrue);
      expect(g.members[_id(2)]!.removed, isTrue);
    });

    test('a stale addition cannot resurrect a removed member', () {
      final g = _group().invite(_id(2), name: 'bob').remove(_id(2));
      // Somebody who last heard about Bob when he was added gossips that to us.
      final stale = GroupMember(id: _id(2), name: 'bob', version: 1);
      expect(g.mergeMember(stale).others, isEmpty);
    });

    test('a re-invite outranks the tombstone that preceded it', () {
      final g = _group().invite(_id(2), name: 'bob').remove(_id(2));
      expect(g.invite(_id(2), name: 'bob').others.map((m) => m.name), ['bob']);
    });

    /// The one merge rule with a choice in it. Two people edit concurrently,
    /// neither has seen the other, and the versions tie. Preferring the
    /// addition would let a removal be silently undone, which is a person back
    /// on screen with nothing to explain it.
    test('removal wins a tie', () {
      final g = _group().invite(_id(2), name: 'bob');
      final removedElsewhere = g.members[_id(2)]!.copyWith(removed: true);
      final renamedHere = g.members[_id(2)]!.copyWith(name: 'bobby');

      expect(g.mergeMember(removedElsewhere).others, isEmpty);
      // And the order the two arrive in makes no difference.
      expect(
        g.mergeMember(renamedHere).mergeMember(removedElsewhere).others,
        isEmpty,
      );
      expect(
        g.mergeMember(removedElsewhere).mergeMember(renamedHere).others,
        isEmpty,
      );
    });

    test('merging is order-independent and repeats are harmless', () {
      final entries = [
        GroupMember(id: _id(2), name: 'bob', version: 3),
        GroupMember(id: _id(2), name: 'bo', version: 1),
        GroupMember(id: _id(3), name: 'carol', version: 2),
      ];
      final forward = _group().merge(entries);
      final backward = _group().merge(entries.reversed);
      final twice = _group().merge(entries).merge(entries);

      String names(Group g) =>
          (g.others.map((m) => m.name).toList()..sort()).join(',');

      expect(names(forward), 'bob,carol');
      expect(names(backward), names(forward));
      expect(names(twice), names(forward));
    });

    test('a full group refuses another member but still accepts a removal', () {
      var g = _group();
      for (var i = 2; i <= Group.maxMembers; i++) {
        g = g.invite(_id(i));
      }
      expect(g.isFull, isTrue);

      final overflowing = g.invite(_id(99));
      expect(overflowing.members.containsKey(_id(99)), isFalse);

      // A tombstone for somebody we have never heard of is still folded in.
      // Refusing it is how a full group becomes one nobody can leave: the
      // removal would bounce off every member who was already full.
      final tombstone = GroupMember(id: _id(98), version: 2, removed: true);
      expect(g.mergeMember(tombstone).members.containsKey(_id(98)), isTrue);
    });

    test('leaving is removing yourself', () {
      final g = _group().invite(_id(2), name: 'bob');
      final left = g.remove(g.self);
      expect(left.roster.map((m) => m.id.value), [_id(2).value]);
    });
  });

  group('persistence', () {
    test('a group survives a round trip through its file', () {
      final g = _group().invite(_id(2), name: 'bob').remove(_id(2));
      final back = Group.fromJson(g.toJson());

      expect(back.id, g.id);
      expect(back.self.value, g.self.value);
      expect(back.name, g.name);
      expect(back.members.length, g.members.length);
      expect(back.members[_id(2)]!.removed, isTrue);
    });

    test('one unreadable member costs that member and not the group', () {
      final json = _group().invite(_id(2), name: 'bob').toJson();
      (json['members'] as List<dynamic>).add({'nonsense': true});

      final back = Group.fromJson(json);
      expect(back.others.map((m) => m.name), ['bob']);
    });
  });
}
