// The estimator fields below are deliberately mutable even though Phase 0 never
// writes some of them: the PDR pipeline (Phase 1) and the relative EKF (Phase 3)
// assign to them from the marked extension points. Making them final now would
// only have to be undone.
// ignore_for_file: prefer_final_fields

import 'dart:math' as math;

import 'engine_config.dart';
import 'engine_state.dart';
import 'events.dart';
import 'fusion/ble_range.dart';
import 'fusion/relative_ekf.dart';
import 'fusion/rendezvous.dart';
import 'fusion/source_selection.dart';
import 'gnss/global_locator.dart';
import 'model.dart';
import 'pdr/heading_tracker.dart';
import 'pdr/pdr_engine.dart';
import 'relay.dart';
import 'peer_track.dart';
import 'truth/gps_truth.dart';
import 'types.dart';

/// The estimation core.
///
/// Deliberately free of I/O, timers and clocks. Feed it [Event]s in timestamp
/// order and it produces an [EngineState]; feed it the same events again and it
/// produces exactly the same state. That property is what lets a night recorded
/// in a real venue be replayed on a laptop in milliseconds, and is why tuning the
/// dead-reckoning pipeline is a five-second loop instead of a redeploy.
///
/// Phase 0 establishes the plumbing: event routing, session lifecycle, link and
/// tier state, and diagnostics. The estimation stages slot into the marked
/// extension points:
///   - Phase 1 attaches the PDR pipeline at [_onImu] / [_onAttitude] / [_onMag].
///   - Phase 3 attaches the relative EKF at [_onPeerPacket] / [_onUwb] and to the
///     rendezvous handling in [_onUserAction].
///
/// ## What lives here and what lives in a track
///
/// There is one of this phone and up to ten friends, and the split follows that
/// exactly. The sensors, the PDR chain, the session and this phone's own
/// trajectory are here, because there is one body carrying one phone. Everything
/// that is a *relationship* — the filter, the anchor, the link, the radio
/// calibration — belongs to a [PeerTrack], one per friend, because none of it
/// transfers between them. See [PeerTrack] for the argument.
class Engine implements SelfView {
  @override
  final EngineConfig config;
  final DeviceCapabilities selfCapabilities;

  /// Dead reckoning for this phone. Owns step detection, motion classification,
  /// heading and step length.
  @override
  late final PdrEngine pdr;

  /// The parallel truth track, when the session is being walked under a sky.
  ///
  /// Deliberately a *sink*. It observes the estimate and never corrects it, so a
  /// log recorded outdoors with GPS running produces the identical trajectory it
  /// would have produced indoors with none. Anything else and the reference
  /// would be scoring a run it had itself steered.
  late final GpsTruth gpsTruth;

  Engine({
    EngineConfig? config,
    required this.selfCapabilities,
  }) : config = config ?? const EngineConfig() {
    pdr = PdrEngine(
      config: this.config.pdr,
      expectedFieldUt: this.config.expectedFieldMagnitudeUt,
      fieldToleranceUt: this.config.fieldMagnitudeToleranceUt,
      fieldStabilityWindow: this.config.fieldStabilityWindow,
    );
    gpsTruth = GpsTruth(
      maxAccuracyM: this.config.gpsMaxAccuracyM,
      windowSpan: this.config.gpsFitWindow,
    );
    // The solo track exists from the start rather than on first contact, so
    // that a session which never joins a group has exactly the shape it always
    // had: one filter, one link, one set of numbers, and no null to handle
    // before the first packet arrives. A group session simply adds tracks
    // beside it.
    _track(PeerId.solo);
  }

  // --- Friends --------------------------------------------------------------

  /// One track per friend, created the first time an event names them.
  ///
  /// Lazily rather than from a roster, and that is deliberate: the engine has no
  /// idea who is in a group and must not need one. It learns of a friend by
  /// being handed an event about them, which is the same way it learns of
  /// anything else, and which keeps a replayed log the sole authority on what
  /// happened.
  final Map<PeerId, PeerTrack> _tracks = {};

  /// Whose numbers the flat fields of [EngineState] describe.
  ///
  /// The screen draws every friend, but the tier, the arrow and the distance at
  /// the top of it are about *one* of them — whoever the user is currently
  /// looking for. Defaults to the first friend heard from, which for a pairing
  /// that belongs to no group is the only one there will ever be.
  PeerId? _focus;

  /// Every friend this session has heard from, in the order they first appeared.
  Iterable<PeerId> get peerIds => _tracks.keys;

