import 'model.dart';
import 'types.dart';

/// Everything that can happen, as one timestamped union.
///
/// The entire estimation core is a pure function of a stream of these. Sensor
/// samples, BLE packets, UWB fixes and user taps all arrive the same way, which
/// is what makes a recorded night replayable on a laptop through the identical
/// code path that ran on the phone.
///
/// Two rules keep that property true, and breaking either one silently destroys
/// the ability to reproduce a bug:
///   1. [t] comes from the hardware sensor clock, never `DateTime.now()`.
///   2. Nothing downstream of the engine may consult a clock of its own.
sealed class Event {
  /// Microseconds on the device's monotonic sensor clock.
  final Micros t;

  const Event(this.t);

  /// Short stable tag used as the log discriminator. Changing one of these
  /// invalidates existing fixture logs, so treat them as a wire format.
  String get kind;

  Map<String, dynamic> toJson();

  static Event fromJson(Map<String, dynamic> j) {
    final t = j['t'] as Micros;
    return switch (j['e'] as String) {
      ImuEvent.tag => ImuEvent.fromJson(t, j),
      MagEvent.tag => MagEvent.fromJson(t, j),
      BaroEvent.tag => BaroEvent.fromJson(t, j),
      AttitudeEvent.tag => AttitudeEvent.fromJson(t, j),
      GpsEvent.tag => GpsEvent.fromJson(t, j),
      LinkEvent.tag => LinkEvent.fromJson(t, j),
      PeerPacketEvent.tag => PeerPacketEvent.fromJson(t, j),
      PeerGpsEvent.tag => PeerGpsEvent.fromJson(t, j),
      UwbEvent.tag => UwbEvent.fromJson(t, j),
      RelayedPeerEvent.tag => RelayedPeerEvent.fromJson(t, j),
      UserActionEvent.tag => UserActionEvent.fromJson(t, j),
      final unknown => throw FormatException('Unknown event kind "$unknown"'),
    };
  }
}

/// Accelerometer and gyroscope, delivered together at the same timestamp.
///
/// [accel] includes gravity (raw accelerometer, not linear acceleration) because
/// step detection keys off the total magnitude, and gravity is also our vertical
/// reference.
///
/// The convention is Android's: proper acceleration, so a device at rest reads
/// +g along whichever axis points up. iOS reconstructs it as
/// `-(gravity + userAcceleration) * 9.80665` — the sum is the raw reading, and
/// the negation matters, since CoreMotion reports -1 g on z where Android
/// reports +9.81 for the same phone lying face up on the same table.
class ImuEvent extends Event {
  static const tag = 'imu';

  /// m/s^2, device body frame, gravity included.
  final Vec3 accel;

  /// rad/s, device body frame.
  final Vec3 gyro;

  const ImuEvent(super.t, {required this.accel, required this.gyro});

  @override
  String get kind => tag;

  @override
  Map<String, dynamic> toJson() =>
      {'t': t, 'e': tag, 'a': accel.toList(), 'g': gyro.toList()};

  static ImuEvent fromJson(Micros t, Map<String, dynamic> j) => ImuEvent(
        t,
        accel: Vec3.fromList(j['a'] as List<dynamic>),
        gyro: Vec3.fromList(j['g'] as List<dynamic>),
      );
}

/// Raw magnetometer, in microtesla.
///
/// Deliberately uncalibrated where the platform offers a choice: we run our own
/// anomaly gate rather than trusting the OS, because a venue full of speaker
/// magnets and lighting rigs produces readings that are not merely noisy but
/// confidently wrong, and the OS filter has no way to know that.
class MagEvent extends Event {
  static const tag = 'mag';

  /// microtesla, device body frame, exactly as the sensor reported it —
  /// including the device's own hard-iron offset where [bias] is non-null.
  /// Consumers want `field - bias`; `HeadingTracker.correctedField` does it.
  final Vec3 field;

  /// Hard-iron bias estimate reported by the platform, if any. Android's
  /// uncalibrated magnetometer supplies it; iOS does not, and there the raw
  /// reading is already factory-corrected.
  final Vec3? bias;

  const MagEvent(super.t, {required this.field, this.bias});

  /// Field strength, microtesla. Earth's is roughly 25-65 uT depending on
  /// latitude; a reading far outside that means we are next to something
  /// ferrous and the sample must be rejected.
  double get magnitude => field.norm;

  @override
  String get kind => tag;

  @override
  Map<String, dynamic> toJson() => {
        't': t,
        'e': tag,
        'm': field.toList(),
        if (bias != null) 'b': bias!.toList(),
      };

