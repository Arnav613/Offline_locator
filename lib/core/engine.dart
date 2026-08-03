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
import 'gnss/global_locator.dart';
import 'model.dart';
import 'pdr/heading_tracker.dart';
import 'pdr/pdr_engine.dart';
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
class Engine {
  final EngineConfig config;
  final DeviceCapabilities selfCapabilities;

  /// Dead reckoning for this phone. Owns step detection, motion classification,
  /// heading and step length.
  late final PdrEngine pdr;

  /// The parallel truth track, when the session is being walked under a sky.
  ///
  /// Deliberately a *sink*. It observes the estimate and never corrects it, so a
  /// log recorded outdoors with GPS running produces the identical trajectory it
  /// would have produced indoors with none. Anything else and the reference
  /// would be scoring a run it had itself steered.
  late final GpsTruth gpsTruth;

  /// The other way of answering the same question: both phones' absolute
  /// coordinates, differenced.
  ///
  /// Runs in parallel with the dead-reckoned solution rather than inside it, and
  /// that separation is deliberate on both sides. The filter stays a pure
  /// function of steps and radio, so [gpsTruth] keeps scoring something GPS has
  /// never touched; and the global answer stays free of anything that
  /// accumulates, so it is worth falling back on in the first place. The choice
  /// between the two is made once, at [snapshot].
  late final GlobalLocator global;

  /// Where the peer is relative to us, and how far the two phones' frames have
  /// rotated apart. See [RelativeEkf] for why this is one filter over the
  /// relationship rather than two positions that get subtracted.
  late final RelativeEkf fusion;

  /// Watches for the pair being in the same place. Proposes; never applies.
  late final RendezvousDetector rendezvous;

