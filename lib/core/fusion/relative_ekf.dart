import 'dart:math' as math;

import '../types.dart';
import 'fusion_config.dart';

/// Why the filter last had something corrected into it. Surfaced so the debug
/// screen can say which measurement collapsed the cone, rather than leaving a
/// sudden jump unexplained.
enum FusionUpdate {
  /// Manual or automatic "we're together".
  rendezvous,

  /// A bracketed window of the pair walking side by side.
  walkTogether,

  /// UWB time-of-flight distance.
  uwbRange,

  /// UWB bearing.
  uwbAzimuth,

  /// A distance inferred from BLE signal strength.
  bleRange,

  /// BLE signal strength at touching distance, applied as a position reset.
  bleProximity,

  /// A position for this peer forwarded by another member of the group.
  ///
  /// Worth naming separately from every other source rather than folding into
  /// one of them, because it is the only one whose error depends on somebody
  /// else's phone. The screen says "via Bob" off the back of this, and a user
  /// who has been told that can reason about a dot that looks wrong.
  relayed,
}

/// The 3-state relative filter: where the peer is, and how the two phones'
/// frames are rotated with respect to each other.
///
/// ## Why relative, and not two absolute positions
///
/// The obvious design tracks each phone's position in a shared frame and
/// subtracts. It is wrong here, and not by a little. There *is* no shared frame:
/// each phone's yaw origin is arbitrary by construction (see [Quat]) and drifts
/// independently, so "the peer's position" only exists relative to a rotation
/// nobody has measured. Subtracting two absolute positions silently assumes that
/// rotation is zero and known — and the one question the app has to answer,
/// "which way do I walk to find them", is precisely the one that assumption
/// destroys.
///
/// Tracking the relationship directly instead makes the unknown rotation a
/// *state*, which means it can be estimated, its uncertainty can be carried
/// honestly into the arrow on screen, and every measurement that touches it —
/// walking together, a UWB bearing, even a rendezvous through the covariance —
/// improves it.
///
/// ## The state
///
/// `[dx, dy, theta]`:
///
///   * `(dx, dy)` is the peer's position **relative to ours, in our own frame**,
///     metres east/north.
///   * `theta` is the counter-clockwise rotation taking a vector expressed in the
///     peer's frame into ours, applied by [Vec2.rotated]. The same convention and
///     the same sign as [TrackFit.rotationRad], deliberately, so the frame offset
///     the GPS truth track measures and the one this filter estimates are
///     directly comparable numbers. Note what that means for *bearings*: they run
///     clockwise, so a bearing in the peer's frame becomes a bearing in ours by
///     **subtracting** theta.
///
/// ## What is deliberately not here
///
/// Neither phone's absolute position, and no shared origin. Both phones run this
/// filter independently over their own sensors and the packets they receive, and
/// converge on mirrored answers; no state is exchanged and there is no master.
/// That is what lets the link drop for a minute and resume without a handshake.
class RelativeEkf {
  final FusionConfig config;

  RelativeEkf({FusionConfig? config}) : config = config ?? const FusionConfig() {
    reset();
  }

  // State.
  double _dx = 0;
  double _dy = 0;
  double _theta = 0;

  /// Covariance, row-major 3x3, symmetric. Kept as a flat list because every
  /// operation on it here is written out explicitly; there is no matrix library
  /// in this project and a 3x3 does not justify one.
  final List<double> _p = List<double>.filled(9, 0);

  /// Timestamp the frame-drift random walk has been charged up to.
  Micros? _driftedTo;

  bool _anchored = false;
  FusionUpdate? _lastUpdate;

  int _rendezvousCount = 0;
  int _walkTogetherCount = 0;
  int _uwbUpdates = 0;
  int _bleUpdates = 0;

  /// Peer position in our frame. Meaningful only once [anchored].
  Vec2 get relativePosition => Vec2(_dx, _dy);

  /// Whether any measurement has ever tied the two frames together.
  ///
  /// Until this is true the filter is still a perfectly valid probability
  /// distribution — it is simply one that says "the peer could be anywhere",
  /// and reporting its mean as a position would be reporting the origin as
  /// though it meant something. The UI must show nothing rather than a confident
  /// arrow at 0 m; see `EngineState.relativePosition`, which stays null until
  /// this flips.
  bool get anchored => _anchored;

