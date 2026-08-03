import 'dart:math' as math;

import 'fusion/relative_ekf.dart';
import 'gnss/global_locator.dart';
import 'model.dart';
import 'pdr/heading_tracker.dart';
import 'truth/gps_truth.dart';
import 'types.dart';

/// Immutable snapshot of everything the UI and the logger need to know.
///
/// Produced on demand from the engine's internal state. Nothing here is
/// computed from a clock: [now] is the timestamp of the last event processed, so
/// a replayed log yields byte-identical snapshots to the live session.
class EngineState {
  /// Engine time — the timestamp of the most recent event, not wall clock.
  final Micros now;

  final bool sessionActive;
  final Micros? sessionStart;

  /// True once the outdoor calibration walk has fixed the shared origin, the
  /// common heading reference and this user's step length.
  final bool calibrated;

  // --- Own dead-reckoned state ---------------------------------------------

  /// Our position in our own local frame, metres from the shared origin.
  final Vec2 selfPosition;

  /// One-sigma uncertainty on [selfPosition], metres. Grows with every step and
  /// is dominated by heading error once that exceeds a few degrees.
  final double selfPositionSigma;

  /// Our heading in our own local frame, radians.
  final double selfHeading;

  final double selfHeadingSigma;
  final int stepCount;

  /// Steps judged to have actually carried us somewhere. The gap between this
  /// and [stepCount] is footfalls that covered no ground.
  final int displacingSteps;

  final MotionState motionState;

  /// How strongly one horizontal axis dominated recent motion, in [0, 1], or
  /// null when there was not enough motion to fit one.
  ///
  /// Reported but **not** used to estimate position directly: on the 2026-08-01
  /// walk the axis it fits tracked travel far worse than the device heading did.
  /// What consumes it is [misalignmentOffset], which asks the narrower question
  /// of how far *off* the phone is and averages that over hundreds of steps.
  final double? travelCoherence;

  /// How far the phone is rotated from the direction of travel, radians, or null
  /// while unknown. Add to [selfHeading] to get the direction the user is
  /// actually walking.
  ///
  /// Reported whether or not it is being acted on, so a recording can be scored
  /// against it before it is trusted with anything. Covers the **full circle**
  /// since 2026-08-03, so a phone carried backwards reads near 180 rather than
  /// near zero — see [MisalignmentConfig.directional].
  final double? misalignmentOffset;

  /// Whether the travel axis currently has a *direction* and not merely a line.
  ///
  /// Worth its own row on the debug screen rather than being folded into
  /// confidence: while this is false the carry angle is not slowly converging,
  /// it is receiving nothing at all, and those two look identical from the
  /// outside. See [TravelDirectionConfig.resolveDirectionFromSkew].
  final bool travelDirectionResolved;

  /// Smoothed along-axis skew the direction was decided from, or null before any
  /// has accumulated. Negative once resolved; its size is the margin.
  final double? travelSkew;

  /// Agreement among the samples behind [misalignmentOffset], in [0, 1].
  final double misalignmentConfidence;

  /// Whether [misalignmentOffset] is actually steering displacement, as opposed
  /// to merely being measured. False whenever the correction is switched off or
  /// has not yet converged.
  final bool misalignmentActive;

  /// Whether the offset currently steering came from the single-step braking
  /// impulse rather than from the converged spectral estimate.
  ///
  /// Read alongside [misalignmentActive], not instead of it. Active-and-fast is
  /// a correction standing on as few as two footfalls — genuinely better than
  /// none, and not the same claim as a settled one. It is reported so that a
  /// replay can attribute a bearing error to the lane that produced it.
  final bool misalignmentFast;

  /// How many times the phone is judged to have been moved to a new carry.
  ///
  /// Worth surfacing on its own: a session full of these is a user fiddling with
  /// their phone, and position is correspondingly less trustworthy than the step
  /// count alone would suggest.
  final int carryChanges;

  /// Why the most recent magnetometer sample was accepted or rejected.
  ///
  /// The *reason* is the interesting signal, not the rate: `deviceMagnet` is
  /// something the user can act on by moving a watch or a magnetic case, while
  /// `badMagnitude` near a speaker is simply the venue.
  final MagGateResult magGate;

