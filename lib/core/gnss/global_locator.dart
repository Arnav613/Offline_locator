import 'dart:math' as math;

import '../events.dart';
import '../truth/geo.dart';
import '../truth/track_fit.dart';
import '../types.dart';

/// Tunables for the global (GNSS) solution.
///
/// Separate from the GPS *truth track* knobs in [EngineConfig], and deliberately
/// so: those decide what is good enough to **score** dead reckoning against,
/// which is a much higher bar than what is good enough to **beat** it. A pair of
/// 20 m fixes is useless as a reference and is still an order of magnitude
/// better than an hour-old dead-reckoned vector.
class GnssConfig {
  /// Whether the global solution may be produced at all.
  ///
  /// A kill switch, like [EngineConfig.bleRangingEnabled]. With it false the
  /// engine behaves exactly as it did before any of this existed: GNSS goes to
  /// the truth track and nowhere else.
  final bool enabled;

  /// Fixes claiming worse horizontal accuracy than this are not used, on either
  /// end. Two of them add in quadrature, so this is roughly half the worst
  /// separation error the solution will ever report.
  final double maxAccuracyM;

  /// A fix older than this stops standing for where its phone is now. At walking
  /// pace 10 s is about 12 m — the same order as the fix error itself, which is
  /// the point at which staleness stops being the smaller of the two problems.
  final Duration fixValidity;

  /// How far back fixes are kept for solving the local-frame rotation.
  final Duration frameWindow;

  /// Fixes the rotation must be solved from before it is believed.
  final int minFramePoints;

  /// Ground the walk must have covered, metres, before a rotation is solved from
  /// it. Scaled up by the measured accuracy at use — a fix cloud wider than the
  /// walk contains no shape to fit.
  final double minFrameSpreadM;

  /// How much of the two tracks' shape the rotation must account for. See
  /// [TrackFit.coherence] — the guard against fitting a confident angle to a
  /// phone that stood still under a clear sky.
  final double minFrameCoherence;

  /// Floor on the rotation's own uncertainty, radians. No fit of a few minutes
  /// of walking against consumer GNSS is better than a few degrees, and claiming
  /// otherwise draws a narrow cone on a wide answer.
  final double minFrameSigmaRad;

  /// Fixes each end's *measured* wander must be built from before it is
  /// believed. Below this the claimed accuracy stands unchallenged.
  final int minResidualPoints;

  /// How much of the two receivers' error is treated as shared, when the sky is
  /// good enough to justify treating any of it that way. See
  /// [GlobalLocator.solve] for where this enters and
  /// [commonModeMaxResidualM] for when it is allowed to.
  ///
  /// The physics: two receivers within a few hundred metres of each other see
  /// the same satellites through the same ionosphere with the same broadcast
  /// ephemeris, and those terms dominate the error budget under open sky. They
  /// subtract out of the difference, so the separation is measured better than
  /// either position is known — which is the entire principle differential GNSS
  /// runs on.
  ///
  /// 0.7 rather than the 0.9-plus a survey-grade pair would earn, because this
  /// is the position domain rather than the measurement domain. Two phones
  /// hand back positions their own receivers have already smoothed, by
  /// undisclosed filters, from constellations that may not even be the same set
  /// — so the common part of the error is real and is nowhere near the whole of
  /// it. Erring low costs a little precision; erring high invents it.
  final double commonModeRho;

  /// The gate on [commonModeRho], metres of measured wander.
  ///
  /// Common-mode cancellation is a claim about *why* two receivers are wrong,
  /// and it is only true while the dominant error is the sky. Indoors and in
  /// street canyons the dominant error is multipath, which is a property of the
  /// individual building each phone is standing next to and correlates between
  /// two handsets not at all — one can be reflecting off a lift shaft while the
  /// other has a window. Applying a common-mode credit there would shrink the
  /// stated uncertainty exactly where it is least deserved, which is the failure
  /// this threshold exists to prevent.
  ///
  /// So the credit is earned rather than assumed: both ends must be *observed*
  /// to be wandering less than this before any of their error is treated as
  /// shared. Below the observation threshold ([minResidualPoints]) no credit is
  /// given at all, and the sigma is the plain quadrature sum it has always been.
  final double commonModeMaxResidualM;

