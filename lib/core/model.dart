import 'types.dart';

/// How the user is currently moving.
///
/// This classification is load-bearing, not cosmetic. A naive step detector fires
/// happily while someone bounces in place on a dancefloor for forty minutes and
/// injects hundreds of metres of phantom displacement. Only [walking] contributes
/// translation; everything else is treated as zero displacement.
///
/// There is deliberately no activity taxonomy here — no "dancing", no "running".
/// The only question the estimator ever asks is whether footfalls are carrying
/// the user anywhere, so bouncing on a dancefloor, marching on the spot and
/// shuffling in a queue are all simply [inPlace].
enum MotionState {
  unknown(0),
  still(1),
  walking(2),

  /// Footfalls that are not going anywhere.
  ///
  /// Wire value 3 is retained from the former `dancing` so a phone on an older
  /// build still decodes byte 14 of the state packet correctly.
  inPlace(3),
  stairs(4);

  const MotionState(this.wireValue);
  final int wireValue;

  static MotionState fromWire(int v) =>
      MotionState.values.firstWhere((s) => s.wireValue == v, orElse: () => MotionState.unknown);

  /// Whether displacement accumulated in this state should be trusted.
  bool get contributesDisplacement => this == walking || this == stairs;
}

/// State of the BLE link to the paired phone.
enum LinkState { idle, scanning, connecting, connected, disconnected }

/// How good the current relative estimate is, and where it comes from.
///
/// Tiers degrade gracefully and the UI names the active tier honestly — the
/// moment users catch the app displaying confident nonsense, they uninstall.
enum RangingTier {
  /// True time-of-flight distance and bearing from UWB. Both phones same OS,
  /// both UWB-capable, in range. Also silently recalibrates the PDR heading offset.
  ranged,

  /// Both phones under a sky, exchanging absolute coordinates. The vector
  /// between them is measured rather than accumulated, so it does not care how
  /// long the night has been or when the pair last met.
  ///
  /// Ranked below [ranged] because UWB is centimetres against GNSS's metres, and
  /// above [linked] because a few metres that never grow beats dead reckoning
  /// that has been drifting since the last rendezvous. Available only outdoors,
  /// which is exactly where dead reckoning is least needed and most easily
  /// checked — see [GlobalLocator].
  global,

  /// BLE connected, exchanging dead-reckoned coordinates. The default, and the
  /// only tier available for cross-platform pairs. Must be good enough alone.
  linked,

  /// Link recently lost. Last known vector, shown with its age.
  stale,

  /// No contact for long enough that the vector is only a weak hint.
  lost,
}

/// What each device can actually do. Negotiated per-pair at handshake and never
/// assumed: mid-range Android (the Samsung A55 included) commonly has neither
/// UWB nor a barometer.
class DeviceCapabilities {
  final bool hasUwb;
  final bool hasBarometer;
  final bool hasMagnetometer;
  final bool hasGyroscope;

  /// Whether GNSS is both present and permitted, so a session can carry a truth
  /// track to score dead reckoning against.
  ///
  /// Deliberately **not** carried in the BLE state packet, unlike every other
  /// flag here. Byte 14 is full, and there is nothing for the flag to do: since
  /// the global tier landed the peer's GNSS is very much our business, but it
  /// announces itself by arriving. A [ControlFrameType.gnssFix] frame is proof
  /// the other end has a fix; a capability bit would only ever be a claim that
  /// one might turn up, and the receiving code has to handle its absence either
  /// way. Decoding a packet therefore always yields false. Do not spend a bit
  /// on it.
  final bool hasGps;

  /// Platform identifier. UWB ranging only works between two devices on the
  /// same platform — there is no practical iOS-to-Android UWB interop.
  final String platform;

  const DeviceCapabilities({
    required this.platform,
    this.hasUwb = false,
    this.hasBarometer = false,
    this.hasMagnetometer = true,
    this.hasGyroscope = true,
    this.hasGps = false,
  });

  /// UWB is attempted only when both sides are capable *and* on the same platform.
  bool canRangeWith(DeviceCapabilities peer) =>
      hasUwb && peer.hasUwb && platform == peer.platform;

  /// Relative altitude requires a barometer on both ends.
  bool canCompareAltitudeWith(DeviceCapabilities peer) =>
      hasBarometer && peer.hasBarometer;

  Map<String, dynamic> toJson() => {
        'platform': platform,
        'uwb': hasUwb,
        'baro': hasBarometer,
        'mag': hasMagnetometer,
        'gyro': hasGyroscope,
        'gps': hasGps,
      };

  static DeviceCapabilities fromJson(Map<String, dynamic> j) => DeviceCapabilities(
        platform: j['platform'] as String? ?? 'unknown',
        hasUwb: j['uwb'] as bool? ?? false,
        hasBarometer: j['baro'] as bool? ?? false,
        hasMagnetometer: j['mag'] as bool? ?? true,
        hasGyroscope: j['gyro'] as bool? ?? true,
        hasGps: j['gps'] as bool? ?? false,
      );

  @override
  String toString() => 'DeviceCapabilities($platform, uwb: $hasUwb, baro: $hasBarometer)';
}

/// The peer's self-reported state, as carried in a BLE state packet.
///
/// Positions are in the peer's *own* local frame. Converting into our frame is
/// the fusion filter's job, since the two frames drift apart over the night.
class PeerState {
  final int sequence;
  final Micros peerTime;

  /// Peer's dead-reckoned position in the peer's local frame, metres.
  final Vec2 position;