  // --- Peer ----------------------------------------------------------------

  final PeerState? peer;
  final Micros? peerLastSeen;

  // --- Relative estimate ----------------------------------------------------

  /// The answer the whole app exists to produce: where the peer is, in our
  /// frame, in metres. Null until something has anything to say.
  ///
  /// Comes from [globalRelative] whenever that exists and from the relative
  /// filter otherwise — see [Engine.snapshot]. Every consumer wants whichever is
  /// better and none of them should have to ask which, so the choice is made
  /// once, here, and [tier] names the winner.
  final Vec2? relativePosition;

  /// One-sigma uncertainty on [relativePosition], metres. Drives the size of the
  /// uncertainty cone the UI draws.
  final double relativeSigmaM;

  /// Estimated rotation between our local frame and the peer's, radians. Drifts
  /// apart over the night; corrected by UWB bearing fixes and by walking together.
  final double frameOffsetRad;

  final double frameOffsetSigmaRad;

  /// The relative filter's own answer, whether or not it is the one being shown.
  ///
  /// Reported separately so that the dead-reckoned solution stays visible while
  /// GNSS is carrying the display. The difference between this and
  /// [globalRelative] is drift, measured for free and without anyone having to
  /// walk anywhere — which is the number that says when the pair should sync up
  /// before they go back indoors.
  final Vec2? fusionRelativePosition;

  final double fusionRelativeSigmaM;

  /// The vector between the two phones as measured by their two GNSS receivers,
  /// or null whenever that is not available — which is most of the time indoors,
  /// and is not an error.
  ///
  /// When this is non-null it *is* [relativePosition], and [tier] reads
  /// [RangingTier.global].
  final GlobalRelative? globalRelative;

  /// Peer's altitude relative to ours, metres. Null unless both phones have a
  /// barometer — much of mid-range Android does not.
  final double? relativeAltitudeM;

  final RangingTier tier;

  // --- Link -----------------------------------------------------------------

  final LinkState linkState;
  final int? rssi;

  final DeviceCapabilities selfCapabilities;

  /// When the pair were last known to be in the same place, which is what bounds
  /// accumulated drift. Everything degrades from this moment, not from the door.
  final Micros? lastRendezvous;

  // --- Corrections the UI has to ask for ------------------------------------

  /// Whether the pair look like they are standing together right now, so the app
  /// should offer to reset drift.
  ///
  /// A *proposal*, never an action. The detector cannot be certain — it is
  /// reading RSSI, which is only ever trusted for "practically touching" — and a
  /// reset applied on a wrong guess declares the relative vector to be zero with
  /// a tight sigma and nothing downstream ever finds out. So the user confirms.
  final bool rendezvousProposed;

  /// How long the rendezvous conditions have held continuously, or null if some
  /// condition is currently false. Lets the UI fill a progress ring rather than
  /// having a button appear from nowhere.
  final Duration? rendezvousHeldFor;

  /// When the pair were last declared together without anyone tapping anything.
  ///
  /// Distinct from [lastRendezvous], which is set by either path. The UI wants
  /// to know which happened: a reset the user asked for needs no explanation,
  /// and one that arrived on its own does.
  final Micros? lastAutoTogether;

  // --- What the radio is saying ---------------------------------------------

  /// Distance implied by signal strength, metres, or null when the link is not
  /// saying anything usable — which is most of the time, and not a fault.
  final double? bleRangeM;

  /// One-sigma on [bleRangeM], metres. Grows with the range itself, so a large
  /// value next to a large range is the model working rather than failing.
  final double? bleRangeSigmaM;

  /// Windowed median signal strength, dBm. Diagnostic: the raw [rssi] above
  /// jumps around far too much to read anything off.
  final double? bleRssiSmoothed;

  /// Spread across the smoothing window, dB. The number that decides whether
  /// [bleRangeM] exists at all.
  final double? bleRssiSpreadDb;

  /// Whether a walk-together window is currently open.
  final bool walkingTogether;

  /// Whether the pair have established a shared north by aligning their phones.
  ///
  /// Until they have, there is no common frame and the direction to the peer is
  /// not merely uncertain but undefined, so the UI asks for the gesture rather
  /// than drawing an arrow it cannot justify.
  final bool aligned;

