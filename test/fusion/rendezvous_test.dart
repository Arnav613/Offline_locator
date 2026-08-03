import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/fusion/rendezvous.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/types.dart';

Micros _sec(double s) => (s * kMicrosPerSecond).round();

void main() {
  RendezvousDetector detector() => RendezvousDetector(
        rssiThreshold: -45,
        stillDuration: const Duration(seconds: 5),
        reArmInterval: const Duration(minutes: 1),
      );

  /// Feeds the "everything says they are together" case at [t].
  void together(RendezvousDetector d, double t, {int rssi = -40}) => d.update(
        t: _sec(t),
        linked: true,
        rssi: rssi,
        self: MotionState.still,
        peer: MotionState.still,
      );

  group('the hold', () {
    test('proposes only after the conditions have held long enough', () {
      final d = detector();
      together(d, 0);
      expect(d.proposed, isFalse);

      together(d, 4.9);
      expect(d.proposed, isFalse, reason: 'brushing past someone is not a meeting');

      together(d, 5.0);
      expect(d.proposed, isTrue);
      expect(d.proposalCount, 1);
    });

    test('reports how far through the hold it is', () {
      final d = detector();
      together(d, 0);
      together(d, 2);
      expect(d.heldFor(_sec(2)), const Duration(seconds: 2));
    });

    test('the hold restarts when any condition breaks', () {
      final d = detector();
      together(d, 0);
      together(d, 4);
      d.update(
        t: _sec(4.5),
        linked: true,
        rssi: -40,
        self: MotionState.walking,
        peer: MotionState.still,
      );
      expect(d.heldFor(_sec(4.5)), isNull);

      together(d, 5);
      together(d, 9.9);
      expect(d.proposed, isFalse, reason: 'the clock restarted at 4.5s');
      together(d, 10);
      expect(d.proposed, isTrue);
    });
  });

  group('what breaks it', () {
    test('a weak signal', () {
      final d = detector();
      for (final t in [0.0, 3.0, 6.0]) {
        together(d, t, rssi: -70);
      }
      expect(d.proposed, isFalse,
          reason: 'RSSI is only ever trusted for "practically touching", and '
              '-70 dBm is not that');
    });

    test('no signal reading at all', () {
      final d = detector();
      for (final t in [0.0, 3.0, 6.0]) {
        d.update(
          t: _sec(t),
          linked: true,
          rssi: null,
          self: MotionState.still,
          peer: MotionState.still,
        );
      }
      expect(d.proposed, isFalse);
    });

    test('either person still moving', () {
      for (final moving in [MotionState.walking, MotionState.inPlace]) {
        final selfMoving = detector();
        final peerMoving = detector();
        for (final t in [0.0, 3.0, 6.0]) {
          selfMoving.update(
            t: _sec(t),
            linked: true,
            rssi: -40,
            self: moving,
            peer: MotionState.still,
          );
          peerMoving.update(
            t: _sec(t),
            linked: true,
            rssi: -40,
            self: MotionState.still,
            peer: moving,
          );
        }
        expect(selfMoving.proposed, isFalse, reason: '$moving');
        expect(peerMoving.proposed, isFalse, reason: '$moving');
      }
    });

    test('the peer having gone quiet, however still it last claimed to be', () {
      // The stale-state trap: a peer that walked away mid-packet leaves
      // MotionState.still behind it, and that would hold half the condition
      // open for as long as nobody noticed the packets had stopped.
      final d = detector();
      for (final t in [0.0, 3.0, 6.0]) {
        d.update(
          t: _sec(t),
          linked: false,
          rssi: -40,
          self: MotionState.still,
          peer: MotionState.still,
        );
      }
      expect(d.proposed, isFalse);
    });

    test('a proposal already raised is withdrawn when the pair separate', () {
      final d = detector();
      together(d, 0);
      together(d, 6);
      expect(d.proposed, isTrue);

      d.update(
        t: _sec(7),
        linked: true,
        rssi: -80,
        self: MotionState.walking,
        peer: MotionState.walking,
      );
      expect(d.proposed, isFalse);
    });
  });

  group('not nagging', () {
    test('a dismissed proposal does not come straight back', () {
      final d = detector();
      together(d, 0);
      together(d, 6);
      expect(d.proposed, isTrue);

      d.dismiss();
      for (final t in [7.0, 12.0, 20.0, 60.0]) {
        together(d, t);
      }
      expect(d.proposed, isFalse,
          reason: 'the pair are still standing together — that is why they '
              'were prompted — so a timer alone brings the prompt right back');
      expect(d.proposalCount, 1);
    });

    test('but it returns once they have parted and met again', () {
      final d = detector();
      together(d, 0);
      together(d, 6);
      d.dismiss();

      d.update(
        t: _sec(30),
        linked: true,
        rssi: -80,
        self: MotionState.walking,
        peer: MotionState.walking,
      );
      together(d, 200);
      together(d, 206);

      expect(d.proposed, isTrue);
      expect(d.proposalCount, 2);
    });

    test('an accepted reset is not immediately proposed again', () {
      final d = detector();
      together(d, 0);
      together(d, 6);
      d.accepted(_sec(6));
      expect(d.proposed, isFalse);

      // Apart, then together again well inside the re-arm interval.
      d.update(
        t: _sec(10),
        linked: true,
        rssi: -80,
        self: MotionState.walking,
        peer: MotionState.walking,
      );
      together(d, 20);
      together(d, 30);
      expect(d.proposed, isFalse, reason: 'inside the one-minute re-arm');

      d.update(
        t: _sec(100),
        linked: true,
        rssi: -80,
        self: MotionState.walking,
        peer: MotionState.walking,
      );
      together(d, 200);
      together(d, 210);
      expect(d.proposed, isTrue);
    });
  });
}