  static MagEvent fromJson(Micros t, Map<String, dynamic> j) => MagEvent(
        t,
        field: Vec3.fromList(j['m'] as List<dynamic>),
        bias: j['b'] == null ? null : Vec3.fromList(j['b'] as List<dynamic>),
      );
}

/// Barometric pressure, pascals. Absent on much of mid-range Android.
///
/// Only ever used as a *difference* between the two phones, which cancels the
/// weather and needs no calibration. Roughly 12 Pa per metre of altitude.
class BaroEvent extends Event {
  static const tag = 'baro';

  final double pressurePa;

  const BaroEvent(super.t, {required this.pressurePa});

  @override
  String get kind => tag;

  @override
  Map<String, dynamic> toJson() => {'t': t, 'e': tag, 'p': pressurePa};

  static BaroEvent fromJson(Micros t, Map<String, dynamic> j) =>
      BaroEvent(t, pressurePa: (j['p'] as num).toDouble());
}

/// Platform-fused device attitude in a gravity-aligned frame whose yaw origin is
/// arbitrary and drifts slowly.
///
/// Sourced from Android `TYPE_GAME_ROTATION_VECTOR` and iOS
/// `CMAttitudeReferenceFrameXArbitraryZVertical` — specifically the variants that
/// exclude the magnetometer. Absolute yaw is recovered separately through our own
/// gated correction pipeline.
class AttitudeEvent extends Event {
  static const tag = 'att';

  final Quat attitude;

  /// Platform's own accuracy estimate in radians, where available.
  final double? accuracyRad;

  const AttitudeEvent(super.t, {required this.attitude, this.accuracyRad});

  @override
  String get kind => tag;

  @override
  Map<String, dynamic> toJson() => {
        't': t,
        'e': tag,
        'q': attitude.toList(),
        if (accuracyRad != null) 'acc': accuracyRad,
      };

  static AttitudeEvent fromJson(Micros t, Map<String, dynamic> j) => AttitudeEvent(
        t,
        attitude: Quat.fromList(j['q'] as List<dynamic>),
        accuracyRad: (j['acc'] as num?)?.toDouble(),
      );
}

/// GNSS fix. Only expected outdoors, where it feeds the satellite fallback and
/// the offline truth track. It used to also drive the calibration walk that
/// solved step length; that walk is gone, and nothing measured here reaches the
/// estimator — see [GpsTruth], which is a sink by design.
class GpsEvent extends Event {
  static const tag = 'gps';

  final double latitude;
  final double longitude;

  /// Horizontal accuracy, metres.
  final double accuracyM;

  /// Course over ground, radians clockwise from true north. Null when stationary,
  /// since course is meaningless below walking speed.
  final double? courseRad;

  final double? speedMps;

  const GpsEvent(
    super.t, {
    required this.latitude,
    required this.longitude,
    required this.accuracyM,
    this.courseRad,
    this.speedMps,
  });

  @override
  String get kind => tag;

  @override
  Map<String, dynamic> toJson() => {
        't': t,
        'e': tag,
        'lat': latitude,
        'lon': longitude,
        'acc': accuracyM,
        if (courseRad != null) 'crs': courseRad,
        if (speedMps != null) 'spd': speedMps,
      };

  static GpsEvent fromJson(Micros t, Map<String, dynamic> j) => GpsEvent(
        t,
        latitude: (j['lat'] as num).toDouble(),
        longitude: (j['lon'] as num).toDouble(),
        accuracyM: (j['acc'] as num).toDouble(),
        courseRad: (j['crs'] as num?)?.toDouble(),
        speedMps: (j['spd'] as num?)?.toDouble(),
      );
}

/// BLE connection state change, plus RSSI samples while connected.
///
/// RSSI is never used as a distance metric — in a packed room it is worthless for
/// that. It is used for exactly one thing: detecting "these two phones are within
/// touching distance", which gates the automatic rendezvous reset. That is a
/// question RSSI can actually answer.
/// A peer-scoped event: one that says something about a particular paired
/// phone rather than about this one.
///
/// [peerId] is written to the log only when it is not [PeerId.solo], and read
/// back as [PeerId.solo] when absent. That is the whole migration: every log
/// recorded before groups existed decodes into a single-peer session and
/// replays exactly as it did, while a group session names its members
/// explicitly.
///
/// Deliberately **not** declared `on Event`. An on-clause would make this a
/// subtype of the sealed [Event] hierarchy, and every exhaustive switch over
/// events in the project would stop compiling with no way to satisfy it.
mixin PeerScoped {
  PeerId get peerId;
}