  /// Which measurement last corrected the relative filter, or null if none ever
  /// has. Surfaced so a sudden collapse of the uncertainty cone has a visible
  /// cause rather than looking like a glitch.
  final FusionUpdate? lastFusionUpdate;

  /// Whether uncertainty has grown past the point where the pair should be
  /// nudged to sync up. See [EngineConfig.syncNudgeSigmaM].
  final bool syncNudge;

  // --- Truth track ----------------------------------------------------------

  /// Dead reckoning scored against GPS, or null when the session is not being
  /// walked under a sky. Purely a measurement: nothing in this class was
  /// computed with any help from it.
  final GpsComparison? gpsComparison;

  /// Sensor-clock time of the last GNSS fix.
  ///
  /// Surfaced on its own because comparing it against [now] is the one check
  /// that catches the failure that would silently ruin a whole night's data: a
  /// native adapter stamping fixes on the wall clock instead of the monotonic
  /// sensor clock. The two are both large numbers and both increase, so a
  /// mismatch is invisible in every other reading — but it puts the truth track
  /// days away from the walk it is supposed to be scoring.
  final Micros? lastGpsFixTime;

  /// When the peer's last GNSS fix arrived, on our clock.
  ///
  /// Read against [lastGpsFixTime] to tell the two ways the global tier fails
  /// apart: our own receiver having nothing to say, versus the peer's fixes not
  /// reaching us. Those look identical from the tier alone and need entirely
  /// different fixes.
  final Micros? lastPeerGpsFixTime;

  final EngineStats stats;

  const EngineState({
    required this.now,
    required this.selfCapabilities,
    this.sessionActive = false,
    this.sessionStart,
    this.calibrated = false,
    this.selfPosition = Vec2.zero,
    this.selfPositionSigma = 0,
    this.selfHeading = 0,
    this.selfHeadingSigma = double.infinity,
    this.stepCount = 0,
    this.displacingSteps = 0,
    this.motionState = MotionState.unknown,
    this.travelCoherence,
    this.travelDirectionResolved = false,
    this.travelSkew,
    this.misalignmentOffset,
    this.misalignmentConfidence = 0,
    this.misalignmentActive = false,
    this.misalignmentFast = false,
    this.carryChanges = 0,
    this.magGate = MagGateResult.noAttitude,
    this.peer,
    this.peerLastSeen,
    this.relativePosition,
    this.relativeSigmaM = double.infinity,
    this.fusionRelativePosition,
    this.fusionRelativeSigmaM = double.infinity,
    this.globalRelative,
    this.frameOffsetRad = 0,
    this.frameOffsetSigmaRad = double.infinity,
    this.relativeAltitudeM,
    this.tier = RangingTier.lost,
    this.linkState = LinkState.idle,
    this.rssi,
    this.lastRendezvous,
    this.rendezvousProposed = false,
    this.rendezvousHeldFor,
    this.lastAutoTogether,
    this.bleRangeM,
    this.bleRangeSigmaM,
    this.bleRssiSmoothed,
    this.bleRssiSpreadDb,
    this.walkingTogether = false,
    this.aligned = false,
    this.lastFusionUpdate,
    this.syncNudge = false,
    this.gpsComparison,
    this.lastGpsFixTime,
    this.lastPeerGpsFixTime,
    this.stats = const EngineStats(),
  });

  /// Whether the vector on screen is being measured from satellites rather than
  /// accumulated from footsteps.
  bool get globalActive => globalRelative != null;

  /// How far the dead-reckoned answer has wandered from the measured one,
  /// metres, or null while only one of the two exists.
  ///
  /// The honest read on accumulated drift, available only outdoors — which is
  /// where to take it, since it is the same drift that will be carried back in.
  double? get fusionDriftM {
    final measured = globalRelative?.vectorLocal;
    final dead = fusionRelativePosition;
    if (measured == null || dead == null) return null;
    return (dead - measured).norm;
  }

  /// How far the last GNSS fix sits from engine time. Should be a second or two.
  ///
  /// Anything larger means the fix timestamps are not on the sensor clock, and
  /// every comparison against them is meaningless — see [lastGpsFixTime].
  Duration? get gpsClockSkew => lastGpsFixTime == null
      ? null
      : Duration(microseconds: now - lastGpsFixTime!);

