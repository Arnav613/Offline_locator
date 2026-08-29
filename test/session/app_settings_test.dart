import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/session/app_settings.dart';

void main() {
  group('AppSettings', () {
    test('satellites are on unless the user turns them off', () {
      // The default decides whether the fallback exists for anyone who never
      // opens Settings, which is most people. It was effectively `false` for
      // the whole life of the app — not as a default but as a hard-coded
      // `gps: false` in the radar screen — and the entire GNSS path was dead
      // because of it.
      expect(const AppSettings().useSatellites, isTrue);
    });

    test('survives a round trip', () {
      const settings = AppSettings(
        useImperial: true,
        haptics: false,
        showDiagnostics: false,
        useSatellites: false,
      );

      final restored = AppSettings.fromJson(settings.toJson());

      expect(restored.useImperial, isTrue);
      expect(restored.haptics, isFalse);
      expect(restored.showDiagnostics, isFalse);
      expect(restored.useSatellites, isFalse);
    });

    test('a v2 file with a theme choice still reads, minus the choice', () {
      // The app had a light theme and a three-way Appearance toggle; it has
      // neither now. A settings file from that version still parses, and the
      // dead key is simply not read back — which is worth a test because the
      // tempting alternative, failing the parse on an unknown field, would wipe
      // every other preference the user had set.
      final old = AppSettings.fromJson(const {
        'v': 2,
        'userName': 'Arnav',
        'themeMode': 'light',
        'useImperial': true,
        'haptics': false,
        'showDiagnostics': false,
        'useSatellites': false,
      });

      expect(old.userName, 'Arnav');
      expect(old.useImperial, isTrue);
      expect(old.haptics, isFalse);
      expect(old.showDiagnostics, isFalse);
      expect(old.useSatellites, isFalse);
    });

    test('a settings file written before this option reads as on', () {
      // The upgrade path. Someone already running the app has a settings.json
      // with no such key, and the fallback should switch itself on for them
      // rather than staying invisibly off for the one user who cannot tell the
      // difference between "off" and "never existed".
      final old = AppSettings.fromJson(const {
        'v': 1,
        'themeMode': 'dark',
        'useImperial': false,
        'haptics': true,
        'showDiagnostics': true,
      });

      expect(old.useSatellites, isTrue);
    });

    test('copyWith leaves the others alone', () {
      const settings = AppSettings(useSatellites: true, haptics: false);
      final off = settings.copyWith(useSatellites: false);

      expect(off.useSatellites, isFalse);
      expect(off.haptics, isFalse);
    });

    test('a malformed file does not lose the fallback', () {
      // Defaults are a perfectly good answer to an unreadable settings file,
      // and the right default here is on.
      expect(AppSettings.fromJson(const {}).useSatellites, isTrue);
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
        'useSatellites': false,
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
