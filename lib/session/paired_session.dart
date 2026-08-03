import 'dart:convert';
import 'dart:io';

import '../ble/ephemeral_id.dart';
import '../core/engine_config.dart';
import '../core/pdr/pdr_config.dart';
import '../platform/log_store.dart';

/// What the outdoor calibration walk solved, for this user, on this phone.
///
/// Kept separately from the pairing itself because the two have different
/// lifetimes: the shared key is good for one night, whereas a person's stride
/// is theirs, and re-solving it from scratch every session would throw away the
/// one measurement that is expensive to make and cheap to keep.
class StepCalibration {
  /// Weinberg gain in `L = k * (a_max - a_min)^(1/4)`, solved against
  /// GPS-measured ground distance.
  final double weinbergK;

  /// One-sigma error on [weinbergK], as a fraction of it.
  final double gainSigma;

  /// Ground actually covered on the walk this was solved from, metres.
  ///
  /// Recorded because it is what makes the number believable or not. A gain
  /// solved over 40 m of walking is arithmetic, not calibration, and the UI has
  /// to be able to say which one it is holding.
  final double distanceM;

  /// Circular mean of `estimator heading - GPS course`, radians, or null if the
  /// walk never moved fast enough for a course to mean anything.
  ///
  /// Not applied to anything. It is the carry angle plus the frame's arbitrary
  /// yaw origin added together, and this phase has no way to separate them — see
  /// the misalignment notes in `HANDOFF.md`. Stored so a later session can
  /// compare against it rather than start from nothing.
  final double? courseOffsetRad;

  /// Wall clock, and legitimately so — see [PairedSession.pairedAt].
  final DateTime measuredAt;

  const StepCalibration({
    required this.weinbergK,
    required this.gainSigma,
    required this.distanceM,
    required this.measuredAt,
    this.courseOffsetRad,
  });

  /// Whether the walk covered enough ground for the gain to be worth trusting.
  ///
  /// 150 m is the point below which GPS's own few-metre error stops being small
  /// against the distance being divided by it. Below it the number is still
  /// stored — it is a real measurement and the next walk can be compared with
  /// it — but it is not applied, and the UI says the walk was too short.
  static const double minUsefulDistanceM = 150.0;

  bool get isUsable => distanceM >= minUsefulDistanceM;

  Map<String, dynamic> toJson() => {
        'k': weinbergK,
        'sigma': gainSigma,
        'distanceM': distanceM,
        if (courseOffsetRad != null) 'courseOffsetRad': courseOffsetRad,
        'measuredAtMs': measuredAt.millisecondsSinceEpoch,
      };

  static StepCalibration fromJson(Map<String, dynamic> j) => StepCalibration(
        weinbergK: (j['k'] as num).toDouble(),
        gainSigma: (j['sigma'] as num).toDouble(),
        distanceM: (j['distanceM'] as num).toDouble(),
        courseOffsetRad: (j['courseOffsetRad'] as num?)?.toDouble(),
        measuredAt:
            DateTime.fromMillisecondsSinceEpoch(j['measuredAtMs'] as int),
      );

  @override
  String toString() => 'StepCalibration(k=${weinbergK.toStringAsFixed(3)}, '
      'over ${distanceM.toStringAsFixed(0)}m)';
}

/// A pairing with one other phone: the shared secret, who it belongs to, and
/// when it stops being valid.
///
/// ## Why there is a wall clock in here
///
/// Everything downstream of the engine is forbidden a clock, because a replayed
/// log has to reproduce the live trajectory exactly. Nothing in this class is
/// downstream of the engine. A pairing's lifetime is a question about a night
/// out — "is this still the person I came with?" — measured in hours a human
/// would recognise, and there is no sensor clock reading that answers it. It
/// never reaches the engine and never appears in a `.olog`.
class PairedSession {
  /// The shared secret. Never transmitted after pairing, never logged.
  final SessionKey key;

  /// What to call the other person on screen. Cosmetic, and never sent over the
  /// air: naming the peer in an advertisement would undo the whole point of the
  /// rotating ephemeral ID.
  final String peerName;

  final DateTime pairedAt;

  /// How long the pairing stays valid.
  ///
  /// Twelve hours covers a night out with room either side, and is short enough
  /// that a phone lost or lent the next day is not carrying a live key. It is
  /// not a security boundary — it is the difference between a key that expires
  /// on its own and one that lives until someone remembers to delete it.
  final Duration lifetime;

  /// This phone's own step-length calibration, if a walk has solved one.
  final StepCalibration? calibration;

  static const Duration defaultLifetime = Duration(hours: 12);

  const PairedSession({
    required this.key,
    required this.pairedAt,
    this.peerName = 'your friend',
    this.lifetime = defaultLifetime,
    this.calibration,
  });

  DateTime get expiresAt => pairedAt.add(lifetime);

  bool isExpired({DateTime? now}) =>
      !(now ?? DateTime.now()).isBefore(expiresAt);

