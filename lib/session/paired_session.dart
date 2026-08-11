import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import '../ble/ephemeral_id.dart';
import '../core/engine_config.dart';
import '../core/fusion/ble_range.dart';
import '../core/fusion/fusion_config.dart';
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


/// What this pair of phones' radios do at arm's length.
///
/// Kept with the pairing rather than with the phone, unlike [StepCalibration],
/// because it describes the *pair*: it folds both antennas, both transmit powers
/// and both cases into one number, and carrying it over to a different peer
/// would be carrying over the wrong half of it. A stride belongs to a person; a
/// reference level belongs to a couple of handsets facing each other.
///
/// Learned rather than configured because there is nothing to configure it from.
/// The reference varies by 10-15 dB across handsets, which through the path-loss
/// curve is a factor of two to three in distance, so an uncalibrated pair does
/// not read imprecisely — it reads wrong by a scale factor, consistently, in a
/// way no amount of smoothing will reveal.
class BleRangeCalibration {
  /// Smoothed signal strength observed while the phones were known to be
  /// together, dBm. This is the `P0` in the path-loss model.
  final double refRssiDbm;

  /// Spread across the observations folded in, dB. Feeds
  /// [BleRangeConfig.rssiSigmaDb], so a pair whose readings scatter widely get
  /// wider distance estimates rather than confident wrong ones.
  final double sigmaDb;

  /// How many confirmed rendezvous have contributed.
  final int samples;

  /// Wall clock, and legitimately so — see [PairedSession.pairedAt].
  final DateTime measuredAt;

  const BleRangeCalibration({
    required this.refRssiDbm,
    required this.sigmaDb,
    required this.samples,
    required this.measuredAt,
  });

  /// Observations below this and the reference is one reading of one moment,
  /// which is as likely to describe how the phone was being held as how the
  /// radios perform. Three is not many; it is enough for a wild one to show up
  /// in [sigmaDb] rather than to *be* the answer.
  static const int minUsefulSamples = 3;

  /// Widest the learned reference is allowed to stray from the built-in default.
  ///
  /// A guard against the failure this whole mechanism could otherwise cause. If
  /// the collection path ever fires on a pair who are not actually together, the
  /// reference learns a level from that distance and every subsequent estimate
  /// is scaled by the error — silently, and in the direction that makes the next
  /// false detection more likely. Clamping keeps a bad observation from being
  /// worse than no calibration at all.
  static const double maxDeviationDb = 20.0;

  bool get isUsable => samples >= minUsefulSamples;

  /// Folds one more observation in as a running mean and spread.
  ///
  /// Deliberately unweighted rather than exponentially weighted: the reference
  /// is a property of two handsets and does not drift over a night, so a later
  /// observation is not better evidence than an earlier one — it is simply more
  /// of it.
  BleRangeCalibration merge(double rssiDbm, {DateTime? at}) {
    final defaultRef = const BleRangeConfig().refRssiDbm;
    final clamped = rssiDbm.clamp(
      defaultRef - maxDeviationDb,
      defaultRef + maxDeviationDb,
    );
    final n = samples + 1;
    final mean = refRssiDbm + (clamped - refRssiDbm) / n;
    // Mean absolute deviation about the running mean, which is enough for a
    // sigma that will only ever be read to the nearest dB and avoids carrying a
    // second accumulator for the sum of squares.
    final spread = (sigmaDb * samples + (clamped - mean).abs()) / n;
    return BleRangeCalibration(
      refRssiDbm: mean,
      sigmaDb: spread,
      samples: n,
      measuredAt: at ?? DateTime.now(),
    );
  }

  /// The first observation for a pair that has none.
  static BleRangeCalibration first(double rssiDbm, {DateTime? at}) {
    final defaultRef = const BleRangeConfig().refRssiDbm;
    return BleRangeCalibration(
      refRssiDbm: rssiDbm.clamp(
        defaultRef - maxDeviationDb,
        defaultRef + maxDeviationDb,
      ),
      sigmaDb: 0,
      samples: 1,
      measuredAt: at ?? DateTime.now(),
    );
  }

  Map<String, dynamic> toJson() => {
        'refRssiDbm': refRssiDbm,
        'sigmaDb': sigmaDb,
        'samples': samples,
        'measuredAtMs': measuredAt.millisecondsSinceEpoch,
      };

  static BleRangeCalibration fromJson(Map<String, dynamic> j) =>
      BleRangeCalibration(
        refRssiDbm: (j['refRssiDbm'] as num).toDouble(),
        sigmaDb: (j['sigmaDb'] as num).toDouble(),
        samples: (j['samples'] as num).toInt(),
        measuredAt:
            DateTime.fromMillisecondsSinceEpoch(j['measuredAtMs'] as int),
      );

  @override
  String toString() =>
      'BleRangeCalibration(${refRssiDbm.toStringAsFixed(1)} dBm @ 1 m '
      '+/- ${sigmaDb.toStringAsFixed(1)}, n=$samples)';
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

  /// What to call the other person on screen.
  ///
  /// ## What is and is not broadcast
  ///
  /// This used to be typed in by hand at pairing and stated here as "never sent
  /// over the air". Half of that reasoning still holds and the half that does
  /// not is worth being precise about, because the difference is the whole
  /// privacy argument.
  ///
  /// What must never carry a name is the **advertisement**. That is shouted
  /// continuously to every radio in the room, by a phone nobody has agreed to
  /// talk to yet, and putting an identity in it would undo the entire point of
  /// the rotating ephemeral ID — see [EphemeralId]. That rule is unchanged.
  ///
  /// What now does carry a name is a control frame sent *inside an established
  /// connection*, to a peer that has already authenticated against the shared
  /// key. Nobody learns anything from it they could not learn by being the
  /// friend. It is not encrypted — the GATT link is plaintext — so someone
  /// sniffing this specific connection reads the name; that is a real cost, and
  /// it buys not making two people type each other's names in every time they
  /// pair.
  final String peerName;