  /// One-sigma positional uncertainty, metres.
  ///
  /// The positional block is a full 2x2 and is generally not circular — walking
  /// apart in a straight line grows the along-track error faster than the
  /// cross-track one. This reduces it to the single number the uncertainty cone
  /// and the sync nudge both want, using the *larger* principal axis rather than
  /// an average, because a cone drawn from the average would exclude the
  /// direction the error is actually worst in.
  double get positionSigmaM => math.sqrt(_largestPositionEigenvalue());

  /// One-sigma on the *length* of the relative vector, metres.
  ///
  /// Not the same number as [positionSigmaM], and the difference is the whole
  /// reason both exist. That one is the worst principal axis of the positional
  /// block — the right answer for a cone that must not exclude the direction the
  /// error is worst in. This one is the along-track component alone, which is
  /// what a *distance* from some other source would be compared against. A pair
  /// who have walked a long way apart in a straight line have a large
  /// cross-track error and a much smaller along-track one, and charging the
  /// former to a distance comparison would lose that comparison on an error the
  /// distance does not have.
  ///
  /// Below [FusionConfig.minBearingDistanceM] this falls back to
  /// [positionSigmaM] rather than projecting, because there is no direction to
  /// project onto — the same degeneracy that makes [updateUwbRange] refuse
  /// there.
  ///
  /// Note the fallback rather than a refusal, which is the opposite of what the
  /// *update* methods do, and deliberately. A measurement at zero separation is
  /// unusable because the Jacobian has no direction in it. A *report* at zero
  /// separation is the best-determined number the filter ever produces — the
  /// pair have just met — and refusing to state it would blank the display at
  /// the one moment it is certainly right.
  double get rangeSigmaM {
    final dist = math.sqrt(_dx * _dx + _dy * _dy);
    if (dist < config.minBearingDistanceM) return positionSigmaM;
    return math.sqrt(_innovationCovariance(_dx / dist, _dy / dist, 0, 0));
  }

  /// One-sigma on the *direction* to the peer, radians.
  ///
  /// Taken through the bearing measurement row rather than off the covariance
  /// diagonal, so it carries the position/frame-offset correlation that
  /// [predictPeer] builds — the same correlation that lets a rendezvous correct
  /// theta. A number read off the diagonal would miss it and understate how
  /// uncertain the direction really is.
  ///
  /// Infinite below [FusionConfig.minBearingDistanceM]: the bearing Jacobian
  /// goes as 1/distance, so at half a metre the direction is not determined at
  /// all, which is exactly why [updateUwbAzimuth] refuses to update there.
  double get bearingSigmaRad {
    final distSq = _dx * _dx + _dy * _dy;
    final dist = math.sqrt(distSq);
    if (dist < config.minBearingDistanceM) return double.infinity;
    return math.sqrt(
        _innovationCovariance(_dy / distSq, -_dx / distSq, 0, 0));
  }

  /// Rotation from the peer's frame into ours, radians, counter-clockwise.
  double get frameOffsetRad => _theta;

  double get frameOffsetSigmaRad => math.sqrt(math.max(0, _p[8]));

  /// Whether the frame offset is determined well enough to point an arrow with.
  ///
  /// The threshold is the same 0.6 rad (~34 degrees) that
  /// `EngineState.headingConfident` uses for our own heading, and for the same
  /// reason: past about a third of a radian the cone is wide enough that the
  /// honest display is "walk a few steps" rather than a direction.
  bool get frameOffsetConfident => frameOffsetSigmaRad < 0.6;

  FusionUpdate? get lastUpdate => _lastUpdate;
  int get rendezvousCount => _rendezvousCount;
  int get walkTogetherCount => _walkTogetherCount;
  int get uwbUpdates => _uwbUpdates;
  int get bleUpdates => _bleUpdates;

  /// Covariance entry, for tests and the debug screen. Row-major, 0-indexed.
  double covariance(int i, int j) => _p[i * 3 + j];