  /// Straight-line distance to the peer in metres, or null if unknown.
  double? get distanceM => relativePosition?.norm;

  /// Bearing to the peer, radians clockwise from our local frame's "north".
  ///
  /// Turning this into an on-screen arrow additionally needs the user's own
  /// absolute heading, which is exactly what a club corrupts — so the UI must
  /// gate the arrow on [headingConfident] rather than always drawing it.
  double? get bearingRad => relativePosition?.bearing;

  /// Half-angle of the uncertainty cone to draw, radians.
  ///
  /// Widens as positional uncertainty grows relative to distance: being 8 m off
  /// at 50 m is a narrow cone, the same error at 10 m is nearly meaningless.
  double get uncertaintyConeRad {
    final d = distanceM;
    if (d == null || !relativeSigmaM.isFinite) return math.pi;
    if (d <= 0.5) return math.pi;
    return math.min(math.pi, math.atan2(relativeSigmaM, d));
  }

  /// Whether our own heading is trustworthy enough to draw a directional arrow.
  /// When false the UI asks the user to walk a few steps instead of pointing
  /// confidently in a direction it cannot actually justify.
  bool get headingConfident => selfHeadingSigma.isFinite && selfHeadingSigma < 0.6;

  /// How long since the peer's last packet.
  Duration? get peerAge => peerLastSeen == null
      ? null
      : Duration(microseconds: now - peerLastSeen!);

  /// How long since drift was last reset by being in the same place.
  Duration? get timeSinceRendezvous => lastRendezvous == null
      ? null
      : Duration(microseconds: now - lastRendezvous!);