  final DateTime pairedAt;

  /// How long the pairing stays valid, or **null to never expire**.
  ///
  /// It was twelve hours, on the reasoning that a night out has a natural end
  /// and a phone lost the next day should not still be carrying a live key.
  /// That is a good argument against a *forgotten* pairing and a bad one against
  /// a remembered friend: the same two people pair again next week, and the
  /// expiry meant re-doing the whole handshake and re-typing both names to get
  /// back exactly where they were.
  ///
  /// Null is now the default, so a pairing lasts until someone ends it. The
  /// deletion path is the one that matters instead, which is why
  /// [SessionStore.clear] overwrites the file before unlinking it — a key with
  /// no expiry makes that scrub more important, not less.
  final Duration? lifetime;

  /// This phone's own step-length calibration, if a walk has solved one.
  final StepCalibration? calibration;

  /// What these two radios do at arm's length, learned from confirmed meetups.
  final BleRangeCalibration? bleCalibration;

  const PairedSession({
    required this.key,
    required this.pairedAt,
    this.peerName = 'your friend',
    this.lifetime,
    this.calibration,
    this.bleCalibration,
  });

  /// When this stops being valid, or null when it never does.
  DateTime? get expiresAt {
    final l = lifetime;
    return l == null ? null : pairedAt.add(l);
  }

  bool isExpired({DateTime? now}) {
    final at = expiresAt;
    return at != null && !(now ?? DateTime.now()).isBefore(at);
  }

  /// Time left, or null when the pairing has no end to count down to.
  ///
  /// Null rather than [Duration] of some enormous length, so a caller drawing a
  /// countdown has to decide what to render instead of quietly showing one that
  /// never moves.
  Duration? remaining({DateTime? now}) {
    final at = expiresAt;
    if (at == null) return null;
    final left = at.difference(now ?? DateTime.now());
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
    final b = bleCalibration;
    if (c == null && b == null) return const EngineConfig();
    return EngineConfig(
      pdr: c == null || !c.isUsable
          ? const PdrConfig()
          : PdrConfig(
              stepLength: StepLengthConfig(
                weinbergK: c.weinbergK,
                // The measured spread, not the uncalibrated guess. This is what
                // narrows the confidence cone after a good walk, and widening it
                // back out would make the calibration invisible to the user.
                gainSigma: c.gainSigma,
              ),
            ),
      fusion: b == null || !b.isUsable
          ? const FusionConfig()
          : FusionConfig(
              bleRange: BleRangeConfig(
                refRssiDbm: b.refRssiDbm,
                // Floored, not taken raw. A pair whose three observations
                // happened to agree exactly have not proved the radio is
                // repeatable to zero dB — they have proved three samples is not
                // many — and a sigma of zero would let signal strength out-vote
                // every other measurement in the filter.
                rssiSigmaDb: math.max(b.sigmaDb, 3.0),
              ),
            ),
    );
  }

  PairedSession copyWith({
    String? peerName,
    Duration? lifetime,
    bool clearLifetime = false,
    StepCalibration? calibration,
    BleRangeCalibration? bleCalibration,
  }) =>
      PairedSession(
        key: key,
        pairedAt: pairedAt,
        peerName: peerName ?? this.peerName,
        lifetime: clearLifetime ? null : (lifetime ?? this.lifetime),
        calibration: calibration ?? this.calibration,
        bleCalibration: bleCalibration ?? this.bleCalibration,
      );

  Map<String, dynamic> toJson() => {
        'v': 1,
        'key': key.toBase64(),
        'peerName': peerName,
        'pairedAtMs': pairedAt.millisecondsSinceEpoch,
        // Omitted entirely when there is none, rather than written as a
        // sentinel. A reader that does not find the key gets null from the
        // cast, which is the same answer by a shorter route.
        if (lifetime != null) 'lifetimeMs': lifetime!.inMilliseconds,
        if (calibration != null) 'calibration': calibration!.toJson(),
        if (bleCalibration != null) 'bleCalibration': bleCalibration!.toJson(),
      };

  static PairedSession fromJson(Map<String, dynamic> j) => PairedSession(
        key: SessionKey.fromBase64(j['key'] as String),
        peerName: j['peerName'] as String? ?? 'your friend',
        pairedAt: DateTime.fromMillisecondsSinceEpoch(j['pairedAtMs'] as int),
        // A file written before pairings became permanent carries a twelve-hour
        // lifetime. Honouring it would delete, on first launch after the update,
        // exactly the pairings this change exists to keep — so the stored value
        // is deliberately ignored and every session read back is permanent.
        lifetime: null,
        calibration: j['calibration'] == null
            ? null
            : StepCalibration.fromJson(
                (j['calibration'] as Map).cast<String, dynamic>()),
        // Absent from every session file written before this existed, which is
        // why it is read with a null guard rather than a schema bump: an old
        // pairing should keep working and simply learn its reference again.
        bleCalibration: j['bleCalibration'] == null
            ? null
            : BleRangeCalibration.fromJson(
                (j['bleCalibration'] as Map).cast<String, dynamic>()),
      );

  /// Redacted on purpose. A session key that reaches a log line is a session key
  /// that has left the device.
  @override
  String toString() => 'PairedSession($peerName, '
      'expires ${expiresAt ?? 'never'}, calibrated: $isCalibrated)';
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