  /// The track the flat [EngineState] fields describe, or null before any
  /// friend has been heard from.
  /// Never null: the solo track is created in the constructor.
  PeerTrack get focused => _tracks[_focus]!;

  // --- The focused friend, for callers that only ever have one --------------
  //
  // Every one of these used to be a field on this class, and reads as one still.
  // A single-peer session — which is every pairing outside a group, and every
  // log recorded before groups existed — sees no difference at all.

  RelativeEkf get fusion => focused.fusion;
  RelativeEkf get stepsOnly => focused.stepsOnly;
  RendezvousDetector get rendezvous => focused.rendezvous;
  BleRangeEstimator get bleRange => focused.bleRange;
  GlobalLocator get global => focused.global;

  /// Whether *this* phone has ever had its north defined.
  ///
  /// A property of the phone, not of a relationship: the alignment gesture is
  /// aimed at one friend but it establishes the local frame every friend is
  /// measured in, so one alignment anywhere in the group aligns them all.
  bool get isAligned => _tracks.values.any((t) => t.isAligned);

  double? get calibrationObservationDbm => focused.calibrationObservationDbm;
  Micros? get calibrationObservationTime => focused.calibrationObservationTime;

  /// The sequence number on the last packet from [id], for the relay.
  int? sequenceFor(PeerId id) => _tracks[id]?.lastSequence;

  /// Points the flat fields of [EngineState] at [id].
  ///
  /// A pure change of viewpoint — no filter is touched, nothing is recomputed,
  /// and taking a snapshot before and after differs only in which relationship
  /// is being described.
  void focusOn(PeerId id) {
    _track(id);
    _focus = id;
  }

  /// The track for [id], created on first sight.
  PeerTrack _track(PeerId id) {
    final existing = _tracks[id];
    if (existing != null) return existing;
    final track = PeerTrack(id: id, self: this);
    _tracks[id] = track;
    _focus ??= id;
    return track;
  }

  // --- What a track may read of this phone ----------------------------------

  @override
  Vec2 get selfPosition => _selfPosition;
  @override
  double get selfHeading => _selfHeading;
  @override
  double get selfHeadingSigma => _selfHeadingSigma;
  @override
  MotionState get motionState => _motionState;

  // --- Time -----------------------------------------------------------------

  Micros _now = 0;
  bool _sawFirstEvent = false;

  // --- Session --------------------------------------------------------------

  bool _sessionActive = false;
  Micros? _sessionStart;
  bool _calibrated = false;

  // --- Latest samples -------------------------------------------------------

  ImuEvent? _lastImu;
  MagEvent? _lastMag;
  BaroEvent? _lastBaro;
  AttitudeEvent? _lastAttitude;
  GpsEvent? _lastGps;

  // --- Own dead-reckoned state (populated in Phase 1) -----------------------

  Vec2 _selfPosition = Vec2.zero;
  double _selfHeading = 0;
  double _selfHeadingSigma = double.infinity;
  int _stepCount = 0;
  MotionState _motionState = MotionState.unknown;

  // --- Diagnostics ----------------------------------------------------------

  int _imuSamples = 0;
  int _magSamples = 0;
  int _magAccepted = 0;
  int _baroSamples = 0;
  int _attitudeSamples = 0;
  int _gpsSamples = 0;
  int _outOfOrder = 0;
  Micros _largestImuGap = 0;

  /// Current engine time: the timestamp of the last event processed.
  @override
  Micros get now => _now;

  bool get sessionActive => _sessionActive;