  void reset() {
    _dx = 0;
    _dy = 0;
    _theta = 0;
    for (var i = 0; i < 9; i++) {
      _p[i] = 0;
    }
    final ps = config.initialPositionSigmaM;
    _p[0] = ps * ps;
    _p[4] = ps * ps;
    final ts = config.initialFrameSigmaRad;
    _p[8] = ts * ts;
    _driftedTo = null;
    _anchored = false;
    _lastUpdate = null;
    _rendezvousCount = 0;
    _walkTogetherCount = 0;
    _uwbUpdates = 0;
    _bleUpdates = 0;
  }

  // --- Prediction -----------------------------------------------------------

  /// Our own step. The peer has not moved, so the vector *to* the peer shortens
  /// by exactly what we walked.
  ///
  /// Note there is no theta term. Our displacement is already expressed in our
  /// own frame, so the rotation between the frames does not enter — which is
  /// half the reason the state was chosen this way round.
  ///
  /// [varianceM2] is the isotropic positional variance the step adds, taken
  /// straight from `Displacement.varianceM2` so that the filter charges exactly
  /// what the dead-reckoner charged itself and the two uncertainties cannot
  /// drift apart as the PDR model is tuned.
  void predictSelf(Vec2 delta, {required double varianceM2}) {
    _dx -= delta.x;
    _dy -= delta.y;
    _p[0] += varianceM2;
    _p[4] += varianceM2;
  }

  /// One hop of the peer's path, as reported over BLE.
  ///
  /// [deltaPeerFrame] is the change in the peer's own dead-reckoned position
  /// between two packets, expressed in the peer's frame — which is why this is
  /// the one prediction step that touches theta, and where the whole filter earns
  /// its keep. Rotating the hop by an uncertain angle makes the peer's motion
  /// *inform* that angle: the Jacobian below couples position and rotation, so a
  /// later position measurement propagates back into the frame offset without
  /// anyone measuring the offset directly.
  ///
  /// [sigmaM] is the peer's own incremental positional uncertainty; the engine
  /// takes it from the growth in the sigma the peer broadcasts.
  ///
  /// [dtSeconds] is the gap the hop spans, used only to charge extra uncertainty
  /// on a long gap — a peer that has been out of contact for a minute did not
  /// walk there in a straight line.
  void predictPeer(
    Vec2 deltaPeerFrame, {
    required double sigmaM,
    double dtSeconds = 0,
  }) {
    // The hop expressed in our frame.
    final u = deltaPeerFrame.rotated(_theta);

    _dx += u.x;
    _dy += u.y;

    // d(u)/d(theta) is u turned a further quarter turn counter-clockwise.
    final dxdTheta = -u.y;
    final dydTheta = u.x;

    // F = I except for the theta column.
    final f = <double>[
      1, 0, dxdTheta, //
      0, 1, dydTheta, //
      0, 0, 1, //
    ];
    _covarianceTransform(f);

    var sigma = math.max(sigmaM, config.minPeerHopSigmaM);
    // A hop that spans more than one packet interval covers ground by an unknown
    // route. Charging it as though the peer walked the straight line between the
    // endpoints would make a reconnection after a gap look like a confident
    // measurement of where the peer went.
    if (dtSeconds > config.peerHopMaxSeconds) {
      sigma *= math.sqrt(dtSeconds / config.peerHopMaxSeconds);
    }
    final v = sigma * sigma;
    _p[0] += v;
    _p[4] += v;
  }

  /// Charges the frame-offset random walk for elapsed time.
  ///
  /// Idempotent in the sense that it tracks the last time it was called and only
  /// charges the interval since, so the engine can call it on every event
  /// without inflating anything. Time going backwards — which the engine permits
  /// for slightly out-of-order sensor batches — charges nothing rather than
  /// crediting uncertainty back.
  void driftTo(Micros t) {
    final last = _driftedTo;
    _driftedTo = t;
    if (last == null) return;
    final dt = (t - last) / kMicrosPerSecond;
    if (dt <= 0) return;
    final q = config.frameDriftRadPerRootSec;
    _p[8] += q * q * dt;
  }

  // --- Measurement updates --------------------------------------------------

