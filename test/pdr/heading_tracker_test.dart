import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/pdr/heading_tracker.dart';
import 'package:offline_location/core/pdr/pdr_config.dart';
import 'package:offline_location/core/types.dart';

/// Attitude of a flat phone whose top edge points at bearing [heading].
///
/// Negated into the quaternion, and that is the point of this helper. The
/// reference frame the platforms deliver is right-handed with `+z` up, so a
/// right-handed rotation about that vertical turns counter-clockwise while a
/// bearing counts clockwise from north. Built as `+heading` — which is what this
/// was until 2026-08-03 — the fixture describes a phone pointing the *other*
/// way, and a heading pipeline that mirrors east for west passes every test
/// below. See [_forwardBearing], which checks this helper against the geometry
/// instead of taking it on trust.
Quat _attitudeFor(double heading) =>
    Quat(math.cos(heading / 2), 0, 0, math.sin(-heading / 2));

/// Where a body-frame direction actually ends up, as a bearing in the reference
/// frame. The independent check on [_attitudeFor].
double _forwardBearing(Quat attitude) {
  final f = attitude.rotate(const Vec3(0, 1, 0));
  return math.atan2(f.x, f.y);
}

/// Earth's field as measured by a device pointing at [heading].
///
/// The world field is constant — north and, in the northern hemisphere,
/// downwards — so the body-frame reading is that vector carried back through the
/// inverse of [_attitudeFor]. Getting this backwards yields a world field that
/// spins with the user, which destroys the only absolute heading reference
/// available indoors.
/// Local dip and field strength, matching [HeadingConfig.expectedDipRad] and
/// [EngineConfig.expectedFieldMagnitudeUt]. Derived rather than written as magic
/// components, so moving the constants cannot leave the fixtures behind: these
/// were 0.4/0.9165, a 66-degree northern-European dip, long after the phone was
/// in Mumbai.
const _localDipRad = 0.50;
const _localFieldUt = 45.0;

Vec3 _fieldFor(double heading, {double magnitude = _localFieldUt, double scale = 1.0}) {
  final horizontal = magnitude * math.cos(_localDipRad) * scale;
  final vertical = magnitude * math.sin(_localDipRad) * scale;
  return Vec3(
    -horizontal * math.sin(heading),
    horizontal * math.cos(heading),
    -vertical,
  );
}

/// Feeds attitude plus a run of magnetometer samples long enough to clear the
/// stability stage of the gate.
MagGateResult _feed(
  HeadingTracker tracker,
  double heading, {
  required int startMs,
  int samples = 40,
  int intervalMs = 50,
  double scale = 1.0,
}) {
  var result = MagGateResult.noAttitude;
  for (var i = 0; i < samples; i++) {
    final t = ((startMs + i * intervalMs) * 1000);
    tracker.updateAttitude(AttitudeEvent(t, attitude: _attitudeFor(heading)));
    result = tracker.updateMagnetometer(
        MagEvent(t, field: _fieldFor(heading, scale: scale)));
  }
  return result;
}

/// Aligns the tracker while the phone is physically at [heading], having first
/// given it one field sample so the differential anchor can be captured.
void _alignAt(HeadingTracker tracker, double heading, {int t = 0}) {
  tracker.updateAttitude(AttitudeEvent(t, attitude: _attitudeFor(heading)));
  tracker.updateMagnetometer(MagEvent(t, field: _fieldFor(heading)));
  expect(tracker.alignToSharedNorth(t), isTrue);
}