  /// Feeds one event. Events should arrive in timestamp order; out-of-order
  /// arrivals are counted and processed without advancing engine time rather
  /// than throwing, since different sensor types genuinely interleave slightly.
  void handle(Event event) {
    if (!_sawFirstEvent) {
      _sawFirstEvent = true;
      _now = event.t;
    } else if (event.t < _now) {
      _outOfOrder++;
    } else {
      _now = event.t;
    }

    // The two phones' yaw origins wander apart whether or not anything is
    // happening, so the frame offset's uncertainty has to grow with the clock
    // rather than with events. Charged here, once, before any handler can use a
    // covariance that has not been brought up to date.
    // Every track, not only the one this event names: Carol's frame drifts away
    // from mine at the same rate whether or not Carol is in radio contact, and
    // charging her filter only when she happens to be heard from would make her
    // look more certain the longer she was silent.
    for (final track in _tracks.values) {
      track.driftTo(_now);
    }

    // A peer-scoped event may be the first mention of a friend, so the track is
    // created here rather than inside each handler.
    if (event is PeerScoped) {
      _track((event as PeerScoped).peerId).driftTo(_now);
    }

    switch (event) {
      case ImuEvent():
        _onImu(event);
      case MagEvent():
        _onMag(event);
      case BaroEvent():
        _onBaro(event);
      case AttitudeEvent():
        _onAttitude(event);
      case GpsEvent():
        _onGps(event);
      case LinkEvent():
        _track(event.peerId).onLink(event);
      case PeerPacketEvent():
        _track(event.peerId).onPeerPacket(event);
      case PeerGpsEvent():
        _track(event.peerId).onPeerGps(event);
      case UwbEvent():
        _track(event.peerId).onUwb(event);
      case RelayedPeerEvent():
        _onRelayed(event);
      case UserActionEvent():
        _onUserAction(event);
    }
  }

  void handleAll(Iterable<Event> events) {
    for (final e in events) {
      handle(e);
    }
  }

  // --- Event handlers -------------------------------------------------------

  void _onImu(ImuEvent e) {
    // Measured before anything consumes the sample, so a stall is recorded even
    // when the step detector quietly discards the sample that ends it — which is
    // what it does: `StepDetector.update` treats any dt over a second as an
    // out-of-order timestamp and returns early without a trace.
    final previous = _lastImu;
    if (previous != null) {
      final gap = e.t - previous.t;
      if (gap > _largestImuGap) _largestImuGap = gap;
    }

    _imuSamples++;
    _lastImu = e;

    // Read before the step is taken, so the filter can be charged the *growth*
    // in our own uncertainty rather than only the per-step scatter. See below.
    final sigmaBefore = pdr.positionSigma;

    final displacement = pdr.handleImu(e);
    _stepCount = pdr.stepCount;
    _motionState = pdr.motionState;

    if (displacement != null) {
      _selfPosition = pdr.position;

      // We moved, so the vector to the peer changed by exactly minus that.
      //
      // Charged the *growth* in our own position uncertainty rather than the
      // step's own variance, because the two are not the same number: the step
      // carries per-step scatter, while `pdr.positionSigma` also carries the
      // systematic step-length scale error, which grows with net displacement
      // and is the larger of the two over any distance. Taking it as a growth is
      // also how the peer's side is handled, so both ends of the relative vector
      // are priced the same way.
      //
      // Floored at the step's own variance, never credited back. Walking back
      // toward the origin genuinely does shrink *absolute* position uncertainty
      // — a scaled trajectory closes — but the filter has accumulated a path,
      // not an endpoint, and there is no sound way to un-accumulate it. This is
      // conservative on the return leg and correct on the way out.
      final sigmaAfter = pdr.positionSigma;
      final growth = sigmaAfter * sigmaAfter - sigmaBefore * sigmaBefore;
      final variance = math.max(displacement.varianceM2, growth);
      // One step of mine moves me relative to every friend at once, so this
      // fans out. It is the only part of the estimator whose cost grows with
      // the size of the group, and at walking pace that is a handful of 3x3
      // updates a second.
      for (final track in _tracks.values) {
        track.predictSelf(displacement.delta, varianceM2: variance);
      }
    }

    final heading = pdr.heading;
    if (heading != null) {
      _selfHeading = heading;
      _selfHeadingSigma = pdr.headingSigma;
    }

    for (final track in _tracks.values) {
      track.updateRendezvousDetector();
    }
  }

  void _onMag(MagEvent e) {
    _magSamples++;
    _lastMag = e;

    // Rejection is the expected outcome near a dancefloor and is not an error
    // condition. The accept rate is a read on how magnetically hostile the venue
    // is, and therefore on how hard heading is having to run on gyro alone.
    if (pdr.handleMagnetometer(e) == MagGateResult.accepted) {
      _magAccepted++;
      _selfHeadingSigma = pdr.headingSigma;
    }
  }

  void _onBaro(BaroEvent e) {
    _baroSamples++;
    _lastBaro = e;
    pdr.handleBarometer(e);
    for (final track in _tracks.values) {
      track.updateRelativeAltitude();
    }
  }

  void _onAttitude(AttitudeEvent e) {
    _attitudeSamples++;
    _lastAttitude = e;
    pdr.handleAttitude(e);

    final heading = pdr.heading;
    if (heading != null) {
      _selfHeading = heading;
      _selfHeadingSigma = pdr.headingSigma;
    }
  }

