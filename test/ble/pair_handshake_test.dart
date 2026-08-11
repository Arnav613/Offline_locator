import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/packet_codec.dart';
import 'package:offline_location/ble/pair_handshake.dart';

void main() {
  group('PairHandshake', () {
    test('both phones arrive at the same key without ever sending it', () async {
      final a = await PairHandshake.generateKeyPair();
      final b = await PairHandshake.generateKeyPair();

      final fromA = await PairHandshake.derive(
          ours: a, theirPublicKey: await PairHandshake.publicKeyBytes(b));
      final fromB = await PairHandshake.derive(
          ours: b, theirPublicKey: await PairHandshake.publicKeyBytes(a));

      expect(fromA.key.bytes, fromB.key.bytes);
      expect(fromA.code, fromB.code);
    });

    test('the derived key is the right size for a session key', () async {
      final a = await PairHandshake.generateKeyPair();
      final b = await PairHandshake.generateKeyPair();
      final r = await PairHandshake.derive(
          ours: a, theirPublicKey: await PairHandshake.publicKeyBytes(b));
      expect(r.key.bytes.length, 32);
    });

    test('a fresh pair is generated per attempt', () async {
      final a = await PairHandshake.generateKeyPair();
      final b = await PairHandshake.generateKeyPair();
      expect(await PairHandshake.publicKeyBytes(a),
          isNot(await PairHandshake.publicKeyBytes(b)));
    });

    test('two different pairings do not share a key', () async {
      final a = await PairHandshake.generateKeyPair();
      final b = await PairHandshake.generateKeyPair();
      final c = await PairHandshake.generateKeyPair();

      final ab = await PairHandshake.derive(
          ours: a, theirPublicKey: await PairHandshake.publicKeyBytes(b));
      final ac = await PairHandshake.derive(
          ours: a, theirPublicKey: await PairHandshake.publicKeyBytes(c));

      expect(ab.key.bytes, isNot(ac.key.bytes));
    });

    group('the comparison code', () {
      test('is four digits, zero-padded', () async {
        // Padding matters: a code rendered as "42" against a peer showing "0042"
        // reads as a mismatch and the user correctly refuses a good pairing.
        for (var i = 0; i < 25; i++) {
          final a = await PairHandshake.generateKeyPair();
          final b = await PairHandshake.generateKeyPair();
          final r = await PairHandshake.derive(
              ours: a, theirPublicKey: await PairHandshake.publicKeyBytes(b));

          expect(r.code.length, PairHandshake.codeDigits);
          expect(int.tryParse(r.code), isNotNull);
        }
      });

      test('differs between pairings', () async {
        final codes = <String>{};
        for (var i = 0; i < 20; i++) {
          final a = await PairHandshake.generateKeyPair();
          final b = await PairHandshake.generateKeyPair();
          codes.add((await PairHandshake.derive(
                  ours: a, theirPublicKey: await PairHandshake.publicKeyBytes(b)))
              .code);
        }
        // Twenty draws from ten thousand values collide with probability about
        // 2%, so this is not a flake risk worth engineering around; a code that
        // is *constant* — the bug that matters — fails it every time.
        expect(codes.length, greaterThan(15));
      });

      test('a man in the middle cannot show both sides the same code', () async {
        // The attack the code exists to defeat. The impostor agrees one secret
        // with each phone and relays between them. Both sides believe they are
        // paired; the two codes are what does not line up.
        final alice = await PairHandshake.generateKeyPair();
        final bob = await PairHandshake.generateKeyPair();
        final mallory = await PairHandshake.generateKeyPair();

        final aliceSees = await PairHandshake.derive(
            ours: alice,
            theirPublicKey: await PairHandshake.publicKeyBytes(mallory));
        final bobSees = await PairHandshake.derive(
            ours: bob,
            theirPublicKey: await PairHandshake.publicKeyBytes(mallory));

        expect(aliceSees.code, isNot(bobSees.code));
        expect(aliceSees.key.bytes, isNot(bobSees.key.bytes));
      });

      test('is not a prefix of the key it ships with', () async {
        // Domain separation. Without it the digits on screen would be derived
        // from the same hash as the secret.
        final a = await PairHandshake.generateKeyPair();
        final b = await PairHandshake.generateKeyPair();
        final r = await PairHandshake.derive(
            ours: a, theirPublicKey: await PairHandshake.publicKeyBytes(b));

        final keyPrefix = r.key.bytes
            .take(4)
            .map((b) => b.toRadixString(16).padLeft(2, '0'))
            .join();
        expect(keyPrefix, isNot(contains(r.code)));
      });
    });

    group('refuses what it cannot trust', () {
      test('a public key of the wrong length', () async {
        final a = await PairHandshake.generateKeyPair();
        expect(
          () => PairHandshake.derive(
              ours: a, theirPublicKey: Uint8List(16)),
          throwsA(isA<PacketFormatException>()),
        );
      });

      test('the all-zero public key', () async {
        // The one genuine vulnerability rather than a robustness nicety: this
        // key forces the shared secret to all zeros whatever our private key
        // is, so anyone in range could otherwise fix the session key to a value
        // they already know.
        final a = await PairHandshake.generateKeyPair();
        expect(
          () => PairHandshake.derive(
              ours: a, theirPublicKey: Uint8List(32)),
          throwsA(isA<PacketFormatException>()),
        );
      });
    });

    test('neither the key nor the secret appears in toString', () async {
      final a = await PairHandshake.generateKeyPair();
      final b = await PairHandshake.generateKeyPair();
      final r = await PairHandshake.derive(
          ours: a, theirPublicKey: await PairHandshake.publicKeyBytes(b));

      expect(r.toString(), isNot(contains(r.key.toBase64())));
      expect(r.toString(), contains(r.code),
          reason: 'the code is meant to be readable — it is shown to the user');
    });
  });
}
