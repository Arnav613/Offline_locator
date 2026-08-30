import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/ephemeral_id.dart';
import 'package:offline_location/session/group.dart';
import 'package:offline_location/session/paired_session.dart';
import 'package:offline_location/ui/design/theme.dart';
import 'package:offline_location/ui/group/group_screen.dart';

MemberId _m(int n) => MemberId(n.toRadixString(16).padLeft(16, '0'));

Group _group({
  String name = 'the pub',
  int others = 0,
  int seed = 0,
  Map<String, DateTime> invitations = const {},
}) =>
    Group(
      key: SessionKey(Uint8List.fromList(List.generate(32, (i) => i + seed))),
      self: _m(1),
      createdAt: DateTime.utc(2026, 8, 30),
      name: name,
      members: {
        _m(1): GroupMember(id: _m(1), name: 'me'),
        for (var i = 2; i <= others + 1; i++)
          _m(i): GroupMember(id: _m(i), name: 'friend$i'),
      },
      invitations: invitations,
    );

PairedSession _peer(String name) => PairedSession(
      key: SessionKey(
        Uint8List.fromList(List.generate(32, (i) => name.hashCode + i & 0xFF)),
      ),
      pairedAt: DateTime.utc(2026, 8, 30),
      peerName: name,
    );

Future<void> _pump(
  WidgetTester tester, {
  List<Group> groups = const [],
  bool loaded = true,
  List<PairedSession> peers = const [],
  void Function(String, List<String>)? onCreate,
  void Function(String, String)? onInvite,
  void Function(String)? onLeave,
  void Function(Group)? onStart,
  VoidCallback? onBack,
}) async {
  await tester.pumpWidget(MaterialApp(
    theme: AppTheme.dark(),
    home: GroupScreen(
      groups: groups,
      loaded: loaded,
      peers: peers,
      onCreate: onCreate,
      onInvite: onInvite,
      onLeave: onLeave,
      onStart: onStart,
      onBack: onBack,
    ),
  ));
}

