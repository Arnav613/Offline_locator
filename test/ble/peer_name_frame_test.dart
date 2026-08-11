import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/packet_codec.dart';
import 'package:offline_location/ble/peer_name_frame.dart';

/// A frame carrying [name] without going through the encoder's truncation, so
/// the decoder's own limits can be tested against something the encoder would
/// never have produced — which is exactly the frame a hostile or mismatched
/// peer sends.
Uint8List _raw(String name, {int version = PeerNameFrame.version}) {
  final body = utf8.encode(name);
  final out = Uint8List(1 + body.length);
  out[0] = version;
  out.setRange(1, out.length, body);
  return out;
}

void main() {
  group('PeerNameFrame', () {
    test('round-trips an ordinary name', () {
      expect(PeerNameFrame.decode(PeerNameFrame.encode('Arnav')), 'Arnav');
    });

    test('round-trips a name that is not ASCII', () {
      // Not a curiosity. The app is two friends in a city, and a name in
      // Devanagari is as ordinary as one in Latin.
      const name = 'अर्णव';
      expect(PeerNameFrame.decode(PeerNameFrame.encode(name)), name);
    });

    test('trims, so a stray space is not part of the name', () {
      expect(PeerNameFrame.decode(PeerNameFrame.encode('  Arnav ')), 'Arnav');
    });

    test('carries an empty name rather than refusing it', () {
      // How someone who has cleared their name tells the peer to go back to the
      // fallback. Refusing to send it would leave the old name up forever.
      expect(PeerNameFrame.decode(PeerNameFrame.encode('')), '');
    });

    group('truncation', () {
      test('cuts a long name down to the limit', () {
        final long = 'a' * 200;
        final encoded = PeerNameFrame.encode(long);
        expect(encoded.length, 1 + PeerNameFrame.maxNameBytes);
        expect(PeerNameFrame.decode(encoded).length,
            PeerNameFrame.maxNameBytes);
      });

      test('never cuts a character in half', () {
        // The failure this exists to prevent: slicing UTF-8 at a byte offset
        // lands mid-sequence for anything outside ASCII, and the name arrives
        // ending in a replacement character.
        //
        // Three bytes each, so a byte-wise cut at 48 would split the 17th.
        final name = 'अ' * 40;
        final decoded = PeerNameFrame.decode(PeerNameFrame.encode(name));

        expect(decoded, isNot(contains('�')));
        expect(utf8.encode(decoded).length,
            lessThanOrEqualTo(PeerNameFrame.maxNameBytes));
        expect(decoded, 'अ' * 16, reason: '48 bytes is exactly 16 of these');
      });

      test('never cuts a surrogate pair in half', () {
        // Emoji are two code units in Dart, so a truncation working in code
        // units rather than runes breaks them even though `substring` looks
        // like the obvious tool.
        final decoded =
            PeerNameFrame.decode(PeerNameFrame.encode('😀' * 40));
        expect(decoded, isNot(contains('�')));
        expect(decoded.runes.every((r) => r == '😀'.runes.first), isTrue);
      });

      test('fits comfortably inside one control message', () {
        // The 4-bit fragment index caps a control message at 272 bytes. A name
        // must never be the thing that discovers this.
        expect(PeerNameFrame.encode('a' * 500).length, lessThan(272));
      });
    });

    group('rejects what it cannot trust', () {
      test('an empty frame', () {
        expect(() => PeerNameFrame.decode(Uint8List(0)),
            throwsA(isA<PacketFormatException>()));
      });

      test('a version this build does not speak', () {
        expect(() => PeerNameFrame.decode(_raw('Arnav', version: 2)),
            throwsA(isA<PacketFormatException>()));
      });

      test('a body longer than the limit, however well-formed', () {
        expect(() => PeerNameFrame.decode(_raw('a' * 200)),
            throwsA(isA<PacketFormatException>()));
      });
    });

    test('replaces malformed UTF-8 rather than dropping the frame', () {
      // Deliberately more forgiving than the frames around it, and the reason is
      // what the payload does. A bad GNSS frame steers the estimate, so a
      // plausible-but-wrong value is dangerous and refusing is right. This is a
      // label on a screen: a mangled one looks wrong, where dropping it leaves
      // the peer permanently nameless for a reason no user could diagnose.
      final broken = Uint8List.fromList([PeerNameFrame.version, 0xC3, 0x28]);
      expect(PeerNameFrame.decode(broken), isNotEmpty);
    });
  });
}