  /// "We're together": the relative vector is zero, to within an arm's length.
  ///
  /// The strongest correction in the system, and the one the whole design leans
  /// on — it is why drift is bounded by time since the last meetup rather than
  /// time since the door.
  ///
  /// It also does something less obvious that is worth not suppressing. A
  /// rendezvous is a position measurement and says nothing directly about
  /// rotation, but [predictPeer] has been building a correlation between the two
  /// ever since the last one, so the update reaches theta through the covariance.
  /// That is a real inference, not a leak: if both walked from a shared point to
  /// another shared point, the same physical displacement was recorded in both
  /// frames, and the angle between those two records *is* the frame offset. When
  /// the geometry says nothing — both returned to where they started — the
  /// correlation is near zero and theta is left alone automatically. This is the
  /// same loop-closure argument that makes a rendezvous worth more than it looks.
  void updateRendezvous(Micros t, {double? sigmaM}) {
    final s = sigmaM ?? config.rendezvousSigmaM;
    _updatePosition(Vec2.zero, s);
    _anchored = true;
    _rendezvousCount++;
    _lastUpdate = FusionUpdate.rendezvous;
  }

  /// A window of the pair walking side by side, which is the one everyday
  /// measurement that observes the frame offset directly.
  ///
  /// [selfDelta] is our net displacement over the window in our frame;
  /// [peerDelta] is the peer's over the same window in theirs. Walking together
  /// means those are the same physical vector, so the angle between them is
  /// theta, straightforwardly and without any UWB hardware.
  ///
  /// Returns false and changes nothing if either path was too short to have a
  /// direction — see [FusionConfig.walkTogetherMinDisplacementM]. Refusing is
  /// important: a pair who tapped the button and then stood still would
  /// otherwise hand the filter the angle between two noise vectors, with the
  /// tight sigma of a deliberate measurement attached to it.
  bool updateWalkTogether(
    Micros t, {
    required Vec2 selfDelta,
    required Vec2 peerDelta,
    double? headingSigmaRad,
    double? positionSigmaM,
  }) {
    final minD = config.walkTogetherMinDisplacementM;
    if (selfDelta.norm < minD || peerDelta.norm < minD) return false;

    // Position first, while the covariance still reflects the walk. Both phones
    // are in the same place to within a stride or two.
    _updatePosition(Vec2.zero, positionSigmaM ?? config.walkTogetherSigmaM);

    // h(x) = angle of the peer's path once rotated into our frame; z = angle of
    // ours. Expressed through [Vec2.bearing] rather than atan2 of the raw
    // components so the clockwise-from-north convention is used consistently —
    // and note the operands are the other way round from what the difference of
    // two *maths* angles would be, because bearings increase clockwise while
    // theta turns counter-clockwise.
    final rotated = peerDelta.rotated(_theta);
    final innovation = wrapPi(rotated.bearing - selfDelta.bearing);
    final s = headingSigmaRad ?? config.walkTogetherHeadingSigmaRad;
    _scalarUpdate(0, 0, 1, innovation, s * s);

    _anchored = true;
    _walkTogetherCount++;
    _lastUpdate = FusionUpdate.walkTogether;
    return true;
  }

  /// UWB time-of-flight distance. Observes the length of the relative vector but
  /// nothing about its direction.
  ///
  /// Returns false when the pair are close enough that the range Jacobian is
  /// degenerate; see [FusionConfig.minBearingDistanceM] for the same argument.
  ///
  /// Also refuses a reading that pushes the pair further apart than
  /// [FusionConfig.uwbInnovationToleranceM] allows. UWB was treated as ground
  /// truth for a long time and did not need that guard; it needs it now, because
  /// a blocked direct path does not produce a noisy distance but a
  /// systematically long one — the receiver ends up timing a reflection — and
  /// systematic error is exactly what a Kalman update cannot average away. The
  /// gate is one-sided for the same reason it is one-sided in
  /// [updateBleRange]: obstruction can only ever lengthen a measured path,
  /// never shorten it, so a reading that says "nearer" is hard to fake and is
  /// let through freely.
  bool updateUwbRange(
    Micros t,
    double rangeM, {
    double? sigmaM,
    double? innovationToleranceM,
  }) {
    final dist = math.sqrt(_dx * _dx + _dy * _dy);
    if (dist < config.minBearingDistanceM) {
      // The gradient of distance with respect to position is a unit vector
      // pointing at the peer, and at zero separation there is no such direction.
      // Anchoring on it anyway is what makes a filter spin.
      return false;
    }

    final innovation = rangeM - dist;
    // Only gated once the filter has been anchored. Before that the prior is
    // "could be anywhere" and no reading should have to argue with it — the
    // same carve-out, and the same reasoning, as in [updateBleRange].
    if (_anchored &&
        innovation > (innovationToleranceM ?? config.uwbInnovationToleranceM)) {
      return false;
    }

    final s = sigmaM ?? config.uwbRangeSigmaM;
    _scalarUpdate(_dx / dist, _dy / dist, 0, innovation, s * s);
    _anchored = true;
    _uwbUpdates++;
    _lastUpdate = FusionUpdate.uwbRange;
    return true;
  }