void main() {
  /// An install with three groups must not flash "no groups yet" on every
  /// launch, which is what inferring emptiness from an unfilled list would do.
  testWidgets('nothing is claimed before the file has been read',
      (tester) async {
    await _pump(tester, loaded: false);
    expect(find.text('No groups yet'), findsNothing);
  });

  testWidgets('an install with no groups is offered one', (tester) async {
    await _pump(tester, onCreate: (_, _) {});
    expect(find.text('No groups yet'), findsOneWidget);
    expect(find.text('Make a group'), findsOneWidget);
  });

  testWidgets('a group with nobody in it says so without calling itself empty',
      (tester) async {
    await _pump(tester, groups: [_group()]);
    expect(find.text('the pub'), findsOneWidget);
    // You are in it, so "empty" would be wrong as well as discouraging.
    expect(find.text('Just you so far'), findsOneWidget);
  });

  testWidgets('a group counts everybody, including you', (tester) async {
    await _pump(tester, groups: [_group(others: 2)]);
    expect(find.text('3 people'), findsOneWidget);
    expect(find.text('friend2'), findsOneWidget);
    expect(find.text('friend3'), findsOneWidget);
  });

  testWidgets('an unnamed group is still identifiable', (tester) async {
    await _pump(tester, groups: [_group(name: '')]);
    expect(find.text('Untitled group'), findsOneWidget);
  });

  testWidgets('creating a group asks for a name and for who is in it',
      (tester) async {
    String? created;
    List<String>? invited;
    final bob = _peer('Bob');
    await _pump(
      tester,
      groups: [_group()],
      peers: [bob],
      onCreate: (n, ids) {
        created = n;
        invited = ids;
      },
    );

    await tester.tap(find.text('New group'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '  festival  ');
    await tester.tap(find.text('Bob'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();

    expect(created, 'festival');
    expect(invited, [bob.id]);
  });

  /// A group of one is a key with nothing to say. The name alone is not enough.
  testWidgets('a group cannot be created with nobody in it', (tester) async {
    var called = false;
    await _pump(
      tester,
      groups: [_group()],
      peers: [_peer('Bob')],
      onCreate: (_, _) => called = true,
    );

    await tester.tap(find.text('New group'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'festival');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();

    expect(called, isFalse);
  });

  testWidgets('a group named only in whitespace is not created', (tester) async {
    var called = false;
    await _pump(
      tester,
      groups: [_group()],
      peers: [_peer('Bob')],
      onCreate: (_, _) => called = true,
    );

    await tester.tap(find.text('New group'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '   ');
    await tester.tap(find.text('Bob'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();

    expect(called, isFalse);
  });

  /// With nobody paired there is nothing an invitation can travel down, so the
  /// flow says the prerequisite rather than letting a dead group be made.
  testWidgets('with nobody paired, the create flow says why it cannot finish',
      (tester) async {
    var called = false;
    await _pump(tester, groups: [_group()], onCreate: (_, _) => called = true);

    await tester.tap(find.text('New group'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'festival');
    await tester.pumpAndSettle();
    expect(find.textContaining('Pair with a friend first'), findsOneWidget);

    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();
    expect(called, isFalse);
  });

  group('inviting', () {
    testWidgets('a paired friend can be invited', (tester) async {
      String? invitedTo;
      await _pump(
        tester,
        groups: [_group()],
        peers: [_peer('Bob')],
        onInvite: (groupId, peerId) => invitedTo = groupId,
      );

      await tester.tap(find.text('Invite a friend'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Bob'));
      await tester.pumpAndSettle();

      expect(invitedTo, isNotNull);
    });

    /// An invitation travels over an already-authenticated pairwise link, so
    /// with nobody paired there is nothing to send one down. Offering a button
    /// that opens an empty sheet would be offering an action that cannot work.
    testWidgets('with nobody paired, no invitation is offered at all',
        (tester) async {
      await _pump(
        tester,
        groups: [_group()],
        peers: const [],
        onInvite: (_, _) {},
      );
      // No invite affordance at all when there is nobody to invite.
      expect(find.text('Invite a friend'), findsNothing);
    });

    testWidgets('a full group says the cap is the radio, not a rule',
        (tester) async {
      await _pump(
        tester,
        groups: [_group(others: Group.maxMembers - 1)],
        peers: [_peer('Bob')],
        onInvite: (_, _) {},
      );
      expect(find.textContaining('Full'), findsOneWidget);
      expect(find.text('Invite a friend'), findsNothing);
    });
  });

  group('leaving', () {
    testWidgets('leaving is confirmed before it happens', (tester) async {
      String? left;
      await _pump(tester, groups: [_group()], onLeave: (id) => left = id);

      await tester.tap(find.byIcon(Icons.logout));
      await tester.pumpAndSettle();
      expect(find.text('Leave this group?'), findsOneWidget);

      await tester.tap(find.text('Stay'));
      await tester.pumpAndSettle();
      expect(left, isNull);
    });

    testWidgets('confirming leaves', (tester) async {
      String? left;
      final g = _group();
      await _pump(tester, groups: [g], onLeave: (id) => left = id);

      await tester.tap(find.byIcon(Icons.logout));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Leave'));
      await tester.pumpAndSettle();

      expect(left, g.id);
    });

    testWidgets('a screen with no leave handler offers no way to leave',
        (tester) async {
      await _pump(tester, groups: [_group()]);
      expect(find.byIcon(Icons.logout), findsNothing);
    });
  });

  group('going to find everybody', () {
    testWidgets('a group can be started the way a friend is', (tester) async {
      Group? started;
      final g = _group(others: 2);
      await _pump(tester, groups: [g], onStart: (x) => started = x);

      await tester.tap(find.text('Find everyone'));
      await tester.pumpAndSettle();

      expect(started?.id, g.id);
    });

    testWidgets('a screen with nowhere to go offers no way to start',
        (tester) async {
      await _pump(tester, groups: [_group()]);
      expect(find.text('Find everyone'), findsNothing);
    });

    /// There is nobody to find, so the radar would draw an empty sweep and read
    /// as the estimator failing rather than as an empty group.
    testWidgets('a group of just you cannot be started', (tester) async {
      var started = false;
      await _pump(tester, groups: [_group()], onStart: (_) => started = true);

      await tester.tap(find.text('Find everyone'), warnIfMissed: false);
      await tester.pumpAndSettle();

      expect(started, isFalse);
      expect(find.textContaining('Invite somebody first'), findsOneWidget);
    });

    /// A delivered invitation is not a member: whether they tapped accept
    /// happened on their phone, out of earshot.
    testWidgets('a delivered invitation is not enough to start', (tester) async {
      var started = false;
      await _pump(
        tester,
        groups: [
          _group(invitations: {'peer-1': DateTime.utc(2026, 8, 30)}),
        ],
        peers: [_peer('Bob')],
        onStart: (_) => started = true,
      );

      await tester.tap(find.text('Find everyone'), warnIfMissed: false);
      await tester.pumpAndSettle();

      expect(started, isFalse);
      expect(find.textContaining('Waiting for somebody to accept'),
          findsOneWidget);
    });

    testWidgets('back is offered explicitly, since a stage is not a route',
        (tester) async {
      var back = false;
      await _pump(tester, groups: [_group()], onBack: () => back = true);

      await tester.tap(find.byIcon(Icons.arrow_back));
      await tester.pumpAndSettle();
      expect(back, isTrue);
    });
  });

  group('invitations that have been sent', () {
    /// This phone cannot tell that the friend it invited is the member who
    /// later appears — the two identities live in different spaces on purpose —
    /// so the screen says what was delivered and not who is coming.
    testWidgets('a delivered invitation is shown as delivered, not as a member',
        (tester) async {
      final peer = _peer('Bob');
      await _pump(
        tester,
        groups: [
          _group(invitations: {peer.id: DateTime.now()}),
        ],
        peers: [peer],
      );

      expect(find.text('Invitations sent'), findsOneWidget);
      expect(find.text('Bob — delivered'), findsOneWidget);
      // Still nobody else in the group.
      expect(find.text('Just you so far'), findsOneWidget);
    });

    testWidgets('an invitation to a pairing since removed still shows',
        (tester) async {
      await _pump(
        tester,
        groups: [
          _group(invitations: {'gone': DateTime.now()}),
        ],
        peers: const [],
      );
      // The invitation still happened, so it does not vanish with the pairing.
      expect(find.text('a friend — delivered'), findsOneWidget);
    });

    testWidgets('an invitation past its day is not shown', (tester) async {
      final peer = _peer('Bob');
      await _pump(
        tester,
        groups: [
          _group(
            invitations: {
              peer.id: DateTime.now().subtract(const Duration(days: 3)),
            },
          ),
        ],
        peers: [peer],
      );
      expect(find.text('Invitations sent'), findsNothing);
    });
  });
}