  Duration remaining({DateTime? now}) {
    final left = expiresAt.difference(now ?? DateTime.now());
    return left.isNegative ? Duration.zero : left;
  }

  /// Whether the calibration walk has produced a gain worth applying.
  bool get isCalibrated => calibration?.isUsable ?? false;

  /// The engine configuration this session should run with.
  ///
  /// Only the fields the calibration actually solved are named; everything else
  /// falls through to the defaults in [EngineConfig], [PdrConfig] and
  /// [StepLengthConfig]. That is deliberate — the alternative is a copy that
  /// enumerates every tunable, which silently pins whatever the values were on
  /// the day it was written and stops tracking the config file it came from.
  EngineConfig engineConfig() {
    final c = calibration;
    if (c == null || !c.isUsable) return const EngineConfig();
    return EngineConfig(
      pdr: PdrConfig(
        stepLength: StepLengthConfig(
          weinbergK: c.weinbergK,
          // The measured spread, not the uncalibrated guess. This is what
          // narrows the confidence cone after a good walk, and widening it back
          // out would make the calibration invisible to the user.
          gainSigma: c.gainSigma,
        ),
      ),
    );
  }

  PairedSession copyWith({
    String? peerName,
    Duration? lifetime,
    StepCalibration? calibration,
  }) =>
      PairedSession(
        key: key,
        pairedAt: pairedAt,
        peerName: peerName ?? this.peerName,
        lifetime: lifetime ?? this.lifetime,
        calibration: calibration ?? this.calibration,
      );

  Map<String, dynamic> toJson() => {
        'v': 1,
        'key': key.toBase64(),
        'peerName': peerName,
        'pairedAtMs': pairedAt.millisecondsSinceEpoch,
        'lifetimeMs': lifetime.inMilliseconds,
        if (calibration != null) 'calibration': calibration!.toJson(),
      };

  static PairedSession fromJson(Map<String, dynamic> j) => PairedSession(
        key: SessionKey.fromBase64(j['key'] as String),
        peerName: j['peerName'] as String? ?? 'your friend',
        pairedAt: DateTime.fromMillisecondsSinceEpoch(j['pairedAtMs'] as int),
        lifetime: Duration(milliseconds: j['lifetimeMs'] as int),
        calibration: j['calibration'] == null
            ? null
            : StepCalibration.fromJson(
                (j['calibration'] as Map).cast<String, dynamic>()),
      );

  /// Redacted on purpose. A session key that reaches a log line is a session key
  /// that has left the device.
  @override
  String toString() => 'PairedSession($peerName, expires $expiresAt, '
      'calibrated: $isCalibrated)';
}

/// Where the pairing lives between launches.
///
/// One file, one session. There is no list: the app pairs with exactly one
/// phone at a time, and a "sessions" table would be a feature nobody asked for
/// carrying a key nobody meant to keep.
class SessionStore {
  /// Resolves the directory to write into. Injectable so tests can point at a
  /// temporary directory instead of a method channel.
  final Future<String> Function() directory;

  SessionStore({Future<String> Function()? directory})
      : directory = directory ?? LogStore.secureDirectory;

  static const String fileName = 'session.json';

  Future<File> _file() async =>
      File('${await directory()}${Platform.pathSeparator}$fileName');

  /// The stored pairing, or null if there is none.
  ///
  /// An expired session is deleted rather than returned, so expiry happens even
  /// on a launch where the user never reaches a screen that would check.
  ///
  /// A corrupt file is treated the same way. There is nothing to recover — the
  /// key either decodes or it does not — and leaving it in place would mean
  /// failing identically on every launch forever.
  Future<PairedSession?> load({DateTime? now}) async {
    final file = await _file();
    if (!await file.exists()) return null;
    PairedSession session;
    try {
      final json = jsonDecode(await file.readAsString());
      session = PairedSession.fromJson((json as Map).cast<String, dynamic>());
    } catch (_) {
      await clear();
      return null;
    }
    if (session.isExpired(now: now)) {
      await clear();
      return null;
    }
    return session;
  }

  Future<void> save(PairedSession session) async {
    final file = await _file();
    await file.parent.create(recursive: true);
    await file.writeAsString(jsonEncode(session.toJson()), flush: true);
  }

  /// Ends the pairing and destroys the key.
  ///
  /// The file is overwritten with a same-length run of zeros before being
  /// deleted. On flash storage that is not a guarantee — the controller may
  /// well write the zeros to a different physical block and leave the original
  /// intact — but it costs one write and it removes the key from anything that
  /// reads the file back by path, which is the realistic case.
  Future<void> clear() async {
    final file = await _file();
    if (!await file.exists()) return;
    try {
      final length = await file.length();
      await file.writeAsString('0' * length, flush: true);
    } catch (_) {
      // Best effort. A failure to overwrite must not stop the delete.
    }
    try {
      await file.delete();
    } catch (_) {
      // Already gone, or read-only. Nothing further to try.
    }
  }
}