  /// UWB bearing to the peer, as a bearing **in our local frame** — the caller
  /// converts from the device-frame azimuth the radio reports by adding our own
  /// heading, and must fold our heading uncertainty into [sigmaRad] when it does.
  ///
  /// This is the measurement the tier system exists for. Its value is not the
  /// live reading, which is only available while both phones are same-platform,
  /// UWB-equipped and roughly facing each other. Its value is that it constrains
  /// the direction of `d` while [predictPeer] has `d` correlated with theta, so
  /// the frame offset it corrects **keeps paying off after UWB drops back out of
  /// range**.
  bool updateUwbAzimuth(Micros t, double bearingRad, {double? sigmaRad}) {
    final distSq = _dx * _dx + _dy * _dy;
    final dist = math.sqrt(distSq);
    if (dist < config.minBearingDistanceM) return false;

    // h(x) = atan2(dx, dy). d/d(dx) = dy/r^2, d/d(dy) = -dx/r^2.
    final predicted = math.atan2(_dx, _dy);
    final innovation = wrapPi(bearingRad - predicted);
    final s = sigmaRad ?? config.uwbAzimuthSigmaRad;
    _scalarUpdate(_dy / distSq, -_dx / distSq, 0, innovation, s * s);

    _anchored = true;
    _uwbUpdates++;
    _lastUpdate = FusionUpdate.uwbAzimuth;
    return true;
  }