  const GnssConfig({
    this.enabled = true,
    this.maxAccuracyM = 20.0,
    this.fixValidity = const Duration(seconds: 10),
    this.frameWindow = const Duration(minutes: 3),
    this.minFramePoints = 8,
    this.minFrameSpreadM = 8.0,
    this.minFrameCoherence = 0.5,
    this.minFrameSigmaRad = 0.09,
    this.minResidualPoints = 8,
    this.commonModeRho = 0.7,
    this.commonModeMaxResidualM = 8.0,
  });
}

/// One phone's position on the Earth, as this device came to know it.
class GlobalFix {
  /// When the fix was *taken*, on this device's sensor clock.
  ///
  /// For our own fixes that is the event timestamp. For the peer's it is the
  /// arrival time minus the age the peer stamped on it — the two phones share no
  /// clock base, so the age is the only part of the peer's timing that can be
  /// carried across.
  final Micros t;

  final double latitude;
  final double longitude;

  /// Horizontal accuracy the receiver claimed, metres.
  final double accuracyM;

  const GlobalFix({
    required this.t,
    required this.latitude,
    required this.longitude,
    required this.accuracyM,
  });
}

/// Where the peer is, solved from two GNSS receivers rather than from dead
/// reckoning.
///
/// The distinguishing property is that **nothing in it accumulates**. A pair who
/// have been walking apart for three hours with no rendezvous get the same
/// answer as a pair who started five seconds ago, because neither phone's error
/// depends on anything it did earlier. That is the entire reason this exists.
class GlobalRelative {
  /// Engine time this was solved at.
  final Micros t;

  /// Peer minus us, metres east and north. A real-world vector: this is the one
  /// quantity in the app that means something off this phone.
  final Vec2 vectorEnu;

  /// The same vector rotated into our own local frame, so it is drop-in
  /// comparable with everything the relative filter produces.
  ///
  /// **Null when the frame rotation has not been solved**, which is the ordinary
  /// state of a pair who have been standing still — the rotation is fitted from
  /// walking and there is nothing to fit. The separation survives that; the
  /// direction does not. See [GlobalLocator.solve].
  final Vec2? vectorLocal;

  /// One-sigma on the whole vector, metres. Both receivers' claimed accuracies
  /// added in quadrature, plus — when there is a rotation at all — what its own
  /// uncertainty costs at this distance.
  ///
  /// This is the positional error of the *vector*, which is what the drift
  /// comparison wants. It is deliberately not what a distance readout wants;
  /// see [separationSigmaM].
  final double sigmaM;

  /// One-sigma on the separation alone, metres: the two receivers' accuracies
  /// in quadrature and nothing else.
  ///
  /// Split out from [sigmaM] because the rotation cost folded into that one is a
  /// *bearing* error. Getting north wrong swings where the peer is drawn; it
  /// does not change how far away they are. Charging it to a distance overstates
  /// the distance's error, which matters now that distances from different
  /// sources are compared against each other by exactly that number.
  final double separationSigmaM;

  /// Rotation taken from our local frame to true north, radians, and its
  /// one-sigma. Solved from our own track against our own fixes. Both null
  /// together with [vectorLocal].
  final double? frameRotationRad;
  final double? frameRotationSigmaRad;

  /// How old each fix was at [t].
  final Duration selfFixAge;
  final Duration peerFixAge;

  /// The worse of the two *effective* accuracies, metres — claimed or measured,
  /// whichever was worse on each end. The honest headline for "how good is the
  /// sky right now", and deliberately not the claimed figure: a receiver that
  /// says 8 m while visibly wandering 25 m is not describing the sky, it is
  /// describing its own optimism.
  final double worstAccuracyM;

  /// What our own receiver was *observed* to be wandering, metres, or null
  /// before enough fixes have accumulated to measure it. See
  /// [GlobalLocator.selfResidualM].
  final double? selfResidualM;

  /// The same for the peer's receiver. See [GlobalLocator.peerResidualM].
  final double? peerResidualM;

