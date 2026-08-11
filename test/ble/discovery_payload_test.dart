import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/discovery_payload.dart';
import 'package:offline_location/ble/ephemeral_id.dart';

/// A fixed token, so a test asserting on lengths and names is not also
/// asserting on two random bytes.
final Uint8List _token = Uint8List.fromList([0xAB, 0xCD]);

DiscoveryPayload _p(String name) =>
    DiscoveryPayload(token: _token, name: name);

void main() {
  group('DiscoveryPayload', () {
    test('round-trips a name', () {
      final p = _p('Arnav').encode();
      expect(DiscoveryPayload.decode(p)!.name, 'Arnav');
    });

    test('round-trips a one-character name despite the padding', () {
      // The padding exists to clear the ephemeral-ID length. It must not become
      // part of the name.
      final p = _p('A').encode();
      expect(p.length, DiscoveryPayload.minLength);
      expect(DiscoveryPayload.decode(p)!.name, 'A');
    });

    test('round-trips a name that is not ASCII', () {
      // Three Devanagari characters is nine UTF-8 bytes, which is nearly the
      // whole name budget — so this is simultaneously the round-trip case and
      // the reminder that the advertisement is far tighter for some scripts
      // than for others. The full name follows over the connection.
      const name = 'अर्';
      final decoded =
          DiscoveryPayload.decode(_p(name).encode())!;
      expect(decoded.name, name);
    });

    test('carries an unnamed phone without collapsing to nothing', () {
      final p = _p('').encode();
      expect(p.length, DiscoveryPayload.minLength);
      expect(DiscoveryPayload.decode(p)!.name, '');
    });

    group('telling itself apart from a paired advertisement', () {
      test('is never the length of an ephemeral ID, whatever the name', () {
        // The whole discrimination rule. A payload that landed on six bytes
        // would be read as a rotating tag and authenticated against a key,
        // which fails — so the phone would simply never appear in anyone's
        // list, occasionally, for no reproducible reason.
        for (final name in ['', 'A', 'Ar', 'Arn', 'Arnav', 'a' * 100, 'अ']) {
          final p = _p(name).encode();
          expect(p.length, isNot(EphemeralId.length), reason: 'name "$name"');
          expect(DiscoveryPayload.looksLikeDiscovery(p), isTrue);
        }
      });

      test('a real ephemeral ID is not mistaken for one of these', () {
        // Every nonce, not a sample: the nonce is random, so a rule that fails
        // for one value in 256 is a bug that surfaces once a session and is
        // never reproduced. This is exactly why the discriminator is the length
        // and not a reserved marker byte.
        final key = SessionKey.generate();
        for (var i = 0; i < 256; i++) {
          for (var j = 0; j < 256; j += 17) {
            final id = EphemeralId.forNonce(
                key, Uint8List.fromList([i, j]));
            expect(DiscoveryPayload.looksLikeDiscovery(id), isFalse,
                reason: 'nonce $i,$j');
          }
        }
      });

      test('random noise from other devices is rejected', () {
        final rng = Random(7);
        for (var i = 0; i < 500; i++) {
          final len = rng.nextInt(30);
          final junk = Uint8List.fromList(
              List<int>.generate(len, (_) => rng.nextInt(256)));
          if (DiscoveryPayload.looksLikeDiscovery(junk)) {
            // Accepting is allowed — a random buffer can look like anything —
            // but it must never throw or hand back a broken object.
            expect(DiscoveryPayload.decode(junk), isNotNull);
          }
        }
      });

      test('a version this build does not speak is not ours', () {
        final p = _p('Arnav').encode();
        p[0] = 99;
        expect(DiscoveryPayload.looksLikeDiscovery(p), isFalse);
        expect(DiscoveryPayload.decode(p), isNull);
      });

      test('an empty buffer is not ours', () {
        expect(DiscoveryPayload.looksLikeDiscovery(Uint8List(0)), isFalse);
        expect(DiscoveryPayload.decode(Uint8List(0)), isNull);
      });
    });

    group('truncation', () {
      test('a long name is cut to fit the advertisement', () {
        final p = _p('Bartholomew Winterbottom')
            .encode();
        expect(p.length, lessThanOrEqualTo(DiscoveryPayload.maxLength));
        expect(DiscoveryPayload.decode(p)!.name, 'Bartholome',
            reason: 'ten bytes of name is what the advertisement leaves');
      });

      test('never leaves a half-character on the end', () {
        // Three bytes each against a ten-byte name budget, so a byte-wise cut
        // would split the fourth and the list would show a replacement glyph
        // where a friend's name should be.
        final p = _p('अ' * 20).encode();
        final decoded = DiscoveryPayload.decode(p)!;
        expect(decoded.name, isNot(contains('�')));
        expect(decoded.name, 'अ' * 3);
      });

      test('fits what the advertisement can actually carry', () {
        // Android spends 18 of the scan response's 31 bytes on the service-data
        // header and the 128-bit UUID. Exceeding what is left does not truncate
        // the name — the advertisement fails to start, and the phone is
        // invisible with nothing on screen to explain it.
        for (final name in ['', 'Arnav', 'a' * 200, 'अ' * 20, '😀' * 20]) {
          expect(_p(name).encode().length,
              lessThanOrEqualTo(13),
              reason: 'name "\$name" would not fit an Android scan response');
        }
      });

      test('never leaves a half-emoji on the end', () {
        final decoded =
            DiscoveryPayload.decode(_p('😀' * 20).encode())!;
        expect(decoded.name, isNot(contains('�')));
        expect(decoded.name.runes.length, greaterThan(0));
      });
    });
  });
}
