import 'dart:math' as math;

import '../../core/engine_state.dart';
import '../../core/fusion/source_selection.dart';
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

  /// The distance is smaller than its own one-sigma, so it does not distinguish
  /// the peer from arm's length.
  ///
  /// ## Why a number can be right and still not be shown
  ///
  /// Two receivers each good to twenty metres, landing thirty metres apart, have
  /// not measured thirty metres. They have measured "somewhere between touching
  /// and about sixty", and thirty is only the middle of it. The reader has no
  /// way to see that from the digits, so a hero number reading `30 m` is not a
  /// measurement being reported, it is a coin flip being reported as a fact —
  /// and the user walks thirty metres on it.
  ///
  /// This is the exact shape of the case that prompted the work: two phones side
  /// by side on a table indoors, thirty metres on screen. Nothing was broken.
  /// The satellites were doing the best they could and the screen was quoting
  /// them without the plus-or-minus that made the answer meaningless.
  ///
  /// Deliberately *not* [together]: that means "you have arrived", which is a
  /// claim, and this is the opposite — a refusal to claim anything except a
  /// bound. So it renders as "within N", never as "Together".
  final bool indistinct;

  /// The upper edge of the one-sigma interval, metres — the honest "no further
  /// than this" when the separation itself cannot be stated.
  ///
  /// What [indistinct] renders instead of the distance. A bound is the right
  /// shape of answer here because it is the only part of the measurement that
  /// survives: a pair reading 30 m with 28 m of uncertainty have established
  /// almost nothing about how far apart they are and quite a lot about how far
  /// apart they are *not*.
  double get boundM => (distanceM ?? 0) + sigmaM;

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
    this.indistinct = false,
  });

  /// How many sigmas a separation must clear before it counts as a separation.
  ///
  /// Two, which is the ordinary threshold for calling a measurement distinct
  /// from zero rather than a fluctuation about it. One sigma is not enough and
  /// the arithmetic of the reported case shows why: two fixes each good to 20 m
  /// land 30 m apart, so sigma is 28 m and the separation clears it — by a
  /// twentieth. Nobody would call that a detection. At two sigma the interval
  /// still comfortably contains zero, which is exactly the statement being made.
  static const double detectionSigmas = 2.0;

  /// Whether [distanceM] fails to clear [detectionSigmas] times [sigmaM].
  ///
  /// Stated once here rather than at each call site, because the two readouts
  /// that need it are built by different constructors and a rule duplicated is a
  /// rule that drifts.
  static bool _indistinct(double? distanceM, double sigmaM) =>
      distanceM != null &&
      sigmaM.isFinite &&
      distanceM < detectionSigmas * sigmaM;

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
        indistinct: indistinct,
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
      // Not when already `together`: at half a metre the pair have arrived, and
      // "within 3 m" would be a step backwards from an answer that is right.
      indistinct: !together && _indistinct(distance, state.relativeSigmaM),
    );
  }

  /// The same readout built from **one source's** own answer instead of from
  /// the fused one.
  ///
  /// Exists for the comparison view, where the question is not "where is my
  /// friend" but "what does this particular sensor think, right now, with
  /// nothing else helping it". Every judgement is made exactly as [from] makes
  /// it — the arrow is refused on the same three grounds — so a panel that
  /// points is pointing on the same terms the real screen would.
  ///
  /// Two things are read from [state] rather than from [solution], because they
  /// are properties of this phone and not of the source: our own heading, which
  /// the bearing is drawn relative to, and whether that heading is trustworthy
  /// at all. A source cannot rescue an arrow when it is *our* facing that is
  /// unknown, so a panel drawing no arrow is not necessarily the source's fault
  /// — which is what the caption is for.
  ///
  /// Note [EstimateSource.radio] can never point, structurally rather than by
  /// policy: signal strength produces no bearing candidate anywhere in the
  /// engine, so `solution.bearing` is always null here and no branch below can
  /// invent one.
  static RadarReadout forSource(
    EngineState state,
    RelativeSolution solution, {
    required EstimateSource source,
    required String peerName,
  }) {
    final bearing = solution.bearingRad;
    final relative =
        bearing == null ? null : wrapPi(bearing - state.selfHeading);
    final distance = solution.rangeM;

    // Same order as [EngineState.uncertaintyConeRad], and for the same reason:
    // at arm's length there is no direction to be right or wrong about, however
    // tight a bearing the source is willing to claim.
    final double cone;
    if (distance != null && distance <= togetherM) {
      cone = math.pi;
    } else if (solution.bearingSigmaRad.isFinite) {
      cone = math.min(math.pi, solution.bearingSigmaRad);
    } else if (distance == null || !solution.rangeSigmaM.isFinite) {
      cone = math.pi;
    } else {
      cone = math.min(math.pi, math.atan2(solution.rangeSigmaM, distance));
    }

    final together = distance != null && distance <= togetherM;
    final pointing = relative != null &&
        state.headingConfident &&
        cone < maxUsefulConeRad &&
        !together;

    return RadarReadout(
      relativeBearing: relative,
      coneHalfAngle: cone,
      distanceM: distance,
      sigmaM: solution.rangeSigmaM,
      // Staleness is a fact about the link, not about this source. A panel
      // whose own source is silent shows nothing rather than showing a memory,
      // so there is no last-known state here to mark as old.
      stale: false,
      pointing: pointing,
      caption: _sourceCaption(
        state,
        solution,
        source: source,
        peerName: peerName,
        together: together,
        cone: cone,
      ),
      relativeAltitudeM: state.relativeAltitudeM,
      together: together,
      // This source's own sigma, not the fused one. The whole point of the
      // panel is what *this* sensor can and cannot establish on its own, and
      // borrowing the fused figure would let a confident neighbour make a
      // hopeless source look decisive.
      indistinct: !together && _indistinct(distance, solution.rangeSigmaM),
    );
  }

  /// What to say under a single source's number.
  ///
  /// Every branch is a case where the dial alone would be read as a verdict on
  /// the source when it is really a verdict on something else — the pair having
  /// stood still, this phone not knowing its own facing, the user not yet having
  /// anchored anything.
  static String _sourceCaption(
    EngineState state,
    RelativeSolution solution, {
    required EstimateSource source,
    required String peerName,
    required bool together,
    required double cone,
  }) {
    if (solution.range == null && solution.bearing == null) {
      return switch (source) {
        EstimateSource.uwb =>
          'No ultra-wideband reading. Either this pair has no such radio, or '
              'it has not resolved one yet.',
        EstimateSource.satellites =>
          'No satellite fix. This needs both phones to see the sky.',
        EstimateSource.radio =>
          'Bluetooth is not stating a distance. It only will once the signal '
              'has been steady for a few seconds.',
        // Not a failure and not a wait — this filter has genuinely never been
        // told where the two phones were relative to each other, and cannot
        // invent it. Steps measure change, and change from an unknown start is
        // still unknown.
        EstimateSource.steps =>
          'Steps alone cannot start from nothing. Meet $peerName and press '
              'rendezvous, and this begins counting from there.',
      };
    }

    if (together) return 'This source has you on top of each other.';

    // Ahead of every branch below, all of which are about the *direction*. When
    // the distance itself has not been established there is no point telling
    // someone to walk a few steps for a better arrow — the number above the
    // caption is the thing that is not saying anything.
    if (_indistinct(solution.rangeM, solution.rangeSigmaM)) {
      final bound = (solution.rangeM! + solution.rangeSigmaM).round();
      return switch (source) {
        // Named plainly, because this is the shape people report as a bug: two
        // phones on a table, tens of metres on screen. The reading is not
        // wrong, it is simply not a measurement of the gap between them.
        EstimateSource.satellites =>
          'Somewhere within $bound m — the two fixes differ by less than either '
              'one is accurate to, so this cannot tell you apart from touching.',
        _ => 'Somewhere within $bound m. Closer than this source can resolve.',
      };
    }

    if (solution.bearing == null) {
      return switch (source) {
        // The honest headline for this panel, and the reason it exists as its
        // own page: signal strength is a distance and never a direction.
        EstimateSource.radio =>
          'That far apart. Signal strength carries no direction, so this page '
              'never has an arrow.',
        // The rotation onto our local frame is fitted from walking, so a pair
        // who stood still have a separation and no way to orient it.
        EstimateSource.satellites =>
          'That far apart. Which way needs both of you to walk a little first.',
        _ => 'That far apart. No direction from this source yet.',
      };
    }

    if (!state.headingConfident) {
      // Worth separating from the source's own troubles: the estimate may be
      // perfectly good and the arrow still be unjustified, because the arrow is
      // drawn relative to a facing this phone is not sure of.
      return 'Walk a few steps — this phone is not sure which way it is facing.';
    }

    if (cone >= maxUsefulConeRad) {
      return 'Roughly that far away. This source has a direction, but too '
          'vague a one to point along.';
    }

    final sigma = solution.rangeSigmaM.isFinite
        ? '${solution.rangeSigmaM.round()} m'
        : 'an unstated amount';

    return switch (source) {
      // Load-bearing honesty. GlobalLocator fits the rotation onto our local
      // frame from the PDR track, so this arrow is a satellite separation drawn
      // in a frame that footsteps defined. Calling it drift-free would be wrong
      // about exactly the half that drifts.
      EstimateSource.satellites =>
        'Give or take $sigma. The distance is from satellites and does not '
            'drift; the direction is borrowed from your step track and does.',
      EstimateSource.steps => 'Give or take $sigma, and growing. Nothing but '
          'footsteps since the last rendezvous.',
      EstimateSource.uwb => 'Give or take $sigma, straight from the radio.',
      EstimateSource.radio => 'Give or take $sigma.',
    };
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
    if (state.distanceM == null) {
      return state.linkState == LinkState.connected
          ? 'Connected. Waiting for $name\'s first position.'
          : 'Looking for $name…';
    }
    // A distance with nothing to point along it. Reachable since distance and
    // direction stopped having to come from the same source — a pair standing
    // still under a sky know how far apart they are and cannot say which way,
    // because the rotation onto this phone's frame is fitted from walking.
    // Saying the distance is far better than saying nothing, which is what the
    // all-or-nothing version did.
    if (state.bearingRad == null) {
      return 'That far away — walk a few steps to work out which way.';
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
    //
    // Keyed on the *bearing* actually coming from satellites, not on a fix
    // merely existing. Keyed on the latter, this claimed the arrow does not
    // drift while UWB — or dead reckoning — was drawing it.
    if (state.bearingFromSatellites) {
      return 'Give or take ${state.relativeSigmaM.round()} m — both phones can '
          'see satellites, so this does not drift.';
    }
    // The mixed case, which is common: satellites measure the gap while the
    // direction still comes from footsteps. Claiming the whole answer is
    // drift-free would be wrong, and so would saying nothing.
    if (state.rangeFromSatellites) {
      return 'Give or take ${state.relativeSigmaM.round()} m — the distance is '
          'from satellites; the direction is from your steps.';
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

/// One friend, as a dot on the dial.
///
/// ## Why this is not just another [RadarReadout]
///
/// A readout answers "where do I walk", and there is one of those however many
/// friends are on screen: one arrow, one hero number, one caption, all about
/// whoever the user is currently looking for. This answers "who else is around
/// and roughly where", which is a weaker question with a weaker answer, and
/// conflating the two would put four arrows on a dial and let the user follow
/// whichever one they happened to read.
///
/// So a dot carries no arrow, no caption and no advice. If it cannot be placed
/// it is not drawn, because a dot at an invented bearing is the one mistake
/// here that a user acts on.
class RadarDot {
  final PeerId id;

  /// What to call them. Falls back to something neutral rather than to an id: a
  /// hex string on a dial is worse than "a friend".
  final String name;

  /// Where they are relative to the way the phone is facing, radians clockwise.
  ///
  /// Null when they cannot be placed — no anchor, or a friend relayed by
  /// somebody we ourselves cannot place. See [drawable].
  final double? relativeBearing;

  final double? distanceM;

  /// One-sigma on the position, metres. Drawn as the size of the halo, so a
  /// vague friend is visibly a vague friend.
  final double sigmaM;

  /// How many links their position crossed to reach us. Zero is first-hand.
  final int hops;

  /// Their packets have stopped arriving and this is the last thing we knew.
  final bool stale;

  /// Whether this is the friend the arrow and the hero number are about.
  final bool focused;

  const RadarDot({
    required this.id,
    required this.name,
    required this.relativeBearing,
    required this.distanceM,
    required this.sigmaM,
    this.hops = 0,
    this.stale = false,
    this.focused = false,
  });

  /// Whether there is enough here to put a mark on the dial.
  ///
  /// Both halves or neither. A distance with no direction is not a point, and
  /// placing it at an arbitrary bearing would invent the one number a user acts
  /// on — the same rule [EngineState.relativePosition] follows, applied to the
  /// thing that draws it.
  bool get drawable =>
      relativeBearing != null && distanceM != null && distanceM!.isFinite;

  /// Whether to say how this friend's position reached us.
  ///
  /// Only when it came through somebody else. A first-hand position needs no
  /// explanation and labelling every dot would bury the one label that matters.
  bool get relayed => hops > 0;

  /// Every friend the session knows about, as dots.
  ///
  /// [names] maps a friend to what to call them; anybody missing from it gets
  /// the fallback. [focus] is whoever the arrow is about, and is excluded from
  /// nothing — the focused friend is a dot like the others, drawn differently.
  static List<RadarDot> from(
    EngineState state, {
    Map<PeerId, String> names = const {},
    PeerId? focus,
    String fallbackName = 'a friend',
  }) {
    final dots = <RadarDot>[];
    for (final entry in state.peers.entries) {
      final solution = entry.value;
      final bearing = solution.bearingRad;

      dots.add(RadarDot(
        id: entry.key,
        name: names[entry.key] ?? fallbackName,
        // Relative to our own facing, like [RadarReadout.relativeBearing] and
        // for the same reason: neither the bearing nor our heading is a
        // real-world direction, and only the difference between them is
        // drawable on a dial that does not know where north is.
        relativeBearing:
            bearing == null ? null : wrapPi(bearing - state.selfHeading),
        distanceM: solution.rangeM,
        sigmaM: solution.sigmaM ?? double.infinity,
        hops: solution.hops,
        stale: solution.tier == RangingTier.stale ||
            solution.tier == RangingTier.lost,
        focused: entry.key == focus,
      ));
    }
    return dots;
  }
}