  const GlobalRelative({
    required this.t,
    required this.vectorEnu,
    required this.vectorLocal,
    required this.sigmaM,
    required this.separationSigmaM,
    required this.frameRotationRad,
    required this.frameRotationSigmaRad,
    required this.selfFixAge,
    required this.peerFixAge,
    required this.worstAccuracyM,
    required this.selfResidualM,
    required this.peerResidualM,
  });

  double get distanceM => vectorEnu.norm;

  /// Whether this fix can point as well as measure.
  bool get hasBearing => vectorLocal != null;

  /// Whether the separation is smaller than its own one-sigma — i.e. whether
  /// this measurement can tell the peer apart from arm's length at all.
  ///
  /// Two fixes each good to 20 m that land 30 m apart have *not* measured a
  /// 30 m separation. They have measured "somewhere between touching and about
  /// sixty metres", and 30 is merely the middle of it. Printing that middle as a
  /// distance is the one way this source lies, because the reader has no way to
  /// know the number was never distinguishable from zero — which is exactly what
  /// two phones sitting side by side indoors will produce.
  bool get separationIndistinct => distanceM < separationSigmaM;

  /// Bearing to the peer, radians clockwise from **true** north. Unlike every
  /// other bearing in the app this one is absolute, and it is the only one that
  /// survives the two phones never having been aligned.
  double get trueBearingRad => vectorEnu.bearing;

  @override
  String toString() => 'GlobalRelative(${distanceM.toStringAsFixed(1)}m, '
      'bearing ${(trueBearingRad * 180 / math.pi).toStringAsFixed(0)}deg true, '
      '+-${sigmaM.toStringAsFixed(1)}m)';
}

/// One of our own fixes, kept for solving the local frame's rotation.
class _FrameSample {
  final Micros t;
  final Vec2 estimate;
  final Vec2 enu;
  final double accuracyM;

  const _FrameSample(this.t, this.estimate, this.enu, this.accuracyM);
}

/// One of the peer's fixes, kept only to measure how much their receiver
/// wanders. See [GlobalLocator.peerResidualM].
class _PeerSample {
  final Micros t;
  final Vec2 enu;

  const _PeerSample(this.t, this.enu);
}

/// Turns two phones' GNSS fixes into the vector between them.
///
/// ## What is hard about this, and what is not
///
/// The separation is easy: project both fixes onto one tangent plane and
/// subtract. Two receivers a few hundred metres apart share most of their error
/// — the same satellites, the same ionosphere — so the difference is usually
/// better than either fix alone, though nothing here assumes that.
///
/// The *bearing* is the work. The app draws an arrow relative to the way the
/// phone is facing, and this phone's facing is only ever known in its own local
/// frame, whose yaw origin is arbitrary by construction (see [Quat]). A vector
/// in true-north coordinates cannot be drawn against it until the rotation
/// between the two frames is known.
///
/// That rotation is not measured from the magnetometer — the whole design
/// refuses to, and a venue is exactly where it fails. It is *fitted*: our own
/// dead-reckoned track against our own GNSS fixes over the last few minutes, by
/// the same [TrackFit] the truth track scores with. Walking a few dozen metres
/// determines it to a few degrees, and standing still determines it not at all,
/// which the coherence gate detects and refuses rather than guessing.
///
/// ## What this deliberately does not do
///
/// It never touches the relative filter, the PDR chain or [GpsTruth]. The GNSS
/// answer is produced *alongside* the dead-reckoned one and chosen between at
/// the output, so a log recorded outdoors still scores dead reckoning against
/// GPS honestly — feeding the reference into the thing it scores would make
/// every number in that comparison meaningless.
class GlobalLocator {
  final GnssConfig config;

  GlobalLocator({this.config = const GnssConfig()});

  LocalTangentPlane? _plane;
  GlobalFix? _selfFix;
  GlobalFix? _peerFix;
  Vec2? _selfEnu;
  Vec2? _peerEnu;

  final List<_FrameSample> _frameSamples = [];
  final List<_PeerSample> _peerSamples = [];

  double? _frameRotationRad;
  double _frameRotationSigmaRad = double.infinity;
  bool _frameDirty = false;

  double? _selfResidualM;
  double? _peerResidualM;

