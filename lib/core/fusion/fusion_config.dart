import 'dart:math' as math;

import 'ble_range.dart';

/// Tunables for the relative filter.
///
/// Same provenance rule as [PdrConfig]: every constant says what measured it, or
/// says `STILL A GUESS`. Phase 3 begins with rather more of the latter than the
/// PDR chain did, and for a structural reason — the two-phone link has never
/// carried a real packet between two devices, so nothing here has been scored
/// against a real pair yet. Every number below that describes *the peer* is
/// therefore a guess by construction, and the ones describing our own motion are
/// inherited from constants the PDR chain did measure.
class FusionConfig {
  // --- Initial uncertainty --------------------------------------------------

  /// One-sigma on the relative vector before anything has anchored it, metres.
  ///
  /// Stands in for "unknown". A genuinely infinite prior is the honest
  /// description and is also unusable: it propagates NaN through the first
  /// Kalman gain that divides by the innovation covariance. Large enough that
  /// the first anchoring measurement overwhelms it completely — a rendezvous at
  /// 0.5 m sigma moves the estimate by a factor of 4e6 — and small enough to
  /// stay far from double precision trouble.
  final double initialPositionSigmaM;

  /// One-sigma on the frame offset before it has been observed, radians.
  ///
  /// pi rather than a circular-uniform prior, which has no finite sigma at all.
  /// The distinction matters less than it looks: any value past about 1.5 rad
  /// means the filter will believe the first real observation almost entirely,
  /// which is the correct behaviour when the two phones have never agreed on
  /// north.
  final double initialFrameSigmaRad;

  // --- Rendezvous -----------------------------------------------------------

  /// One-sigma on "we are in the same place", metres.
  ///
  /// Not zero, and it must not be. Two people who have just found each other are
  /// an arm's length apart, not co-located, and a filter told the distance is
  /// exactly zero will happily conclude the residual it cannot explain must be
  /// frame offset instead. 0.5 m is roughly arm's length and is the value the
  /// pre-Phase-3 placeholder in `Engine._applyRendezvous` already used.
  final double rendezvousSigmaM;

  // --- Walking together -----------------------------------------------------

  /// One-sigma on the relative position while the pair walk side by side.
  ///
  /// Looser than [rendezvousSigmaM] because side by side is a metre or two of
  /// separation that varies as they walk, not a handshake.
  final double walkTogetherSigmaM;

  /// Net displacement each phone must have accumulated over the window before
  /// the directions of the two paths are compared, metres.
  ///
  /// The update reads an *angle* between two displacement vectors, and the angle
  /// between two short vectors is mostly the angle between their errors. At 5 m
  /// with a per-step cross-track error of a few tens of centimetres the
  /// direction is good to a few degrees; at 1 m it is not determined at all.
  ///
  /// STILL A GUESS in the sense that no two-phone walk has been recorded, but
  /// the 5 m figure is not arbitrary — it is the distance at which the PDR
  /// chain's own per-step heading sigma stops dominating the path direction.
  final double walkTogetherMinDisplacementM;

  /// One-sigma on the frame offset observed by one walk-together window.
  ///
  /// STILL A GUESS. Two people walking "together" do not walk on parallel
  /// lines — they converge, diverge, and swap sides — and the spread of that is
  /// exactly what this number is, so it cannot be derived from sensor specs. It
  /// needs one recording of two phones walking a straight line side by side.
  final double walkTogetherHeadingSigmaRad;

  // --- Frame drift ----------------------------------------------------------

  /// Random-walk intensity on the frame offset, radians per root second.
  ///
  /// The two phones' yaw origins wander apart because each one's gyro bias is
  /// integrated independently, and this is what charges the filter for that
  /// between corrections. Modelled as a random walk rather than a ramp: a bias
  /// really does produce a ramp, but its sign and size are unknown and change
  /// with temperature, so a random walk is the honest description of a drift
  /// whose direction we cannot predict.
  ///
  /// STILL A GUESS, but no longer an unmeasurable one — `GpsComparison`
  /// .headingDriftRadPerMin now measures exactly this quantity for one phone
  /// from a walk under a clear sky, and two independent phones drift as the root
  /// of twice one phone's rate. Seeded at 0.01 rad/sqrt(s), which charges about
  /// 4.5 degrees after one minute and 35 degrees after an hour.
  final double frameDriftRadPerRootSec;

  // --- UWB ------------------------------------------------------------------

  /// One-sigma on a UWB range, metres. Vendor figures for U1-class hardware are
  /// around 10 cm in line of sight; 0.3 m allows for a body in the way.
  final double uwbRangeSigmaM;

