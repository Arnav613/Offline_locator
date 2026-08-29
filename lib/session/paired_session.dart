import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';

import '../ble/ephemeral_id.dart';
import '../core/engine_config.dart';
import '../core/fusion/ble_range.dart';
import '../core/fusion/fusion_config.dart';
import '../platform/log_store.dart';

/// What this pair of phones' radios do at arm's length.
///
/// Kept with the pairing rather than with the phone, because it describes the
/// *pair*: it folds both antennas, both transmit powers and both cases into one
/// number, and carrying it over to a different peer would be carrying over the
/// wrong half of it.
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

  /// Whether [peerName] was typed on *this* phone rather than announced by the
  /// peer.
  ///
  /// It exists to settle a conflict between two things that are both correct.
  /// A peer announces their own name on every connection and the receiver
  /// applies it, which is what stops a pair looking at "your friend" all night.
  /// Someone who renames a friend in settings — "Sam from work", because they
  /// know two Sams — means it, and having it silently reverted on the next
  /// connection is the app losing an edit the user made deliberately.
  ///
  /// So a hand-typed name wins over the announcement, and stops winning at the
  /// next **pairing**: a fresh handshake is a fresh key, a fresh entry in the
  /// list, and this back to false. That is the moment a name should be believed
  /// again — pairing is done in person, so whoever is standing there is who the
  /// new entry is about, and carrying an old label onto it would be the
  /// mistake this flag exists to prevent.
  final bool nameChosenHere;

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
  /// [PeerStore.remove] overwrites the file before rewriting it — a key with
  /// no expiry makes that scrub more important, not less.
  final Duration? lifetime;

  /// What these two radios do at arm's length, learned from confirmed meetups.
  final BleRangeCalibration? bleCalibration;

  const PairedSession({
    required this.key,
    required this.pairedAt,
    this.peerName = 'your friend',
    this.nameChosenHere = false,
    this.lifetime,
    this.bleCalibration,
  });

  /// A stable handle for this pairing, safe to put in a widget key or a
  /// callback.
  ///
  /// Derived from the key rather than stored, so it needs no migration and
  /// cannot drift out of step with the pairing it names. It is a **truncated
  /// hash and never the key itself**: the UI needs to say "remove this one" and
  /// nothing more, and a screen holding raw key material to identify a list row
  /// is a key that will eventually be logged by whoever adds the next
  /// `toString`. Sixteen hex characters is 64 bits, which is far past enough to
  /// tell apart a list a human is willing to scroll.
  ///
  /// Computed on demand. The list is a handful of entries long and this is one
  /// SHA-256 of 32 bytes; caching it would buy nothing and add a field that
  /// [copyWith] could forget to carry.
  String get id => sha256.convert(key.bytes).toString().substring(0, 16);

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

  /// The engine configuration this session should run with.
  ///
  /// Only the fields the pair actually learned are named; everything else falls
  /// through to the defaults in [EngineConfig] and [FusionConfig]. That is
  /// deliberate — the alternative is a copy that enumerates every tunable, which
  /// silently pins whatever the values were on the day it was written and stops
  /// tracking the config file it came from.
  ///
  /// Step length is no longer among them. It is the `StepLengthConfig`
  /// population default for everyone, which is what removing the outdoor walk
  /// costs: distances carry the uncalibrated +-16% gain error rather than a
  /// measured one. The estimator still reports that band honestly, so the
  /// confidence cone is wider rather than wrong.
  EngineConfig engineConfig() {
    final b = bleCalibration;
    if (b == null) return const EngineConfig();
    return EngineConfig(
      fusion: !b.isUsable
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
    bool? nameChosenHere,
    Duration? lifetime,
    bool clearLifetime = false,
    BleRangeCalibration? bleCalibration,
  }) =>
      PairedSession(
        key: key,
        pairedAt: pairedAt,
        peerName: peerName ?? this.peerName,
        // Deliberately not inferred from `peerName` being passed. Both callers
        // pass a name — the settings rename and the frame that arrives over the
        // link — and the whole point of the flag is that those two mean
        // opposite things, so each one says which it is.
        nameChosenHere: nameChosenHere ?? this.nameChosenHere,
        lifetime: clearLifetime ? null : (lifetime ?? this.lifetime),
        bleCalibration: bleCalibration ?? this.bleCalibration,
      );

  Map<String, dynamic> toJson() => {
        'v': 1,
        'key': key.toBase64(),
        'peerName': peerName,
        // Written only when set. Absent reads back as false, which is the right
        // answer for every pairing made before this existed: those names all
        // came off the wire.
        if (nameChosenHere) 'nameChosenHere': true,
        'pairedAtMs': pairedAt.millisecondsSinceEpoch,
        // Omitted entirely when there is none, rather than written as a
        // sentinel. A reader that does not find the key gets null from the
        // cast, which is the same answer by a shorter route.
        if (lifetime != null) 'lifetimeMs': lifetime!.inMilliseconds,
        if (bleCalibration != null) 'bleCalibration': bleCalibration!.toJson(),
      };

  static PairedSession fromJson(Map<String, dynamic> j) => PairedSession(
        key: SessionKey.fromBase64(j['key'] as String),
        peerName: j['peerName'] as String? ?? 'your friend',
        nameChosenHere: j['nameChosenHere'] as bool? ?? false,
        pairedAt: DateTime.fromMillisecondsSinceEpoch(j['pairedAtMs'] as int),
        // A file written before pairings became permanent carries a twelve-hour
        // lifetime. Honouring it would delete, on first launch after the update,
        // exactly the pairings this change exists to keep — so the stored value
        // is deliberately ignored and every session read back is permanent.
        lifetime: null,
        // A file written while the outdoor calibration walk still existed
        // carries a solved gain under 'calibration'. It is deliberately not
        // read back: the walk is gone, and a stride solved by a feature the app
        // no longer has is a number nobody can re-measure or explain.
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
      'expires ${expiresAt ?? 'never'})';
}

