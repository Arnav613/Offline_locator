import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/platform/log_store.dart';

void main() {
  group('LogStore.sessionFileName', () {
    final startedAt = DateTime(2026, 7, 31, 23, 4, 9);

    test('sorts chronologically as plain text', () {
      // The listing sorts by name, so the timestamp has to be zero-padded and
      // most-significant-first or the newest log is not the one at the top.
      final earlier = LogStore.sessionFileName(startedAt: DateTime(2026, 7, 31, 9, 5, 1));
      final later = LogStore.sessionFileName(startedAt: startedAt);
      expect(earlier.compareTo(later), lessThan(0));
      expect(earlier, '2026-07-31_090501.olog');
    });

    test('slugs the label so it survives a file system', () {
      final name = LogStore.sessionFileName(
        startedAt: startedAt,
        label: 'A55 pocket, Bar Kolibri / closed loop',
      );
      expect(name, '2026-07-31_230409_a55-pocket-bar-kolibri-closed-loop.olog');
    });

    test('omits the slug entirely when there is no label', () {
      expect(LogStore.sessionFileName(startedAt: startedAt), '2026-07-31_230409.olog');
    });

    test('truncates a rambling label rather than producing an unopenable name', () {
      final name = LogStore.sessionFileName(
        startedAt: startedAt,
        label: 'a' * 200,
      );
      expect(name.length, lessThan(70));
      expect(name, endsWith(LogStore.logExtension));
    });

    test('a label of pure punctuation degrades to no slug', () {
      expect(LogStore.sessionFileName(startedAt: startedAt, label: '///'),
          '2026-07-31_230409.olog');
    });
  });
}