  int _selfFixes = 0;
  int _peerFixes = 0;

  /// Fixes seen from each end, including ones too poor to use. Counted so a
  /// session where the global tier never engaged can be told apart from one
  /// where the peer was never sending fixes at all.
  int get selfFixCount => _selfFixes;
  int get peerFixCount => _peerFixes;

  /// The tangent plane both phones' fixes are projected onto, or null before the
  /// first usable one of ours.
  LocalTangentPlane? get plane => _plane;

  /// Rotation from our local frame to true north, radians, or null while it has
  /// not been determined. Positive means our frame's "north" is rotated
  /// counter-clockwise of the real one.
  double? get frameRotationRad {
    _refitFrame();
    return _frameRotationRad;
  }

  double get frameRotationSigmaRad {
    _refitFrame();
    return _frameRotationSigmaRad;
  }

  /// How far our own fixes actually scatter about our own dead-reckoned track,
  /// metres RMS, or null before the frame has been fitted even once.
  ///
  /// ## Why this is trusted over the number the receiver reports
  ///
  /// `accuracyM` is a *claim*, and the two platforms do not make the same one.
  /// Android's `Location.accuracy` is a 68% horizontal radius from a receiver
  /// running raw `GPS_PROVIDER`. iOS's `horizontalAccuracy` comes out of
  /// CoreLocation, which fuses wifi and cell into the answer without saying so
  /// and reports the confidence of the *fused* estimate — which indoors is
  /// frequently a cheerful 10 m around a position forty metres from the truth.
  /// Two phones differencing those two numbers in quadrature are combining
  /// statistics that do not mean the same thing.
  ///
  /// This is a *measurement* instead, and it needs nothing from either platform.
  /// [TrackFit] already fits the last few minutes of dead reckoning against the
  /// same window of fixes, and its residual is what is left after the walk has
  /// been explained — which over three minutes, with dead reckoning good to a
  /// couple of metres, is very nearly the receiver's own wander. It was already
  /// being computed for the rotation and thrown away.
  ///
  /// It is a lower bound, not the whole error: a fix cloud sitting steadily
  /// fifteen metres off true has a small residual and a large bias, and nothing
  /// on this phone can see that bias. That is why this *raises* the effective
  /// accuracy and never lowers it.
  double? get selfResidualM {
    _refitFrame();
    return _selfResidualM;
  }

  /// The same quantity for the peer's receiver, metres RMS, or null before
  /// enough of their fixes have arrived.
  ///
  /// Measured differently, because we have no dead-reckoned track for their
  /// phone to fit against — only the fixes themselves. So a constant-velocity
  /// line is fitted through their recent positions and the scatter about *that*
  /// is taken as the wander.
  ///
  /// Detrending matters and its absence would invert the result: raw dispersion
  /// about a centroid reads a peer walking briskly in a straight line as an
  /// enormously noisy receiver, which is the opposite of true and would make the
  /// solution refuse hardest exactly when it works best. A line absorbs steady
  /// motion and leaves the noise.
  ///
  /// What a line does *not* absorb is turning, so a peer walking a circle reads
  /// noisier than they are. That is the acceptable direction to be wrong in —
  /// it widens the stated uncertainty rather than narrowing it — and it is why
  /// no attempt is made to fit anything cleverer than a line.
  double? get peerResidualM => _peerResidualM;

  GlobalFix? get lastSelfFix => _selfFix;
  GlobalFix? get lastPeerFix => _peerFix;

  /// Records one of our own fixes, with what the estimator believed at the same
  /// instant — which is what makes the pair fittable.
  void addSelf(GpsEvent e, {required Vec2 estimate}) {
    _selfFixes++;
    if (!_usable(e.accuracyM)) return;

    _plane ??= LocalTangentPlane.at(e.latitude, e.longitude);
    final enu = _plane!.project(e.latitude, e.longitude);

    _selfFix = GlobalFix(
      t: e.t,
      latitude: e.latitude,
      longitude: e.longitude,
      accuracyM: e.accuracyM,
    );
    _selfEnu = enu;

    _frameSamples.add(_FrameSample(e.t, estimate, enu, e.accuracyM));
    _trim(e.t);
    _frameDirty = true;
  }

