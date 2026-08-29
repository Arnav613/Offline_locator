import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/ephemeral_id.dart';
import 'package:offline_location/core/pdr/pdr_config.dart';
import 'package:offline_location/session/paired_session.dart';

void main() {
  late Directory temp;
  late PeerStore store;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('offline_location_session');
    store = PeerStore(directory: () async => temp.path);
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  PairedSession session({
    String peerName = 'Arnav',
    DateTime? pairedAt,
    Duration? lifetime,
    BleRangeCalibration? bleCalibration,
  }) =>
      PairedSession(
        key: SessionKey.generate(),
        pairedAt: pairedAt ?? DateTime(2026, 8, 2, 21),
        peerName: peerName,
        lifetime: lifetime,
        bleCalibration: bleCalibration,
      );

  BleRangeCalibration ble(double dbm, {int samples = 3, double sigmaDb = 2}) =>
      BleRangeCalibration(
        refRssiDbm: dbm,
        sigmaDb: sigmaDb,
        samples: samples,
        measuredAt: DateTime(2026, 8, 2, 22),
      );

  group('PairedSession', () {
    test('round-trips through JSON', () {
      final original = session();

      final restored = PairedSession.fromJson(original.toJson());

      expect(restored.key.bytes, original.key.bytes);
      expect(restored.peerName, 'Arnav');
      expect(restored.pairedAt, original.pairedAt);
      expect(restored.lifetime, original.lifetime);
    });

    test('ignores a stride solved by the calibration walk that no longer exists',
        () {
      // Written by a build that still had the outdoor walk. The walk is gone,
      // so the gain it solved is a number nobody can re-measure or explain, and
      // silently running on it would make two phones on the same version behave
      // differently for a reason neither user could see.
      final legacy = session().toJson()
        ..['calibration'] = {
          'k': 0.61,
          'sigma': 0.04,
          'distanceM': 420.0,
          'measuredAtMs': DateTime(2026, 8, 2, 20).millisecondsSinceEpoch,
        };

      final restored = PairedSession.fromJson(legacy);

      expect(
        restored.engineConfig().pdr.stepLength.weinbergK,
        const StepLengthConfig().weinbergK,
        reason: 'the population default, not the stored measurement',
      );
    });

    test('expires after its lifetime, on the wall clock', () {
      final s = session(
          pairedAt: DateTime(2026, 8, 2, 21),
          lifetime: const Duration(hours: 12));
      expect(s.isExpired(now: DateTime(2026, 8, 3, 8)), isFalse);
      expect(s.isExpired(now: DateTime(2026, 8, 3, 9, 1)), isTrue);
    });

    test('remaining never goes negative', () {
      final s = session(
          pairedAt: DateTime(2026, 8, 2, 21),
          lifetime: const Duration(hours: 12));
      expect(s.remaining(now: DateTime(2026, 8, 4)), Duration.zero);
    });

    test('a pairing with no lifetime outlives any clock you ask it about', () {
      // The default now. A friend is remembered until someone ends the pairing,
      // rather than until the night is over.
      final s = session(pairedAt: DateTime(2026, 8, 2, 21));
      expect(s.lifetime, isNull);
      expect(s.expiresAt, isNull);
      expect(s.isExpired(now: DateTime(2030, 1, 1)), isFalse);
      expect(s.remaining(now: DateTime(2030, 1, 1)), isNull,
          reason: 'null so a countdown has to decide what to draw instead');
    });

    test('a stored twelve-hour lifetime is not honoured on the way back in', () {
      // Every session file written before pairings became permanent carries
      // one. Reading it faithfully would delete, on the first launch after the
      // update, exactly the pairings this change exists to preserve.
      final legacy = session(
        pairedAt: DateTime(2026, 8, 2, 21),
        lifetime: const Duration(hours: 12),
      ).toJson();
      expect(legacy['lifetimeMs'], const Duration(hours: 12).inMilliseconds);

      final restored = PairedSession.fromJson(legacy);
      expect(restored.lifetime, isNull);
      expect(restored.isExpired(now: DateTime(2030, 1, 1)), isFalse);
    });

    test('a permanent pairing writes no lifetime at all', () {
      expect(session().toJson().containsKey('lifetimeMs'), isFalse,
          reason: 'absent reads back as null without a sentinel to interpret');
    });

    test('never puts the key in toString', () {
      final s = session();
      expect(s.toString().contains(s.key.toBase64()), isFalse);
    });
  });

  group('engineConfig', () {
    test('every session runs on the assumed stride', () {
      // The only state there is, now that the outdoor walk is gone. It is not a
      // fallback for a measurement that failed — there is no measurement to
      // fail — so the wide uncalibrated band is the honest one and nothing may
      // narrow it.
      const defaults = StepLengthConfig();
      final tuned = session().engineConfig().pdr.stepLength;

      expect(tuned.weinbergK, defaults.weinbergK);
      expect(tuned.gainSigma, defaults.gainSigma);
    });

    test('leaves every other tunable at its default', () {
      // The alternative — a copy that enumerates every field — silently pins
      // whatever the values were the day it was written, and stops tracking the
      // config file it came from.
      const defaults = StepLengthConfig();
      final tuned = session(bleCalibration: ble(-48)).engineConfig().pdr.stepLength;

      expect(tuned.minStepM, defaults.minStepM);
      expect(tuned.maxStepM, defaults.maxStepM);
      expect(tuned.defaultStepM, defaults.defaultStepM);
      expect(tuned.relativeSigma, defaults.relativeSigma);
    });
  });

  group('nameChosenHere', () {
    test('is off for a name that came off the wire', () {
      expect(session().nameChosenHere, isFalse);
      expect(
        session().copyWith(peerName: 'Announced').nameChosenHere,
        isFalse,
        reason: 'passing a name is not by itself a claim about where it came '
            'from - the announcement path passes one too',
      );
    });

    test('survives a round trip once set', () {
      final renamed =
          session().copyWith(peerName: 'Sam from work', nameChosenHere: true);
      final restored = PairedSession.fromJson(renamed.toJson());

      expect(restored.peerName, 'Sam from work');
      expect(restored.nameChosenHere, isTrue);
    });

    test('a pairing stored before this existed reads as not chosen', () {
      // Every name on disk before the flag came from an announcement, so false
      // is not merely the safe default - it is the true answer.
      final old = session().toJson()..remove('nameChosenHere');
      expect(PairedSession.fromJson(old).nameChosenHere, isFalse);
    });

    test('the flag is not written unless it is set', () {
      // Keeps the common case out of the file, so a pairing nobody renamed
      // round-trips byte-for-byte through a version that has never heard of
      // this.
      expect(session().toJson().containsKey('nameChosenHere'), isFalse);
    });

    test('a fresh pairing with the same person does not inherit it', () async {
      // The rule the user asked for: a hand-typed name holds until these two
      // pair again, and a new handshake is a new key, a new entry, and a name
      // that is believed again.
      final store = PeerStore(directory: () async => temp.path);
      final first = session(peerName: 'Sam');
      await store.add(first);
      await store.update(
        first.copyWith(peerName: 'Sam from work', nameChosenHere: true),
      );

      // Pairing again in person. A different key, so a different entry.
      final second = session(peerName: 'Sam');
      final peers = await store.add(second);

      expect(peers.first.id, isNot(first.id));
      expect(peers.first.nameChosenHere, isFalse,
          reason: 'the new pairing should take the name they announce');
      expect(peers.first.peerName, 'Sam');
    });
  });

  group('PairedSession.id', () {
    test('is stable and derived from the key, not from the name', () {
      final original = session();
      expect(original.id, PairedSession.fromJson(original.toJson()).id);
      expect(original.copyWith(peerName: 'Someone else').id, original.id);
    });

    test('is not the key', () {
      // The id exists so screens can address a pairing without holding key
      // material. If it were ever a prefix of the key, every list row would be
      // leaking one.
      final original = session();
      expect(original.key.toBase64(), isNot(contains(original.id)));
      expect(original.id.length, 16);
    });

    test('differs between pairings', () {
      expect(session().id, isNot(session().id));
    });
  });

  group('PeerStore', () {
    File file() =>
        File('${temp.path}${Platform.pathSeparator}${PeerStore.fileName}');
    File legacyFile() => File(
        '${temp.path}${Platform.pathSeparator}${PeerStore.legacyFileName}');

    test('is empty when nothing has been paired', () async {
      expect(await store.load(), isEmpty);
    });

    test('adds and loads', () async {
      final original = session();
      await store.add(original);

      final loaded = await store.load(now: DateTime(2026, 8, 2, 22));

      expect(loaded, hasLength(1));
      expect(loaded.single.key.bytes, original.key.bytes);
      expect(loaded.single.peerName, 'Arnav');
    });

    test('keeps several friends, newest first', () async {
      final first = session(peerName: 'First');
      final second = session(peerName: 'Second');
      await store.add(first);
      final peers = await store.add(second);

      expect(peers.map((p) => p.peerName), ['Second', 'First']);
      expect((await store.load()).map((p) => p.peerName), ['Second', 'First']);
    });

    test('re-adding the same pairing replaces it', () async {
      final original = session(peerName: 'Arnav');
      await store.add(original);
      await store.add(original.copyWith(peerName: 'Arnav B'));

      final peers = await store.load();
      expect(peers, hasLength(1));
      expect(peers.single.peerName, 'Arnav B');
    });

    test('keeps a pairing however long ago it was made', () async {
      // A pairing is a friend rather than a night, so the only thing that ends
      // it is someone ending it. The expiry machinery is still here and still
      // correct - see the isExpired tests above - it simply has nothing to act
      // on, because a session read back from disk never carries a lifetime.
      await store.add(session(pairedAt: DateTime(2026, 8, 2, 21)));

      final loaded = await store.load(now: DateTime(2030, 1, 1));

      expect(loaded, hasLength(1));
      expect(file().existsSync(), isTrue,
          reason: 'nothing has asked for this pairing to be forgotten');
    });

    test('update replaces in place and keeps the order', () async {
      final first = session(peerName: 'First');
      final second = session(peerName: 'Second');
      await store.add(first);
      await store.add(second);

      final peers = await store.update(first.copyWith(peerName: 'Renamed'));

      expect(peers.map((p) => p.peerName), ['Second', 'Renamed']);
    });

    test('update does not resurrect a friend that was removed', () async {
      // The case this guards is a session still running against a peer the user
      // has just forgotten in settings: the radar learns a calibration, writes
      // it back, and without this the deleted key returns to disk.
      final peer = session();
      await store.add(peer);
      await store.remove(peer.id);

      final peers = await store.update(peer.copyWith(peerName: 'Back?'));

      expect(peers, isEmpty);
      expect(await store.load(), isEmpty);
    });

    test('remove takes one friend and leaves the rest', () async {
      final first = session(peerName: 'First');
      final second = session(peerName: 'Second');
      await store.add(first);
      await store.add(second);

      final peers = await store.remove(first.id);

      expect(peers.map((p) => p.peerName), ['Second']);
    });

    test('removing one scrubs its key out of the file', () async {
      // The failure this exists for: rewriting the list shorter leaves the tail
      // of the old file - carrying the key just deleted - on disk behind the
      // new content.
      final first = session(peerName: 'First');
      final second = session(peerName: 'Second');
      await store.add(first);
      await store.add(second);
      expect(file().readAsStringSync(), contains(first.key.toBase64()));

      await store.remove(first.id);

      final raw = file().readAsStringSync();
      expect(raw, isNot(contains(first.key.toBase64())));
      expect(raw, contains(second.key.toBase64()));
    });

    test('removing the last friend deletes the file', () async {
      final only = session();
      await store.add(only);

      expect(await store.remove(only.id), isEmpty);
      expect(file().existsSync(), isFalse);
    });

    test('removing somebody who is not there changes nothing', () async {
      await store.add(session(peerName: 'First'));
      expect(await store.remove('not-an-id'), hasLength(1));
    });

    test('drops one unreadable entry rather than the whole list', () async {
      // The real advantage of the list over the single file it replaced: a bad
      // parse used to cost the only pairing you had.
      final good = session(peerName: 'Good');
      await store.add(good);
      final raw = jsonDecode(file().readAsStringSync()) as Map<String, dynamic>;
      raw['peers'] = [
        {'v': 1, 'peerName': 'Broken'},
        ...(raw['peers'] as List),
      ];
      file().writeAsStringSync(jsonEncode(raw));

      final peers = await store.load();

      expect(peers.map((p) => p.peerName), ['Good']);
      // Rewritten without it, so the next load does not have to skip it again.
      expect(file().readAsStringSync(), isNot(contains('Broken')));
    });

    test('discards a corrupt file instead of failing forever', () async {
      file().writeAsStringSync('{not json');

      expect(await store.load(), isEmpty);
      expect(await store.load(), isEmpty);
    });

    test('clear removes the keys from the file before deleting it', () async {
      final original = session();
      await store.add(original);
      expect(file().readAsStringSync(), contains(original.key.toBase64()));

      await store.clear();

      expect(file().existsSync(), isFalse);
      expect(await store.load(), isEmpty);
    });

    test('clear on an empty store is not an error', () async {
      await store.clear();
      expect(await store.load(), isEmpty);
    });

    group('migration from the single-session file', () {
      test('a stored pairing becomes a list of one', () async {
        final original = session();
        legacyFile().writeAsStringSync(jsonEncode(original.toJson()));

        final peers = await store.load();

        expect(peers, hasLength(1));
        expect(peers.single.key.bytes, original.key.bytes);
        expect(peers.single.peerName, 'Arnav');
        expect(file().existsSync(), isTrue);
      });

      test('the old file is scrubbed, not left behind', () async {
        final original = session();
        legacyFile().writeAsStringSync(jsonEncode(original.toJson()));

        await store.load();

        expect(legacyFile().existsSync(), isFalse,
            reason: 'a live key nothing reads is a key nothing ever deletes');
      });

      test('does not run once there is a peers file', () async {
        // Otherwise forgetting your only friend and reopening the app hands
        // them straight back.
        final migrated = session();
        legacyFile().writeAsStringSync(jsonEncode(migrated.toJson()));
        await store.load();
        await store.remove(migrated.id);

        expect(await store.load(), isEmpty);
      });

      test('an unreadable old file costs nothing', () async {
        legacyFile().writeAsStringSync('{not json');

        expect(await store.load(), isEmpty);
        expect(legacyFile().existsSync(), isFalse);
      });
    });
  });

  group('BleRangeCalibration', () {
    test('round-trips through JSON', () {
      final original = session(bleCalibration: ble(-52.5));
      final restored = PairedSession.fromJson(original.toJson());
      expect(restored.bleCalibration!.refRssiDbm, -52.5);
      expect(restored.bleCalibration!.sigmaDb, 2);
      expect(restored.bleCalibration!.samples, 3);
    });

    test('a session file written before this existed still loads', () {
      final old = session().toJson()..remove('bleCalibration');
      final restored = PairedSession.fromJson(old);
      expect(restored.bleCalibration, isNull,
          reason: 'an old pairing should keep working and learn again');
    });

    test('averages the observations it is given', () {
      var c = BleRangeCalibration.first(-50, at: DateTime(2026));
      c = c.merge(-52, at: DateTime(2026));
      c = c.merge(-54, at: DateTime(2026));
      expect(c.refRssiDbm, closeTo(-52, 1e-9));
      expect(c.samples, 3);
      expect(c.sigmaDb, greaterThan(0),
          reason: 'three readings that disagree should widen the estimate');
    });

    test('clamps an observation that cannot be a metre of air', () {
      // The failure this guard exists for: something fires "together" while the
      // pair are not, and the reference learns a level from that distance.
      final c = BleRangeCalibration.first(-95, at: DateTime(2026));
      expect(c.refRssiDbm,
          greaterThanOrEqualTo(-55.0 - BleRangeCalibration.maxDeviationDb));
    });

    test('is not applied until enough meetups have contributed', () {
      final one = session(bleCalibration: ble(-48, samples: 1));
      expect(one.bleCalibration!.isUsable, isFalse);
      expect(one.engineConfig().fusion.bleRange.refRssiDbm, -55.0,
          reason: 'one reading of one moment is not a calibration');

      final three = session(bleCalibration: ble(-48, samples: 3));
      expect(three.engineConfig().fusion.bleRange.refRssiDbm, -48.0);
    });

    test('never reports a spread tighter than three observations can support', () {
      final agreed = session(bleCalibration: ble(-48, sigmaDb: 0));
      expect(agreed.engineConfig().fusion.bleRange.rssiSigmaDb, 3.0,
          reason: 'three readings agreeing exactly proves the sample is small, '
              'not that the radio is repeatable');
    });

    test('leaves the assumed stride alone', () {
      final both = session(bleCalibration: ble(-48));
      final config = both.engineConfig();
      expect(config.pdr.stepLength.weinbergK,
          const StepLengthConfig().weinbergK);
      expect(config.fusion.bleRange.refRssiDbm, -48.0);
    });
  });
}