  /// A distance inferred from smoothed BLE signal strength.
  ///
  /// Two things make this not simply [updateUwbRange] with a bigger sigma.
  ///
  /// **The degenerate case is the feature.** [updateUwbRange] refuses below
  /// [FusionConfig.minBearingDistanceM] because the range Jacobian is a unit
  /// vector pointing at the peer and there is no such direction at zero
  /// separation. For BLE that refusal would be exactly backwards: touching
  /// distance is the one regime where signal strength is unambiguous. So a
  /// measurement that short is applied as an isotropic *position* update toward
  /// the origin instead — "you are within `rangeM` of each other" is a statement
  /// about the whole vector, not about its length — which is the same primitive
  /// [updateRendezvous] uses, at a sigma the radio earned rather than one a user
  /// asserted. This is what makes the distance snap back to zero when the pair
  /// find each other.
  ///
  /// **The gate does the work a user would otherwise do.** Signal strength is
  /// the only input here with no internal consistency check and nobody behind
  /// it, so it has to prove it is not contradicting the rest of the filter. Note
  /// the two gates run in opposite directions, deliberately:
  ///
  ///   * At range, the risk is attenuation — a pocketed phone at 2 m reads like
  ///     15 m. Since attenuation only ever pushes the reading *outwards*, the
  ///     update may pull the pair together freely and push them apart only
  ///     within [FusionConfig.bleInnovationToleranceM].
  ///   * At touching distance, the risk is the opposite one: a reflection
  ///     briefly reading strong and resetting the estimate to zero while the
  ///     pair are streets apart. That failure is silent and unrecoverable, so
  ///     here it is the *inward* jump that must clear the gate.
  ///
  /// Returns false, changing nothing, when either gate rejects the reading.
  bool updateBleRange(
    Micros t,
    double rangeM, {
    required double sigmaM,
    double? gateSigmas,
  }) {
    if (!rangeM.isFinite || rangeM < 0 || !sigmaM.isFinite || sigmaM <= 0) {
      return false;
    }
    final gate = gateSigmas ?? config.bleGateSigmas;
    final dist = math.sqrt(_dx * _dx + _dy * _dy);

    if (rangeM < config.minBearingDistanceM) {
      final s = math.max(sigmaM, config.bleProximityMinSigmaM);
      // Only gated once something has anchored the filter. Before that the prior
      // is 1000 m of "could be anywhere", which no reading should have to argue
      // with — and letting the first anchor come from BLE is what lets a session
      // started with the phones side by side anchor without a button press.
      if (_anchored) {
        final spread = math.sqrt(
          positionSigmaM * positionSigmaM + s * s,
        );
        if (dist - rangeM > gate * spread) return false;
      }
      _updatePosition(Vec2.zero, s);
      _lastUpdate = FusionUpdate.bleProximity;
    } else {
      // Same argument as [updateUwbRange]: no direction to project onto.
      if (dist < config.minBearingDistanceM) return false;

      final innovation = rangeM - dist;
      if (innovation > config.bleInnovationToleranceM) return false;

      final h0 = _dx / dist;
      final h1 = _dy / dist;
      final s = _innovationCovariance(h0, h1, 0, sigmaM * sigmaM);
      if (!s.isFinite || s <= 0) return false;
      if (innovation.abs() > gate * math.sqrt(s)) return false;

      _scalarUpdate(h0, h1, 0, innovation, sigmaM * sigmaM);
      _lastUpdate = FusionUpdate.bleRange;
    }

    _anchored = true;
    _bleUpdates++;
    return true;
  }

  // --- Linear algebra -------------------------------------------------------

  /// Two scalar updates for the two components of a position measurement.
  ///
  /// Sequential scalar updates are exactly equivalent to the joint 2x3 update
  /// when the measurement noise is diagonal, which it is here — the measurement
  /// is isotropic — and they avoid inverting a 2x2 in code that would then need
  /// its own conditioning check. The second update sees the covariance the first
  /// produced, which is what makes the two equivalent rather than merely similar.
  void _updatePosition(Vec2 measured, double sigmaM) {
    final r = sigmaM * sigmaM;
    _scalarUpdate(1, 0, 0, measured.x - _dx, r);
    _scalarUpdate(0, 1, 0, measured.y - _dy, r);
  }

  /// Declares the two phones' local frames to coincide, to within [sigmaRad].
  ///
  /// Called when both phones adopt their current facing as local north at the
  /// same instant. That is a direct statement about the frame offset — it is
  /// zero — and it is the only correction that observes rotation without anyone
  /// having to walk anywhere, which is what a rendezvous conspicuously cannot do
  /// (see [updateRendezvous]).
  ///
  /// Written as a covariance reset rather than a measurement update because it
  /// replaces the prior outright: before the alignment the offset is unknown
  /// over the whole circle, and no Kalman gain computed against a sigma of pi
  /// would take a fraction of that seriously enough.
  ///
  /// The cross-covariances to position go with it. Keeping correlations built
  /// against the discarded belief would let the filter infer position from a
  /// frame offset that no longer has anything to do with it, and can leave the
  /// matrix non-positive-definite — a state from which the gains stop meaning
  /// anything at all.
  void applyFrameAlignment(double sigmaRad) {
    _theta = 0;
    _p[2] = 0;
    _p[5] = 0;
    _p[6] = 0;
    _p[7] = 0;
    _p[8] = sigmaRad * sigmaRad;
  }