  void _onGps(GpsEvent e) {
    _gpsSamples++;
    _lastGps = e;

    // Paired here, at the one moment the two are genuinely simultaneous. Doing
    // it later from a saved trajectory would mean interpolating to the fix time,
    // which puts an error of its own inside the measurement.
    //
    // Note what does *not* happen: none of `_selfPosition`, `_selfHeading` or
    // the PDR chain is touched. See [gpsTruth].
    gpsTruth.add(e, estimate: _selfPosition, estimateHeading: _selfHeading);

    // The same fix, to the other consumer. [GlobalLocator] keeps it as *our*
    // half of the global solution and uses the pairing with the estimate to fit
    // the rotation between our local frame and true north — which is what makes
    // a real-world bearing drawable on a screen whose north is arbitrary.
    //
    // Note what still does not happen: none of `_selfPosition`, `_selfHeading`
    // or the PDR chain is touched, and neither is the relative filter. Both
    // solutions are computed independently and one of them is chosen at
    // [snapshot]. See [global].
    // To every friend's locator: this is *our* half of the global solution, and
    // each track pairs it with that friend's own fixes independently.
    for (final track in _tracks.values) {
      track.global.addSelf(e, estimate: _selfPosition);
    }

    // There was once a Phase 4 path here in which the calibration walk fixed
    // the shared origin, solved the heading offset from course-over-ground and
    // calibrated step length. The walk is gone. The rule it was written to
    // protect outlives it and is the reason this stays a comment rather than
    // code: nothing GPS measures may reach the estimator, or the truth track
    // stops being independent of the estimate it scores.
  }

  /// A friend's position, forwarded by another member of the group.
  ///
  /// ## The composition, which is the whole of this method
  ///
  /// The relay stated the position in **its own** frame. We hold that frame —
  /// it is our filter for the relay — so placing the origin costs one
  /// composition:
  ///
  ///     origin_from_us = relay_from_us + rotate(origin_from_relay, theta_relay)
  ///
  /// Nothing here can be done without an anchored filter for the relay. A friend
  /// forwarded by somebody we ourselves cannot place is a vector in a frame we
  /// have no transform for, and the honest response is to drop it rather than to
  /// draw it somewhere: the failure of relaying a stranger's stranger is that
  /// the answer is arbitrary, not that it is noisy.
  ///
  /// The uncertainty adds in quadrature — our uncertainty about the relay, plus
  /// theirs about the origin, plus [RelayRouter.perHopSigmaM] for each frame
  /// transform that has been composed along the way. The last of those is an
  /// assumption and is marked as one where it is defined.
  void _onRelayed(RelayedPeerEvent e) {
    if (e.peerId == PeerId.solo) return;

    final via = _tracks[e.viaPeerId];
    if (via == null || !via.fusion.anchored) {
      _relayedUnplaceable++;
      return;
    }

    final relayFromUs = via.fusion.relativePosition;
    final originFromUs =
        relayFromUs + e.position.rotated(via.fusion.frameOffsetRad);

    final sigma = math.sqrt(
      via.fusion.positionSigmaM * via.fusion.positionSigmaM +
          e.sigmaM * e.sigmaM,
    );

    if (_track(e.peerId).applyRelayed(
      e.t,
      originFromUs,
      sigmaM: RelayRouter.inflatedSigma(sigma, e.hops),
      hops: e.hops,
      sequence: e.sequence,
      via: e.viaPeerId,
    )) {
      _relayedApplied++;
    } else {
      _relayedRefused++;
    }
  }

  /// Relayed positions we could not place, because we cannot place the person
  /// who forwarded them.
  int _relayedUnplaceable = 0;

  /// Relayed positions the filter refused as contradicting what it already
  /// believed. Counted apart from [_relayedUnplaceable] because they mean
  /// different things: one is a gap in the mesh, the other is a disagreement.
  int _relayedRefused = 0;
  int _relayedApplied = 0;

  int get relayedApplied => _relayedApplied;
  int get relayedRefused => _relayedRefused;
  int get relayedUnplaceable => _relayedUnplaceable;

