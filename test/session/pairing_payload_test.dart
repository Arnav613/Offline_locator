import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/ephemeral_id.dart';
import 'package:offline_location/session/pairing_payload.dart';

void main() {
  group('PairingPayload', () {
    test('round-trips a key and a name', () {
      final key = SessionKey.generate();
      final encoded = PairingPayload(key: key, name: 'Arnav').encode();

      final decoded = PairingPayload.decode(encoded);

      expect(decoded.key.bytes, key.bytes);
      expect(decoded.name, 'Arnav');
    });

    test('round-trips every byte value, not just printable ones', () {
      // The key is 32 bytes of CSPRNG output, so any encoding that quietly
      // mangles high bytes would fail rarely and unreproducibly — the two
      // phones would hold keys differing in one byte and simply never recognise
      // each other, which presents as "out of range" all night.
      final key = SessionKey(
        Uint8List.fromList(List<int>.generate(32, (i) => (i * 8) & 0xFF)),
      );
      final decoded = PairingPayload.decode(PairingPayload(key: key).encode());
      expect(decoded.key.bytes, key.bytes);
    });

    test('survives a name containing a colon, the field separator', () {
      final key = SessionKey.generate();
      const name = 'A: B: C';
      final decoded =
          PairingPayload.decode(PairingPayload(key: key, name: name).encode());
      expect(decoded.name, name);
    });

    test('accepts an empty name', () {
      final key = SessionKey.generate();
      final decoded = PairingPayload.decode(PairingPayload(key: key).encode());
      expect(decoded.name, isEmpty);
      expect(decoded.key.bytes, key.bytes);
    });

    test('tolerates surrounding whitespace from a scanner', () {
      final key = SessionKey.generate();
      final raw = '  ${PairingPayload(key: key).encode()}\n';
      expect(PairingPayload.decode(raw).key.bytes, key.bytes);
    });

    test('emits no base64 padding, which QR does not need', () {
      final encoded = PairingPayload(key: SessionKey.generate()).encode();
      expect(encoded.contains('='), isFalse);
    });

    group('rejects', () {
      // A camera pointed across a table reads posters, receipts and other apps'
      // codes. Every one of these must fail loudly rather than produce 32 bytes
      // that are not a key — a phone paired with nothing behaves exactly like a
      // phone whose friend is out of range, and stays that way all night.
      test('an unrelated QR code', () {
        expect(
          () => PairingPayload.decode('https://example.com/menu'),
          throwsA(isA<PairingPayloadException>()),
        );
      });

      test('an empty scan', () {
        expect(
          () => PairingPayload.decode(''),
          throwsA(isA<PairingPayloadException>()),
        );
      });

      test('a future version of our own format, by name', () {
        final key = SessionKey.generate();
        final future = PairingPayload(key: key).encode().replaceFirst('ofl1', 'ofl2');
        expect(
          () => PairingPayload.decode(future),
          throwsA(predicate((e) =>
              e is PairingPayloadException && e.message.contains('version'))),
        );
      });

      test('a truncated key', () {
        final encoded = PairingPayload(key: SessionKey.generate()).encode();
        final parts = encoded.split(':');
        final short = '${parts[0]}:${parts[1].substring(0, 20)}:${parts[2]}';
        expect(
          () => PairingPayload.decode(short),
          throwsA(isA<PairingPayloadException>()),
        );
      });

      test('a key field that is not base64 at all', () {
        expect(
          () => PairingPayload.decode('ofl1:not a key:x'),
          throwsA(isA<PairingPayloadException>()),
        );
      });
    });

    test('never puts the key in toString', () {
      // This class is the single most likely thing in the app to end up in a
      // debug print, and it is the whole secret.
      final key = SessionKey.generate();
      final text = PairingPayload(key: key, name: 'Arnav').toString();
      expect(text.contains(key.toBase64()), isFalse);
      expect(text, contains('redacted'));
    });
  });
}
