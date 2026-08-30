import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/control_frame.dart';
import 'package:offline_location/ble/ephemeral_id.dart';
import 'package:offline_location/ble/group_frame.dart';
import 'package:offline_location/ble/packet_codec.dart';
import 'package:offline_location/session/group.dart';

final _key = SessionKey(Uint8List.fromList(List.generate(32, (i) => i * 7 % 256)));

MemberId _id(int n) => MemberId(n.toRadixString(16).padLeft(16, '0'));

void main() {
  group('the invitation', () {
    test('carries the key, the sender and the name intact', () {
      final bytes = GroupInviteFrame.encode(
        key: _key,
        sender: _id(42),
        name: 'the pub',
      );
      final back = GroupInviteFrame.decode(bytes);

      expect(back.key.bytes, _key.bytes);
      expect(back.sender.value, _id(42).value);
      expect(back.name, 'the pub');
    });

    test('fits inside one control message', () {
      final bytes = GroupInviteFrame.encode(
        key: _key,
        sender: _id(1),
        name: 'x' * GroupInviteFrame.maxNameBytes,
      );
      expect(bytes.length, lessThanOrEqualTo(ControlFrameCodec.maxMessageLength));
    });

    test('a name is cut between characters, never mid-sequence', () {
      // Four bytes each, so a byte-offset cut would land inside one and decode
      // to a replacement character.
      final bytes = GroupInviteFrame.encode(
        key: _key,
        sender: _id(1),
        name: '😀' * 20,
      );
      final name = GroupInviteFrame.decode(bytes).name;
      expect(name.runes.every((r) => r == '😀'.runes.first), isTrue);
      expect(name, isNotEmpty);
    });

    /// Stricter than [PeerNameFrame] on purpose. A mangled name is a label that
    /// looks wrong; a mangled key is a group nobody can talk to and no user can
    /// diagnose.
    test('a truncated frame is refused rather than half-read', () {
      final bytes = GroupInviteFrame.encode(
        key: _key,
        sender: _id(1),
        name: 'x',
      );
      expect(
        () => GroupInviteFrame.decode(bytes.sublist(0, 20)),
        throwsA(isA<PacketFormatException>()),
      );
    });

    test('a frame from a build that speaks a different layout is refused', () {
      final bytes = GroupInviteFrame.encode(
        key: _key,
        sender: _id(1),
        name: 'x',
      );
      bytes[0] = GroupInviteFrame.version + 1;
      expect(
        () => GroupInviteFrame.decode(bytes),
        throwsA(isA<PacketFormatException>()),
      );
    });
  });

  group('the roster', () {
    List<GroupMember> members(int n) => [
          for (var i = 0; i < n; i++)
            GroupMember(id: _id(i), name: 'friend$i', version: i + 1),
        ];

    test('a full group round-trips through its pages', () {
      final original = members(Group.maxMembers);
      final pages = GroupRosterFrame.encodePages(original);

      final decoded = <GroupMember>[];
      for (final page in pages) {
        decoded.addAll(GroupRosterFrame.decode(page).members);
      }

      expect(decoded.length, original.length);
      for (var i = 0; i < original.length; i++) {
        expect(decoded[i].id.value, original[i].id.value);
        expect(decoded[i].name, original[i].name);
        expect(decoded[i].version, original[i].version);
      }
    });

    test('every page fits the control channel', () {
      for (final page in GroupRosterFrame.encodePages(members(Group.maxMembers))) {
        expect(page.length, lessThanOrEqualTo(ControlFrameCodec.maxMessageLength));
      }
    });

    test('a tombstone survives the wire', () {
      final pages = GroupRosterFrame.encodePages([
        GroupMember(id: _id(3), name: 'bob', version: 4, removed: true),
      ]);
      final back = GroupRosterFrame.decode(pages.single).members.single;
      expect(back.removed, isTrue);
      expect(back.version, 4);
    });

    /// A page is applied on arrival rather than held until the roster is whole,
    /// so a link that drops halfway costs only the members that page carried.
    test('one page on its own is a usable merge', () {
      final pages = GroupRosterFrame.encodePages(members(Group.maxMembers));
      expect(pages.length, greaterThan(1));

      var g = Group(
        key: _key,
        self: _id(0),
        createdAt: DateTime.utc(2026, 8, 30),
      );
      g = g.merge(GroupRosterFrame.decode(pages.first).members);

      expect(g.roster, isNotEmpty);
      expect(g.roster.length, lessThan(Group.maxMembers));
    });

    test('an empty roster is still one page, not silence', () {
      final pages = GroupRosterFrame.encodePages([]);
      expect(pages, hasLength(1));
      final back = GroupRosterFrame.decode(pages.single);
      expect(back.members, isEmpty);
      expect(back.pageCount, 1);
    });

    test('a page that claims to be outside its own count is refused', () {
      final page = GroupRosterFrame.encodePages(members(1)).single;
      page[1] = 5; // page index
      page[2] = 2; // of two
      expect(
        () => GroupRosterFrame.decode(page),
        throwsA(isA<PacketFormatException>()),
      );
    });

    test('an entry that ends mid-name is refused rather than guessed at', () {
      final page = GroupRosterFrame.encodePages(members(1)).single;
      expect(
        () => GroupRosterFrame.decode(page.sublist(0, page.length - 3)),
        throwsA(isA<PacketFormatException>()),
      );
    });

    /// A version that wrapped past 255 would read as *older* than the entry it
    /// replaces, and the roster would stop converging — which shows up as a
    /// member who cannot be renamed, with nothing to point at.
    test('a version past the field saturates rather than wrapping', () {
      final pages = GroupRosterFrame.encodePages([
        GroupMember(id: _id(1), name: 'bob', version: 300),
      ]);
      expect(GroupRosterFrame.decode(pages.single).members.single.version, 255);
    });
  });
}
