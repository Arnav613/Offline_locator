import 'dart:math' as math;

import '../../core/engine_state.dart';
import '../../core/model.dart';
import '../../core/types.dart';

/// Everything the radar screen shows, derived from one [EngineState].
///
/// Pulled out of the widget on purpose. Every judgement on this screen is about
/// when *not* to show something — when the arrow is not justified, when the
/// distance is a memory rather than a measurement — and those are exactly the
/// decisions that are hard to see in a widget tree and easy to get wrong in a
/// way nobody notices until a user is standing in a club being pointed at a
/// wall. As a plain value they can be asserted.
class RadarReadout {
  /// Where to point, relative to the way the phone is currently facing,
  /// radians clockwise. Null when there is nothing to point at.
  ///
  /// Relative, not absolute, and that is what makes it drawable: the bearing to
  /// the peer and our own heading are both in our own local frame, whose yaw
  /// origin is arbitrary. Neither is a real-world direction; the difference
  /// between them is. Nothing here needs to know where north is — which is
  /// fortunate, because a club is precisely where the magnetometer stops being
  /// able to say.
  final double? relativeBearing;

  /// Half-angle of the uncertainty wedge, radians.
  final double coneHalfAngle;

  final double? distanceM;

  /// One-sigma on the distance, metres.
  final double sigmaM;

  /// The link is gone and these numbers are the last thing we knew.
  final bool stale;

  /// Whether to draw the arrow at all.
  ///
  /// False whenever pointing would be a claim the estimate does not support:
  /// no peer position, our own heading not trustworthy, or a cone so wide it
  /// has stopped being a direction. The first users to catch the app pointing
  /// confidently at nothing are the last users it gets.
  final bool pointing;

  /// The sentence under the number. Never decoration — every branch of it is a
  /// case where the arrow and the distance alone would mislead.
  final String caption;

  /// Peer's altitude relative to ours, metres, or null when either phone has no
  /// barometer.
  final double? relativeAltitudeM;

  /// The two phones are close enough that the separation is not the number the
  /// user wants any more.
  ///
  /// A distance of "0 m" is technically what the filter says and is a poor thing
  /// to show someone standing next to the person they were looking for: it reads
  /// like a failure state rather than an arrival. It is also the moment the
  /// arrow stops meaning anything, since a bearing over half a metre of
  /// separation is noise pointed confidently.
  final bool together;

  const RadarReadout({
    required this.relativeBearing,
    required this.coneHalfAngle,
    required this.distanceM,
    required this.sigmaM,
    required this.stale,
    required this.pointing,
    required this.caption,
    this.relativeAltitudeM,
    this.together = false,
  });

  /// The same readout with the two continuously-varying values replaced by
  /// smoothed ones for drawing.
  ///
  /// Exists so the radar can animate between snapshots without any judgement
  /// being made against an interpolated value. Every decision on this class —
  /// [pointing], [together], [caption] — is computed by [from] against the real
  /// estimate first, and this only swaps in what the painter positions things
  /// with afterwards. Doing it the other way round would mean the app could
  /// decide to draw an arrow based on a number the estimator never produced.
  ///
  /// Both arguments overwrite unconditionally, including with null, which is
  /// why this is not a general `copyWith`: "there is no bearing" has to be
  /// expressible, and a `??` would silently keep the old one.
  RadarReadout withDisplayValues({
    required double? relativeBearing,
    required double? distanceM,
  }) =>
      RadarReadout(
        relativeBearing: relativeBearing,
        coneHalfAngle: coneHalfAngle,
        distanceM: distanceM,
        sigmaM: sigmaM,
        stale: stale,
        pointing: pointing,
        caption: caption,
        relativeAltitudeM: relativeAltitudeM,
        together: together,
      );

  /// Separation below which the pair have arrived rather than being 1 m apart.
  ///
  /// Matches [FusionConfig.rendezvousSigmaM]: that is the sigma a rendezvous
  /// asserts precisely because two people who have found each other are an
  /// arm's length apart and not co-located, so it is the same distance at which
  /// a number stops being useful.
  static const double togetherM = 0.5;

  /// Past this, the wedge covers so much of the room that calling it a
  /// direction is a stretch. 60° either side of the arrow is a third of a turn.
  static const double maxUsefulConeRad = math.pi / 3;

  static RadarReadout from(EngineState state, {required String peerName}) {
    final stale =
        state.tier == RangingTier.stale || state.tier == RangingTier.lost;
    final bearing = state.bearingRad;
    final relative =
        bearing == null ? null : wrapPi(bearing - state.selfHeading);
    final cone = state.uncertaintyConeRad;

    final distance = state.distanceM;
    final together = !stale && distance != null && distance <= togetherM;

    final pointing = relative != null &&
        state.headingConfident &&
        cone < maxUsefulConeRad &&
        !together;

    return RadarReadout(
      relativeBearing: relative,
      coneHalfAngle: cone,
      distanceM: state.distanceM,
      sigmaM: state.relativeSigmaM,
      stale: stale,
      pointing: pointing,
      caption: _caption(state, peerName,
          stale: stale, cone: cone, together: together),
      relativeAltitudeM: state.relativeAltitudeM,
      together: together,
    );
  }

  static String _caption(
    EngineState state,
    String name, {
    required bool stale,
    required double cone,
    required bool together,
  }) {
    if (together) {
      return state.lastAutoTogether != null
          ? 'You have found each other. Drift has been reset.'
          : 'You have found each other.';
    }
    if (state.relativePosition == null) {
      return state.linkState == LinkState.connected
          ? 'Connected. Waiting for $name\'s first position.'
          : 'Looking for $name…';
    }
    if (!state.headingConfident) {
      // The relative estimate may be perfectly good; it is *our own* facing
      // that is not, and the arrow is drawn relative to that. Walking is what
      // fixes it, because direction of travel is observable from steps where
      // absolute heading is not observable from anything indoors.
      return 'Walk a few steps — this phone is not sure which way it is facing.';
    }
    if (stale) {
      final age = state.peerAge;
      return age == null
          ? 'Out of range. This is the last thing we knew.'
          : 'Out of range for ${formatAge(age)}. This is where $name was then.';
    }
    if (cone >= maxUsefulConeRad) {
      return 'Roughly that far away, but the direction has gone vague. Meet up '
          'to reset it.';
    }
    // Worth saying out loud, because it changes what the number means rather
    // than only how big it is: a GPS separation does not get worse the longer
    // the night goes on, so a user who has learnt to distrust the arrow after an
    // hour should stop distrusting it here.
    if (state.globalActive) {
      return 'Give or take ${state.relativeSigmaM.round()} m — both phones can '
          'see satellites, so this does not drift.';
    }
    return 'Give or take ${state.relativeSigmaM.round()} m.';
  }

  /// Coarse on purpose. "2 min ago" is what the user needs; "127 s ago" is a
  /// precision the underlying number does not have either.
  static String formatAge(Duration d) {
    if (d.inMinutes < 1) return '${d.inSeconds}s';
    if (d.inHours < 1) return '${d.inMinutes} min';
    return '${d.inHours}h';
  }
}