  /// Records a fix the peer sent over the link.
  ///
  /// Dropped, not stored, until we have a plane of our own. Without one there is
  /// no shared frame to project it into, and there is no useful answer to be had
  /// from the peer's position alone: this app only ever reports a *relationship*.
  void addPeer(PeerGpsEvent e) {
    _peerFixes++;
    if (!_usable(e.accuracyM)) return;
    final plane = _plane;
    if (plane == null) return;

    _peerFix = GlobalFix(
      // Their clock and ours share no base, so the age they stamped on the fix
      // is the only part of their timing that transfers. Subtracting it here
      // puts the fix on our clock at the moment it was actually taken.
      t: e.t - e.ageMicros,
      latitude: e.latitude,
      longitude: e.longitude,
      accuracyM: e.accuracyM,
    );
    final enu = plane.project(e.latitude, e.longitude);
    _peerEnu = enu;

    // Stamped with the fix's own instant, not its arrival: the residual below
    // is fitted against time, and using arrival times would fold the link's
    // jitter into a number that is supposed to describe their receiver.
    _peerSamples.add(_PeerSample(e.t - e.ageMicros, enu));
    _trimPeer(e.t);
    _peerResidualM =
        _detrendedResidual(_peerSamples, minimum: config.minResidualPoints);
  }

  /// The global answer at [now], or null when it is not available — which is the
  /// normal case indoors and is not an error.
  ///
  /// Null for any of: the feature switched off, or either phone without a recent
  /// usable fix.
  ///
  /// **The frame rotation is no longer a precondition.** It used to be, and that
  /// threw away a good answer to hide a bad one. The rotation decides where the
  /// vector *points*, not how long it is, so a pair who have been standing still
  /// — which is exactly when the rotation cannot be fitted, since it is fitted
  /// from walking — knew their separation perfectly well and were told nothing.
  /// The result now carries the separation always and the local-frame direction
  /// only when it has been earned: [vectorLocal] is null in that case, and no
  /// arrow is drawn from it, which was the original and still-correct concern.
  GlobalRelative? solve(Micros now) {
    if (!config.enabled) return null;

    final self = _selfFix;
    final peer = _peerFix;
    final selfEnu = _selfEnu;
    final peerEnu = _peerEnu;
    if (self == null || peer == null || selfEnu == null || peerEnu == null) {
      return null;
    }

    final validity = config.fixValidity.inMicroseconds;
    final selfAge = now - self.t;
    final peerAge = now - peer.t;
    if (selfAge > validity || peerAge > validity) return null;
    // A fix stamped in the future is a clock fault, not a fresh fix.
    if (selfAge < 0 || peerAge < 0) return null;

    _refitFrame();
    final rotation = _frameRotationRad;

    final enu = peerEnu - selfEnu;
    final distance = enu.norm;

    // Each end's error, taken as the worse of what it claimed and what it was
    // caught doing. See [selfResidualM] for why the claim alone will not do.
    final selfSigma = _effectiveAccuracy(self.accuracyM, _selfResidualM);
    final peerSigma = _effectiveAccuracy(peer.accuracyM, _peerResidualM);

    // The separation part. Nothing about the rotation belongs here — see
    // [GlobalRelative.separationSigmaM].
    final separationSigma = _separationSigma(selfSigma, peerSigma);

    // The rotation's error is a *bearing* error, so what it costs in metres
    // grows with the separation: a 5-degree frame error is 9 cm at a metre and
    // 9 m at a hundred. Added in quadrature on top, for the whole-vector figure.
    final rotationCostM =
        rotation == null ? 0.0 : distance * _frameRotationSigmaRad;
    final sigma = math.sqrt(
        separationSigma * separationSigma + rotationCostM * rotationCostM);

    return GlobalRelative(
      t: now,
      vectorEnu: enu,
      // Our frame rotated counter-clockwise by `rotation` lands on true north,
      // so a true-north vector comes back the other way. See [TrackFit] for the
      // sign convention this shares.
      vectorLocal: rotation == null ? null : enu.rotated(-rotation),
      sigmaM: sigma,
      separationSigmaM: separationSigma,
      frameRotationRad: rotation,
      frameRotationSigmaRad: rotation == null ? null : _frameRotationSigmaRad,
      selfFixAge: Duration(microseconds: selfAge),
      peerFixAge: Duration(microseconds: peerAge),
      worstAccuracyM: math.max(selfSigma, peerSigma),
      selfResidualM: _selfResidualM,
      peerResidualM: _peerResidualM,
    );
  }