  /// Turns the link's signal strength into a distance, when it is willing to.
  late final BleRangeEstimator bleRange;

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
    global = GlobalLocator(config: this.config.gnss);
    fusion = RelativeEkf(config: this.config.fusion);
    rendezvous = RendezvousDetector(
      rssiThreshold: this.config.rendezvousRssiThreshold,
      stillDuration: this.config.rendezvousStillDuration,
      reArmInterval: this.config.rendezvousReArmInterval,
    );
    bleRange = BleRangeEstimator(config: this.config.fusion.bleRange);
  }

  // --- Time -----------------------------------------------------------------

  Micros _now = 0;
  bool _sawFirstEvent = false;

  // --- Session --------------------------------------------------------------

  bool _sessionActive = false;
  Micros? _sessionStart;
  bool _calibrated = false;
  Micros? _lastRendezvous;

  /// When the shared frame was last defined. Null until the first alignment,
  /// which is also the point before which no arrow should be drawn at all.
  Micros? _lastAlignment;

  /// Whether the pair have ever agreed on a shared north.
  bool get isAligned => _lastAlignment != null;

  // --- Latest samples -------------------------------------------------------

  ImuEvent? _lastImu;
  MagEvent? _lastMag;
  BaroEvent? _lastBaro;
  AttitudeEvent? _lastAttitude;
  GpsEvent? _lastGps;
  PeerGpsEvent? _lastPeerGps;

  // --- Own dead-reckoned state (populated in Phase 1) -----------------------

  Vec2 _selfPosition = Vec2.zero;
  double _selfHeading = 0;
  double _selfHeadingSigma = double.infinity;
  int _stepCount = 0;
  MotionState _motionState = MotionState.unknown;

  // --- Peer and link --------------------------------------------------------

  PeerState? _peer;
  Micros? _peerLastSeen;
  LinkState _linkState = LinkState.idle;
  int? _rssi;
  Micros? _lastUwbFix;

  // --- Relative estimate ----------------------------------------------------

  double? _relativeAltitudeM;

  /// The last distance signal strength was willing to state, or null.
  BleRange? _lastBleRange;

  /// When the pair were last declared together without anyone tapping anything.
  Micros? _lastAutoTogether;

  int _autoTogetherCount = 0;
  int _bleRangeApplied = 0;

  /// The peer's last packet, kept so the *change* between packets can be taken.
  ///
  /// The filter is driven by the peer's displacement, never by its absolute
  /// position, because that position lives in a frame whose origin we have no
  /// access to. Only the difference between two of them is a physical quantity.
  PeerState? _previousPeer;

  /// Peer packets that could not be turned into a hop, because time went
  /// backwards or the peer had plainly restarted its own dead reckoning.
  int _peerDiscontinuities = 0;

  /// Whether a walk-together window is open, and the positions bracketing it:
  /// ours in our frame, the peer's in theirs.
  ///
  /// The two starts are latched together on the first packet to arrive after the
  /// window opens, never separately. Latching ours at the tap and the peer's
  /// half a second later would have the two displacement vectors spanning
  /// different intervals, and the angle between them — which is the entire
  /// measurement — would carry whatever the pair did in the gap.
  bool _walkTogetherOpen = false;
  Vec2? _walkTogetherSelfStart;
  Vec2? _walkTogetherPeerStart;
  bool _walkTogetherApplied = false;

  // --- Diagnostics ----------------------------------------------------------

  int _imuSamples = 0;
  int _magSamples = 0;
  int _magAccepted = 0;
  int _baroSamples = 0;
  int _attitudeSamples = 0;
  int _gpsSamples = 0;
  int _peerGpsFixes = 0;
  int _peerPackets = 0;
  int _uwbFixes = 0;
  int _outOfOrder = 0;
  Micros _largestImuGap = 0;

  /// Current engine time: the timestamp of the last event processed.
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
    fusion.driftTo(_now);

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
        _onLink(event);
      case PeerPacketEvent():
        _onPeerPacket(event);
      case PeerGpsEvent():
        _onPeerGps(event);
      case UwbEvent():
        _onUwb(event);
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
      fusion.predictSelf(
        displacement.delta,
        varianceM2: math.max(displacement.varianceM2, growth),
      );
    }

    final heading = pdr.heading;
    if (heading != null) {
      _selfHeading = heading;
      _selfHeadingSigma = pdr.headingSigma;
    }

    _updateRendezvousDetector();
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
    _updateRelativeAltitude();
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
    global.addSelf(e, estimate: _selfPosition);

    // Phase 4: during the calibration walk this fixes the shared origin, solves
    // the heading offset from course-over-ground, and calibrates step length.
    // That is a separate, opt-in path — it must not be folded in here, or the
    // truth track stops being independent of the estimate it scores.
  }

  /// A fix from the peer's receiver.
  ///
  /// Recorded as an event like everything else, so a night walked outdoors
  /// replays with the global tier engaging at exactly the moments it did on the
  /// phone. Nothing else in the engine reads it.
  void _onPeerGps(PeerGpsEvent e) {
    _peerGpsFixes++;
    _lastPeerGps = e;
    global.addPeer(e);
  }

  void _onLink(LinkEvent e) {
    _linkState = e.state;
    if (e.rssi != null) {
      _rssi = e.rssi;
      _onRssi(e.t, e.rssi!);
    }
    if (e.state == LinkState.disconnected) {
      _rssi = null;
      // A fresh connection is a fresh channel — possibly different frequencies,
      // certainly a different moment — and averaging across the gap would blend
      // two of them into a distance that describes neither.
      bleRange.reset();
      _lastBleRange = null;
    }
    _updateRendezvousDetector();
  }

  /// One signal-strength sample from the link.
  ///
  /// The estimator decides whether the sample says anything about distance at
  /// all; most of the time, in a moving pair, it does not, and this does
  /// nothing. When it does, the filter's own gates decide whether to believe it
  /// — see [RelativeEkf.updateBleRange], which carries the argument for why
  /// signal strength is allowed to pull the pair together far more readily than
  /// it is allowed to push them apart.
  void _onRssi(Micros t, int rssi) {
    if (!config.bleRangingEnabled) return;
    final r = bleRange.add(t, rssi);
    _lastBleRange = r;
    if (r == null) return;
    if (fusion.updateBleRange(r.t, r.rangeM,
        sigmaM: r.sigmaM, gateSigmas: config.fusion.bleGateSigmas)) {
      _bleRangeApplied++;
    }
  }

  void _onPeerPacket(PeerPacketEvent e) {
    _peerPackets++;
    final previous = _previousPeer;
    _peer = e.state;
    _peerLastSeen = e.t;
    _previousPeer = e.state;

    if (previous != null) {
      _applyPeerHop(previous, e.state);
    }

    _latchWalkTogetherStart();
    _updateRelativeAltitude();
    _updateRendezvousDetector();
  }

  /// Turns two consecutive peer packets into one hop of the peer's path and
  /// feeds it to the filter.
  ///
  /// The peer's *position* is never used as a position — it is expressed in a
  /// frame whose origin is on the other phone and means nothing here. Only the
  /// difference between two packets is physical, and even that has to survive
  /// the peer restarting its own dead reckoning underneath us.
  void _applyPeerHop(PeerState previous, PeerState current) {
    // Ordering comes off the sequence byte, never off the clock. The peer's
    // clock is 32 bits of milliseconds on the wire and wraps every 49.7 days of
    // uptime, so "later minus earlier" is not a subtraction that can be trusted
    // to have the right sign — see [PeerState.elapsedSince].
    final gap = current.sequenceGapSince(previous);
    if (gap == 0 || gap > 128) {
      // A duplicate, or a packet that arrived after one newer than it. There is
      // no hop to apply and applying one anyway would move the estimate on no
      // information at all.
      _peerDiscontinuities++;
      return;
    }

    final dt = current.elapsedSince(previous);
    if (dt <= 0) {
      _peerDiscontinuities++;
      return;
    }

    // A peer that has re-anchored its own origin reports a position that jumped
    // for reasons that have nothing to do with walking, and applying that jump
    // would be the single worst thing this function could do. The tell is its
    // uncertainty falling: `PdrEngine.setOrigin` zeroes the accumulated variance,
    // and nothing else makes a phone *more* sure of where it is.
    if (current.positionSigma < previous.positionSigma - 1.0) {
      _peerDiscontinuities++;
      return;
    }

    // The honest incremental noise is the growth in the peer's own sigma across
    // the hop, which is exactly what it accumulated walking it.
    final grown = current.positionSigma * current.positionSigma -
        previous.positionSigma * previous.positionSigma;
    final sigma = grown > 0 ? math.sqrt(grown) : 0.0;

    fusion.predictPeer(
      current.position - previous.position,
      sigmaM: sigma,
      dtSeconds: dt / kMicrosPerSecond,
    );
  }

  void _onUwb(UwbEvent e) {
    _uwbFixes++;
    _lastUwbFix = e.t;

    fusion.updateUwbRange(e.t, e.distanceM);

    // The radio reports azimuth in *our device frame*; the filter wants a
    // bearing in our local frame, so our own heading has to be added — and its
    // uncertainty has to be added with it. Skipping that would let a UWB fix
    // taken while our heading was adrift correct the frame offset to whatever
    // our heading happened to be wrong by, with a tight sigma on it.
    final azimuth = e.azimuthRad;
    if (azimuth != null) {
      final headingSigma = _selfHeadingSigma;
      if (headingSigma.isFinite) {
        final base = config.fusion.uwbAzimuthSigmaRad;
        fusion.updateUwbAzimuth(
          e.t,
          wrapPi(azimuth + _selfHeading),
          sigmaRad: math.sqrt(base * base + headingSigma * headingSigma),
        );
      }
    }
  }

  /// Feeds the detector everything it watches. Called from the sensor path as
  /// well as the link path, so that a peer going quiet breaks the hold on the
  /// next IMU sample rather than leaving a proposal standing on stale evidence.
  void _updateRendezvousDetector() {
    final peerAge = _peerLastSeen == null ? null : _now - _peerLastSeen!;
    final linked = _linkState == LinkState.connected &&
        peerAge != null &&
        peerAge <= config.peerPacketValidity.inMicroseconds;

    rendezvous.update(
      t: _now,
      linked: linked,
      rssi: _rssi,
      self: _motionState,
      peer: _peer?.motionState ?? MotionState.unknown,
    );

    if (rendezvous.proposed && config.autoRendezvousEnabled) {
      _applyAutoTogether(_now);
    }
  }

  /// The pair have found each other and the app can say so without being asked.
  ///
  /// The detector's own gate has already been satisfied: linked, both phones
  /// still, and a signal strength only reachable at arm's length, held
  /// continuously for [EngineConfig.rendezvousStillDuration]. What is added here
  /// is everything that makes an *unattended* correction defensible, since
  /// [_applyRendezvous] has a human behind it and this does not:
  ///
  ///   * The smoothing window must be stable, so the strong reading is a
  ///     sustained channel rather than one lucky reflection.
  ///   * The correction goes through [RelativeEkf.updateBleRange] rather than
  ///     [RelativeEkf.updateRendezvous], which subjects it to the innovation
  ///     gate. A filter that confidently disagrees wins, and the user still has
  ///     the button for when the filter is confidently wrong.
  ///
  /// Note the correction is applied **exactly once**, by exactly one of those
  /// two methods. Applying both would fold one measurement into the covariance
  /// twice and leave the filter more certain than the evidence allows.
  void _applyAutoTogether(Micros t) {
    if (!config.bleRangingEnabled) return;
    if (!bleRange.stable) return;

    final applied = fusion.updateBleRange(
      t,
      0.0,
      sigmaM: config.fusion.rendezvousSigmaM,
      gateSigmas: config.fusion.bleGateSigmas,
    );
    if (!applied) return;

    _lastRendezvous = t;
    _lastAutoTogether = t;
    _autoTogetherCount++;
    _relativeAltitudeM = 0;
    // Clears the proposal and starts the re-arm interval, so the pair standing
    // around after a reset are not reset — or prompted — every two seconds.
    rendezvous.accepted(t);
  }

  void _onUserAction(UserActionEvent e) {
    switch (e.action) {
      case UserAction.sessionStart:
        _sessionActive = true;
        _sessionStart = e.t;
      case UserAction.calibrationComplete:
        _calibrated = true;
      case UserAction.rendezvous:
        _applyRendezvous(e.t);
      case UserAction.walkTogetherStart:
        _beginWalkTogether();
      case UserAction.walkTogetherEnd:
        _endWalkTogether(e.t);
      case UserAction.align:
        _applyAlignment(e.t);
      case UserAction.sessionEnd:
        _sessionActive = false;
    }
  }

  /// Both phones adopt their current facing as local north.
  ///
  /// The mirror image of a rendezvous: that one pins position and says nothing
  /// about rotation, this one pins rotation and says nothing about position.
  /// Together they are the only two corrections that need no walking.
  ///
  /// The frame offset is declared zero because both phones have just defined
  /// their local north as the same physical direction. The sigma is the two
  /// gestures' errors added in quadrature — each user aimed their own phone by
  /// eye, and those mistakes are independent — which is why it is
  /// `alignSigma * sqrt(2)` and not `alignSigma`.
  ///
  /// Nothing happens to the frame offset if this phone had no attitude to align
  /// (it was never delivering heading either), because claiming the frames
  /// agree while one of them does not exist is how a confidently wrong arrow
  /// gets drawn.
  void _applyAlignment(Micros t) {
    if (!pdr.alignHeading(t)) return;
    fusion.applyFrameAlignment(config.pdr.heading.alignSigma * math.sqrt2);
    _lastAlignment = t;
  }

  /// The strongest correction the system has: the two phones are in the same
  /// place, so the relative vector is zero and accumulated drift is gone.
  ///
  /// Standing together is a statement about *position* and none about rotation —
  /// two people face to face have learnt nothing about whether their phones
  /// agree on north. The filter may still move the frame offset a little, and
  /// that is not a contradiction: it does so only through the correlation its
  /// own prediction steps built, which is the loop-closure argument set out in
  /// [RelativeEkf.updateRendezvous]. What does *not* happen is the offset being
  /// declared known because the pair stood next to each other.
  void _applyRendezvous(Micros t) {
    _lastRendezvous = t;
    fusion.updateRendezvous(t);
    rendezvous.accepted(t);
    _relativeAltitudeM = 0;
    _observeCalibration(t);
  }

  /// The smoothed signal strength at the last confirmed meetup, dBm, or null.
  ///
  /// The engine records this and never stores it, because a calibration is a
  /// file and the engine is forbidden one — see the class comment. `LiveSession`
  /// watches [calibrationObservationTime] and does the persisting.
  double? get calibrationObservationDbm => _calibrationObservationDbm;
  Micros? get calibrationObservationTime => _calibrationObservationTime;

  double? _calibrationObservationDbm;
  Micros? _calibrationObservationTime;

  /// Records what the radio was reading at a meetup the *user* confirmed.
  ///
  /// Called only from [_applyRendezvous], never from [_applyAutoTogether], and
  /// the asymmetry is the whole point. The automatic path decides the phones are
  /// together partly *because* of the reference level; learning a new reference
  /// from that decision closes a loop with no external input in it, and a loop
  /// like that does not stay where it started — each slightly-wrong reference
  /// makes the next detection slightly wronger, in the direction that makes
  /// detections easier. A human tapping the button is the outside evidence that
  /// breaks the loop.
  ///
  /// The window must be stable for the same reason it must be stable to produce
  /// a range at all: a reference learned from a bouncing channel is a reference
  /// learned from one arbitrary sample of it.
  void _observeCalibration(Micros t) {
    if (!bleRange.stable) return;
    final smoothed = bleRange.smoothedRssiDbm;
    if (smoothed == null) return;
    _calibrationObservationDbm = smoothed;
    _calibrationObservationTime = t;
  }

  /// Opens the window over which the two trajectories should be parallel.
  ///
  /// This exists because a rendezvous pins position and leaves rotation exactly
  /// as uncertain as it found it — which is why the UI prompts "walk a few steps
  /// together" straight after one. It is the only correction available to a
  /// cross-platform pair that observes the frame offset at all, UWB being
  /// same-platform only.
  void _beginWalkTogether() {
    _walkTogetherOpen = true;
    _walkTogetherSelfStart = null;
    _walkTogetherPeerStart = null;
    _walkTogetherApplied = false;
    _latchWalkTogetherStart();
  }

  /// Pins both ends of the window, once, as soon as there is a peer packet to
  /// pin the far end to.
  ///
  /// Deferring is the normal case rather than an edge case: a user taps "walk
  /// together" whenever they like, and packets arrive at 1-2 Hz, so the window
  /// usually opens between two of them. Waiting costs at most half a second of
  /// the walk and keeps the two displacements measured over the same interval.
  void _latchWalkTogetherStart() {
    if (!_walkTogetherOpen || _walkTogetherSelfStart != null) return;
    final peer = _peer;
    if (peer == null) return;
    _walkTogetherSelfStart = _selfPosition;
    _walkTogetherPeerStart = peer.position;
  }

  /// Closes the window and, if both phones actually covered ground, reads the
  /// frame offset off the angle between the two paths.
  void _endWalkTogether(Micros t) {
    final selfStart = _walkTogetherSelfStart;
    final peerStart = _walkTogetherPeerStart;
    final peerNow = _peer?.position;
    _walkTogetherOpen = false;
    _walkTogetherSelfStart = null;
    _walkTogetherPeerStart = null;
    _walkTogetherApplied = false;

    if (selfStart == null || peerStart == null || peerNow == null) return;

    _walkTogetherApplied = fusion.updateWalkTogether(
      t,
      selfDelta: _selfPosition - selfStart,
      peerDelta: peerNow - peerStart,
    );
  }

  /// Relative altitude from the pressure difference, ~12 Pa per metre.
  ///
  /// Differencing cancels the weather, so no calibration is needed — but it
  /// requires a barometer on both ends, which much of mid-range Android lacks.
  void _updateRelativeAltitude() {
    final ours = _lastBaro?.pressurePa;
    final theirs = _peer?.pressurePa;
    if (ours == null || theirs == null) {
      _relativeAltitudeM = null;
      return;
    }
    const pascalsPerMetre = 12.0;
    _relativeAltitudeM = (ours - theirs) / pascalsPerMetre;
  }

  // --- Tier -----------------------------------------------------------------

  RangingTier _computeTier({required bool hasGlobal}) {
    final uwbAge = _lastUwbFix == null ? null : _now - _lastUwbFix!;
    if (uwbAge != null && uwbAge <= config.uwbFixValidity.inMicroseconds) {
      return RangingTier.ranged;
    }

    // Below UWB and above everything else. A global fix is worth less than
    // centimetre ranging and worth more than any amount of dead reckoning,
    // because unlike dead reckoning its error does not grow — see
    // [RangingTier.global].
    if (hasGlobal) return RangingTier.global;

    final peerAge = _peerLastSeen == null ? null : _now - _peerLastSeen!;
    if (peerAge == null) return RangingTier.lost;

    if (_linkState == LinkState.connected &&
        peerAge <= config.peerPacketValidity.inMicroseconds) {
      return RangingTier.linked;
    }
    if (peerAge <= config.staleValidity.inMicroseconds) {
      return RangingTier.stale;
    }
    return RangingTier.lost;
  }

  // --- Snapshot -------------------------------------------------------------

  /// Builds an immutable snapshot for the UI and the logger.
  ///
  /// This is where the two solutions meet. When [global] has an answer it is
  /// the one reported, because it is the only one whose error does not grow with
  /// the length of the night; the dead-reckoned estimate carries on underneath
  /// untouched, ready for the moment the pair walk back indoors, and is still
  /// reported in full through [EngineState.fusionRelativePosition] so a replay
  /// can score the two against each other.
  EngineState snapshot() {
    final globalFix = global.solve(_now);
    return _snapshot(globalFix);
  }

  EngineState _snapshot(GlobalRelative? globalFix) => EngineState(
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
        peer: _peer,
        peerLastSeen: _peerLastSeen,
        // Null until something has tied the two frames together. Reporting the
        // filter's mean before that would put the peer confidently at the origin
        // — a specific, wrong answer dressed as an estimate.
        relativePosition: globalFix != null
            ? globalFix.vectorLocal
            : (fusion.anchored ? fusion.relativePosition : null),
        relativeSigmaM:
            globalFix != null ? globalFix.sigmaM : fusion.positionSigmaM,
        // Kept alongside, never replaced. The dead-reckoned answer is what the
        // pair fall back *to* when the sky goes away, and the gap between the
        // two while both exist is the only free measurement of how far the
        // filter has drifted that does not need a walk to collect.
        fusionRelativePosition: fusion.anchored ? fusion.relativePosition : null,
        fusionRelativeSigmaM: fusion.positionSigmaM,
        globalRelative: globalFix,
        frameOffsetRad: fusion.frameOffsetRad,
        frameOffsetSigmaRad: fusion.frameOffsetSigmaRad,
        relativeAltitudeM: _relativeAltitudeM,
        tier: _computeTier(hasGlobal: globalFix != null),
        linkState: _linkState,
        rssi: _rssi,
        lastRendezvous: _lastRendezvous,
        rendezvousProposed: rendezvous.proposed,
        lastAutoTogether: _lastAutoTogether,
        bleRangeM: _lastBleRange?.rangeM,
        bleRangeSigmaM: _lastBleRange?.sigmaM,
        bleRssiSmoothed: bleRange.smoothedRssiDbm,
        bleRssiSpreadDb: bleRange.spreadDb,
        rendezvousHeldFor: rendezvous.heldFor(_now),
        walkingTogether: _walkTogetherOpen,
        aligned: isAligned,
        lastFusionUpdate: fusion.lastUpdate,
        syncNudge: fusion.anchored &&
            fusion.positionSigmaM > config.syncNudgeSigmaM,
        // Cached behind the fix count, so this costs nothing on the snapshots
        // taken between fixes — which is nearly all of them.
        gpsComparison: gpsTruth.comparison,
        lastGpsFixTime: _lastGps?.t,
        lastPeerGpsFixTime: _lastPeerGps?.t,
        stats: EngineStats(
          imuSamples: _imuSamples,
          magSamples: _magSamples,
          magSamplesAccepted: _magAccepted,
          baroSamples: _baroSamples,
          attitudeSamples: _attitudeSamples,
          gpsSamples: _gpsSamples,
          peerGpsFixes: _peerGpsFixes,
          peerPackets: _peerPackets,
          uwbFixes: _uwbFixes,
          outOfOrderEvents: _outOfOrder,
          largestImuGap: _largestImuGap,
          rendezvousResets: fusion.rendezvousCount,
          walkTogetherFixes: fusion.walkTogetherCount,
          bleRangeUpdates: _bleRangeApplied,
          autoTogetherResets: _autoTogetherCount,
          peerDiscontinuities: _peerDiscontinuities,
        ),
      );

  /// Whether the last closed walk-together window actually produced a heading
  /// fix, as opposed to being refused for covering too little ground. Exposed
  /// so the UI can say "walk a bit further" instead of silently doing nothing.
  bool get lastWalkTogetherAccepted => _walkTogetherApplied;

  /// Most recent raw samples, for the debug screen.
  ImuEvent? get lastImu => _lastImu;
  MagEvent? get lastMag => _lastMag;
  BaroEvent? get lastBaro => _lastBaro;
  AttitudeEvent? get lastAttitude => _lastAttitude;
  GpsEvent? get lastGps => _lastGps;
  PeerGpsEvent? get lastPeerGps => _lastPeerGps;
}
