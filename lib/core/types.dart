import 'dart:math' as math;

/// Time is always microseconds taken from the *hardware sensor clock*, never from
/// wall clock or from arrival time in Dart. Sample arrival is jittery enough to
/// corrupt gyro integration and step timing, so the native layer forwards the
/// sensor timestamp and everything downstream uses only that.
typedef Micros = int;

const double kMicrosPerSecond = 1e6;

/// Standard gravity, used to sanity-check accelerometer magnitude.
const double kGravity = 9.80665;

class Vec3 {
  final double x;
  final double y;
  final double z;

  const Vec3(this.x, this.y, this.z);

  static const Vec3 zero = Vec3(0, 0, 0);

  double get norm => math.sqrt(x * x + y * y + z * z);

  Vec3 operator +(Vec3 o) => Vec3(x + o.x, y + o.y, z + o.z);
  Vec3 operator -(Vec3 o) => Vec3(x - o.x, y - o.y, z - o.z);
  Vec3 operator *(double s) => Vec3(x * s, y * s, z * s);
  Vec3 operator /(double s) => Vec3(x / s, y / s, z / s);
  Vec3 operator -() => Vec3(-x, -y, -z);

  double dot(Vec3 o) => x * o.x + y * o.y + z * o.z;

  Vec3 cross(Vec3 o) => Vec3(
        y * o.z - z * o.y,
        z * o.x - x * o.z,
        x * o.y - y * o.x,
      );

  Vec3 normalized() {
    final n = norm;
    return n == 0 ? Vec3.zero : this / n;
  }

  List<double> toList() => [x, y, z];

  static Vec3 fromList(List<dynamic> l) =>
      Vec3((l[0] as num).toDouble(), (l[1] as num).toDouble(), (l[2] as num).toDouble());

  @override
  String toString() =>
      'Vec3(${x.toStringAsFixed(4)}, ${y.toStringAsFixed(4)}, ${z.toStringAsFixed(4)})';

  @override
  bool operator ==(Object other) =>
      other is Vec3 && other.x == x && other.y == y && other.z == z;

  @override
  int get hashCode => Object.hash(x, y, z);
}

/// Unit quaternion, `w` scalar-first, describing the rotation from the device
/// body frame to a gravity-aligned reference frame with an arbitrary yaw origin.
///
/// The yaw origin being arbitrary is deliberate: we deliberately avoid the
/// platform's magnetometer-fused attitude because a club's speaker magnets make
/// it confidently wrong. Yaw is instead corrected by our own gated pipeline.
class Quat {
  final double w;
  final double x;
  final double y;
  final double z;

  const Quat(this.w, this.x, this.y, this.z);

  static const Quat identity = Quat(1, 0, 0, 0);

  double get norm => math.sqrt(w * w + x * x + y * y + z * z);

  Quat normalized() {
    final n = norm;
    if (n == 0) return identity;
    return Quat(w / n, x / n, y / n, z / n);
  }

  Quat get conjugate => Quat(w, -x, -y, -z);

  Quat operator *(Quat o) => Quat(
        w * o.w - x * o.x - y * o.y - z * o.z,
        w * o.x + x * o.w + y * o.z - z * o.y,
        w * o.y - x * o.z + y * o.w + z * o.x,
        w * o.z + x * o.y - y * o.x + z * o.w,
      );

  /// Rotates [v] from the body frame into the reference frame.
  Vec3 rotate(Vec3 v) {
    // v' = v + 2 * q_vec x (q_vec x v + w * v)
    final qv = Vec3(x, y, z);
    final t = qv.cross(v) + v * w;
    return v + qv.cross(t) * 2.0;
  }

  /// Yaw about the reference-frame vertical, in radians, wrapped to (-pi, pi].
  ///
  /// Only meaningful as a *relative* measure since the yaw origin is arbitrary.
  double get yaw => math.atan2(2 * (w * z + x * y), 1 - 2 * (y * y + z * z));

  double get pitch {
    final s = 2 * (w * y - z * x);
    return math.asin(s.clamp(-1.0, 1.0));
  }

  List<double> toList() => [w, x, y, z];

  static Quat fromList(List<dynamic> l) => Quat(
        (l[0] as num).toDouble(),
        (l[1] as num).toDouble(),
        (l[2] as num).toDouble(),
        (l[3] as num).toDouble(),
      );

