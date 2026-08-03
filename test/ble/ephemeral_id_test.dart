import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/ephemeral_id.dart';

SessionKey keyOf(int seed) => SessionKey(
      Uint8List.fromList(List<int>.generate(SessionKey.length, (i) => (i + seed) & 0xFF)),
    );

void main() {
  group('SessionKey', () {
    test('rejects a key of the wrong length', () {
      expect(() => SessionKey(Uint8List(16)), throwsArgumentError);
    });

    test('survives the pairing round trip', () {
      final key = SessionKey.generate();
      expect(SessionKey.fromBase64(key.toBase64()).bytes, key.bytes);
    });

    test('generates distinct keys', () {
      expect(SessionKey.generate().bytes, isNot(SessionKey.generate().bytes));
    });

    test('never prints its bytes', () {
      // A key that reaches a log file or a crash report is a key that has to be
      // treated as public.
      final key = SessionKey(Uint8List.fromList(List.filled(32, 0xAB)));
      expect(key.toString(), isNot(contains('ab')));
      expect(key.toString(), contains('redacted'));
    });
  });

  group('EphemeralId', () {
    test('fits the advertisement budget', () {
      // A 128-bit service UUID already eats 18 of the 31 legacy advertisement
      // bytes. Overflowing is silent on Android and fatal on iOS.
      expect(EphemeralId.length, lessThanOrEqualTo(8));
    });

    test('a phone recognises its own partner', () {
      final key = keyOf(1);
      expect(EphemeralId.matches(key, EphemeralId.generate(key)), isTrue);
    });

    test('does not recognise a different session', () {
      final ours = keyOf(1);
      final theirs = keyOf(2);
      expect(EphemeralId.matches(ours, EphemeralId.generate(theirs)), isFalse);
    });

    test('rotates — two payloads from one key differ', () {
      final key = keyOf(1);
      final seen = <String>{};
      for (var i = 0; i < 50; i++) {
        seen.add(EphemeralId.generate(key).toString());
      }
      // With a 2-byte nonce, 50 draws colliding into fewer than 20 distinct
      // values would mean the nonce is not actually varying.
      expect(seen.length, greaterThan(20));
    });

    test('every rotation is still recognised', () {
      final key = keyOf(7);
      for (var i = 0; i < 200; i++) {
        expect(EphemeralId.matches(key, EphemeralId.generate(key)), isTrue,
            reason: 'rotation $i must not lock the pair out');
      }
    });

    test('needs no shared clock — a fresh listener matches immediately', () {
      // The whole point of the nonce-and-tag scheme. Both sides hold only the
      // key; neither has any notion of elapsed time or a slot counter.
      final key = keyOf(3);
      final advertised = EphemeralId.generate(key);
      final freshListener = SessionKey(Uint8List.fromList(key.bytes));
      expect(EphemeralId.matches(freshListener, advertised), isTrue);
    });

    test('is deterministic for a given nonce', () {
      final key = keyOf(5);
      final nonce = Uint8List.fromList([0x12, 0x34]);
      expect(EphemeralId.forNonce(key, nonce), EphemeralId.forNonce(key, nonce));
    });

    test('the tag actually depends on the nonce', () {
      final key = keyOf(5);
      final a = EphemeralId.forNonce(key, Uint8List.fromList([0x00, 0x01]));
      final b = EphemeralId.forNonce(key, Uint8List.fromList([0x00, 0x02]));
      expect(a.sublist(2), isNot(b.sublist(2)));
    });

    test('rejects a payload of the wrong length rather than throwing', () {
      // The radio surfaces advertisements from every unrelated device nearby.
      final key = keyOf(1);
      expect(EphemeralId.matches(key, Uint8List(0)), isFalse);
      expect(EphemeralId.matches(key, Uint8List(3)), isFalse);
      expect(EphemeralId.matches(key, Uint8List(64)), isFalse);
    });

    test('rejects a payload with a corrupted tag', () {
      final key = keyOf(1);
      final payload = EphemeralId.generate(key);
      payload[EphemeralId.length - 1] ^= 0xFF;
      expect(EphemeralId.matches(key, payload), isFalse);
    });

    test('rejects a tag lifted onto a different nonce', () {
      // A replayed tag must not authenticate a new nonce, or the ID stops
      // rotating in any meaningful sense.
      final key = keyOf(1);
      final a = EphemeralId.forNonce(key, Uint8List.fromList([0xAA, 0xBB]));
      final forged = Uint8List.fromList([0xCC, 0xDD, ...a.sublist(2)]);
      expect(EphemeralId.matches(key, forged), isFalse);
    });

    test('a wrong key never matches, across many nonces', () {
      final ours = keyOf(1);
      final theirs = keyOf(99);
      final rng = Random(4);
      for (var i = 0; i < 500; i++) {
        expect(EphemeralId.matches(ours, EphemeralId.generate(theirs, random: rng)),
            isFalse);
      }
    });
  });
}