  /// What one end's error really is: its claim, or its measured wander,
  /// whichever is worse.
  ///
  /// Never the smaller of the two. A receiver whose fixes sit still is not
  /// thereby accurate — a fix cloud can be tight and biased, and the bias is
  /// invisible from this phone. The measurement can therefore catch optimism and
  /// must never be allowed to manufacture confidence.
  static double _effectiveAccuracy(double claimedM, double? residualM) =>
      residualM == null ? claimedM : math.max(claimedM, residualM);

  /// The two ends' errors combined into one figure for the separation.
  ///
  /// `sqrt(sa^2 + sb^2 - 2*rho*sa*sb)`, which at `rho = 0` is the plain
  /// quadrature sum this used to be unconditionally. The credit is only taken
  /// when both ends have been *observed* to be quiet; see
  /// [GnssConfig.commonModeMaxResidualM] for why an assumed rho would be
  /// actively harmful indoors, which is where this app spends most of its life.
  double _separationSigma(double selfSigma, double peerSigma) {
    final rho = _commonModeRho();
    final variance = selfSigma * selfSigma +
        peerSigma * peerSigma -
        2.0 * rho * selfSigma * peerSigma;
    // Cannot go negative for rho in [0, 1], but the arithmetic is one config
    // typo away from it and a NaN sigma would silently win every selection.
    return math.sqrt(math.max(0.0, variance));
  }

  /// The common-mode credit currently earned, or zero.
  double _commonModeRho() {
    final self = _selfResidualM;
    final peer = _peerResidualM;
    // Unmeasured is not the same as good. Without evidence from both ends the
    // errors are treated as independent, which is the conservative reading and
    // the behaviour this had before any of it was measured.
    if (self == null || peer == null) return 0.0;
    if (self > config.commonModeMaxResidualM) return 0.0;
    if (peer > config.commonModeMaxResidualM) return 0.0;
    return config.commonModeRho.clamp(0.0, 1.0);
  }

  bool _usable(double accuracyM) =>
      accuracyM > 0 && accuracyM <= config.maxAccuracyM;

  void _trim(Micros now) {
    final cutoff = now - config.frameWindow.inMicroseconds;
    var drop = 0;
    while (drop < _frameSamples.length && _frameSamples[drop].t < cutoff) {
      drop++;
    }
    if (drop > 0) _frameSamples.removeRange(0, drop);
  }

  void _trimPeer(Micros now) {
    final cutoff = now - config.frameWindow.inMicroseconds;
    var drop = 0;
    while (drop < _peerSamples.length && _peerSamples[drop].t < cutoff) {
      drop++;
    }
    if (drop > 0) _peerSamples.removeRange(0, drop);
  }