  @override
  String toString() => 'Quat(${w.toStringAsFixed(4)}, ${x.toStringAsFixed(4)}, '
      '${y.toStringAsFixed(4)}, ${z.toStringAsFixed(4)})';

  @override
  bool operator ==(Object other) =>
      other is Quat && other.w == w && other.x == x && other.y == y && other.z == z;

  @override
  int get hashCode => Object.hash(w, x, y, z);
}

/// A 2D position in a session-local frame: metres east/north of the shared
/// origin, which is fixed by the pair's most recent rendezvous.
///
/// "North" here means the calibrated common reference the two phones agreed on,
/// not necessarily true north. Only the agreement matters.
class Vec2 {
  final double x;
  final double y;

  const Vec2(this.x, this.y);

  static const Vec2 zero = Vec2(0, 0);

  double get norm => math.sqrt(x * x + y * y);
  double get bearing => math.atan2(x, y); // clockwise from +y

  Vec2 operator +(Vec2 o) => Vec2(x + o.x, y + o.y);
  Vec2 operator -(Vec2 o) => Vec2(x - o.x, y - o.y);
  Vec2 operator *(double s) => Vec2(x * s, y * s);
  Vec2 operator -() => Vec2(-x, -y);

  /// Rotates counter-clockwise by [radians].
  Vec2 rotated(double radians) {
    final c = math.cos(radians);
    final s = math.sin(radians);
    return Vec2(x * c - y * s, x * s + y * c);
  }

  List<double> toList() => [x, y];

  static Vec2 fromList(List<dynamic> l) =>
      Vec2((l[0] as num).toDouble(), (l[1] as num).toDouble());

  @override
  String toString() => 'Vec2(${x.toStringAsFixed(2)}, ${y.toStringAsFixed(2)})';

  @override
  bool operator ==(Object other) => other is Vec2 && other.x == x && other.y == y;

  @override
  int get hashCode => Object.hash(x, y);
}

/// Wraps an angle to (-pi, pi]. Used everywhere headings are differenced —
/// forgetting to wrap is the classic source of 360-degree jumps in the filter.
double wrapPi(double radians) {
  var a = radians % (2 * math.pi);
  if (a > math.pi) a -= 2 * math.pi;
  if (a <= -math.pi) a += 2 * math.pi;
  return a;
}

/// Shortest signed difference `a - b`, wrapped to (-pi, pi].
double angleDiff(double a, double b) => wrapPi(a - b);

/// Running circular mean of angles, with optional weighting and time decay.
///
/// Angles do not average arithmetically — the mean of 179 and -179 degrees is
/// 180, not 0 — so they are summed as unit vectors and the mean read back off
/// the resultant. The length of that resultant, [concentration], doubles as the
/// confidence: 1 means every sample agreed, 0 means they cancelled out.
///
/// ## Axial mode
///
/// Set [harmonic] to 2 for quantities defined only up to 180 degrees, such as
/// the principal axis of an ellipse. Angles are doubled before accumulation and
/// halved on read, which makes 10 degrees and 190 degrees the same observation
/// instead of opposite ones.
///
/// This is not a nicety. `TravelDirectionEstimator` fits a *line*, and its sign
/// is chosen by continuity with the previous estimate — a test that is exactly
/// degenerate at a 90-degree turn. Measured on the synthetic rectangular loop:
/// directional concentration collapses to **r = 0.023** while the axial
/// concentration of the same samples is **r = 0.896**, with only 2 sign flips in
/// 5356 estimates, all of them at corners. Accumulated directionally the signal
/// looks like noise; accumulated axially it is one of the cleanest numbers in
/// the pipeline. The 180-degree choice is a separate problem and is not solved
/// by averaging harder.
class CircularAccumulator {
  /// 1 for directions, 2 for axes. See the class comment.
  final int harmonic;

  /// Time for the influence of a sample to halve. Null disables decay, making
  /// this a plain running mean over everything ever added.
  ///
  /// Decay rather than a sliding window because the quantity being tracked
  /// drifts slowly and a window boundary would let a single stale sample fall
  /// out and jump the answer.
  final Duration? halfLife;