  EngineState copyWith({
    Micros? now,
    bool? sessionActive,
    Micros? sessionStart,
    bool? calibrated,
    Vec2? selfPosition,
    double? selfPositionSigma,
    double? selfHeading,
    double? selfHeadingSigma,
    int? stepCount,
    int? displacingSteps,
    MotionState? motionState,
    double? travelCoherence,
    bool? travelDirectionResolved,
    double? travelSkew,
    double? misalignmentOffset,
    double? misalignmentConfidence,
    bool? misalignmentActive,
    bool? misalignmentFast,
    int? carryChanges,
    MagGateResult? magGate,
    PeerState? peer,
    Micros? peerLastSeen,
    Vec2? relativePosition,
    double? relativeSigmaM,
    Vec2? fusionRelativePosition,
    double? fusionRelativeSigmaM,
    GlobalRelative? globalRelative,
    double? frameOffsetRad,
    double? frameOffsetSigmaRad,
    double? relativeAltitudeM,
    RangingTier? tier,
    LinkState? linkState,
    int? rssi,
    DeviceCapabilities? selfCapabilities,
    Micros? lastRendezvous,
    bool? rendezvousProposed,
    Duration? rendezvousHeldFor,
    Micros? lastAutoTogether,
    double? bleRangeM,
    double? bleRangeSigmaM,
    double? bleRssiSmoothed,
    double? bleRssiSpreadDb,
    bool? walkingTogether,
    bool? aligned,
    FusionUpdate? lastFusionUpdate,
    bool? syncNudge,
    GpsComparison? gpsComparison,
    Micros? lastGpsFixTime,
    Micros? lastPeerGpsFixTime,
    EngineStats? stats,
  }) =>
      EngineState(
        now: now ?? this.now,
        sessionActive: sessionActive ?? this.sessionActive,
        sessionStart: sessionStart ?? this.sessionStart,
        calibrated: calibrated ?? this.calibrated,
        selfPosition: selfPosition ?? this.selfPosition,
        selfPositionSigma: selfPositionSigma ?? this.selfPositionSigma,
        selfHeading: selfHeading ?? this.selfHeading,
        selfHeadingSigma: selfHeadingSigma ?? this.selfHeadingSigma,
        stepCount: stepCount ?? this.stepCount,
        displacingSteps: displacingSteps ?? this.displacingSteps,
        motionState: motionState ?? this.motionState,
        travelCoherence: travelCoherence ?? this.travelCoherence,
        travelDirectionResolved:
            travelDirectionResolved ?? this.travelDirectionResolved,
        travelSkew: travelSkew ?? this.travelSkew,
        misalignmentOffset: misalignmentOffset ?? this.misalignmentOffset,
        misalignmentConfidence:
            misalignmentConfidence ?? this.misalignmentConfidence,
        misalignmentActive: misalignmentActive ?? this.misalignmentActive,
        misalignmentFast: misalignmentFast ?? this.misalignmentFast,
        carryChanges: carryChanges ?? this.carryChanges,
        magGate: magGate ?? this.magGate,
        peer: peer ?? this.peer,
        peerLastSeen: peerLastSeen ?? this.peerLastSeen,
        relativePosition: relativePosition ?? this.relativePosition,
        relativeSigmaM: relativeSigmaM ?? this.relativeSigmaM,
        fusionRelativePosition:
            fusionRelativePosition ?? this.fusionRelativePosition,
        fusionRelativeSigmaM: fusionRelativeSigmaM ?? this.fusionRelativeSigmaM,
        globalRelative: globalRelative ?? this.globalRelative,
        frameOffsetRad: frameOffsetRad ?? this.frameOffsetRad,
        frameOffsetSigmaRad: frameOffsetSigmaRad ?? this.frameOffsetSigmaRad,
        relativeAltitudeM: relativeAltitudeM ?? this.relativeAltitudeM,
        tier: tier ?? this.tier,
        linkState: linkState ?? this.linkState,
        rssi: rssi ?? this.rssi,
        selfCapabilities: selfCapabilities ?? this.selfCapabilities,
        lastRendezvous: lastRendezvous ?? this.lastRendezvous,
        rendezvousProposed: rendezvousProposed ?? this.rendezvousProposed,
        rendezvousHeldFor: rendezvousHeldFor ?? this.rendezvousHeldFor,
        lastAutoTogether: lastAutoTogether ?? this.lastAutoTogether,
        bleRangeM: bleRangeM ?? this.bleRangeM,
        bleRangeSigmaM: bleRangeSigmaM ?? this.bleRangeSigmaM,
        bleRssiSmoothed: bleRssiSmoothed ?? this.bleRssiSmoothed,
        bleRssiSpreadDb: bleRssiSpreadDb ?? this.bleRssiSpreadDb,
        walkingTogether: walkingTogether ?? this.walkingTogether,
        aligned: aligned ?? this.aligned,
        lastFusionUpdate: lastFusionUpdate ?? this.lastFusionUpdate,
        syncNudge: syncNudge ?? this.syncNudge,
        gpsComparison: gpsComparison ?? this.gpsComparison,
        lastGpsFixTime: lastGpsFixTime ?? this.lastGpsFixTime,
        lastPeerGpsFixTime: lastPeerGpsFixTime ?? this.lastPeerGpsFixTime,
        stats: stats ?? this.stats,
      );

  @override
  String toString() {
    final d = distanceM;
    return 'EngineState(t=${(now / kMicrosPerSecond).toStringAsFixed(1)}s, '
        'tier=${tier.name}, '
        'dist=${d == null ? "?" : "${d.toStringAsFixed(1)}m"}, '
        'sigma=${relativeSigmaM.isFinite ? "${relativeSigmaM.toStringAsFixed(1)}m" : "inf"}, '
        'steps=$stepCount, motion=${motionState.name})';
  }
}

/// Counters for diagnostics and for asserting log integrity in tests.
class EngineStats {
  final int imuSamples;
  final int magSamples;
  final int baroSamples;
  final int attitudeSamples;
  final int gpsSamples;

  /// GNSS fixes received from the peer over the link.
  ///
  /// Zero against a healthy [gpsSamples] is the diagnosis for a global tier that
  /// never engages: this phone can see satellites and the other end either
  /// cannot or is not sending. Nothing else distinguishes the two.
  final int peerGpsFixes;

  final int peerPackets;
  final int uwbFixes;

  /// Magnetometer samples that passed the anomaly gate. The ratio against
  /// [magSamples] is a direct read on how magnetically hostile a venue is, and
  /// is worth surfacing on the debug screen.
  final int magSamplesAccepted;

