import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/session/app_settings.dart';

void main() {
  group('AppSettings', () {
    test('a v3 file with a satellite choice still reads, minus the choice', () {
      // `useSatellites` was a user setting for one version. It is gone — the
      // satellite fallback is the only source whose error does not grow with
      // the night, so a switch that turned it off only ever made the app
      // quietly worse. A file from that version still parses and the dead key
      // is simply not read back, which is worth a test because the tempting
      // alternative — failing the parse on an unknown field — would wipe every
      // other preference the user had set.
      final old = AppSettings.fromJson(const {
        'v': 3,
        'userName': 'Arnav',
        'useImperial': true,
        'haptics': false,
        'showDiagnostics': false,
        'useSatellites': false,
      });

      expect(old.userName, 'Arnav');
      expect(old.useImperial, isTrue);
      expect(old.haptics, isFalse);
      expect(old.showDiagnostics, isFalse);
    });

    test('survives a round trip', () {
      const settings = AppSettings(
        useImperial: true,
        haptics: false,
        showDiagnostics: false,
        onboarded: true,
      );

      final restored = AppSettings.fromJson(settings.toJson());

      expect(restored.useImperial, isTrue);
      expect(restored.haptics, isFalse);
      expect(restored.showDiagnostics, isFalse);
      expect(restored.onboarded, isTrue);
    });

    test('a v2 file with a theme choice still reads, minus the choice', () {
      // The app had a light theme and a three-way Appearance toggle; it has
      // neither now. A settings file from that version still parses, and the
      // dead key is simply not read back.
      final old = AppSettings.fromJson(const {
        'v': 2,
        'userName': 'Arnav',
        'themeMode': 'light',
        'useImperial': true,
        'haptics': false,
        'showDiagnostics': false,
      });

      expect(old.userName, 'Arnav');
      expect(old.useImperial, isTrue);
      expect(old.haptics, isFalse);
      expect(old.showDiagnostics, isFalse);
    });

    test('copyWith leaves the others alone', () {
      const settings = AppSettings(haptics: false);
      final on = settings.copyWith(showDiagnostics: false);

      expect(on.showDiagnostics, isFalse);
      expect(on.haptics, isFalse);
    });
  });

  group('the onboarding flag', () {
    test('a fresh install has not been onboarded', () {
      // No settings file at all, which is the state `SettingsStore.load`
      // returns the defaults for. This is the one case that must show the
      // introduction.
      expect(const AppSettings().onboarded, isFalse);
    });

    test('a malformed or empty file reads as a fresh install', () {
      expect(AppSettings.fromJson(const {}).onboarded, isFalse);
    });

    test('an existing install is not made to sit through it again', () {
      // The upgrade path, and the reason the fallback is not simply `false`:
      // anyone with a settings file predating this flag has been through
      // onboarding — having a file is the proof — and replaying the
      // introduction on their next launch would be the only thing they notice
      // about the update.
      final old = AppSettings.fromJson(const {
        'v': 3,
        'userName': 'Arnav',
        'haptics': true,
      });

      expect(old.onboarded, isTrue);
    });

    test('round-trips once set', () {
      final restored =
          AppSettings.fromJson(const AppSettings(onboarded: true).toJson());
      expect(restored.onboarded, isTrue);
    });
  });

  group('the name the phone remembers', () {
    test('starts empty rather than guessing at one', () {
      expect(const AppSettings().userName, '');
    });

    test('round-trips', () {
      final restored =
          AppSettings.fromJson(const AppSettings(userName: 'Arnav').toJson());
      expect(restored.userName, 'Arnav');
    });

    test('reads a file written before the field existed', () {
      // Exactly the shape of a v1 settings.json. It must load rather than
      // throw, and land on the same state a fresh install starts in — so the
      // migration is the default and there is no version branch to get wrong.
      final v1 = {
        'v': 1,
        'themeMode': 'light',
        'useImperial': true,
        'haptics': false,
        'showDiagnostics': false,
      };
      final restored = AppSettings.fromJson(v1);
      expect(restored.userName, '');
      expect(restored.useImperial, isTrue,
          reason: 'the rest of the old file is still honoured');
    });

    test('is trimmed on the way in, so a stray space is not a name', () {
      expect(AppSettings.fromJson({'userName': '  Arnav  '}).userName, 'Arnav');
    });

    test('survives a change to something unrelated', () {
      const s = AppSettings(userName: 'Arnav');
      expect(s.copyWith(haptics: false).userName, 'Arnav');
    });
  });
}