  /// Something the user did. The corrections that assert a geometry are aimed
  /// at the friend the action names — standing next to Bob is not evidence
  /// about Carol — while the session actions are about the session.
  void _onUserAction(UserActionEvent e) {
    switch (e.action) {
      case UserAction.sessionStart:
        _sessionActive = true;
        _sessionStart = e.t;
      case UserAction.calibrationComplete:
        _calibrated = true;
      case UserAction.rendezvous:
        _track(e.peerId).applyRendezvous(e.t);
      case UserAction.walkTogetherStart:
        _track(e.peerId).beginWalkTogether();
      case UserAction.walkTogetherEnd:
        _track(e.peerId).endWalkTogether(e.t);
      case UserAction.align:
        _applyAlignment(e);
      case UserAction.sessionEnd:
        _sessionActive = false;
    }
  }

  /// Both phones adopt their current facing as local north.
  ///
  /// Aimed at one friend — it is that pair who are standing together pointing
  /// their phones the same way — but it is not a pairwise act, because what it
  /// changes is *this phone's* local north, and my north is the frame every
  /// other friend's estimate is expressed in.
  ///
  /// So it happens in two parts. The PDR chain adopts the new datum once, and
  /// the rotation it just turned through is handed to every other track as a
  /// change of coordinates — see [PeerTrack.rotateFrame] for why omitting that
  /// would swing every other friend's dot across the screen on no physical
  /// event at all. The friend being aligned *with* is the exception: their
  /// frame offset is not rotated but declared zero, which is the whole content
  /// of the gesture.
  ///
  /// Nothing happens at all if this phone had no attitude to align, because
  /// claiming the frames agree while one of them does not exist is how a
  /// confidently wrong arrow gets drawn.
  void _applyAlignment(UserActionEvent e) {
    final before = pdr.headingOffset;
    if (!pdr.alignHeading(e.t)) return;
    // How far north itself turned, clockwise. The *negative* of the change in
    // the heading offset, because that offset is where the reference frame's
    // north sits as seen from the local one — the two run in opposite
    // directions by construction. See [HeadingTracker.offset].
    final delta = wrapPi(before - pdr.headingOffset);

    final target = _track(e.peerId);
    for (final track in _tracks.values) {
      if (identical(track, target)) continue;
      track.rotateFrame(delta);
    }
    target.applyAlignment(e.t);
  }

  // --- Snapshot -------------------------------------------------------------

  /// Builds an immutable snapshot for the UI and the logger.
  ///
  /// This is where the sources meet, and the one place the choice between them
  /// is made. Distance and direction are chosen **separately**, each from
  /// whichever source currently states the smaller uncertainty, so a Bluetooth
  /// distance at touching range can be reported alongside a satellite bearing
  /// even though neither source could have produced that pair on its own. See
  /// [RelativeSolution].
  ///
  /// A pure query, and it has to stay one. Nothing here may latch, smooth or
  /// remember what it chose last time: the UI and the replay tool take snapshots
  /// at different rates, and any state kept across calls would make two engines
  /// fed identical events report different answers depending on how often they
  /// were asked. Hysteresis, if it is ever wanted, belongs in the UI.
  ///
  /// The dead-reckoned estimate carries on underneath untouched whatever gets
  /// selected, and is still reported in full through
  /// [EngineState.fusionRelativePosition] so a replay can score the sources
  /// against each other.
  EngineState snapshot() {
    final globalFix = global.solve(_now);
    return _snapshot(globalFix);
  }

  EngineState _snapshot(GlobalRelative? globalFix) {
    final solution = RelativeSolution.select(
      focused.rangeCandidates(globalFix),
      focused.bearingCandidates(globalFix),
    );
    return _stateFrom(globalFix, solution, focused.sourceViews(globalFix));
  }