  /// Events arriving with a timestamp earlier than one already processed.
  /// A handful across sensor types is normal; a flood means the native adapter
  /// is timestamping with arrival time instead of the hardware clock.
  final int outOfOrderEvents;

  /// Longest interval between two consecutive IMU samples on the sensor clock,
  /// microseconds. Zero until at least two have arrived.
  ///
  /// The counter that would have caught the silent failure in
  /// `logs/2026-08-02_020115_*.olog`: one sample, then **35.1 seconds of
  /// nothing**, then flawless 8 ms delivery for the remaining two minutes. The
  /// only trace it left anywhere was an average rate of 89.7 Hz instead of 125,
  /// which reads as "running a bit slow" rather than "the first half-minute is
  /// missing". Fifteen of sixteen sessions that night had a maximum gap of 8 ms,
  /// exactly one sample period, so a real stall stands out by three orders of
  /// magnitude.
  ///
  /// Kept here rather than in the live session so that replay sees it too: a
  /// `.olog` recorded through a stall carries the hole, and any number computed
  /// from it is missing that stretch of walking.
  final Micros largestImuGap;

  /// Times the relative estimate was reset by the pair being in the same place.
  ///
  /// The headline number for the whole design, because drift is bounded by time
  /// since the last one of these rather than time since the door. A session with
  /// zero is a session where the estimate has been running open-loop all night.
  final int rendezvousResets;

  /// Walk-together windows that actually produced a frame-offset fix. Windows
  /// refused for covering too little ground are not counted, which is the point:
  /// this is corrections applied, not buttons pressed.
  final int walkTogetherFixes;

  /// Signal-strength readings the filter actually accepted.
  ///
  /// Worth reading against the session length rather than in isolation. A
  /// session with thousands is one where the radio has been steering the
  /// estimate; one with a handful means the gates were doing their job and the
  /// answer came from dead reckoning, which is the expected case for a pair who
  /// spent the night far apart.
  final int bleRangeUpdates;

  /// Resets applied because the pair were detected together, with no tap.
  ///
  /// A subset of [rendezvousResets]. The difference between the two is how often
  /// the user had to think about it.
  final int autoTogetherResets;

  /// Peer packets that could not be turned into a hop of the peer's path,
  /// because time went backwards or the peer restarted its dead reckoning.
  ///
  /// Each one is a stretch of the peer's motion the filter never saw, so the
  /// relative estimate is worse than its covariance believes. A handful over a
  /// night is reconnection noise; a steady stream means the two phones disagree
  /// about the peer's clock.
  final int peerDiscontinuities;

  const EngineStats({
    this.imuSamples = 0,
    this.magSamples = 0,
    this.baroSamples = 0,
    this.attitudeSamples = 0,
    this.gpsSamples = 0,
    this.peerGpsFixes = 0,
    this.peerPackets = 0,
    this.uwbFixes = 0,
    this.magSamplesAccepted = 0,
    this.outOfOrderEvents = 0,
    this.largestImuGap = 0,
    this.rendezvousResets = 0,
    this.walkTogetherFixes = 0,
    this.bleRangeUpdates = 0,
    this.autoTogetherResets = 0,
    this.peerDiscontinuities = 0,
  });

  int get totalEvents =>
      imuSamples + magSamples + baroSamples + attitudeSamples + gpsSamples + peerPackets + uwbFixes;

  /// Fraction of magnetometer samples the anomaly gate trusted, or null if none
  /// have been seen yet.
  double? get magAcceptRate => magSamples == 0 ? null : magSamplesAccepted / magSamples;

  Map<String, dynamic> toJson() => {
        'imu': imuSamples,
        'mag': magSamples,
        'magOk': magSamplesAccepted,
        'baro': baroSamples,
        'att': attitudeSamples,
        'gps': gpsSamples,
        'peerGps': peerGpsFixes,
        'peer': peerPackets,
        'uwb': uwbFixes,
        'ooo': outOfOrderEvents,
        'imuGapUs': largestImuGap,
        'rdv': rendezvousResets,
        'walkTogether': walkTogetherFixes,
        'peerGaps': peerDiscontinuities,
        'bleRange': bleRangeUpdates,
        'autoTogether': autoTogetherResets,
      };

  @override
  String toString() => 'EngineStats(${toJson()})';
}