/// Where the pairings live between launches.
///
/// One file, a list of peers. It used to be one file and exactly one peer, on
/// the reasoning that a "sessions" table would be a feature nobody asked for
/// carrying a key nobody meant to keep. The second half of that is still true
/// and is why [remove] scrubs; the first half stopped being true the moment the
/// app had a friends list, because the same two people pairing again next week
/// were re-doing a handshake the phone already had the answer to.
///
/// The engine is still strictly one peer at a time. This stores who you *know*;
/// choosing which of them to go and find is a decision made a layer up.
class PeerStore {
  /// Resolves the directory to write into. Injectable so tests can point at a
  /// temporary directory instead of a method channel.
  final Future<String> Function() directory;

  PeerStore({Future<String> Function()? directory})
      : directory = directory ?? LogStore.secureDirectory;

  static const String fileName = 'peers.json';

  /// The single-session file this store replaced.
  ///
  /// Read once, on the first load that finds no [fileName], and scrubbed away
  /// after. Kept as a constant rather than inlined because the migration test
  /// has to write one.
  static const String legacyFileName = 'session.json';

  Future<File> _file() async =>
      File('${await directory()}${Platform.pathSeparator}$fileName');

  Future<File> _legacyFile() async =>
      File('${await directory()}${Platform.pathSeparator}$legacyFileName');

  /// Every pairing this phone remembers, newest first.
  ///
  /// Always a fresh growable list, including when it is empty. The mutators
  /// below read through this and then edit what comes back, so handing out a
  /// `const []` — or, worse, a list somebody else is holding — turns adding
  /// your first friend into a runtime error.
  ///
  /// Expired and unreadable entries are dropped rather than returned, and the
  /// file is rewritten without them, so expiry happens even on a launch where
  /// the user never reaches a screen that would check. A single corrupt entry
  /// costs that entry and not the list — which is the one real advantage of
  /// this shape over the old one, where a bad parse meant losing the only
  /// pairing you had.
  Future<List<PairedSession>> load({DateTime? now}) async {
    final file = await _file();
    if (!await file.exists()) return _migrate(now: now);


    List<dynamic> raw;
    try {
      final json = jsonDecode(await file.readAsString());
      raw = (json as Map)['peers'] as List<dynamic>;
    } catch (_) {
      await _scrub(file);
      return [];
    }

    final peers = <PairedSession>[];
    for (final entry in raw) {
      try {
        final peer =
            PairedSession.fromJson((entry as Map).cast<String, dynamic>());
        if (!peer.isExpired(now: now)) peers.add(peer);
      } catch (_) {
        // One unreadable peer. Skipping it drops it on the next write.
      }
    }
    if (peers.length != raw.length) await _write(peers);
    return peers;
  }

