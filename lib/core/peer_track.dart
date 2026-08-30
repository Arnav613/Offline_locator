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
import 'pdr/pdr_engine.dart';
import 'types.dart';

/// The half of this phone that a [PeerTrack] is allowed to read.
///
/// A track answers "where is *that* friend, relative to me", and every part of
/// that question needs my own dead reckoning — the hop my last step took, the
/// heading a UWB azimuth has to be added to, whether I am standing still. None
/// of it is the track's to own: there is one body carrying one phone, however
/// many friends are being tracked, so this is deliberately read-only.
///
/// Narrow on purpose. A track that could reach the whole engine would be a
/// track that could quietly make one friend's estimate depend on another's,
/// which is the one coupling the group must not have.
abstract interface class SelfView {
  EngineConfig get config;

  /// Dead reckoning for this phone, shared by every track.
  PdrEngine get pdr;

  /// Engine time: the timestamp of the last event processed.
  Micros get now;

  Vec2 get selfPosition;
  double get selfHeading;
  double get selfHeadingSigma;
  MotionState get motionState;

  /// The last barometer sample, for the altitude difference.
  BaroEvent? get lastBaro;
}

/// Everything this phone believes about **one** friend.
///
/// ## Why the estimator splits along this line
///
/// The relationship to each friend is its own filter, its own anchor and its own
/// history, and none of it transfers. A rendezvous with Bob resets the drift
/// between me and Bob; it says nothing whatsoever about Carol, who may be a
/// kilometre away and has not been beside me since this morning. Before groups
/// there was one of these and it lived in [Engine] as a set of fields; the
/// change is that there are now up to ten, and the compiler now stops the
/// mistake of applying Bob's evidence to Carol's estimate.
///
/// What stays in [Engine] is everything there is exactly one of: the sensors,
/// the PDR chain, the session, and this phone's own trajectory. A track reads
/// those through [SelfView] and never writes them.
///
/// ## The cost of ten of these
///
/// Ten filters, each a handful of doubles, stepped once per footfall and once
/// per received packet. The prediction step is the only thing that fans out with
/// the group size, and it runs at walking pace — about two hertz — so a full
/// group costs twenty small matrix updates a second. The radio was always going
/// to be the constraint here, not the arithmetic.
class PeerTrack {
  /// Which friend this is. See [PeerId.solo] for the single-peer case and for
  /// every log recorded before groups existed.
  final PeerId id;

  /// This phone, read-only. See [SelfView].
  final SelfView self;

  EngineConfig get config => self.config;

  PeerTrack({required this.id, required this.self}) {
    global = GlobalLocator(config: config.gnss);
    fusion = RelativeEkf(config: config.fusion);
    stepsOnly = RelativeEkf(config: config.fusion);
    rendezvous = RendezvousDetector(
      rssiThreshold: config.rendezvousRssiThreshold,
      stillDuration: config.rendezvousStillDuration,
      reArmInterval: config.rendezvousReArmInterval,
    );
    bleRange = BleRangeEstimator(config: config.fusion.bleRange);
  }

  /// Charges the frame offset's uncertainty forward to [t].
  ///
  /// The two phones' yaw origins wander apart whether or not anything is
  /// happening, so this is driven by the clock rather than by events — and it
  /// runs on every track, not just the one an arriving event names, because
  /// Carol's frame drifts away from mine at the same rate whether or not Carol
  /// is in radio contact.
  void driftTo(Micros t) {
    fusion.driftTo(t);
    stepsOnly.driftTo(t);
  }

  /// One hop of *our* movement, applied to this friend's filter.
  ///
  /// Fans out from the single PDR chain: one step of mine moves me relative to
  /// every friend at once.
  void predictSelf(Vec2 delta, {required double varianceM2}) {
    fusion.predictSelf(delta, varianceM2: varianceM2);
    stepsOnly.predictSelf(delta, varianceM2: varianceM2);
  }