  /// One-sigma on a UWB azimuth, radians.
  ///
  /// Deliberately pessimistic at ~11 degrees. UWB direction needs the two
  /// devices roughly facing each other and degrades sharply off-axis, and unlike
  /// range it has no internal consistency check.
  final double uwbAzimuthSigmaRad;

  /// Below this separation a bearing measurement is dropped, metres.
  ///
  /// The bearing Jacobian goes as 1/distance, so at half a metre a tenth of a
  /// degree of real error asks the filter to move the estimate by more than the
  /// whole separation. Refusing the update is right: at that range the pair can
  /// see each other and the vector is not what they need anyway.
  final double minBearingDistanceM;

  // --- Peer motion ----------------------------------------------------------

  /// Largest gap between peer packets that is still treated as one hop of the
  /// peer's path, seconds.
  ///
  /// Past this the peer's reported position has moved by an unknown route rather
  /// than a straight line, and — more importantly — the frame offset has had
  /// time to drift, so the rotation applied to the hop is the wrong one. The hop
  /// is still applied, because dropping it would silently discard real motion,
  /// but see `RelativeEkf.predictPeer`: it is charged the extra uncertainty.
  final double peerHopMaxSeconds;

  /// Floor on the uncertainty charged to one peer hop, metres.
  ///
  /// The peer's own sigma arrives in the packet, and the honest incremental
  /// noise is the *growth* in it between packets. That growth is zero while the
  /// peer stands still and can be zero across a hop where the peer's sigma
  /// happens to be quantised flat by the 1 cm wire resolution, and a hop with
  /// exactly zero process noise makes the filter briefly certain of something it
  /// has no right to be.
  final double minPeerHopSigmaM;

  // --- BLE signal strength --------------------------------------------------

  /// How a signal strength becomes a distance and a sigma. See [BleRangeConfig].
  final BleRangeConfig bleRange;

  /// Floor on the sigma of a BLE proximity update, metres.
  ///
  /// The same arm's-length argument as [rendezvousSigmaM], and the same value.
  /// Two phones reading a sub-metre range are in the same hands or the same
  /// pocket, and a filter told the separation is *exactly* zero starts
  /// attributing the residual it cannot explain to frame offset instead.
  final double bleProximityMinSigmaM;

  /// Slack on the one-sided gate in [RelativeEkf.updateBleRange], metres.
  ///
  /// RSSI error is one-sided in the physical sense — bodies, pockets, walls and
  /// antenna orientation only ever *attenuate* — so a reading that says the peer
  /// is further away than the filter believes carries almost no information,
  /// while one that says nearer is hard to fake. The update is therefore allowed
  /// to pull the pair together freely and to push them apart only within this
  /// slack, which exists so that a pair genuinely walking apart is not
  /// permanently pinned by a stale belief.
  final double bleInnovationToleranceM;

  /// How many sigma of disagreement between a BLE reading and the current belief
  /// are tolerated before the reading is discarded.
  ///
  /// This is what makes an *automatic* correction safe. Every other measurement
  /// in the system has either a user behind it or an internal consistency check;
  /// signal strength has neither, so it is the one input that has to prove it is
  /// not contradicting everything else before it is believed.
  ///
  /// Note the gate widens as the filter loses confidence, which is the correct
  /// behaviour and also its main limitation: a filter that has drifted badly has
  /// a large [positionSigmaM] and will accept the correction, but a filter that
  /// is *confidently* wrong will refuse it. That case is what the manual
  /// "We're together" button is for — it bypasses the gate, because a human
  /// asserting the two phones are touching outranks the filter.
  final double bleGateSigmas;

  const FusionConfig({
    this.initialPositionSigmaM = 1000.0,
    this.initialFrameSigmaRad = math.pi,
    this.rendezvousSigmaM = 0.5,
    this.walkTogetherSigmaM = 2.0,
    this.walkTogetherMinDisplacementM = 5.0,
    this.walkTogetherHeadingSigmaRad = 0.20,
    this.frameDriftRadPerRootSec = 0.01,
    this.uwbRangeSigmaM = 0.3,
    this.uwbAzimuthSigmaRad = 0.20,
    this.minBearingDistanceM = 1.0,
    this.peerHopMaxSeconds = 10.0,
    this.minPeerHopSigmaM = 0.1,
    this.bleRange = const BleRangeConfig(),
    this.bleProximityMinSigmaM = 0.5,
    this.bleInnovationToleranceM = 1.0,
    this.bleGateSigmas = 5.0,
  });
}