  EngineState _stateFrom(
    GlobalRelative? globalFix,
    RelativeSolution solution,
    Map<EstimateSource, RelativeSolution> sourceViews,
  ) =>
      EngineState(
        now: _now,
        selfCapabilities: selfCapabilities,
        sessionActive: _sessionActive,
        sessionStart: _sessionStart,
        calibrated: _calibrated,
        selfPosition: _selfPosition,
        selfPositionSigma: pdr.positionSigma,
        selfHeading: _selfHeading,
        selfHeadingSigma: _selfHeadingSigma,
        stepCount: _stepCount,
        displacingSteps: pdr.displacingSteps,
        motionState: _motionState,
        travelCoherence: pdr.lastTravel?.coherence,
        travelDirectionResolved: pdr.travelDirectionResolved,
        travelSkew: pdr.travelSkew,
        misalignmentOffset: pdr.misalignmentOffset,
        misalignmentConfidence: pdr.misalignmentConfidence,
        misalignmentActive: pdr.misalignmentActive,
        misalignmentFast: pdr.misalignmentFast,
        carryChanges: pdr.carryChanges,
        magGate: pdr.lastMagGate,
        peer: focused.peer,
        peerLastSeen: focused.peerLastSeen,
        // Null until *both* halves have been chosen. A distance with no
        // direction is not a point, and placing it at an arbitrary bearing
        // would invent the one number the user acts on — the same argument that
        // kept this null before anything anchored the filter, which also still
        // holds. The distance survives on its own in [relativeRangeM].
        relativePosition: solution.vector,
        relativeSigmaM: solution.rangeSigmaM,
        relativeRangeM: solution.rangeM,
        relativeBearingRad: solution.bearingRad,
        relativeBearingSigmaRad: solution.bearingSigmaRad,
        rangeSource: solution.rangeSource,
        bearingSource: solution.bearingSource,
        sourceViews: sourceViews,
        // Kept alongside, never replaced. The dead-reckoned answer is what the
        // pair fall back *to* when the sky goes away, and the gap between the
        // two while both exist is the only free measurement of how far the
        // filter has drifted that does not need a walk to collect.
        fusionRelativePosition: fusion.anchored ? fusion.relativePosition : null,
        fusionRelativeSigmaM: fusion.positionSigmaM,
        globalRelative: globalFix,
        tier: focused.tierFor(solution),
        frameOffsetRad: fusion.frameOffsetRad,
        frameOffsetSigmaRad: fusion.frameOffsetSigmaRad,
        relativeAltitudeM: focused.relativeAltitudeM,
        linkState: focused.linkState,
        rssi: focused.rssi,
        lastRendezvous: focused.lastRendezvous,
        rendezvousProposed: rendezvous.proposed,
        lastAutoTogether: focused.lastAutoTogether,
        bleRangeM: focused.lastBleRange?.rangeM,
        bleRangeSigmaM: focused.lastBleRange?.sigmaM,
        bleRssiSmoothed: bleRange.smoothedRssiDbm,
        bleRssiSpreadDb: bleRange.spreadDb,
        rendezvousHeldFor: rendezvous.heldFor(_now),
        walkingTogether: focused.walkTogetherOpen,
        aligned: isAligned,
        lastFusionUpdate: fusion.lastUpdate,
        // Read off the *selected* distance, not the filter's own. The nudge asks
        // the pair to meet up because the answer on screen has gone vague, and
        // once a satellite fix is supplying that answer the filter's drift is no
        // longer what the screen is showing — telling them to walk to each other
        // to fix a number that is not being displayed is asking for a chore with
        // no payoff.
        syncNudge: solution.range != null &&
            solution.rangeSigmaM > config.syncNudgeSigmaM,
        // Cached behind the fix count, so this costs nothing on the snapshots
        // taken between fixes — which is nearly all of them.
        gpsComparison: gpsTruth.comparison,
        lastGpsFixTime: _lastGps?.t,
        lastPeerGpsFixTime: focused.lastPeerGps?.t,
        // Every friend, each solved from their own sources. The flat fields
        // above describe [focused]; this describes all of them, and the two
        // agree about that one by construction — they come from the same
        // selection over the same candidates.
        peers: {
          for (final track in _tracks.values) track.id: track.solve(),
        },
        stats: EngineStats(
          imuSamples: _imuSamples,
          magSamples: _magSamples,
          magSamplesAccepted: _magAccepted,
          baroSamples: _baroSamples,
          attitudeSamples: _attitudeSamples,
          gpsSamples: _gpsSamples,
          peerGpsFixes: focused.peerGpsFixes,
          peerPackets: focused.peerPackets,
          uwbFixes: focused.uwbFixes,
          outOfOrderEvents: _outOfOrder,
          largestImuGap: _largestImuGap,
          rendezvousResets: fusion.rendezvousCount,
          walkTogetherFixes: fusion.walkTogetherCount,
          bleRangeUpdates: focused.bleRangeUpdates,
          satelliteVetoes: focused.satelliteVetoes,
          autoTogetherResets: focused.autoTogetherResets,
          peerDiscontinuities: focused.peerDiscontinuities,
        ),
      );

  /// Most recent raw samples, for the debug screen.
  ImuEvent? get lastImu => _lastImu;
  MagEvent? get lastMag => _lastMag;
  @override
  BaroEvent? get lastBaro => _lastBaro;
  AttitudeEvent? get lastAttitude => _lastAttitude;
  GpsEvent? get lastGps => _lastGps;
}