  /// Rotates this friend's frame offset by [delta] radians.
  ///
  /// Needed because aligning with one friend redefines *my* local north, and my
  /// north is the frame every other friend's offset is measured against. Point
  /// my phone at Bob's and adopt that as north, and Carol has not moved an inch
  /// — but the number describing how far her frame is rotated from mine is now
  /// wrong by exactly the amount mine just turned, and her dot would swing
  /// across the screen for no physical reason.
  ///
  /// This is the multi-peer form of the reflection bug: a rotation that no
  /// closed-loop test can see, because closure error is invariant under it.
  void rotateFrame(double delta) {
    fusion.rotateFrameOffset(delta);
    stepsOnly.rotateFrameOffset(delta);
  }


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

  /// The same filter with the radios unplugged: dead reckoning and the user's
  /// own anchors, and nothing else.
  ///
  /// Exists purely so the comparison view can answer "what do the steps alone
  /// say", which [fusion] cannot: that filter is corrected by BLE range, by UWB
  /// range and azimuth, and by the automatic together-detection, so reading it
  /// as the step-only answer would be comparing Bluetooth against itself.
  ///
  /// Fed exactly the prediction steps — [RelativeEkf.predictSelf] from our own
  /// PDR, [RelativeEkf.predictPeer] from the peer's — plus the three corrections
  /// a human asks for by pressing something: rendezvous, align, walk-together.
  /// Those are not measurements from a sensor; they are the user asserting a
  /// geometry, and without at least one of them this filter is unanchored and
  /// says nothing at all. That silence is honest and is the point.
  ///
  /// Deliberately *not* fed the automatic together-detection in
  /// [_applyAutoTogether], which is triggered by signal strength and would put
  /// the radio back in through the anchor.
  ///
  /// Never consulted by [snapshot]'s own selection. It is a shadow, and the
  /// answer on the screen does not depend on it.
  late final RelativeEkf stepsOnly;

  /// Watches for the pair being in the same place. Proposes; never applies.
  late final RendezvousDetector rendezvous;

  /// Turns the link's signal strength into a distance, when it is willing to.
  late final BleRangeEstimator bleRange;
  Micros? _lastRendezvous;

  /// When the shared frame was last defined. Null until the first alignment,
  /// which is also the point before which no arrow should be drawn at all.
  Micros? _lastAlignment;

  /// Whether the pair have ever agreed on a shared north.
  bool get isAligned => _lastAlignment != null;
  PeerGpsEvent? _lastPeerGps;

  // --- Peer and link --------------------------------------------------------

  PeerState? _peer;
  Micros? _peerLastSeen;
  LinkState _linkState = LinkState.idle;
  int? _rssi;
  Micros? _lastUwbFix;

  /// The last UWB report, kept so [snapshot] can offer it as a candidate and
  /// judge its health from whether the radio resolved a direction on it.
  UwbEvent? _lastUwb;

  // --- Relative estimate ----------------------------------------------------

  double? _relativeAltitudeM;

  /// The last distance signal strength was willing to state, or null.
  BleRange? _lastBleRange;

  /// When the pair were last declared together without anyone tapping anything.
  Micros? _lastAutoTogether;

  int _autoTogetherCount = 0;
  int _bleRangeApplied = 0;

  /// Times a satellite fix pair was withheld because signal strength
  /// contradicted it. Counted so "the sky was never good enough" and "the sky
  /// was fine and the answer was wrong anyway" are distinguishable afterwards
  /// from the log alone — they look identical on screen.
  int _satelliteVetoes = 0;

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
  int _peerGpsFixes = 0;
  int _peerPackets = 0;
  int _uwbFixes = 0;

  /// A fix from the peer's receiver.
  ///
  /// Recorded as an event like everything else, so a night walked outdoors
  /// replays with the global tier engaging at exactly the moments it did on the
  /// phone. Nothing else in the engine reads it.
  void onPeerGps(PeerGpsEvent e) {
    _peerGpsFixes++;
    _lastPeerGps = e;
    global.addPeer(e);
  }

  void onLink(LinkEvent e) {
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
    updateRendezvousDetector();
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

    // Counted here rather than where the veto is applied, and the distinction
    // is not cosmetic: `snapshot()` is a pure query its callers run at whatever
    // rate suits them — `LiveSession` calls it several times in a row — so a
    // counter incremented from the candidate list would tally *snapshots* and
    // would not survive a replay producing identical state. This path runs once
    // per reading.
    final globalFix = global.solve(self.now);
    if (globalFix != null && _satellitesContradicted(globalFix)) {
      _satelliteVetoes++;
    }
  }