  double _sumSin = 0;
  double _sumCos = 0;
  double _sumWeight = 0;
  Micros? _lastDecay;

  CircularAccumulator({this.harmonic = 1, this.halfLife});

  /// Number of samples added since the last [reset], undecayed. Decay changes
  /// how much each sample *counts*, not whether it happened.
  int get count => _count;
  int _count = 0;

  /// Total weight currently in the accumulator, after decay.
  double get weight => _sumWeight;

  /// Resultant length in [0, 1]. This is the confidence: how much the samples
  /// agreed with each other, independent of how many there were.
  double get concentration {
    if (_sumWeight <= 0) return 0;
    final r = math.sqrt(_sumSin * _sumSin + _sumCos * _sumCos) / _sumWeight;
    return r.clamp(0.0, 1.0);
  }

  /// Circular mean, or null when nothing has been added or the samples cancelled
  /// exactly. In axial mode the result is wrapped to (-pi/2, pi/2].
  double? get mean {
    if (_sumWeight <= 0) return null;
    if (_sumSin == 0 && _sumCos == 0) return null;
    return wrapPi(math.atan2(_sumSin, _sumCos)) / harmonic;
  }

  /// Adds one angle. [weight] lets a more trustworthy sample count for more —
  /// the misalignment pipeline passes travel coherence here, so a well
  /// determined axis outvotes a marginal one rather than merely outnumbering it.
  void add(double radians, {double weight = 1.0, Micros? t}) {
    if (weight <= 0) return;
    if (t != null) _decayTo(t);
    _sumSin += math.sin(radians * harmonic) * weight;
    _sumCos += math.cos(radians * harmonic) * weight;
    _sumWeight += weight;
    _count++;
  }

  /// Applies decay up to [t] without adding anything, so that confidence falls
  /// while no samples are arriving rather than sitting frozen at its last value.
  void decayTo(Micros t) => _decayTo(t);

  void _decayTo(Micros t) {
    final hl = halfLife;
    final last = _lastDecay;
    _lastDecay = t;
    if (hl == null || last == null) return;
    final dt = t - last;
    if (dt <= 0) return;
    final factor = math.pow(0.5, dt / hl.inMicroseconds).toDouble();
    _sumSin *= factor;
    _sumCos *= factor;
    _sumWeight *= factor;
  }

  void reset() {
    _sumSin = 0;
    _sumCos = 0;
    _sumWeight = 0;
    _count = 0;
    _lastDecay = null;
  }
}

/// Circular mean of a fixed collection, or null if it is empty or cancels.
/// See [CircularAccumulator] for [harmonic].
double? circularMean(Iterable<double> radians, {int harmonic = 1}) {
  final acc = CircularAccumulator(harmonic: harmonic);
  for (final a in radians) {
    acc.add(a);
  }
  return acc.mean;
}

/// Resultant length of a fixed collection, in [0, 1].
double circularConcentration(Iterable<double> radians, {int harmonic = 1}) {
  final acc = CircularAccumulator(harmonic: harmonic);
  for (final a in radians) {
    acc.add(a);
  }
  return acc.concentration;
}

/// Which paired phone an event, a filter or a drawn dot belongs to.
///
/// Wraps [PairedSession.id] — the first sixteen hex characters of the SHA-256 of
/// the pairing's session key — so the identifier the radio, the store and the
/// estimator use is literally the same string. An extension type rather than a
/// class because it must be free: it is a map key on every peer-scoped event,
/// and at ten members that is ten filters looked up twice a second.
///
/// ## Why [solo] exists
///
/// Every event that names a peer used to name it by not having to: there was one
/// peer, so `_peer` was a field. Logs recorded before this carry no identifier at
/// all, and a log the replayer cannot open is a walk that stops existing — so a
/// peer-scoped event decoded without one takes [solo], and a single-peer session
/// replays byte for byte the way it always did.
///
/// It is a real id, not a null in disguise: a session that never joins a group
/// runs its one track under [solo] and nothing downstream needs a special case.
extension type const PeerId(String value) implements Object {
  /// The identifier of the only peer there is, for a pairing that belongs to no
  /// group and for every log recorded before groups existed.
  static const PeerId solo = PeerId('solo');

  bool get isSolo => value == solo.value;
}