class LinkEvent extends Event with PeerScoped {
  static const tag = 'link';

  @override
  final PeerId peerId;

  final LinkState state;

  /// dBm, when connected.
  final int? rssi;

  const LinkEvent(super.t, {required this.state, this.rssi, this.peerId = PeerId.solo});

  @override
  String get kind => tag;

  @override
  Map<String, dynamic> toJson() =>
      {'t': t, 'e': tag, 's': state.name, if (rssi != null) 'r': rssi, ...?_peerJson(peerId)};

  static LinkEvent fromJson(Micros t, Map<String, dynamic> j) => LinkEvent(
        t,
        state: LinkState.values.byName(j['s'] as String),
        rssi: j['r'] as int?,
        peerId: _peerFrom(j),
      );
}

/// A decoded state packet received from the paired phone.
class PeerPacketEvent extends Event with PeerScoped {
  static const tag = 'peer';

  @override
  final PeerId peerId;

  final PeerState state;

  const PeerPacketEvent(super.t, {required this.state, this.peerId = PeerId.solo});

  @override
  String get kind => tag;

  @override
  Map<String, dynamic> toJson() =>
      {'t': t, 'e': tag, 'st': state.toJson(), ...?_peerJson(peerId)};

  static PeerPacketEvent fromJson(Micros t, Map<String, dynamic> j) => PeerPacketEvent(
        t,
        state: PeerState.fromJson(j['st'] as Map<String, dynamic>),
        peerId: _peerFrom(j),
      );
}

/// A GNSS fix the peer sent us over the link.
///
/// Carried as its own event rather than as a field on [PeerPacketEvent] because
/// the two travel at different rates and in different frames: the state packet
/// is 2 Hz of *relative* dead reckoning that must stay inside the 20-byte BLE
/// payload floor, while this is a slower trickle of *absolute* coordinates that
/// would not fit beside it.
///
/// [t] is when the frame arrived on our sensor clock. The fix itself is older by
/// [ageMicros], which is the only part of the peer's timing that transfers — the
/// two phones stamp their events with their own monotonic uptimes and share no
/// clock base at all.
class PeerGpsEvent extends Event with PeerScoped {
  static const tag = 'peergps';

  @override
  final PeerId peerId;

  final double latitude;
  final double longitude;

  /// Horizontal accuracy the peer's receiver claimed, metres.
  final double accuracyM;

  /// How old the fix already was when the peer sent it, microseconds.
  final Micros ageMicros;

  const PeerGpsEvent(
    super.t, {
    required this.latitude,
    required this.longitude,
    required this.accuracyM,
    this.ageMicros = 0,
    this.peerId = PeerId.solo,
  });

  @override
  String get kind => tag;

  @override
  Map<String, dynamic> toJson() => {
        't': t,
        'e': tag,
        'lat': latitude,
        'lon': longitude,
        'acc': accuracyM,
        'age': ageMicros,
        ...?_peerJson(peerId),
      };

  static PeerGpsEvent fromJson(Micros t, Map<String, dynamic> j) => PeerGpsEvent(
        t,
        latitude: (j['lat'] as num).toDouble(),
        longitude: (j['lon'] as num).toDouble(),
        accuracyM: (j['acc'] as num).toDouble(),
        ageMicros: (j['age'] as num?)?.toInt() ?? 0,
        peerId: _peerFrom(j),
      );
}

/// A UWB ranging fix: true time-of-flight distance, and bearing where available.
///
/// The bearing matters more than the distance in the long run. It observes the
/// heading offset between the two phones' local frames, and that correction keeps
/// paying off after UWB drops back out of range.
class UwbEvent extends Event with PeerScoped {
  static const tag = 'uwb';

  @override
  final PeerId peerId;

  /// Metres.
  final double distanceM;

  /// Horizontal angle to the peer in our device frame, radians. Null often:
  /// direction needs the devices roughly facing each other, so treat it as
  /// intermittently available even on hardware that supports it.
  final double? azimuthRad;

  final double? elevationRad;

  const UwbEvent(
    super.t, {
    required this.distanceM,
    this.azimuthRad,
    this.elevationRad,
    this.peerId = PeerId.solo,
  });

  @override
  String get kind => tag;

  @override
  Map<String, dynamic> toJson() => {
        't': t,
        'e': tag,
        'd': distanceM,
        if (azimuthRad != null) 'az': azimuthRad,
        if (elevationRad != null) 'el': elevationRad,
        ...?_peerJson(peerId),
      };