  /// RMS scatter of [samples] about the constant-velocity line through them,
  /// metres, or null when there are too few to say.
  ///
  /// Ordinary least squares on each axis against time, which is the whole model:
  /// a position that changes linearly is a phone walking, and only what is left
  /// over is the receiver. Time is taken relative to the first sample so the
  /// normal equations are conditioned on seconds rather than on microseconds
  /// since boot, whose squares overflow the useful precision of a double.
  static double? _detrendedResidual(List<_PeerSample> samples, {int minimum = 8}) {
    final n = samples.length;
    if (n < minimum) return null;

    final t0 = samples.first.t;
    final ts = [for (final s in samples) (s.t - t0) / 1e6];

    var meanT = 0.0;
    for (final t in ts) {
      meanT += t;
    }
    meanT /= n;

    var stt = 0.0;
    for (final t in ts) {
      final dt = t - meanT;
      stt += dt * dt;
    }

    // Every sample at the same instant. No line to fit, and no motion to
    // remove either, so the plain scatter about the centroid is the answer.
    final degenerate = stt < 1e-9;

    var meanX = 0.0, meanY = 0.0;
    for (final s in samples) {
      meanX += s.enu.x;
      meanY += s.enu.y;
    }
    meanX /= n;
    meanY /= n;

    var slopeX = 0.0, slopeY = 0.0;
    if (!degenerate) {
      var stx = 0.0, sty = 0.0;
      for (var i = 0; i < n; i++) {
        final dt = ts[i] - meanT;
        stx += dt * (samples[i].enu.x - meanX);
        sty += dt * (samples[i].enu.y - meanY);
      }
      slopeX = stx / stt;
      slopeY = sty / stt;
    }

    var sumSq = 0.0;
    for (var i = 0; i < n; i++) {
      final dt = ts[i] - meanT;
      final rx = samples[i].enu.x - (meanX + slopeX * dt);
      final ry = samples[i].enu.y - (meanY + slopeY * dt);
      sumSq += rx * rx + ry * ry;
    }

    final rms = math.sqrt(sumSq / n);
    return rms.isFinite ? rms : null;
  }

  /// Re-solves the local-frame rotation, at most once per fix.
  ///
  /// A previously good rotation is **kept** when a later fit fails. Failure here
  /// means the last few minutes contained no walk to fit — someone sat down —
  /// not that the frames have stopped being related. Discarding it would drop
  /// the whole global tier every time the pair stood still, which is precisely
  /// when they are most likely to be looking at the screen.
  void _refitFrame() {
    if (!_frameDirty) return;
    _frameDirty = false;

    if (_frameSamples.length < config.minFramePoints) return;

    final estimates = [for (final s in _frameSamples) s.estimate];
    final truths = [for (final s in _frameSamples) s.enu];

    final accuracies = [for (final s in _frameSamples) s.accuracyM]..sort();
    final medianAccuracy = accuracies[accuracies.length ~/ 2];

    final fit = TrackFit.solve(
      estimates,
      truths,
      fitScale: false,
      minSpreadM: math.max(config.minFrameSpreadM, 2.0 * medianAccuracy),
      minCoherence: config.minFrameCoherence,
    );
    if (fit == null) return;

    _frameRotationRad = fit.rotationRad;
    _frameRotationSigmaRad = _rotationSigma(fit, truths);

    // Kept rather than discarded with the rest of the fit: this is the only
    // measurement of our own receiver's quality the app ever gets, and it is a
    // by-product of work already being done. See [selfResidualM].
    if (_frameSamples.length >= config.minResidualPoints && fit.rmsM.isFinite) {
      _selfResidualM = fit.rmsM;
    }
  }

  /// How well the fitted rotation is determined, radians.
  ///
  /// A residual of `rms` on a track whose points sit `radius` from its centroid
  /// scatters each point's implied angle by about `rms / radius` — the same
  /// reason a long baseline measures a bearing better than a short one. The
  /// *fitted* angle averages that scatter down over the points, hence the
  /// `sqrt(n)`: taking the per-point figure as the answer's error would report a
  /// 25-degree uncertainty on a three-minute walk that pins the frame to about
  /// two, and the cone drawn from it would swallow the screen.
  ///
  /// Floored, because averaging does not keep paying: the fixes share a
  /// receiver, an ionosphere and a constellation, so their errors are nothing
  /// like independent, and a long enough window would otherwise claim a
  /// precision no consumer GNSS has ever had.
  double _rotationSigma(TrackFit fit, List<Vec2> truths) {
    var cx = 0.0, cy = 0.0;
    for (final p in truths) {
      cx += p.x;
      cy += p.y;
    }
    cx /= truths.length;
    cy /= truths.length;

    var sumSq = 0.0;
    for (final p in truths) {
      final dx = p.x - cx;
      final dy = p.y - cy;
      sumSq += dx * dx + dy * dy;
    }
    final radius = math.sqrt(sumSq / truths.length);
    if (radius < 1e-6) return math.pi;

    final perPoint = fit.rmsM / radius;
    return math.min(
      math.pi,
      math.max(config.minFrameSigmaRad, perPoint / math.sqrt(truths.length)),
    );
  }
}