  void onPeerPacket(PeerPacketEvent e) {
    _peerPackets++;
    // A friend we can hear first-hand has stopped being a second-hand rumour,
    // and the screen must stop saying they are one. Cleared here rather than on
    // link state, because it is the arrival of *their* packet that makes the
    // relayed copy redundant — a connected link with nothing coming down it is
    // still a friend we only know about through somebody else.
    _hops = 0;
    _relayedVia = null;
    final previous = _previousPeer;
    _peer = e.state;
    _peerLastSeen = e.t;
    _previousPeer = e.state;

    if (previous != null) {
      _applyPeerHop(previous, e.state);
    }

    _latchWalkTogetherStart();
    updateRelativeAltitude();
    updateRendezvousDetector();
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

    final hop = current.position - previous.position;
    final dtSeconds = dt / kMicrosPerSecond;
    fusion.predictPeer(hop, sigmaM: sigma, dtSeconds: dtSeconds);
    stepsOnly.predictPeer(hop, sigmaM: sigma, dtSeconds: dtSeconds);
  }

  void onUwb(UwbEvent e) {
    _uwbFixes++;
    _lastUwbFix = e.t;
    _lastUwb = e;

    fusion.updateUwbRange(e.t, e.distanceM, sigmaM: _uwbRangeSigma(e));

    // The radio reports azimuth in *our device frame*; the filter wants a
    // bearing in our local frame, so our own heading has to be added — and its
    // uncertainty has to be added with it. Skipping that would let a UWB fix
    // taken while our heading was adrift correct the frame offset to whatever
    // our heading happened to be wrong by, with a tight sigma on it.
    final azimuth = e.azimuthRad;
    if (azimuth != null) {
      final headingSigma = self.selfHeadingSigma;
      if (headingSigma.isFinite) {
        final base = config.fusion.uwbAzimuthSigmaRad;
        fusion.updateUwbAzimuth(
          e.t,
          wrapPi(azimuth + self.selfHeading),
          sigmaRad: math.sqrt(base * base + headingSigma * headingSigma),
        );
      }
    }
  }

  /// Whether the radio resolved a direction on this fix.
  ///
  /// This is the platform's own verdict on the geometry, not an inference of
  /// ours: `NINearbyObject.direction` goes nil on iOS and `position.azimuth`
  /// goes null on Android when the stack cannot resolve arrival angle. In normal
  /// use the commonest cause is the phone being stowed, and it is the only free
  /// indication the radio gives that the path it just timed was not the direct
  /// one. See [FusionConfig.uwbBlockedRangeSigmaM].
  static bool _uwbResolved(UwbEvent e) => e.azimuthRad != null;

  /// Whether this fix is good enough to outrank a satellite pair.
  ///
  /// Two conditions, and both are needed. The radio must have resolved a
  /// direction, which is its own verdict on whether it timed the direct path —
  /// see [_uwbResolved]. And the pair must be close, because a resolved azimuth
  /// stops being evidence of a clean path at range: phone angle-of-arrival is
  /// specified for a few metres and degrades sharply beyond, so a value that far
  /// out is something the stack still returns rather than something it stands
  /// behind.
  ///
  /// Inside both, UWB is the best measurement in the app by an order of
  /// magnitude and this is the final approach — the last few metres of finding
  /// someone, where a ten-metre satellite figure is no use at all. Outside
  /// either, satellites win, because their error does not depend on where the
  /// phone is being carried and cannot quietly go wrong.
  bool _uwbHealthy(UwbEvent e) =>
      _uwbResolved(e) && e.distanceM <= config.fusion.uwbTrustDistanceM;

  /// What a UWB distance is actually worth, metres.
  ///
  /// A body absorbs 10-30 dB at UWB frequencies. When the direct path falls
  /// below the detection threshold the receiver times a reflection instead, and
  /// the number that comes back is not noisy but systematically **long** — the
  /// same one-sided failure BLE attenuation has, which is why the two are now
  /// gated the same way. Charging the line-of-sight sigma to a reading like that
  /// is what let a pocketed phone outrank a GNSS fix that was right.
  double _uwbRangeSigma(UwbEvent e) => _uwbResolved(e)
      ? config.fusion.uwbRangeSigmaM
      : config.fusion.uwbBlockedRangeSigmaM;

