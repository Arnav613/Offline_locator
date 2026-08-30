import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/ephemeral_id.dart';
import 'package:offline_location/session/paired_session.dart';
import 'package:offline_location/ui/design/design.dart';
import 'package:offline_location/ui/pairing/pair_screen.dart';

PairedSession _peer(String name) => PairedSession(
      key: SessionKey(
        Uint8List.fromList(List.generate(32, (i) => name.hashCode + i & 0xFF)),
      ),
      pairedAt: DateTime.utc(2026, 8, 30),
      peerName: name,
    );

/// The landing screen is a `SingleChildScrollView`, so everything is built
/// whether or not it is on screen — but a small surface still clips taps, and
/// the friend list sits below two buttons.
Future<void> _pump(
  WidgetTester tester, {
  List<PairedSession> peers = const [],
  ValueChanged<PairedSession>? onStart,
  VoidCallback? onOpenGroups,
  int groupCount = 0,
}) async {
  tester.view.physicalSize = const Size(1000, 3000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(MaterialApp(
    theme: AppTheme.dark(),
    home: PairScreen(
      peers: peers,
      onPaired: (_) {},
      userName: 'me',
      onStart: onStart,
      onOpenGroups: onOpenGroups,
      groupCount: groupCount,
    ),
  ));
  await tester.pump();
}

void main() {
  /// The hub that used to sit in front of this is gone. Everything it was the
  /// only home for has to be here, or it is unreachable — which is exactly how
  /// groups became invisible when they lived on the hub alone.
  group('as the front of the app', () {
    testWidgets('pairing and groups are both offered on a fresh install',
        (tester) async {
      var groups = 0;
      await _pump(tester, onOpenGroups: () => groups++);

      expect(find.text('Find nearby'), findsOneWidget);
      await tester.tap(find.text('Make a group'));
      expect(groups, 1);
    });

    testWidgets('the group button counts them once there are some',
        (tester) async {
      await _pump(tester, onOpenGroups: () {}, groupCount: 3);
      expect(find.text('Groups (3)'), findsOneWidget);
      expect(find.text('Make a group'), findsNothing);
    });

    testWidgets('friends are listed, and tapping one goes and finds them',
        (tester) async {
      PairedSession? started;
      await _pump(
        tester,
        peers: [_peer('bob'), _peer('carol')],
        onStart: (p) => started = p,
      );

      expect(find.text('bob'), findsOneWidget);
      expect(find.text('carol'), findsOneWidget);

      await tester.tap(find.text('carol'));
      expect(started?.peerName, 'carol');
    });

    testWidgets('no list at all when this phone knows nobody', (tester) async {
      await _pump(tester);
      expect(find.text('Your friends'), findsNothing);
    });
  });

  /// Readiness used to be a permanent list, most of it green on every launch.
  /// Something correct every time is something people stop reading, which is
  /// the wrong habit for the surface that explains why nothing works.
  group('the readiness banner', () {
    testWidgets('stays out of the way while nothing is wrong', (tester) async {
      // `Permissions.status` has no platform behind it under test and answers
      // `unknown`, which counts as ready on purpose — see [PermissionStatus].
      await _pump(tester);
      expect(find.byIcon(Icons.error_outline), findsNothing);
    });
  });
}