  /// A position for this peer that reached us through somebody else.
  ///
  /// [measured] is already in **our** frame: whoever forwarded it stated it in
  /// theirs, and the composition through our filter for *them* has been done
  /// before this is called. See [RelayFrame] for why the relay re-expresses
  /// rather than passing the original packet along.
  ///
  /// Gated on innovation, which a rendezvous deliberately is not, and the
  /// difference is who is asserting it. A rendezvous is a person saying "we are
  /// standing together", and a filter that argues with that is a filter the user
  /// cannot correct. This is a second-hand estimate carrying at least two other
  /// people's drift, and a confident filter has every right to refuse it — a
  /// relayed fix that would teleport a friend across a venue is far more likely
  /// to be a stale composition than a discovery.
  ///
  /// Returns whether the update was applied, so the caller can count refusals
  /// rather than silently doing nothing.
  ///
  /// Note it can anchor a filter that nothing else has: a friend nobody here has
  /// ever stood beside has no other way to appear at all, and refusing to place
  /// them until they walk over is refusing the one thing the relay is for. The
  /// gate only has an opinion once there is a belief to contradict.
  bool updateRelayedPosition(
    Micros t,
    Vec2 measured, {
    required double sigmaM,
    double? gateSigmas,
  }) {
    if (!measured.x.isFinite || !measured.y.isFinite) return false;
    if (!sigmaM.isFinite || sigmaM <= 0) return false;

    if (_anchored) {
      final gate = gateSigmas ?? config.bleGateSigmas;
      final spread = math.sqrt(
        positionSigmaM * positionSigmaM + sigmaM * sigmaM,
      );
      final innovation = (measured - Vec2(_dx, _dy)).norm;
      if (innovation > gate * spread) return false;
    }

    _updatePosition(measured, sigmaM);
    _anchored = true;
    _lastUpdate = FusionUpdate.relayed;
    _relayUpdates++;
    return true;
  }

  int _relayUpdates = 0;

  /// Positions accepted from a relay.
  int get relayUpdates => _relayUpdates;

  /// Re-expresses everything this filter holds in a local frame that has just
  /// rotated by [delta] radians.
  ///
  /// Nothing has moved. This is a change of coordinates, forced by the fact that
  /// aligning with *one* friend redefines this phone's local north — and that
  /// north is the frame in which every other friend's relative vector and frame
  /// offset are expressed. Skip it and every other friend's dot swings by the
  /// angle the alignment gesture turned through, which is a rotation no
  /// closed-loop test in this project can see. See the mirrored-frame entry in
  /// the project notes for what that class of bug costs.
  ///
  /// [delta] is how far local north itself turned, **clockwise**, in the frame
  /// it is leaving. Every bearing measured in that frame therefore drops by
  /// `delta`, which is the single fact the rest of this follows from: the
  /// relative vector rotates by `-delta`, and the frame offset — subtracted to
  /// turn a bearing of the peer's into one of ours — grows by `+delta` so that
  /// the same physical direction still comes out of the subtraction.
  ///
  /// The covariance goes through the full similarity transform `R P R^T` rather
  /// than being reset: the belief is exactly as good as it was a moment ago, and
  /// discarding correlations that are still true would throw away the loop
  /// closure that earned them. The rotation block is
  /// `[[c, -s, 0], [s, c, 0], [0, 0, 1]]` — the third coordinate is an angle,
  /// which shifts rather than rotates, so its own variance is unchanged while
  /// its correlations with position rotate with position.
  void rotateFrameOffset(double delta) {
    if (delta == 0) return;
    final c = math.cos(delta);
    final s = math.sin(delta);

    final dx = _dx * c - _dy * s;
    final dy = _dx * s + _dy * c;
    _dx = dx;
    _dy = dy;
    _theta = wrapPi(_theta + delta);

    // R P R^T, written out. Read the old matrix before writing any of it back:
    // every entry below is a function of several of the others.
    final p00 = _p[0], p01 = _p[1], p02 = _p[2];
    final p11 = _p[4], p12 = _p[5];
    final p22 = _p[8];

    _p[0] = c * c * p00 - 2 * c * s * p01 + s * s * p11;
    _p[1] = _p[3] = (p00 - p11) * c * s + p01 * (c * c - s * s);
    _p[4] = s * s * p00 + 2 * c * s * p01 + c * c * p11;
    _p[2] = _p[6] = c * p02 - s * p12;
    _p[5] = _p[7] = s * p02 + c * p12;
    _p[8] = p22;
  }