  static UwbEvent fromJson(Micros t, Map<String, dynamic> j) => UwbEvent(
        t,
        distanceM: (j['d'] as num).toDouble(),
        azimuthRad: (j['az'] as num?)?.toDouble(),
        elevationRad: (j['el'] as num?)?.toDouble(),
        peerId: _peerFrom(j),
      );
}

/// Something the user did. Recorded in the log so a replay reproduces the same
/// corrections at the same moments as the live session.
/// A friend's position, forwarded to us by another member of the group.
///
/// [peerId] is who this is **about** — the origin — and [viaPeerId] is who
/// handed it to us. Both matter: the first says which filter it belongs to, the
/// second says whose frame [position] is expressed in, and getting them the
/// wrong way round would place a friend at the relay's own position.
///
/// [position] is in the **relayer's** local frame, not ours and not the
/// origin's. Composing it into ours needs our filter for the relayer, which is
/// why that happens in the engine rather than here. See `RelayFrame` for why
/// the relay re-expresses rather than forwarding the original packet.
class RelayedPeerEvent extends Event with PeerScoped {
  static const tag = 'relay';

  /// Who the position is about.
  @override
  final PeerId peerId;

  /// Who forwarded it to us.
  final PeerId viaPeerId;

  /// The origin's own packet sequence number — the de-duplication key. Authored
  /// by the person this is about, so two relays forwarding the same observation
  /// are recognisably doing that. See [RelayRouter].
  final int sequence;

  /// How many links this crossed to reach us.
  final int hops;

  /// Where they are, in the relayer's frame.
  final Vec2 position;

  final double sigmaM;

  /// How old the observation was when it arrived, accumulated hop by hop.
  ///
  /// Never an absolute timestamp: the phones stamp their events with their own
  /// monotonic uptimes and share no clock base at all, so elapsed time is the
  /// only part of the origin's timing that transfers. Same argument as
  /// [PeerGpsEvent.ageMicros].
  final Micros ageMicros;

  const RelayedPeerEvent(
    super.t, {
    required this.peerId,
    required this.viaPeerId,
    required this.sequence,
    required this.position,
    required this.sigmaM,
    this.hops = 1,
    this.ageMicros = 0,
  });

  @override
  String get kind => tag;

  @override
  Map<String, dynamic> toJson() => {
        't': t,
        'e': tag,
        'p': peerId.value,
        'via': viaPeerId.value,
        'q': sequence,
        'h': hops,
        'x': position.x,
        'y': position.y,
        'sg': sigmaM,
        'age': ageMicros,
      };

  static RelayedPeerEvent fromJson(Micros t, Map<String, dynamic> j) =>
      RelayedPeerEvent(
        t,
        peerId: PeerId(j['p'] as String),
        viaPeerId: PeerId(j['via'] as String),
        sequence: (j['q'] as num).toInt(),
        hops: (j['h'] as num?)?.toInt() ?? 1,
        position: Vec2(
          (j['x'] as num).toDouble(),
          (j['y'] as num).toDouble(),
        ),
        sigmaM: (j['sg'] as num).toDouble(),
        ageMicros: (j['age'] as num?)?.toInt() ?? 0,
      );
}

/// Something the user did to, or about, one particular friend.
///
/// [peerId] is meaningful for the corrections that assert a geometry —
/// rendezvous, align, walk-together — because each of those is a claim about
/// *this pair*, not about the group: standing next to Bob says nothing about
/// where Carol is. It is ignored for [UserAction.sessionStart], which is about
/// the session as a whole.
class UserActionEvent extends Event with PeerScoped {
  static const tag = 'user';

  @override
  final PeerId peerId;

  final UserAction action;

  const UserActionEvent(super.t, {required this.action, this.peerId = PeerId.solo});

  @override
  String get kind => tag;

  @override
  Map<String, dynamic> toJson() =>
      {'t': t, 'e': tag, 'a': action.name, ...?_peerJson(peerId)};

  static UserActionEvent fromJson(Micros t, Map<String, dynamic> j) => UserActionEvent(
        t,
        action: UserAction.values.byName(j['a'] as String),
        peerId: _peerFrom(j),
      );
}


/// The identifier written into a peer-scoped event's JSON, or nothing at all
/// when it is [PeerId.solo].
///
/// Omitting the common case keeps a single-peer log byte-identical to the ones
/// recorded before groups existed, which is what lets the `real-log` tests keep
/// asserting on trajectories rather than on a format.
Map<String, dynamic>? _peerJson(PeerId id) =>
    id.isSolo ? null : {'p': id.value};

PeerId _peerFrom(Map<String, dynamic> j) {
  final raw = j['p'] as String?;
  return raw == null ? PeerId.solo : PeerId(raw);
}