  /// Adds a pairing, or replaces the existing one with the same [PairedSession.id].
  ///
  /// Re-pairing with someone you already know produces a *new* key and so a new
  /// id, which means it lands as a second entry rather than replacing the
  /// first. That is correct — they are two different shared secrets and only
  /// one of them is the one the other phone kept — but it is why the settings
  /// list has to show when each was paired.
  Future<List<PairedSession>> add(PairedSession session) async {
    final peers = await load();
    peers.removeWhere((p) => p.id == session.id);
    // Newest first: the pairing you just made is the one you are about to use.
    final next = [session, ...peers];
    await _write(next);
    return next;
  }

  /// Replaces a peer in place, keeping its position.
  ///
  /// For what a running session learns about a pairing — the radio calibration
  /// — and for renaming. A peer that is no longer in the list is not re-added;
  /// it was removed while a session was running, and resurrecting a key the
  /// user deleted is the one outcome this must not have.
  Future<List<PairedSession>> update(PairedSession session) async {
    final peers = await load();
    final at = peers.indexWhere((p) => p.id == session.id);
    if (at < 0) return peers;
    peers[at] = session;
    await _write(peers);
    return peers;
  }

  /// Forgets one pairing and destroys its key.
  Future<List<PairedSession>> remove(String id) async {
    final peers = await load();
    peers.removeWhere((p) => p.id == id);
    if (peers.isEmpty) {
      await clear();
      return [];
    }
    await _write(peers);
    return peers;
  }

  /// Forgets everyone.
  Future<void> clear() async => _scrub(await _file());

  /// Writes the whole list, scrubbing what was there first.
  ///
  /// The scrub matters on every write and not only on delete, which is the part
  /// that is easy to get wrong: removing one peer of three rewrites the file
  /// shorter, and without the overwrite the tail of the old file — containing
  /// the key that was just deleted — stays on disk behind the new content.
  ///
  /// On flash storage this is not a guarantee. The controller may well put the
  /// zeros in a different physical block and leave the original intact. It
  /// costs one write and it removes the key from anything that reads the file
  /// back by path, which is the realistic case.
  Future<void> _write(List<PairedSession> peers) async {
    final file = await _file();
    await file.parent.create(recursive: true);
    await _zero(file);
    await file.writeAsString(
      jsonEncode({'v': 1, 'peers': [for (final p in peers) p.toJson()]}),
      flush: true,
    );
  }

  /// Overwrites a file with zeros, if it is there.
  Future<void> _zero(File file) async {
    try {
      if (!await file.exists()) return;
      await file.writeAsString('0' * await file.length(), flush: true);
    } catch (_) {
      // Best effort. A failure to overwrite must not stop the write or the
      // delete that follows it.
    }
  }

  Future<void> _scrub(File file) async {
    if (!await file.exists()) return;
    await _zero(file);
    try {
      await file.delete();
    } catch (_) {
      // Already gone, or read-only. Nothing further to try.
    }
  }

  /// Brings a pre-list install forward: one pairing becomes a list of one.
  ///
  /// Runs only when there is no peers file at all, so it cannot resurrect a
  /// friend the user removed after upgrading. The old file is scrubbed rather
  /// than left in place, because leaving it would leave a live key on disk that
  /// nothing reads and therefore nothing ever deletes.
  Future<List<PairedSession>> _migrate({DateTime? now}) async {
    final legacy = await _legacyFile();
    if (!await legacy.exists()) return [];

    PairedSession? session;
    try {
      final json = jsonDecode(await legacy.readAsString());
      session = PairedSession.fromJson((json as Map).cast<String, dynamic>());
    } catch (_) {
      session = null;
    }
    await _scrub(legacy);

    if (session == null || session.isExpired(now: now)) return [];
    await _write([session]);
    return [session];
  }
}
