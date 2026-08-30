import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/ephemeral_id.dart';
import 'package:offline_location/session/app_settings.dart';
import 'package:offline_location/session/paired_session.dart';
import 'package:offline_location/ui/design/design.dart';
import 'package:offline_location/ui/home/home_screen.dart';

PairedSession _peer(String name) => PairedSession(
      key: SessionKey(
        Uint8List.fromList(List.generate(32, (i) => name.hashCode + i & 0xFF)),
      ),
      pairedAt: DateTime.utc(2026, 8, 30),
      peerName: name,
    );

/// Pumps the hub on a surface tall enough to hold all of it.
///
/// The hub is a `ListView`, which builds lazily, and the entry point into
/// groups is the last thing on it — on a default 800pt test surface it is never
/// built and every finder for it reports nothing, which looks exactly like the
/// button being missing.
///
/// The pending periodic timer is the other trap: the expiry countdown ticks
/// once a minute forever, and a test that ends without disposing the widget
/// fails on the pending timer rather than on anything it asserted. Every test
/// here tears the tree down through [_settle].
Future<void> _pump(
  WidgetTester tester, {
  List<PairedSession> peers = const [],
  VoidCallback? onAddFriend,
  VoidCallback? onOpenGroups,
  int groupCount = 0,
}) async {
  tester.view.physicalSize = const Size(1000, 3000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(MaterialApp(
    theme: AppTheme.dark(),
    home: HomeScreen(
      peers: peers,
      active: null,
      settings: const AppSettings(),
      onSelect: (_) {},
      onStart: (_) {},
      onAddFriend: onAddFriend ?? () {},
      onOpenSettings: () {},
      onOpenGroups: onOpenGroups,
      groupCount: groupCount,
    ),
  ));
  await tester.pump();
}

/// Disposes the tree so the countdown timer is cancelled.
Future<void> _settle(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
}

void main() {
  /// A fresh install used to be sent to pairing and never reached the hub,
  /// which made groups undiscoverable: the only way into them is from here. So
  /// the hub has to survive knowing nobody.
  group('with nobody paired', () {
    testWidgets('the hub builds rather than throwing on an empty list',
        (tester) async {
      await _pump(tester);
      expect(find.text('Nobody yet'), findsOneWidget);
      await _settle(tester);
    });

    testWidgets('the way into groups is offered before anyone is paired',
        (tester) async {
      var opened = 0;
      await _pump(tester, onOpenGroups: () => opened++);

      await tester.tap(find.text('Make a group'));
      expect(opened, 1);
      await _settle(tester);
    });

    testWidgets('pairing is the one thing asked for', (tester) async {
      var asked = 0;
      await _pump(tester, onAddFriend: () => asked++);

      // Exactly one, not two: the empty card asks, and the standing "pair with
      // someone new" button below stands down so the screen has a single job.
      expect(find.text('Pair with someone new'), findsNothing);
      await tester.tap(find.text('Pair with someone'));
      expect(asked, 1);
      await _settle(tester);
    });

    /// The readiness list is worth reading *before* pairing — it is what tells
    /// you Bluetooth is off — so it must not name a friend who does not exist.
    testWidgets('the readiness list still draws with no friend to name',
        (tester) async {
      await _pump(tester);
      expect(find.text('Signal calibration'), findsOneWidget);
      await _settle(tester);
    });
  });

  group('with somebody paired', () {
    testWidgets('the hub is about them, and still offers groups',
        (tester) async {
      await _pump(tester, peers: [_peer('bob')], groupCount: 2,
          onOpenGroups: () {});

      expect(find.text('Nobody yet'), findsNothing);
      expect(find.text('Groups (2)'), findsOneWidget);
      expect(find.text('Pair with someone new'), findsOneWidget);
      await _settle(tester);
    });
  });
}