  /// One-sigma positional uncertainty, metres.
  final double positionSigma;

  /// Peer's heading in its own local frame, radians.
  final double heading;

  /// One-sigma heading uncertainty, radians.
  final double headingSigma;

  /// Barometric pressure in pascals, or null where the device has no barometer.
  final double? pressurePa;

  final int stepCount;
  final MotionState motionState;
  final DeviceCapabilities capabilities;
  final double batteryFraction;

  /// Microseconds of the peer's clock between [earlier] and this packet.
  ///
  /// Not a subtraction, and it must not become one. The wire format carries the
  /// peer's clock as 32 bits of milliseconds, which wraps roughly every 49.7
  /// days of device uptime — rare on a phone that gets rebooted, entirely
  /// possible on one that does not. An unguarded subtraction across that wrap
  /// yields a gap of about minus 49 days, which reads to the relative filter as
  /// the peer having teleported, and the filter would believe it.
  ///
  /// Always non-negative, so a genuinely reordered packet reports an absurdly
  /// large gap rather than a negative one. Reordering is detected from
  /// [sequence] instead, which is what that byte is for.
  Micros elapsedSince(PeerState earlier) =>
      wireElapsedMicros(earlier.peerTime, peerTime);

  /// Packets between this one and [earlier], read off the wrapping sequence
  /// byte. Zero means a duplicate; anything past half the range means the
  /// packets arrived out of order.
  int sequenceGapSince(PeerState earlier) =>
      (sequence - earlier.sequence) & 0xFF;

  const PeerState({
    required this.sequence,
    required this.peerTime,
    required this.position,
    required this.positionSigma,
    required this.heading,
    required this.headingSigma,
    required this.stepCount,
    required this.motionState,
    required this.capabilities,
    this.pressurePa,
    this.batteryFraction = 1.0,
  });

  Map<String, dynamic> toJson() => {
        'seq': sequence,
        'pt': peerTime,
        'p': position.toList(),
        'ps': positionSigma,
        'h': heading,
        'hs': headingSigma,
        if (pressurePa != null) 'pa': pressurePa,
        'steps': stepCount,
        'ms': motionState.wireValue,
        'caps': capabilities.toJson(),
        'batt': batteryFraction,
      };

  static PeerState fromJson(Map<String, dynamic> j) => PeerState(
        sequence: j['seq'] as int,
        peerTime: j['pt'] as int,
        position: Vec2.fromList(j['p'] as List<dynamic>),
        positionSigma: (j['ps'] as num).toDouble(),
        heading: (j['h'] as num).toDouble(),
        headingSigma: (j['hs'] as num).toDouble(),
        pressurePa: (j['pa'] as num?)?.toDouble(),
        stepCount: j['steps'] as int,
        motionState: MotionState.fromWire(j['ms'] as int),
        capabilities: DeviceCapabilities.fromJson(j['caps'] as Map<String, dynamic>),
        batteryFraction: (j['batt'] as num?)?.toDouble() ?? 1.0,
      );
}

/// Elapsed microseconds between two peer clock readings, correct across the
/// 32-bit millisecond wrap the wire format imposes.
///
/// Lives here rather than in the packet codec because the engine has to make the
/// same calculation and must not reach across into the link layer to do it — but
/// the constant is a property of the wire format, so there is exactly one copy.
/// See [PeerState.elapsedSince] for why this is not a subtraction.
Micros wireElapsedMicros(Micros earlier, Micros later) {
  const wrapMs = 0x100000000;
  final deltaMs = ((later ~/ 1000) - (earlier ~/ 1000)) % wrapMs;
  return deltaMs * 1000;
}

/// Discrete things the user does that the engine must react to.
enum UserAction {
  /// Session created or joined; establishes the shared origin.
  sessionStart,

  /// The outdoor calibration walk finished.
  ///
  /// Nothing in the app fires this any more — the walk was removed, and step
  /// length is the population default for everyone. It is kept because it
  /// appears in logs recorded before that, and an action the replayer cannot
  /// decode is a log it cannot open at all.
  calibrationComplete,

  /// "We're together" — the strongest correction available. Relative position
  /// is known to be exactly zero, which resets accumulated drift.
  ///
  /// Note this resets position but *not* heading offset, which only
  /// [UserAction.align] establishes.
  rendezvous,

  /// A bracketed window of the pair walking side by side, which used to observe
  /// the heading offset.
  ///
  /// **Nothing fires these any more and nothing acts on them.** The correction
  /// was removed; shared north now comes only from [UserAction.align]. They are
  /// kept for the same reason [calibrationComplete] is — [UserActionEvent]
  /// decodes an action by name, so deleting the names would make every log
  /// recorded before the removal unopenable rather than merely out of date.
  walkTogetherStart,
  walkTogetherEnd,

  /// "Both phones are pointing the same way, now."
  ///
  /// This is what defines local north, and it is the *only* thing that does.
  /// The session's shared frame is whatever direction the two phones were held
  /// in at this instant; neither phone ever learns, or needs, where the Earth's
  /// north is.
  ///
  /// Deliberately not derived from the magnetometer. Two phones metres apart in
  /// a venue full of steel and speaker magnets do not measure the same magnetic
  /// north, so anchoring each phone to its own reading builds the disagreement
  /// straight into the shared frame — which is the one quantity the whole
  /// relative solution depends on. Agreeing with each other matters here;
  /// agreeing with the Earth does not.
  ///
  /// One phone raises this and the peer applies it too, over the link, so both
  /// latch the same moment rather than two taps a second apart.
  align,

  sessionEnd,
}
