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

  const GnssConfig({
    this.enabled = true,
    this.maxAccuracyM = 20.0,
    this.fixValidity = const Duration(seconds: 10),
    this.frameWindow = const Duration(minutes: 3),
    this.minFramePoints = 8,
    this.minFrameSpreadM = 8.0,
    this.minFrameCoherence = 0.5,
    this.minFrameSigmaRad = 0.09,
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
  final Vec2 vectorLocal;

  /// One-sigma on the separation, metres. Both receivers' claimed accuracies
  /// added in quadrature, plus what the frame rotation's own uncertainty costs
  /// at this distance.
  final double sigmaM;

  /// Rotation taken from our local frame to true north, radians, and its
  /// one-sigma. Solved from our own track against our own fixes.
  final double frameRotationRad;
  final double frameRotationSigmaRad;

  /// How old each fix was at [t].
  final Duration selfFixAge;
  final Duration peerFixAge;

  /// The worse of the two claimed accuracies, metres. The honest headline for
  /// "how good is the sky right now".
  final double worstAccuracyM;

  const GlobalRelative({
    required this.t,
    required this.vectorEnu,
    required this.vectorLocal,
    required this.sigmaM,
    required this.frameRotationRad,
    required this.frameRotationSigmaRad,
    required this.selfFixAge,
    required this.peerFixAge,
    required this.worstAccuracyM,
  });

  double get distanceM => vectorEnu.norm;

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

  double? _frameRotationRad;
  double _frameRotationSigmaRad = double.infinity;
  bool _frameDirty = false;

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
    _peerEnu = plane.project(e.latitude, e.longitude);
  }

  /// The global answer at [now], or null when it is not available — which is the
  /// normal case indoors and is not an error.
  ///
  /// Null for any of: the feature switched off, either phone without a recent
  /// usable fix, or the local frame's rotation not yet determined. The last of
  /// those is the interesting one: the separation would be perfectly good
  /// without it, but an arrow drawn against an unknown frame rotation points
  /// somewhere arbitrary, and a confident arrow pointing at a wall is worse than
  /// no arrow at all.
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
    if (rotation == null) return null;

    final enu = peerEnu - selfEnu;
    final distance = enu.norm;

    // The rotation's error is a *bearing* error, so what it costs in metres
    // grows with the separation: a 5-degree frame error is 9 cm at a metre and
    // 9 m at a hundred. Added in quadrature with the two receivers' own claimed
    // accuracies, which are the position part.
    final rotationCostM = distance * _frameRotationSigmaRad;
    final sigma = math.sqrt(self.accuracyM * self.accuracyM +
        peer.accuracyM * peer.accuracyM +
        rotationCostM * rotationCostM);

    return GlobalRelative(
      t: now,
      vectorEnu: enu,
      // Our frame rotated counter-clockwise by `rotation` lands on true north,
      // so a true-north vector comes back the other way. See [TrackFit] for the
      // sign convention this shares.
      vectorLocal: enu.rotated(-rotation),
      sigmaM: sigma,
      frameRotationRad: rotation,
      frameRotationSigmaRad: _frameRotationSigmaRad,
      selfFixAge: Duration(microseconds: selfAge),
      peerFixAge: Duration(microseconds: peerAge),
      worstAccuracyM: math.max(self.accuracyM, peer.accuracyM),
    );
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
