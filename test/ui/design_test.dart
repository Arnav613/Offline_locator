import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/ui/design/design.dart';

/// Pumps [child] under the app theme and fails if it throws.
///
/// This used to pump under two themes, and the bug it was looking for was a
/// colour that only resolved under the brightness the developer happened to be
/// running. There is one brightness now, so that bug cannot exist; what remains
/// worth checking is that every widget in the design system builds at all under
/// the real theme rather than under the bare default a careless test provides.
Future<void> _pumpBoth(WidgetTester tester, Widget child) async {
  await tester.pumpWidget(MaterialApp(
    theme: AppTheme.dark(),
    home: Scaffold(body: SingleChildScrollView(child: child)),
  ));
  await tester.pump(const Duration(milliseconds: 300));
  expect(tester.takeException(), isNull);
}

/// Perceived luminance, for the contrast checks below.
double _luminance(Color c) => Color(c.toARGB32()).computeLuminance();

/// WCAG contrast ratio between two opaque colours.
double _contrast(Color a, Color b) {
  final la = _luminance(a);
  final lb = _luminance(b);
  final hi = la > lb ? la : lb;
  final lo = la > lb ? lb : la;
  return (hi + 0.05) / (lo + 0.05);
}

void main() {
  group('theme', () {
    test('carries the semantic colours', () {
      expect(AppTheme.dark().extension<AppColors>(), isNotNull);
    });

    test('is dark, and its surfaces step in one direction', () {
      final scheme = AppTheme.dark().colorScheme;
      expect(scheme.brightness, Brightness.dark);

      // The container ladder is what gives a stack of cards its depth. Out of
      // order — which is easy to do by hand-writing six hex values — and a
      // "higher" surface reads as a hole instead of as a raised panel.
      final ladder = [
        scheme.surfaceContainerLowest,
        scheme.surfaceContainerLow,
        scheme.surfaceContainer,
        scheme.surfaceContainerHigh,
        scheme.surfaceContainerHighest,
      ];
      for (var i = 1; i < ladder.length; i++) {
        expect(
          _luminance(ladder[i]),
          greaterThan(_luminance(ladder[i - 1])),
          reason: 'container step $i is not lighter than the one below it',
        );
      }
    });

    test('every semantic colour is readable on the surface it sits on', () {
      // The failure this catches is the one a retuned palette actually has:
      // an accent picked to look right next to another accent, which then does
      // not clear contrast against the dark field it is drawn on. 3:1 is the
      // WCAG threshold for large text and graphical objects, which is what all
      // of these are — chips, dial strokes, chart lines.
      final scheme = AppTheme.dark().colorScheme;
      final colors = AppColors.dark;
      final onSurface = <String, Color>{
        'tierRanged': colors.tierRanged,
        'tierGlobal': colors.tierGlobal,
        'tierLinked': colors.tierLinked,
        'tierStale': colors.tierStale,
        'tierLost': colors.tierLost,
        'statusOk': colors.statusOk,
        'statusDegraded': colors.statusDegraded,
        'statusDead': colors.statusDead,
        'seriesEstimate': colors.seriesEstimate,
        'seriesTruth': colors.seriesTruth,
        'seriesPeer': colors.seriesPeer,
        'primary': scheme.primary,
        'secondary': scheme.secondary,
      };
      onSurface.forEach((name, color) {
        expect(
          _contrast(color, scheme.surface),
          greaterThanOrEqualTo(3.0),
          reason: '$name does not clear 3:1 against the app surface',
        );
      });
    });

    test('the working tiers do not collide with the brand', () {
      // tierLinked deliberately sits in the brand family — the ordinary state
      // should look like the app — which is exactly why it needs a floor. Too
      // close and a LINKED chip disappears into a primary button behind it.
      expect(
        _contrast(AppColors.dark.tierLinked, kBrandSeed),
        greaterThan(1.6),
      );
    });

    testWidgets('semantic colours survive a theme with no extension',
        (tester) async {
      // A bare MaterialApp, as a widget test or a foreign route would provide.
      // This used to throw on the null assertion and take the screen with it.
      late AppColors resolved;
      await tester.pumpWidget(MaterialApp(
        home: Builder(builder: (context) {
          resolved = context.appColors;
          return const SizedBox();
        }),
      ));
      expect(tester.takeException(), isNull);
      expect(resolved.tierRanged, isNotNull);
    });
  });

  group('tier presentation', () {
    test('every tier has a distinct label, icon and colour', () {
      // Colour alone is not enough — five states keyed on hue are unreadable to
      // a red/green deficiency and in direct sunlight — so each channel has to
      // distinguish them on its own.
      final labels = RangingTier.values.map(tierLabel).toSet();
      final icons = RangingTier.values.map(tierIcon).toSet();
      final colours =
          RangingTier.values.map(AppColors.dark.forTier).toSet();
      expect(labels.length, RangingTier.values.length);
      expect(icons.length, RangingTier.values.length);
      expect(colours.length, RangingTier.values.length);
    });

    test('every tier has an explanation', () {
      for (final tier in RangingTier.values) {
        expect(tierExplanation(tier), isNotEmpty);
      }
    });
  });

  group('confidence', () {
    test('grades sigma from good to hopeless without repeating itself', () {
      const colors = AppColors.dark;
      expect(colors.forSigma(1), colors.confidenceHigh);
      expect(colors.forSigma(10), colors.confidenceMedium);
      expect(colors.forSigma(40), colors.confidenceLow);
    });

    test('the sentence changes with the number', () {
      final wordings = [1.0, 4.0, 10.0, 40.0]
          .map(ConfidenceBar.describe)
          .toSet();
      expect(wordings.length, 4);
    });
  });

  group('TimeSeries', () {
    test('drops the oldest once full rather than growing', () {
      final s = TimeSeries(name: 'x', capacity: 10);
      for (var i = 0; i < 50; i++) {
        s.add(i.toDouble(), i.toDouble());
      }
      expect(s.length, 10);
      expect(s.latest!.value, 49);
      expect(s.points.first.value, 40);
    });

    test('refuses values that would poison the axis', () {
      final s = TimeSeries(name: 'x');
      s
        ..add(0, double.nan)
        ..add(1, double.infinity)
        ..add(2, 5);
      expect(s.length, 1);
    });

    test('keeps out-of-order points instead of hiding them', () {
      // The sensor streams genuinely deliver these and the debug screen exists
      // to expose that, so a chart that silently dropped them would hide the
      // defect it was opened to find.
      final s = TimeSeries(name: 'x')
        ..add(0, 1)
        ..add(5, 2)
        ..add(3, 3);
      expect(s.length, 3);
    });

    test('a flat series still gets a non-zero range', () {
      final s = TimeSeries(name: 'x')
        ..add(0, 7)
        ..add(1, 7);
      final r = s.range();
      expect(r.max, greaterThan(r.min));
    });

    test('the range covers the sigma band, not just the line', () {
      final s = TimeSeries(name: 'x')
        ..add(0, 10, sigma: 4)
        ..add(1, 10, sigma: 4);
      final r = s.range();
      expect(r.min, lessThan(6));
      expect(r.max, greaterThan(14));
    });
  });

  group('SpanRecorder', () {
    test('only records a boundary when the value actually changes', () {
      final r = SpanRecorder<String>();
      for (var i = 0; i < 100; i++) {
        r.observe(i.toDouble(), 'a');
      }
      r.observe(100, 'b');
      expect(r.spans.length, 2);
      expect(r.spans.first.endT, 100);
      expect(r.spans.last.endT, isNull, reason: 'the current span stays open');
      expect(r.current, 'b');
    });

    test('bounds itself on a pathological stream of changes', () {
      final r = SpanRecorder<int>(maxSpans: 10);
      for (var i = 0; i < 500; i++) {
        r.observe(i.toDouble(), i);
      }
      expect(r.spans.length, 10);
    });
  });

  group('widgets render', () {
    testWidgets('cards, rows and status', (tester) async {
      await _pumpBoth(
        tester,
        Column(
          children: [
            const SectionHeader(title: 'Section', subtitle: 'With a subtitle'),
            AppCard(
              child: Column(
                children: [
                  for (final tier in RangingTier.values) TierChip(tier: tier),
                  const MetricRow(label: 'A number', value: '12.34'),
                  const MetricRow(
                      label: 'Prose', value: 'connected', numeric: false),
                  for (final status in HealthStatus.values)
                    StatusRow(status: status, label: status.name),
                  const ConfidenceBar(sigmaM: 12),
                  const StatTile(label: 'Tile', value: '42', unit: 'm'),
                ],
              ),
            ),
            const EmptyState(
              icon: Icons.inbox,
              title: 'Nothing here',
              message: 'And here is why.',
            ),
          ],
        ),
      );
    });

    testWidgets('charts, including with no data at all', (tester) async {
      final full = TimeSeries(name: 'full', unit: 'm');
      for (var i = 0; i < 200; i++) {
        full.add(i.toDouble(), (i % 20).toDouble(), sigma: 2);
      }
      final empty = TimeSeries(name: 'empty');
      final single = TimeSeries(name: 'single')..add(0, 1);

      await _pumpBoth(
        tester,
        Column(
          children: [
            for (final s in [full, empty, single]) ...[
              SizedBox(
                height: 40,
                child: Sparkline(series: s),
              ),
              StripChart(
                series: [ChartSeries(data: s, color: Colors.blue, showBand: true)],
                events: const [
                  SeriesEvent(10, 'rendezvous'),
                  SeriesEvent(20, 'walking', endT: 40),
                ],
                now: 200,
              ),
            ],
          ],
        ),
      );
    });

    testWidgets('timeline, including an empty lane', (tester) async {
      await _pumpBoth(
        tester,
        TimelineChart(
          startT: 0,
          endT: 100,
          scrubT: 50,
          lanes: [
            TimelineLane(
              name: 'Tier',
              bands: TimelineBand.fromSpans(
                (SpanRecorder<RangingTier>()
                      ..observe(0, RangingTier.linked)
                      ..observe(40, RangingTier.stale))
                    .spans,
                now: 100,
                color: AppColors.dark.forTier,
                label: tierLabel,
              ),
            ),
            const TimelineLane(name: 'Nothing'),
            const TimelineLane(
              name: 'Events',
              markers: [SeriesEvent(25, 'align')],
            ),
          ],
        ),
      );
    });
  });
}
