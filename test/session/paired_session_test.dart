import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/ephemeral_id.dart';
import 'package:offline_location/core/pdr/pdr_config.dart';
import 'package:offline_location/session/paired_session.dart';

void main() {
  late Directory temp;
  late SessionStore store;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('offline_location_session');
    store = SessionStore(directory: () async => temp.path);
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  PairedSession session({
    DateTime? pairedAt,
    Duration? lifetime,
    StepCalibration? calibration,
    BleRangeCalibration? bleCalibration,
  }) =>
      PairedSession(
        key: SessionKey.generate(),
        pairedAt: pairedAt ?? DateTime(2026, 8, 2, 21),
        peerName: 'Arnav',
        lifetime: lifetime,
        calibration: calibration,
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
    test('round-trips through JSON with its calibration', () {
      final original = session(
        calibration: StepCalibration(
          weinbergK: 0.61,
          gainSigma: 0.04,
          distanceM: 420,
          courseOffsetRad: 0.25,
          measuredAt: DateTime(2026, 8, 2, 20, 30),
        ),
      );

      final restored = PairedSession.fromJson(original.toJson());

      expect(restored.key.bytes, original.key.bytes);
      expect(restored.peerName, 'Arnav');
      expect(restored.pairedAt, original.pairedAt);
      expect(restored.lifetime, original.lifetime);
      expect(restored.calibration!.weinbergK, closeTo(0.61, 1e-9));
      expect(restored.calibration!.distanceM, closeTo(420, 1e-9));
      expect(restored.calibration!.courseOffsetRad, closeTo(0.25, 1e-9));
    });

    test('round-trips with no calibration at all', () {
      final restored = PairedSession.fromJson(session().toJson());
      expect(restored.calibration, isNull);
      expect(restored.isCalibrated, isFalse);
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
    test('applies a calibrated gain and its narrower band', () {
      final s = session(
        calibration: StepCalibration(
          weinbergK: 0.61,
          gainSigma: 0.04,
          distanceM: 400,
          measuredAt: DateTime(2026, 8, 2),
        ),
      );

      final config = s.engineConfig();

      expect(config.pdr.stepLength.weinbergK, closeTo(0.61, 1e-9));
      expect(config.pdr.stepLength.gainSigma, closeTo(0.04, 1e-9));
    });

    test('leaves every other tunable at its default', () {
      // The alternative — a copy that enumerates every field — silently pins
      // whatever the values were the day it was written, and stops tracking the
      // config file it came from.
      final s = session(
        calibration: StepCalibration(
          weinbergK: 0.61,
          gainSigma: 0.04,
          distanceM: 400,
          measuredAt: DateTime(2026, 8, 2),
        ),
      );

      const defaults = StepLengthConfig();
      final tuned = s.engineConfig().pdr.stepLength;

      expect(tuned.minStepM, defaults.minStepM);
      expect(tuned.maxStepM, defaults.maxStepM);
      expect(tuned.defaultStepM, defaults.defaultStepM);
      expect(tuned.relativeSigma, defaults.relativeSigma);
    });

    test('ignores a gain solved over too little ground', () {
      // A gain fitted over 40 m is arithmetic on GPS noise. Storing it is fine
      // — the next walk can be compared against it — but applying it would let
      // a bad number scale every step of the night.
      final s = session(
        calibration: StepCalibration(
          weinbergK: 0.90,
          gainSigma: 0.04,
          distanceM: 40,
          measuredAt: DateTime(2026, 8, 2),
        ),
      );

      expect(s.isCalibrated, isFalse);
      expect(
        s.engineConfig().pdr.stepLength.weinbergK,
        const StepLengthConfig().weinbergK,
      );
    });

    test('an uncalibrated session keeps the wide uncalibrated band', () {
      const defaults = StepLengthConfig();
      final config = session().engineConfig();
      expect(config.pdr.stepLength.weinbergK, defaults.weinbergK);
      expect(config.pdr.stepLength.gainSigma, defaults.gainSigma);
    });
  });

  group('SessionStore', () {
    test('returns null when nothing has been paired', () async {
      expect(await store.load(), isNull);
    });

    test('saves and loads', () async {
      final original = session();
      await store.save(original);

      final loaded = await store.load(now: DateTime(2026, 8, 2, 22));

      expect(loaded, isNotNull);
      expect(loaded!.key.bytes, original.key.bytes);
      expect(loaded.peerName, 'Arnav');
    });

    test('keeps a pairing however long ago it was made', () async {
      // This used to assert the opposite, and the change is the point: a
      // pairing is a friend rather than a night, so the only thing that ends it
      // is someone ending it. The expiry machinery is still here and still
      // correct — see the isExpired tests above — it simply has nothing to act
      // on, because a session read back from disk never carries a lifetime.
      await store.save(session(pairedAt: DateTime(2026, 8, 2, 21)));

      final loaded = await store.load(now: DateTime(2030, 1, 1));

      expect(loaded, isNotNull);
      expect(loaded!.peerName, 'Arnav');
      expect(
          File('${temp.path}${Platform.pathSeparator}${SessionStore.fileName}')
              .existsSync(),
          isTrue,
          reason: 'nothing has asked for this pairing to be forgotten');
    });

    test('discards a corrupt file instead of failing forever', () async {
      File('${temp.path}${Platform.pathSeparator}${SessionStore.fileName}')
          .writeAsStringSync('{not json');

      expect(await store.load(), isNull);
      expect(await store.load(), isNull);
    });

    test('clear removes the key from the file before deleting it', () async {
      final original = session();
      await store.save(original);
      final file =
          File('${temp.path}${Platform.pathSeparator}${SessionStore.fileName}');
      expect(file.readAsStringSync(), contains(original.key.toBase64()));

      await store.clear();

      expect(file.existsSync(), isFalse);
      expect(await store.load(), isNull);
    });

    test('clear on an empty store is not an error', () async {
      await store.clear();
      expect(await store.load(), isNull);
    });

    test('a saved calibration survives a reload', () async {
      await store.save(session(
        calibration: StepCalibration(
          weinbergK: 0.61,
          gainSigma: 0.04,
          distanceM: 400,
          measuredAt: DateTime(2026, 8, 2, 20),
        ),
      ));

      final loaded = await store.load(now: DateTime(2026, 8, 2, 22));

      expect(loaded!.isCalibrated, isTrue);
      expect(loaded.engineConfig().pdr.stepLength.weinbergK, closeTo(0.61, 1e-9));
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

    test('does not disturb the step calibration alongside it', () {
      final both = session(
        calibration: StepCalibration(
          weinbergK: 0.61,
          gainSigma: 0.04,
          distanceM: 420,
          measuredAt: DateTime(2026, 8, 2, 20),
        ),
        bleCalibration: ble(-48),
      );
      final config = both.engineConfig();
      expect(config.pdr.stepLength.weinbergK, 0.61);
      expect(config.fusion.bleRange.refRssiDbm, -48.0);
    });
  });
}
