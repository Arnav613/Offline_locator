import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ui/design/design.dart';
import 'package:offline_location/ui/pairing/pair_screen.dart';

/// Onboarding hands a fresh install straight to this screen, and until it had a
/// back button the only way off it was the system back gesture. Nothing on the
/// screen said so, so the hub — and everything reachable from it, groups
/// included — was invisible on a phone that had not paired yet.
void main() {
  Widget app(Widget child) => MaterialApp(theme: AppTheme.dark(), home: child);

  testWidgets('there is a way back to the hub', (tester) async {
    var back = 0;
    await tester.pumpWidget(app(PairScreen(
      onPaired: (_) {},
      userName: 'me',
      onBack: () => back++,
    )));
    await tester.pump();

    await tester.tap(find.byIcon(Icons.arrow_back));
    expect(back, 1);
  });

  testWidgets('and none drawn when there is nowhere to go', (tester) async {
    await tester.pumpWidget(app(PairScreen(
      onPaired: (_) {},
      userName: 'me',
    )));
    await tester.pump();

    expect(find.byIcon(Icons.arrow_back), findsNothing);
  });
}
