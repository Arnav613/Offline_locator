import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/control_frame.dart';
import 'package:offline_location/ble/packet_codec.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/types.dart';

Uint8List _payload(int length, {int seed = 0}) =>
    Uint8List.fromList(List.generate(length, (i) => (i * 7 + seed) & 0xFF));

void main() {
  group('framing', () {
    test('a short message is one fragment and survives the round trip', () {
      final payload = _payload(10);
      final frames = ControlFrameCodec.encode(
        ControlFrameType.uwbHandshake,
        payload,
        messageId: 3,
      );

      expect(frames, hasLength(1));

      final message = ControlFrameReassembler().add(frames.single);
      expect(message, isNotNull);
      expect(message!.type, ControlFrameType.uwbHandshake);
      expect(message.payload, payload);
    });

    test('an iOS-sized discovery token fragments and reassembles', () {
      // ~100 bytes is the size of an archived NIDiscoveryToken, which is the
      // whole reason fragmentation exists: it does not fit the 20-byte payload
      // of the default BLE MTU, and the link is built to work before MTU
      // negotiation completes.
      final payload = _payload(104, seed: 11);
      final frames = ControlFrameCodec.encode(
        ControlFrameType.uwbHandshake,
        payload,
        messageId: 9,
      );

      expect(frames.length, greaterThan(1));
      for (final frame in frames) {
        expect(frame.length, lessThanOrEqualTo(20),
            reason: 'a fragment must fit the MTU floor or the link cannot '
                'carry it before negotiation');
      }

      final reassembler = ControlFrameReassembler();
      ControlMessage? out;
      for (final frame in frames) {
        out = reassembler.add(frame) ?? out;
      }
      expect(out?.payload, payload);
    });

    test('an empty payload still produces a deliverable message', () {
      // Losing an empty message entirely would leave the peer waiting for a
      // handshake this side believes it already sent.
      final frames = ControlFrameCodec.encode(
        ControlFrameType.uwbHandshake,
        Uint8List(0),
        messageId: 1,
      );
      expect(frames, hasLength(1));
      final message = ControlFrameReassembler().add(frames.single);
      expect(message, isNotNull);
      expect(message!.payload, isEmpty);
    });

    test('a payload too large to address is refused rather than truncated', () {
      expect(
        () => ControlFrameCodec.encode(
          ControlFrameType.uwbHandshake,
          _payload(ControlFrameCodec.maxMessageLength + 1),
          messageId: 0,
        ),
        throwsArgumentError,
      );
    });
  });

  group('reassembly', () {
    test('fragments arriving out of order still rebuild in order', () {
      final payload = _payload(60, seed: 3);
      final frames = ControlFrameCodec.encode(
        ControlFrameType.uwbHandshake,
        payload,
        messageId: 4,
      );

      final reassembler = ControlFrameReassembler();
      ControlMessage? out;
      for (final frame in frames.reversed) {
        out = reassembler.add(frame) ?? out;
      }
      expect(out?.payload, payload,
          reason: 'the index in the header, not arrival order, decides '
              'placement');
    });

    test('a dropped fragment never completes and is not silently short', () {
      final frames = ControlFrameCodec.encode(
        ControlFrameType.uwbHandshake,
        _payload(60, seed: 5),
        messageId: 6,
      );

      final reassembler = ControlFrameReassembler();
      // Every fragment but one. A message assembled from a subset would be a
      // truncated discovery token that looks well-formed.
      for (final frame in frames.skip(1)) {
        expect(reassembler.add(frame), isNull);
      }
      expect(reassembler.isAssembling, isTrue);
    });

    test('a new message id abandons the partial one', () {
      final first = ControlFrameCodec.encode(
        ControlFrameType.uwbHandshake,
        _payload(60, seed: 1),
        messageId: 1,
      );
      final second = ControlFrameCodec.encode(
        ControlFrameType.uwbHandshake,
        _payload(30, seed: 2),
        messageId: 2,
      );

      final reassembler = ControlFrameReassembler();
      reassembler.add(first.first);

      ControlMessage? out;
      for (final frame in second) {
        out = reassembler.add(frame) ?? out;
      }

      expect(out, isNotNull, reason: 'the newer message must complete');
      expect(out!.payload, _payload(30, seed: 2),
          reason: 'no bytes from the abandoned message may leak into it');
      expect(reassembler.droppedFragments, greaterThan(0));
    });

    test('a stale partial message is abandoned rather than mixed with a later one', () {
      // The hazard this guards: message ids wrap at 256, so a fragment stranded
      // by a lost packet can meet a fragment of a much later message that
      // happens to reuse the id. The two would reassemble into a blob that is
      // well-formed and wrong.
      final frames = ControlFrameCodec.encode(
        ControlFrameType.uwbHandshake,
        _payload(60, seed: 8),
        messageId: 7,
      );

      final reassembler = ControlFrameReassembler(timeout: const Duration(seconds: 5));
      final start = DateTime(2026, 8, 2, 3, 0, 0);
      reassembler.add(frames.first, now: start);

      final out = reassembler.add(
        frames[1],
        now: start.add(const Duration(seconds: 6)),
      );
      expect(out, isNull);
      expect(reassembler.droppedFragments, greaterThan(0));
    });

    test('an index past the declared count is refused', () {
      final frame = Uint8List.fromList([
        ControlFrameCodec.controlFlag | ControlFrameType.uwbHandshake.wireValue,
        1,
        // index 5, count 1 — self-contradictory.
        (5 << 4) | 0,
        0xAA,
      ]);
      final reassembler = ControlFrameReassembler();
      expect(reassembler.add(frame), isNull);
      expect(reassembler.droppedFragments, 1);
    });

    test('an unknown type is ignored rather than fatal', () {
      // A newer build talking to an older one. The state packet on the same
      // characteristic must keep flowing.
      final frame = Uint8List.fromList([
        ControlFrameCodec.controlFlag | 0x0E,
        1,
        0,
        0xAA,
      ]);
      expect(ControlFrameReassembler().add(frame), isNull);
    });

    test('reset drops a partial message so it cannot span a reconnect', () {
      final frames = ControlFrameCodec.encode(
        ControlFrameType.uwbHandshake,
        _payload(60),
        messageId: 2,
      );
      final reassembler = ControlFrameReassembler();
      reassembler.add(frames.first);
      expect(reassembler.isAssembling, isTrue);

      reassembler.reset();
      expect(reassembler.isAssembling, isFalse);

      // The remaining fragments of the old message must not now complete.
      ControlMessage? out;
      for (final frame in frames.skip(1)) {
        out = reassembler.add(frame) ?? out;
      }
      expect(out, isNull,
          reason: 'a token from the previous connection has been discarded by '
              'the peer and must not be assembled here');
    });
  });

  group('telling control frames from state packets', () {
    test('a state packet is never mistaken for a control frame', () {
      final packet = StatePacket.encode(PeerState(
        sequence: 1,
        peerTime: 1000,
        position: const Vec2(1.0, 2.0),
        positionSigma: 3.0,
        heading: 0.5,
        headingSigma: 0.2,
        stepCount: 0,
        motionState: MotionState.walking,
        capabilities: const DeviceCapabilities(platform: 'android'),
        batteryFraction: 1.0,
      ));
      expect(ControlFrameCodec.isControlFrame(packet), isFalse);
    });

    test('a control frame handed to StatePacket.decode is refused', () {
      // THE regression this pair of checks exists for. A control frame of type 1
      // has a header byte of 0x81, whose low nibble is 1 — exactly the layout
      // version StatePacket accepts. Without an explicit control-bit check the
      // version guard waves it through and 17 bytes of opaque handshake decode
      // into a plausible position, a heading and a sigma. Nothing downstream
      // could catch that; the peer would simply appear somewhere they are not.
      final frames = ControlFrameCodec.encode(
        ControlFrameType.uwbHandshake,
        _payload(40),
        messageId: 1,
      );

      for (final frame in frames) {
        expect(ControlFrameCodec.isControlFrame(frame), isTrue);
      }

      // A full fragment is 20 bytes, comfortably over the state packet's 16-byte
      // minimum, so the length guard cannot be what rejects it — the control bit
      // has to be doing the work.
      final frame = frames.first;
      expect(frame.length, greaterThanOrEqualTo(StatePacket.baseLength));
      expect(frame[0] & 0x0F, StatePacket.version,
          reason: 'the low nibble must genuinely collide with the version, or '
              'this test is not exercising the hazard');

      expect(
        () => StatePacket.decode(frame),
        throwsA(isA<PacketFormatException>()),
      );
    });

    test('an empty buffer is not a control frame', () {
      expect(ControlFrameCodec.isControlFrame(Uint8List(0)), isFalse);
    });
  });
}