  /// Feeds the detector everything it watches. Called from the sensor path as
  /// well as the link path, so that a peer going quiet breaks the hold on the
  /// next IMU sample rather than leaving a proposal standing on stale evidence.
  void updateRendezvousDetector() {
    final peerAge = _peerLastSeen == null ? null : self.now - _peerLastSeen!;
    final linked = _linkState == LinkState.connected &&
        peerAge != null &&
        peerAge <= config.peerPacketValidity.inMicroseconds;

    rendezvous.update(
      t: self.now,
      linked: linked,
      rssi: _rssi,
      self: self.motionState,
      peer: _peer?.motionState ?? MotionState.unknown,
    );

    if (rendezvous.proposed && config.autoRendezvousEnabled) {
      _applyAutoTogether(self.now);
    }
  }

  /// The pair have found each other and the app can say so without being asked.
  ///
  /// The detector's own gate has already been satisfied: linked, both phones
  /// still, and a signal strength only reachable at arm's length, held
  /// continuously for [EngineConfig.rendezvousStillDuration]. What is added here
  /// is everything that makes an *unattended* correction defensible, since
  /// [applyRendezvous] has a human behind it and this does not:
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
  void applyAlignment(Micros t) {
    final sigma = config.pdr.heading.alignSigma * math.sqrt2;
    fusion.applyFrameAlignment(sigma);
    // A gesture, not a measurement — so the shadow filter takes it too. See
    // [stepsOnly] for which corrections it is and is not entitled to.
    stepsOnly.applyFrameAlignment(sigma);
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
  void applyRendezvous(Micros t) {
    _lastRendezvous = t;
    fusion.updateRendezvous(t);
    // The user pressed the button, so this is the one anchor the shadow filter
    // is allowed. [_applyAutoTogether] deliberately does not do the same.
    stepsOnly.updateRendezvous(t);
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
  /// Called only from [applyRendezvous], never from [_applyAutoTogether], and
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
  void beginWalkTogether() {
    _walkTogetherOpen = true;
    _walkTogetherSelfStart = null;
    _walkTogetherPeerStart = null;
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
    _walkTogetherSelfStart = self.selfPosition;
    _walkTogetherPeerStart = peer.position;
  }

  /// Closes the window and, if both phones actually covered ground, reads the
  /// frame offset off the angle between the two paths.
  void endWalkTogether(Micros t) {
    final selfStart = _walkTogetherSelfStart;
    final peerStart = _walkTogetherPeerStart;
    final peerNow = _peer?.position;
    _walkTogetherOpen = false;
    _walkTogetherSelfStart = null;
    _walkTogetherPeerStart = null;

    if (selfStart == null || peerStart == null || peerNow == null) return;

    final selfDelta = self.selfPosition - selfStart;
    final peerDelta = peerNow - peerStart;
    fusion.updateWalkTogether(
      t,
      selfDelta: selfDelta,
      peerDelta: peerDelta,
    );
    stepsOnly.updateWalkTogether(t, selfDelta: selfDelta, peerDelta: peerDelta);
  }

  /// Relative altitude from the pressure difference, ~12 Pa per metre.
  ///
  /// Differencing cancels the weather, so no calibration is needed — but it
  /// requires a barometer on both ends, which much of mid-range Android lacks.
  void updateRelativeAltitude() {
    final ours = self.lastBaro?.pressurePa;
    final theirs = _peer?.pressurePa;
    if (ours == null || theirs == null) {
      _relativeAltitudeM = null;
      return;
    }
    const pascalsPerMetre = 12.0;
    _relativeAltitudeM = (ours - theirs) / pascalsPerMetre;
  }

  // --- Source selection -----------------------------------------------------

  /// Every distance any source is currently entitled to state.
  ///
  /// Offered best-ranked first, which only decides exact ties. What decides
  /// everything else is the sigma each source attaches, so the interesting work
  /// here is not the ordering but the *eligibility*: a source outside the regime
  /// where it can be believed either inflates its own sigma honestly or does not
  /// appear in this list at all. See [RelativeSolution] for why a stated
  /// uncertainty is a better selector than a fixed table.
  List<RangeCandidate> rangeCandidates(GlobalRelative? globalFix) => [
        ?_uwbRange(globalFix, applyVeto: true),
        ?_satelliteRange(globalFix, applyVeto: true),
        ?_radioRange(),
        ?_stepsRange(fusion),
      ];

  /// Every direction any source is currently entitled to state, as a bearing in
  /// our own local frame.
  List<BearingCandidate> bearingCandidates(GlobalRelative? globalFix) => [
        ?_uwbBearing(globalFix, applyVeto: true),
        ?_satelliteBearing(globalFix),
        ?_stepsBearing(fusion),
      ];

  /// What time-of-flight is currently willing to state about the distance.
  ///
  /// [applyVeto] carries the cross-source rule, and only that rule: with it on,
  /// an unhealthy reading stands aside for a satellite fix entirely rather than
  /// merely pricing itself higher. That distinction has to be a veto, because a
  /// sigma alone does not do what was asked — an inflated 5 m still beats a pair
  /// of 5 m fixes added in quadrature, so an unhealthy reading would keep
  /// winning on the arithmetic. See [_uwbHealthy].
  ///
  /// The comparison view passes false, because a panel that goes blank whenever
  /// *another* source is working cannot show the disagreement it exists to show.
  /// The sigma is unaffected either way, so a blocked reading still appears
  /// there with an honestly enormous plus-or-minus rather than a flattering one.
  RangeCandidate? _uwbRange(GlobalRelative? globalFix,
      {required bool applyVeto}) {
    final uwb = _freshUwb();
    if (uwb == null) return null;
    if (applyVeto && !_uwbHealthy(uwb) && globalFix != null) return null;
    return RangeCandidate(
      EstimateSource.uwb,
      uwb.distanceM,
      _uwbRangeSigma(uwb),
    );
  }

  /// Both phones' fixes, differenced.
  ///
  /// The separation sigma, not the whole-vector one: a rotation error moves
  /// where the peer is drawn and not how far away they are.
  ///
  /// [applyVeto] carries the cross-source rule and follows the same convention
  /// as [_uwbRange] — the comparison view passes false so the satellites panel
  /// keeps showing what the satellites said even when they lost. See
  /// [_satellitesContradicted].
  RangeCandidate? _satelliteRange(GlobalRelative? globalFix,
      {required bool applyVeto}) {
    if (globalFix == null) return null;
    if (applyVeto && _satellitesContradicted(globalFix)) return null;
    return RangeCandidate(EstimateSource.satellites, globalFix.distanceM,
        globalFix.separationSigmaM);
  }

  /// Whether signal strength has caught the satellites out.
  ///
  /// ## The case this exists for
  ///
  /// Two phones side by side indoors. Both receivers are looking at a strip of
  /// sky through a roof, both fixes are somewhere in a thirty-metre cloud, and
  /// the cloud each one lands in is decided by which wall it is reflecting off —
  /// so the errors are independent and the difference between them is not a
  /// separation at all. Meanwhile the two radios are ten centimetres apart and
  /// the received strength says so, unambiguously, to within a metre or two.
  ///
  /// A sigma comparison alone does not resolve this, for the same reason it did
  /// not resolve the blocked-UWB case: both sources state their uncertainty
  /// honestly and BLE usually does win on the arithmetic — but *usually* is not
  /// good enough when the loser is wrong by thirty metres and the screen has
  /// room for one number. And the failure is not symmetric. If they disagree
  /// this badly, at least one is not measuring what it claims, and the one
  /// measuring a ten-centimetre gap over a ten-centimetre path is the one to
  /// keep.
  ///
  /// ## Why this is a disagreement test and not a distance cutoff
  ///
  /// The tempting version — "ignore satellites below N metres" — is wrong in
  /// both directions. It would suppress a perfectly good outdoor fix pair that
  /// happens to read five metres, and it would let a thirty-metre indoor
  /// reading through untouched, which is the actual complaint. What matters is
  /// not how far the satellites think the peer is, but whether anything better
  /// disagrees.
  ///
  /// ## Why the test is against the radio's error bar and not the combined one
  ///
  /// The obvious form — reject when the gap exceeds a few times
  /// `sqrt(bleSigma^2 + separationSigma^2)` — was tried first and is inert. The
  /// satellite figure it would be dividing by is *itself* around thirty metres
  /// in this regime, so a thirty-metre disagreement sits comfortably inside one
  /// sigma and nothing is ever rejected. Widening the sigma is not evidence of
  /// agreement; it is the absence of evidence either way, and folding it into
  /// the denominator lets a source excuse any error by admitting it might make
  /// one.
  ///
  /// So the comparison is against the radio's uncertainty alone, which is the
  /// only one here that describes a measurement rather than a shrug. A received
  /// strength of −55 dBm does not mean "probably somewhere under thirty metres",
  /// it means the two antennas are a couple of metres apart, and a claim of
  /// thirty is not compatible with it whatever the claim's own error bar says.
  ///
  /// Requires a *stable* BLE window, which is [BleRangeEstimator]'s own verdict
  /// on whether its samples describe a distance at all — a bouncing channel is
  /// not entitled to veto anything — and a window good enough to be worth
  /// listening to ([EngineConfig.satelliteVetoMaxBleSigmaM]).
  bool _satellitesContradicted(GlobalRelative globalFix) {
    final ble = _freshBleRange();
    if (ble == null) return false;
    if (ble.sigmaM > config.satelliteVetoMaxBleSigmaM) return false;

    final gap = (ble.rangeM - globalFix.distanceM).abs();
    return gap > config.satelliteVetoSigmas * ble.sigmaM;
  }

  /// Signal strength, converted to a distance.
  ///
  /// No bearing counterpart, ever. Signal strength carries no direction, and
  /// that is precisely the case per-quantity selection exists to serve: at
  /// touching distance this is the best distance in the system and it would
  /// have been discarded for having nothing to say about which way.
  RangeCandidate? _radioRange() {
    final ble = _freshBleRange();
    return ble == null
        ? null
        : RangeCandidate(EstimateSource.radio, ble.rangeM, ble.sigmaM);
  }

  /// What the given relative filter makes the separation.
  ///
  /// Takes the filter rather than reading [fusion] directly so the comparison
  /// view can ask the same question of [stepsOnly] and get an answer with no
  /// radio in it. Unanchored filters decline, which is the whole reason the
  /// step-only panel is silent until the user has pressed rendezvous once.
  RangeCandidate? _stepsRange(RelativeEkf ekf) => ekf.anchored
      ? RangeCandidate(
          EstimateSource.steps, ekf.relativePosition.norm, ekf.rangeSigmaM)
      : null;

  /// The direction time-of-flight is currently willing to state.
  ///
  /// Same veto as the range, for the same reason, and gated the same way. A
  /// resolved azimuth is evidence the path was clean only while the pair are
  /// close; at forty metres the stack still returns an angle, and it is a value
  /// rather than a claim.
  BearingCandidate? _uwbBearing(GlobalRelative? globalFix,
      {required bool applyVeto}) {
    final uwb = _freshUwb();
    final azimuth = uwb?.azimuthRad;
    if (uwb == null || azimuth == null) return null;
    if (!self.selfHeadingSigma.isFinite) return null;
    if (applyVeto && !_uwbHealthy(uwb) && globalFix?.vectorLocal != null) {
      return null;
    }
    // The radio reports azimuth in *our device frame*, so our own heading has
    // to be added — and its uncertainty added with it, or a fix taken while our
    // heading was adrift would carry that adrift-ness as though it were
    // precision. Same arithmetic as the filter update in [onUwb], so the fix
    // that corrects the filter is the one that can win the selection.
    final base = config.fusion.uwbAzimuthSigmaRad;
    return BearingCandidate(
      EstimateSource.uwb,
      wrapPi(azimuth + self.selfHeading),
      math.sqrt(base * base + self.selfHeadingSigma * self.selfHeadingSigma),
    );
  }

  /// The direction between the two fixes, rotated onto our own frame.
  ///
  /// Null whenever that rotation is unsolved, which is the standing-still case:
  /// a pair under a sky know their separation perfectly well and cannot say
  /// which way it points until one of them has walked.
  BearingCandidate? _satelliteBearing(GlobalRelative? globalFix) {
    final local = globalFix?.vectorLocal;
    final rotationSigma = globalFix?.frameRotationSigmaRad;
    if (globalFix == null || local == null || rotationSigma == null) return null;
    final distance = globalFix.distanceM;
    if (distance <= 0) return null;
    // Two error mechanisms, independent, added in quadrature. The rotation fit
    // is one. The other is the separation error itself, which becomes a
    // *bearing* error inversely with distance — two fixes good to 5 m that are
    // 8 m apart determine the direction between them to about 0.6 rad, however
    // perfectly the frame rotation was solved. Without this term a satellite
    // bearing would win at close range on the strength of the fit alone, which
    // is where it is at its very worst.
    final spreadRad = globalFix.separationSigmaM / distance;
    return BearingCandidate(
      EstimateSource.satellites,
      local.bearing,
      math.min(math.pi,
          math.sqrt(rotationSigma * rotationSigma + spreadRad * spreadRad)),
    );
  }

  /// Which way the given relative filter puts the peer. See [_stepsRange].
  BearingCandidate? _stepsBearing(RelativeEkf ekf) => ekf.anchored
      ? BearingCandidate(EstimateSource.steps, ekf.relativePosition.bearing,
          ekf.bearingSigmaRad)
      : null;

  /// What each source says on its own, with no other source able to silence it.
  ///
  /// Not a decomposition of the answer — a set of four parallel answers, one of
  /// which the selection usually agrees with. Every entry is present, including
  /// [RelativeSolution.none] for a source that has nothing to say, so a UI can
  /// render a blank panel for a radio the phone does not have rather than
  /// silently omitting it.
  ///
  /// Two deliberate differences from the fused answer:
  ///
  ///   * The cross-source vetoes are off (`applyVeto: false`). A panel that
  ///     blanks because a *different* sensor is working hides the very
  ///     disagreement it was built to show. The honest sigma is still there, so
  ///     a reading the fused path rightly ignored is visible as an enormous
  ///     plus-or-minus rather than as an absence.
  ///   * `steps` comes from [stepsOnly], never from [fusion], because [fusion]
  ///     is corrected by BLE and UWB and would be reporting them back.
  ///
  /// Pure, like everything reachable from [snapshot]: nothing here is
  /// remembered between calls.
  Map<EstimateSource, RelativeSolution> sourceViews(GlobalRelative? globalFix) {
    RelativeSolution one(RangeCandidate? range, BearingCandidate? bearing) =>
        RelativeSolution.select([?range], [?bearing]);

    return {
      EstimateSource.uwb: one(
        _uwbRange(globalFix, applyVeto: false),
        _uwbBearing(globalFix, applyVeto: false),
      ),
      EstimateSource.satellites: one(
        _satelliteRange(globalFix, applyVeto: false),
        _satelliteBearing(globalFix),
      ),
      // No bearing argument, and there is no overload that takes one.
      EstimateSource.radio: one(_radioRange(), null),
      EstimateSource.steps: one(
        _stepsRange(stepsOnly),
        _stepsBearing(stepsOnly),
      ),
    };
  }

  /// The last UWB report, if it is recent enough to describe the present.
  UwbEvent? _freshUwb() {
    final t = _lastUwbFix;
    final e = _lastUwb;
    if (t == null || e == null) return null;
    if (self.now - t > config.uwbFixValidity.inMicroseconds) return null;
    return e;
  }

  /// The last signal-strength range, if the window it came from is not stale.
  BleRange? _freshBleRange() {
    if (!config.bleRangingEnabled) return null;
    final r = _lastBleRange;
    if (r == null) return null;
    if (self.now - r.t > config.fusion.bleRange.windowSpan.inMicroseconds) {
      return null;
    }
    return r;
  }

  // --- Tier -----------------------------------------------------------------

  /// The tier names where the **direction** came from.
  ///
  /// The arrow is what a user acts on, so that is what the one-word summary at
  /// the top of the screen should describe. A consequence worth stating: a pair
  /// whose distance is coming from UWB in a pocket while their direction comes
  /// from steps reads `linked`, not `ranged` — which is honest about the arrow
  /// and deliberately says nothing about the distance. The per-quantity
  /// breakdown lives in the detail sheet, where there is room to be exact.
  ///
  /// Computed from the same [RelativeSolution] the displayed vector comes from,
  /// so the tier and the answer can no longer disagree. They used to be two
  /// separate expressions over the same value, which is a bug waiting to happen
  /// rather than a bug that had happened.
  RangingTier tierFor(RelativeSolution solution) =>
      switch (solution.bearingSource) {
        EstimateSource.uwb => RangingTier.ranged,
        EstimateSource.satellites => RangingTier.global,
        _ => linkTier(),
      };

  /// How good contact with the peer is, independent of any estimate.
  RangingTier linkTier() {
    final peerAge = _peerLastSeen == null ? null : self.now - _peerLastSeen!;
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

  // --- What the snapshot reads ----------------------------------------------
  //
  // These were fields on [Engine] and are read exactly as often as they were.
  // Exposed as getters rather than made public fields so that nothing outside
  // can write a track's state without going through an event.

  PeerState? get peer => _peer;
  Micros? get peerLastSeen => _peerLastSeen;
  LinkState get linkState => _linkState;
  int? get rssi => _rssi;
  double? get relativeAltitudeM => _relativeAltitudeM;
  Micros? get lastRendezvous => _lastRendezvous;
  Micros? get lastAutoTogether => _lastAutoTogether;
  BleRange? get lastBleRange => _lastBleRange;
  bool get walkTogetherOpen => _walkTogetherOpen;
  PeerGpsEvent? get lastPeerGps => _lastPeerGps;

  int get peerGpsFixes => _peerGpsFixes;
  int get peerPackets => _peerPackets;
  int get uwbFixes => _uwbFixes;
  int get bleRangeUpdates => _bleRangeApplied;
  int get satelliteVetoes => _satelliteVetoes;
  int get autoTogetherResets => _autoTogetherCount;
  int get peerDiscontinuities => _peerDiscontinuities;

  /// This friend's own answer, chosen from this friend's own sources.
  ///
  /// Every track selects independently, which is the point of the split: Bob
  /// may be on UWB at four metres while Carol is a satellite bearing two
  /// hundred away, and neither figure has anything to say about the other.
  PeerSolution solve() {
    final globalFix = global.solve(self.now);
    final solution = RelativeSolution.select(
      rangeCandidates(globalFix),
      bearingCandidates(globalFix),
    );
    return PeerSolution(
      id: id,
      position: solution.vector,
      sigmaM: solution.rangeSigmaM,
      rangeM: solution.rangeM,
      bearingRad: solution.bearingRad,
      rangeSource: solution.rangeSource,
      bearingSource: solution.bearingSource,
      tier: tierFor(solution),
      hops: _hops,
      lastSeen: _peerLastSeen,
    );
  }

  // --- Relayed ---------------------------------------------------------------

  /// How many links the last accepted position for this friend crossed.
  ///
  /// Zero once we hear from them directly, and it goes back to zero the moment
  /// a first-hand packet arrives — a friend who walks into range stops being a
  /// second-hand rumour, and the screen has to stop saying they are one.
  int get hops => _hops;
  int _hops = 0;

  /// Who forwarded the last relayed position, so the screen can say "via Bob".
  PeerId? get relayedVia => _relayedVia;
  PeerId? _relayedVia;

  /// The origin's sequence number on the last relayed position we applied.
  int? get lastRelaySequence => _lastRelaySequence;
  int? _lastRelaySequence;

  /// Applies a position that reached us through somebody else.
  ///
  /// [position] is already in **our** frame: the composition through the
  /// relay's filter is done by the engine, which is the only place that holds
  /// both filters. See `Engine._onRelayed`.
  bool applyRelayed(
    Micros t,
    Vec2 position, {
    required double sigmaM,
    required int hops,
    required int sequence,
    required PeerId via,
  }) {
    final applied = fusion.updateRelayedPosition(t, position, sigmaM: sigmaM);
    if (!applied) return false;

    _hops = hops;
    _relayedVia = via;
    _lastRelaySequence = sequence;
    _peerLastSeen = t;
    // Deliberately not fed to [stepsOnly]. That filter answers "what do the
    // steps alone say", and a relayed position is somebody else's radio, three
    // people's dead reckoning and a composition — everything the shadow filter
    // exists to exclude.
    return true;
  }

  /// The sequence number on the last packet we had from this friend.
  ///
  /// Read by the relay so a position we forward is keyed by the number its
  /// *origin* authored. See [RelayRouter] for why a key minted by the relay
  /// would make one observation look like several.
  int? get lastSequence => _peer?.sequence ?? _lastRelaySequence;
}