void main() {
  // Every other test here drives the tracker through [_attitudeFor], so if that
  // helper and the tracker share a sign error they agree with each other and the
  // suite stays green. These four ask the question a different way: they build
  // the attitude from where a body axis physically lands, and check the reported
  // heading against that.
  //
  // MEASURED 2026-08-03. This is not hypothetical — the tracker mapped reference
  // bearings into the local frame by reflection rather than rotation, the
  // synthetic fixture and [_attitudeFor] encoded the same reflection, and all
  // 466 tests passed while the phone drew every walk mirrored east for west. On
  // `10-steps-forward-turning-my-phone-90-deg` the phone was turned ninety
  // degrees left and the heading went +16 to +106.
  group('frame handedness', () {
    test('the fixture puts the phone where it says it does', () {
      // Guards the guard: if this helper drifts, everything below it means
      // nothing. A phone facing east has its top edge at bearing +pi/2.
      for (final bearing in [0.0, math.pi / 2, -math.pi / 2, 2.0]) {
        expect(angleDiff(_forwardBearing(_attitudeFor(bearing)), bearing).abs(),
            lessThan(1e-9),
            reason: 'bearing $bearing');
      }
    });

    test('a phone facing east reads east, not west', () {
      // The single case that separates a rotation from a reflection. Under a
      // mirror this reports -90 degrees, and under an arbitrary-but-consistent
      // yaw origin it still reports +90 — so no amount of "the origin is
      // arbitrary anyway" rescues a wrong sign here.
      final tracker = HeadingTracker();
      _feed(tracker, math.pi / 2, startMs: 0);
      expect(angleDiff(tracker.heading!, math.pi / 2).abs(), lessThan(0.05));
    });

    test('turning the phone left lowers the heading', () {
      // Reproduces the recorded walk directly. Left is counter-clockwise seen
      // from above, so the bearing must *fall* by ninety degrees.
      final tracker = HeadingTracker();
      _feed(tracker, 0.3, startMs: 0);
      final before = tracker.heading!;

      tracker.updateAttitude(AttitudeEvent(3 * 1000 * 1000,
          attitude: _attitudeFor(0.3 - math.pi / 2)));
      final turn = angleDiff(tracker.heading!, before);

      expect(turn, closeTo(-math.pi / 2, 1e-6),
          reason: 'a left turn that reads as +90 is the mirrored frame');
    });

    test('reference bearings map by rotation, so their spacing survives', () {
      // The property that fails under a reflection and under nothing else: a
      // reflection reverses the order of bearings around the circle while
      // preserving every gap's size, so it has to be caught on sign.
      final tracker = HeadingTracker();
      _feed(tracker, 0.7, startMs: 0);

      final a = tracker.localFromReference(0.2)!;
      final b = tracker.localFromReference(0.9)!;
      expect(angleDiff(b, a), closeTo(0.7, 1e-9));
    });
  });

  group('before any correction', () {
    test('heading is null until an attitude arrives', () {
      expect(HeadingTracker().heading, isNull);
    });

    test('uncertainty is infinite, not zero', () {
      // The offset between the platform's arbitrary yaw origin and the shared
      // frame is genuinely unknown at this point. Reporting zero uncertainty
      // would let the UI draw a confident arrow built on nothing.
      final t = HeadingTracker();
      t.updateAttitude(const AttitudeEvent(0, attitude: Quat.identity));
      expect(t.sigma, double.infinity);
      expect(t.isConfident, isFalse);
    });
  });

  group('magnetic gate', () {
    test('accepts a clean field without letting it define north', () {
      // The gate is unchanged; what the accepted sample is *used for* is not.
      // A clean Earth-like field is still recognised as clean, and still does
      // not establish a heading, because north is defined by the alignment
      // gesture and by nothing else.
      //
      // This is the whole point of the change: two phones metres apart measure
      // different magnetic norths in a steel-framed room, so a frame anchored
      // to each phone's own reading disagrees with its peer by exactly that
      // difference.
      final tracker = HeadingTracker();
      final result = _feed(tracker, 0.9, startMs: 0);

      expect(result, MagGateResult.accepted);
      expect(tracker.isAligned, isFalse);
      expect(tracker.sigma, double.infinity,
          reason: 'the offset is unknown, and unknown is not zero');
      expect(tracker.isConfident, isFalse);
    });

    test('alignment defines north whatever the platform yaw origin is', () {
      // The case that matters and the one that is easy to miss. The platform's
      // gravity-aligned frame has an *arbitrary* yaw origin — that is the whole
      // reason this class exists. Alignment has to land on exactly zero for
      // every one of them, because it is the two phones agreeing with each
      // other that makes the shared frame, and an origin-dependent result would
      // make it depend on which handset happened to boot facing which way.
      for (final originOffset in [0.0, 0.8, -1.4, 2.6]) {
        final tracker = HeadingTracker();
        _alignAt(tracker, originOffset);

        expect(tracker.heading, isNotNull, reason: 'offset $originOffset');
        expect(tracker.heading!.abs(), lessThan(1e-9),
            reason: 'origin offset $originOffset gave ${tracker.heading}');
        expect(tracker.sigma, const HeadingConfig().alignSigma);
      }
    });

    test('a constant local distortion cannot drag the frame off the alignment', () {
      // The failure this change exists to prevent, stated directly. Each phone
      // stands in its own distorted field — here one pointing 0.5 rad away from
      // where a clean field would — and must keep the north its user gave it.
      // Anchoring to the reading instead would put the two local norths exactly
      // that far apart while both phones reported confidence.
      //
      // A differential correction is blind to this because the distortion is
      // present in the anchor and in every sample alike, so it cancels. Note
      // the alignment happens *in* the distorted field, which is what makes
      // that true — see the test below for the case where it is not.
      final tracker = HeadingTracker();
      tracker.updateAttitude(AttitudeEvent(0, attitude: _attitudeFor(0.0)));
      tracker.updateMagnetometer(MagEvent(0, field: _fieldFor(0.5)));
      expect(tracker.alignToSharedNorth(0), isTrue);

      for (var i = 1; i <= 400; i++) {
        final t = i * 50 * 1000;
        tracker.updateAttitude(AttitudeEvent(t, attitude: _attitudeFor(0.0)));
        tracker.updateMagnetometer(MagEvent(t, field: _fieldFor(0.5)));
      }

      expect(tracker.heading!.abs(), lessThan(0.05),
          reason: 'the frame followed the field instead of the alignment');
    });

    test('a field that changes underfoot does move the frame, slowly', () {
      // The known cost of the differential approach, recorded rather than
      // wished away: it cannot tell a yaw origin that drifted from a field that
      // changed, so walking from one magnetic environment into another is read
      // as drift and partly followed.
      //
      // The mitigation is the gain, not the gate — a step this large is exactly
      // what a steel column does, and it passes every stage of the gate because
      // the field is clean, strong and steady in its new direction. What keeps
      // it survivable is that 400 samples move the frame by a fraction of the
      // change rather than all of it, leaving the user's own re-align as the
      // authority.
      final tracker = HeadingTracker();
      tracker.updateAttitude(AttitudeEvent(0, attitude: _attitudeFor(0.0)));
      tracker.updateMagnetometer(MagEvent(0, field: _fieldFor(0.0)));
      expect(tracker.alignToSharedNorth(0), isTrue);

      for (var i = 1; i <= 400; i++) {
        final t = i * 50 * 1000;
        tracker.updateAttitude(AttitudeEvent(t, attitude: _attitudeFor(0.0)));
        tracker.updateMagnetometer(MagEvent(t, field: _fieldFor(0.5)));
      }

      // Followed, but not wholly, and in the direction the field moved.
      expect(tracker.heading!, greaterThan(0.0));
      expect(tracker.heading!, lessThan(0.5));
    });

    test('differential correction cancels a drifting yaw origin', () {
      // What the magnetometer is still for. The phone and the field both hold
      // still while the platform's yaw origin creeps by 0.4 rad over a minute;
      // heading must stay put rather than follow it.
      final tracker = HeadingTracker();
      _alignAt(tracker, 0.0);

      const totalDrift = 0.4;
      const samples = 1200;
      for (var i = 1; i <= samples; i++) {
        final t = i * 50 * 1000;
        final drifted = totalDrift * i / samples;
        tracker.updateAttitude(AttitudeEvent(t, attitude: _attitudeFor(drifted)));
        tracker.updateMagnetometer(MagEvent(t, field: _fieldFor(0.0)));
      }

      expect(tracker.heading!.abs(), lessThan(0.1),
          reason: 'uncorrected this would sit at $totalDrift');
    });

    test('without the magnetometer the same drift goes uncorrected', () {
      // The control for the test above: it is the magnetometer doing that work,
      // not some accident of the fixture.
      final tracker = HeadingTracker();
      _alignAt(tracker, 0.0);

      for (var i = 1; i <= 1200; i++) {
        final t = i * 50 * 1000;
        tracker.updateAttitude(
            AttitudeEvent(t, attitude: _attitudeFor(0.4 * i / 1200)));
      }

      expect(angleDiff(tracker.heading!, 0.4).abs(), lessThan(1e-6));
    });

    test('rejects a speaker magnet on magnitude', () {
      final tracker = HeadingTracker();
      final result = _feed(tracker, 0.5, startMs: 0, scale: 4.0);
      expect(result, MagGateResult.badMagnitude);
      expect(tracker.acceptedSamples, 0);
    });

    test('rejects a bent field that still has plausible magnitude', () {
      // The dangerous case, and the reason magnitude alone is not enough:
      // nearby steel can attenuate the field back into a believable range while
      // rotating it. That passes stage one and then poisons the heading.
      final tracker = HeadingTracker();
      const heading = 0.4;
      for (var i = 0; i < 40; i++) {
        final t = i * 50 * 1000;
        tracker.updateAttitude(AttitudeEvent(t, attitude: _attitudeFor(heading)));
        // Correct magnitude, but lying flat instead of dipping steeply.
        tracker.updateMagnetometer(MagEvent(t, field: const Vec3(48, 0, 0)));
      }
      expect(tracker.lastGateResult, MagGateResult.badInclination);
      expect(tracker.acceptedSamples, 0);
    });

    test('rejects a field that has not settled', () {
      // A momentarily plausible reading taken while walking past a door frame is
      // still the wrong direction.
      final tracker = HeadingTracker();
      final rng = math.Random(1);
      for (var i = 0; i < 40; i++) {
        final t = i * 50 * 1000;
        tracker.updateAttitude(AttitudeEvent(t, attitude: _attitudeFor(0.3)));
        tracker.updateMagnetometer(MagEvent(t,
            field: _fieldFor(rng.nextDouble() * 2 * math.pi)));
      }
      expect(tracker.acceptedSamples, 0);
      expect(tracker.lastGateResult, MagGateResult.unstable);
    });

    test('reports no attitude when none has arrived', () {
      final tracker = HeadingTracker();
      expect(tracker.updateMagnetometer(const MagEvent(0, field: Vec3(0, 48, 0))),
          MagGateResult.noAttitude);
    });

    test('accept rate reflects how hostile the venue is', () {
      final tracker = HeadingTracker();
      // Long enough to clear the 1 s stability stage, then an anomalous stretch.
      _feed(tracker, 0.3, startMs: 0, samples: 40);
      _feed(tracker, 0.3, startMs: 3000, samples: 40, scale: 4.0);

      final rate = tracker.acceptRate!;
      expect(rate, greaterThan(0.0));
      expect(rate, lessThan(1.0));
    });
  });

  group('hard-iron bias', () {
    // Android's uncalibrated magnetometer reports the device's own magnetic
    // offset still in the reading, and it is commonly the same order as Earth's
    // field. Left in, every sample fails the magnitude stage and heading runs
    // open-loop while the accept-rate readout looks like an honestly hostile
    // venue. This is the shape of the bug, so it gets a test.
    const bias = Vec3(18, -22, 14);

    test('a magnet riding with the phone is refused even after subtraction', () {
      // MEASURED 2026-08-01: a smartwatch on the hand holding the phone produced
      // a 613 uT hard-iron offset, and Android happily subtracted it. What was
      // left passed the magnitude and inclination stages often enough to set the
      // heading and make the readout claim confidence — on a field that was
      // mostly wristwatch. A confidently wrong arrow is the one failure the
      // whole gate exists to prevent.
      final tracker = HeadingTracker();
      const bias = Vec3(-22, 164, -613);
      var result = MagGateResult.noAttitude;
      for (var i = 0; i < 40; i++) {
        final t = i * 50 * 1000;
        tracker.updateAttitude(AttitudeEvent(t, attitude: Quat.identity));
        // Deliberately a *perfect* local field once the bias is removed, so the
        // only thing that can reject it is the size of the bias itself.
        result = tracker.updateMagnetometer(
            MagEvent(t, field: _fieldFor(0.0) + bias, bias: bias));
      }
      expect(result, MagGateResult.deviceMagnet);
      expect(tracker.acceptRate, 0.0);
      expect(tracker.isConfident, isFalse,
          reason: 'never claim a usable heading while a magnet is attached');
    });

    test('an ordinary handset offset is still accepted', () {
      // The guard must not reject real phones. A handset's own permanent offset
      // is normally tens of microtesla, not hundreds.
      final tracker = HeadingTracker();
      const bias = Vec3(12, -30, 18);
      var result = MagGateResult.noAttitude;
      for (var i = 0; i < 40; i++) {
        final t = i * 50 * 1000;
        tracker.updateAttitude(AttitudeEvent(t, attitude: Quat.identity));
        result = tracker.updateMagnetometer(
            MagEvent(t, field: _fieldFor(0.0) + bias, bias: bias));
      }
      expect(result, MagGateResult.accepted);
    });

    test('a biased field is rejected outright when the bias is not declared', () {
      final tracker = HeadingTracker();
      var result = MagGateResult.noAttitude;
      for (var i = 0; i < 40; i++) {
        final t = i * 50 * 1000;
        tracker.updateAttitude(AttitudeEvent(t, attitude: _attitudeFor(0.4)));
        result = tracker.updateMagnetometer(
            MagEvent(t, field: _fieldFor(0.4) + bias));
      }
      expect(result, MagGateResult.badMagnitude);
      expect(tracker.acceptRate, 0.0);
    });

    test('declaring the bias recovers the same heading as a clean field', () {
      final tracker = HeadingTracker();
      const heading = 0.4;
      var result = MagGateResult.noAttitude;
      for (var i = 0; i < 40; i++) {
        final t = i * 50 * 1000;
        tracker.updateAttitude(AttitudeEvent(t, attitude: _attitudeFor(heading)));
        result = tracker.updateMagnetometer(MagEvent(
          t,
          field: _fieldFor(heading) + bias,
          bias: bias,
        ));
      }
      expect(result, MagGateResult.accepted);
      expect(angleDiff(tracker.heading!, heading).abs(), lessThan(0.05));
    });

    test('the log keeps the raw reading, so bias stays recoverable', () {
      // Subtracting in the engine rather than in the native adapter is what
      // makes a recording still contain what the sensor actually said — a bias
      // re-estimate looks exactly like the room turning hostile, and that has to
      // stay visible on replay.
      const event = MagEvent(0, field: Vec3(38, 26, -34), bias: bias);
      expect(HeadingTracker.correctedField(event), event.field - bias);
      expect(event.field, const Vec3(38, 26, -34));
    });
  });

  group('uncertainty', () {
    test('grows with time since the last correction', () {
      final tracker = HeadingTracker();
      _alignAt(tracker, 0.5);
      final afterFix = tracker.sigma;

      tracker.updateAttitude(
          AttitudeEvent(60 * 1000 * 1000, attitude: _attitudeFor(0.5)));
      expect(tracker.sigma, greaterThan(afterFix));
    });

    test('shrinks again on a fresh correction', () {
      final tracker = HeadingTracker();
      _alignAt(tracker, 0.5);

      tracker.updateAttitude(
          AttitudeEvent(120 * 1000 * 1000, attitude: _attitudeFor(0.5)));
      final drifted = tracker.sigma;

      _feed(tracker, 0.5, startMs: 120 * 1000, samples: 60);
      expect(tracker.sigma, lessThan(drifted));
    });

    test('never claims to beat the gesture that defined the frame', () {
      // Every correction is measured against the alignment, so none of them can
      // be better than it was. Letting sigma fall below that would report a
      // shared frame more trustworthy than the two users' aim, which is the one
      // error nothing downstream could detect.
      final tracker = HeadingTracker();
      _alignAt(tracker, 0.0);

      for (var i = 1; i <= 2000; i++) {
        final t = i * 50 * 1000;
        tracker.updateAttitude(AttitudeEvent(t, attitude: _attitudeFor(0.0)));
        tracker.updateMagnetometer(MagEvent(t, field: _fieldFor(0.0)));
      }

      expect(tracker.sigma, greaterThanOrEqualTo(const HeadingConfig().alignSigma));
    });

    test('confidence eventually decays enough to suppress the arrow', () {
      // The UI must stop pointing confidently long before the estimate becomes
      // nonsense, because a wrong arrow costs more trust than an absent one.
      final tracker = HeadingTracker(
          config: const HeadingConfig(driftSigmaPerSecond: 0.02));
      _alignAt(tracker, 0.5);
      expect(tracker.isConfident, isTrue);

      tracker.updateAttitude(
          AttitudeEvent(300 * 1000 * 1000, attitude: _attitudeFor(0.5)));
      expect(tracker.isConfident, isFalse);
    });
  });

  group('alignment', () {
    test('is refused before any attitude exists', () {
      // Reported rather than silently ignored: a user who believes they have
      // aligned, and has not, is worse off than one told to try again.
      final tracker = HeadingTracker();
      expect(tracker.alignToSharedNorth(0), isFalse);
      expect(tracker.isAligned, isFalse);
      expect(tracker.heading, isNull);
    });

    test('survives the phone turning afterwards', () {
      // The alignment calibrates the frame, so turning away from the aligned
      // direction reports the turn rather than losing the datum.
      final tracker = HeadingTracker();
      _alignAt(tracker, 0.0);

      tracker.updateAttitude(
          AttitudeEvent(1000000, attitude: _attitudeFor(0.7)));
      expect(angleDiff(tracker.heading!, 0.7).abs(), lessThan(1e-6));
    });

    test('re-aligning moves the frame to the new facing', () {
      // The recovery path when drift has visibly won. The second gesture must
      // replace the first outright rather than average with it.
      final tracker = HeadingTracker();
      _alignAt(tracker, 0.0);

      tracker.updateAttitude(
          AttitudeEvent(1000000, attitude: _attitudeFor(1.2)));
      expect(tracker.alignToSharedNorth(1000000), isTrue);
      expect(tracker.heading!.abs(), lessThan(1e-9));
    });
  });

  group('absolute heading', () {
    test('GPS course pins the heading directly', () {
      final tracker = HeadingTracker();
      tracker.updateAttitude(AttitudeEvent(0, attitude: _attitudeFor(1.0)));
      tracker.applyAbsoluteHeading(2.5, t: 0);

      expect(angleDiff(tracker.heading!, 2.5).abs(), lessThan(1e-6));
      expect(tracker.isConfident, isTrue);
    });

    test('is ignored before any attitude exists', () {
      final tracker = HeadingTracker();
      tracker.applyAbsoluteHeading(1.0, t: 0);
      expect(tracker.heading, isNull);
    });

    test('the offset persists as raw yaw changes', () {
      // This is what makes a single correction worth having: it calibrates the
      // frame, so the benefit outlives the moment the fix was taken.
      final tracker = HeadingTracker();
      tracker.updateAttitude(AttitudeEvent(0, attitude: _attitudeFor(0.0)));
      tracker.applyAbsoluteHeading(1.0, t: 0);

      tracker.updateAttitude(
          AttitudeEvent(1000000, attitude: _attitudeFor(0.5)));
      expect(angleDiff(tracker.heading!, 1.5).abs(), lessThan(1e-6));
    });
  });

  test('reset clears everything', () {
    final tracker = HeadingTracker();
    _feed(tracker, 0.5, startMs: 0);
    expect(tracker.heading, isNotNull);

    tracker.reset();
    expect(tracker.heading, isNull);
    expect(tracker.sigma, double.infinity);
    expect(tracker.acceptedSamples, 0);
  });
}
