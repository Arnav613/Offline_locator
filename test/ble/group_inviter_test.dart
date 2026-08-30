import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/ble_transport.dart';
import 'package:offline_location/ble/control_frame.dart';
import 'package:offline_location/ble/ephemeral_id.dart';
import 'package:offline_location/ble/group_frame.dart';
import 'package:offline_location/ble/group_inviter.dart';
import 'package:offline_location/session/group.dart';

import 'fake_transport.dart';

final _pairKey =
    SessionKey(Uint8List.fromList(List.generate(32, (i) => i * 3 % 256)));
final _groupKey = SessionKey(Uint8List.fromList(List.generate(32, (i) => i)));

MemberId _m(int n) => MemberId(n.toRadixString(16).padLeft(16, '0'));

Group _group({String name = 'the pub'}) => Group(
      key: _groupKey,
      self: _m(1),
      createdAt: DateTime.utc(2026, 8, 30),
      name: name,
      members: {_m(1): GroupMember(id: _m(1), name: 'me')},
    );

GroupInviter _inviter(FakeBleTransport transport) => GroupInviter(
      transport: transport,
      timeout: const Duration(milliseconds: 400),
      tickInterval: const Duration(milliseconds: 5),
    );

/// The invite frame among everything the fake was asked to send, decoded.
({SessionKey key, MemberId sender, String name})? _sentInvite(
  FakeBleTransport transport,
) {
  final reassembler = ControlFrameReassembler();
  for (final packet in transport.sent) {
    if (!ControlFrameCodec.isControlFrame(packet)) continue;
    final message = reassembler.add(packet);
    if (message?.type == ControlFrameType.groupInvite) {
      return GroupInviteFrame.decode(message!.payload);
    }
  }
  return null;
}

void main() {
  late FakeBleTransport transport;

  setUp(() => transport = FakeBleTransport());

  test('a friend who answers gets the key, the sender and the name', () async {
    final inviter = _inviter(transport);

    final pending = inviter.invite(peerKey: _pairKey, group: _group());
    // Let the manager start scanning before the friend appears.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    transport.discover(0, id: EphemeralId.generate(_pairKey), device: 'bob');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    transport.phase(0, BleLinkPhase.ready, mtu: 185, device: 'bob');

    final result = await pending;
    expect(result.outcome, InviteOutcome.delivered);

    final invite = _sentInvite(transport);
    expect(invite, isNotNull);
    expect(invite!.key.bytes, _groupKey.bytes);
    expect(invite.sender.value, _m(1).value);
    expect(invite.name, 'the pub');
  });

  /// The ordinary case, not a fault: nothing in this app advertises while idle,
  /// so a friend whose app is closed simply cannot be found.
  test('a friend who never answers is reported as not found', () async {
    final result =
        await _inviter(transport).invite(peerKey: _pairKey, group: _group());
    expect(result.outcome, InviteOutcome.notFound);
    expect(_sentInvite(transport), isNull);
  });

  test('a radio that is off is reported as off, not as a missing friend',
      () async {
    transport.availabilityResult = const BleAvailability(
      ready: false,
      reason: BleUnavailableReason.adapterOff,
    );
    final result =
        await _inviter(transport).invite(peerKey: _pairKey, group: _group());
    expect(result.outcome, InviteOutcome.radioUnavailable);
  });

  /// The radio is shared with the session the user is about to start, so a link
  /// left open here is a slot that session cannot have.
  test('the link is given back however it ended', () async {
    await _inviter(transport).invite(peerKey: _pairKey, group: _group());
    expect(transport.calls, contains('stopScanning'));
  });

  test('a stranger advertising is not invited', () async {
    final stranger =
        SessionKey(Uint8List.fromList(List.generate(32, (i) => 255 - i)));
    final inviter = _inviter(transport);

    final pending = inviter.invite(peerKey: _pairKey, group: _group());
    await Future<void>.delayed(const Duration(milliseconds: 20));
    transport.discover(0, id: EphemeralId.generate(stranger), device: 'nope');

    final result = await pending;
    expect(result.outcome, InviteOutcome.notFound);
    expect(transport.calls, isNot(contains('connect(nope)')));
  });

  group('reading one', () {
    test('a well-formed invitation decodes', () {
      final bytes = GroupInviteFrame.encode(
        key: _groupKey,
        sender: _m(2),
        name: 'the pub',
      );
      final decoded = GroupInviter.decode(bytes);
      expect(decoded!.key.bytes, _groupKey.bytes);
      expect(decoded.name, 'the pub');
    });

    /// Null rather than a throw: the caller is a control-message handler that
    /// has to keep running, and one malformed frame is one invitation lost
    /// rather than the session it arrived on.
    test('a malformed one is null rather than an exception', () {
      expect(GroupInviter.decode(Uint8List.fromList([1, 2, 3])), isNull);
    });
  });
}