  /// Innovation covariance `h P h^T + r` for a measurement row that has not been
  /// applied yet.
  ///
  /// Duplicates three multiplies from [_scalarUpdate] rather than restructuring
  /// it to hand the value back, because the two callers want different things:
  /// the update wants the gain, a gate wants only to decide whether to call the
  /// update at all.
  double _innovationCovariance(double h0, double h1, double h2, double r) {
    final ph0 = _p[0] * h0 + _p[1] * h1 + _p[2] * h2;
    final ph1 = _p[3] * h0 + _p[4] * h1 + _p[5] * h2;
    final ph2 = _p[6] * h0 + _p[7] * h1 + _p[8] * h2;
    return h0 * ph0 + h1 * ph1 + h2 * ph2 + r;
  }

  /// One scalar Kalman update with measurement row `h` and noise `r`.
  void _scalarUpdate(double h0, double h1, double h2, double innovation, double r) {
    // ph = P * h^T. P is symmetric, so this is also (h * P)^T, which is what the
    // covariance update below needs — computing it once is the only reason the
    // symmetry is worth relying on here.
    final ph0 = _p[0] * h0 + _p[1] * h1 + _p[2] * h2;
    final ph1 = _p[3] * h0 + _p[4] * h1 + _p[5] * h2;
    final ph2 = _p[6] * h0 + _p[7] * h1 + _p[8] * h2;

    final s = h0 * ph0 + h1 * ph1 + h2 * ph2 + r;
    if (!s.isFinite || s <= 0) return;

    final k0 = ph0 / s;
    final k1 = ph1 / s;
    final k2 = ph2 / s;

    _dx += k0 * innovation;
    _dy += k1 * innovation;
    _theta = wrapPi(_theta + k2 * innovation);

    // P <- (I - K H) P, written out as P[i][j] -= K[i] * (H P)[j]. Symmetric by
    // construction, since K[i] = ph[i]/S makes the subtracted term ph[i]*ph[j]/S.
    final ph = [ph0, ph1, ph2];
    final k = [k0, k1, k2];
    for (var i = 0; i < 3; i++) {
      for (var j = 0; j < 3; j++) {
        _p[i * 3 + j] -= k[i] * ph[j];
      }
    }
    _symmetrize();
  }

  /// P <- F P F^T, for a general 3x3 [f] given row-major.
  void _covarianceTransform(List<double> f) {
    final fp = List<double>.filled(9, 0);
    for (var i = 0; i < 3; i++) {
      for (var j = 0; j < 3; j++) {
        var sum = 0.0;
        for (var k = 0; k < 3; k++) {
          sum += f[i * 3 + k] * _p[k * 3 + j];
        }
        fp[i * 3 + j] = sum;
      }
    }
    for (var i = 0; i < 3; i++) {
      for (var j = 0; j < 3; j++) {
        var sum = 0.0;
        for (var k = 0; k < 3; k++) {
          sum += fp[i * 3 + k] * f[j * 3 + k];
        }
        _p[i * 3 + j] = sum;
      }
    }
    _symmetrize();
  }

  /// Forces exact symmetry and a non-negative diagonal.
  ///
  /// Both halves drift apart by rounding over a long session, and once they do,
  /// the shortcut in [_scalarUpdate] that treats `P h^T` and `(h P)^T` as the
  /// same vector stops being true. Averaging the off-diagonals is the standard
  /// cheap fix and costs nothing at these rates.
  void _symmetrize() {
    for (var i = 0; i < 3; i++) {
      for (var j = i + 1; j < 3; j++) {
        final a = (_p[i * 3 + j] + _p[j * 3 + i]) * 0.5;
        _p[i * 3 + j] = a;
        _p[j * 3 + i] = a;
      }
      if (_p[i * 3 + i] < 0) _p[i * 3 + i] = 0;
    }
  }

  /// Larger eigenvalue of the 2x2 positional block.
  double _largestPositionEigenvalue() {
    final a = _p[0];
    final b = _p[1];
    final d = _p[4];
    final mean = (a + d) * 0.5;
    final diff = (a - d) * 0.5;
    final disc = math.sqrt(diff * diff + b * b);
    final lambda = mean + disc;
    return lambda.isFinite && lambda > 0 ? lambda : 0;
  }
}
