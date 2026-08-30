import 'dart:async';

import 'package:flutter/material.dart';

import '../../platform/permissions.dart';
import '../../session/paired_session.dart';
import '../design/brand_mark.dart';
import '../design/design.dart';
import 'nearby_screen.dart';

/// The screen the app opens on: pair with somebody, make a group, or go and
/// find a friend you already know.
///
/// ## Why this is the landing screen and not a hub
///
/// There used to be a separate hub in front of this, holding the friend list,
/// the readiness list and the button that started a session. It was one screen
/// too many. The two things a person opens this app to do are *pair* and *go
/// and find someone*, and putting a menu between the launcher and both of them
/// bought nothing — worse, the way into groups lived only on that hub, so a
/// phone that had not paired yet never saw it.
///
/// So this screen is the whole front of the app. Pairing is the headline
/// because it is the thing that has to happen first and the thing that must
/// happen with both phones together. Groups sit directly under it. Friends you
/// already have sit below both, because tapping one starts a session and that
/// is a decision, not a default.
///
/// ## Pairing itself
///
/// The key is agreed over the air by X25519 and never sent, and the numeric
/// comparison is what closes the relay attack — see `ble/pair_handshake.dart`.
/// There is no server to trust, which is also what makes everything afterwards
/// anonymous: the BLE advertisement carries nothing but a rotating tag derived
/// from that key.
///
/// The QR fallback is gone from this screen. It was a second, asymmetric way in
/// — one phone shows, the other scans — kept for older Android devices that
/// report `canAdvertise == false` and so can never be discovered by scanning.
/// If such a pair turns up, that is the thing to put back; `scan_screen.dart`
/// is still here, and the code that showed a QR is in git history.
class PairScreen extends StatefulWidget {
  /// Everyone this phone has paired with, newest first. Often empty, and that
  /// is the state this screen is designed around.
  final List<PairedSession> peers;

  /// Called once a session exists on this device. The caller decides what
  /// happens next.
  final ValueChanged<PairedSession> onPaired;

  /// Goes and finds a friend already paired with. The only thing here that
  /// starts a session.
  final ValueChanged<PairedSession>? onStart;

  /// Opens settings.
  ///
  /// This screen is the whole app for anyone who has not paired yet, and
  /// settings is where the name it broadcasts is set — so without this, the one
  /// thing you might want to fix before pairing would be behind the pairing.
  final VoidCallback? onOpenSettings;

  /// Opens the groups screen.
  ///
  /// Optional so a test can pump this screen without one, but in the app it is
  /// always wired: a group is the thing somebody who has not made one most
  /// needs to be told exists.
  final VoidCallback? onOpenGroups;

  /// How many groups this phone belongs to, for the button's label.
  final int groupCount;

  /// What this phone's owner calls themselves, from [AppSettings.userName].
  ///
  /// Passed in rather than typed here. It used to be a text field on the
  /// show-code screen, which made the user's own name a property of each
  /// pairing — retyped every time, and lost whenever a pairing ended.
  final String userName;

  const PairScreen({
    super.key,
    required this.onPaired,
    required this.userName,
    this.peers = const [],
    this.onStart,
    this.onOpenSettings,
    this.onOpenGroups,
    this.groupCount = 0,
  });

  @override
  State<PairScreen> createState() => _PairScreenState();
}

class _PairScreenState extends State<PairScreen> with WidgetsBindingObserver {
  PermissionStatus _permissions = const PermissionStatus();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refresh());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // The user may have granted something in the Settings app, or turned
    // Bluetooth on from the shade. Nothing tells us that happened.
    if (state == AppLifecycleState.resumed) unawaited(_refresh());
  }

  Future<void> _refresh() async {
    final status = await Permissions.status();
    if (mounted) setState(() => _permissions = status);
  }

  Future<void> _fixPermissions() async {
    if (_permissions.canRequest) {
      final status = await Permissions.request();
      if (mounted) setState(() => _permissions = status);
      return;
    }
    await Permissions.openSettings();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final peers = widget.peers;

    return Scaffold(
      appBar: AppBar(
        titleSpacing: Spacing.md,
        title: const Row(
          children: [
            BrandMark(size: 28),
            SizedBox(width: Spacing.xs),
            Text('Offline Location'),
          ],
        ),
        actions: [
          if (widget.onOpenSettings != null)
            IconButton(
              onPressed: widget.onOpenSettings,
              icon: const Icon(Icons.settings_outlined),
              tooltip: 'Settings',
            ),
          const SizedBox(width: Spacing.xxs),
        ],
      ),
      body: SafeArea(
        top: false,
        child: RefreshIndicator(
          onRefresh: _refresh,
          // Centred while this is only a sentence and two buttons, top-aligned
          // once there is a list under them. A plain ListView left the empty
          // case huddled under the app bar with the bottom two thirds of the
          // phone blank; centring a list that can outgrow the screen is worse.
          // So the content is given at least the height of the viewport and
          // centred within it only when there is nothing below to anchor it.
          child: LayoutBuilder(
            builder: (context, constraints) => SingleChildScrollView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(
                  Spacing.md, Spacing.xs, Spacing.md, Spacing.xl),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  minHeight: constraints.maxHeight - Spacing.xs - Spacing.xl,
                ),
                child: Column(
                  mainAxisAlignment: peers.isEmpty
                      ? MainAxisAlignment.center
                      : MainAxisAlignment.start,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Only when something is actually wrong. A list of green
                    // ticks on every launch teaches the user to stop reading
                    // the one place that will eventually tell them why nothing
                    // is working.
                    if (!_permissions.ready) ...[
                      _ReadinessBanner(
                        status: _permissions,
                        onFix: _fixPermissions,
                      ),
                      const SectionGap(),
                    ],
                    Padding(
                      padding:
                          const EdgeInsets.symmetric(horizontal: Spacing.xs),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          Text(
                            'Do this before you go in.',
                            textAlign: TextAlign.center,
                            style: theme.textTheme.headlineSmall,
                          ),
                          const SizedBox(height: Spacing.xs),
                          Text(
                            'You both tap Find nearby, then check the same '
                            'digits come up on both phones.',
                            textAlign: TextAlign.center,
                            style: theme.textTheme.bodyMedium
                                ?.copyWith(color: context.mutedColor),
                          ),
                        ],
                      ),
                    ),
                    const SectionGap(),
                    // One primary way in, not two equal halves. The QR pair
                    // used to be given equal weight because exactly one of them
                    // was right for the phone in your hand and the app could
                    // not tell which — that question no longer exists, because
                    // this path is symmetric: both people do the same thing.
                    FilledButton.icon(
                      onPressed: () => _findNearby(context),
                      style: FilledButton.styleFrom(
                          minimumSize: const Size.fromHeight(56)),
                      icon: const Icon(Icons.bluetooth_searching),
                      label: const Text('Find nearby'),
                    ),
                    if (widget.onOpenGroups != null) ...[
                      const SizedBox(height: Spacing.sm),
                      OutlinedButton.icon(
                        onPressed: widget.onOpenGroups,
                        style: OutlinedButton.styleFrom(
                            minimumSize: const Size.fromHeight(56)),
                        icon: const Icon(Icons.group_outlined),
                        label: Text(
                          // Named for what it does when there are none, because
                          // that is the state where the entry point has to
                          // teach as well as navigate.
                          widget.groupCount == 0
                              ? 'Make a group'
                              : 'Groups (${widget.groupCount})',
                        ),
                      ),
                    ],
                    if (peers.isNotEmpty) ...[
                      const SectionGap(),
                      const SectionHeader(
                        title: 'Your friends',
                        subtitle: 'Tap one to go and find them.',
                      ),
                      AppCard(
                        padding:
                            const EdgeInsets.symmetric(vertical: Spacing.xs),
                        child: Column(
                          children: [
                            for (final peer in peers)
                              _PeerRow(
                                peer: peer,
                                onTap: widget.onStart == null
                                    ? null
                                    : () => widget.onStart!(peer),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _findNearby(BuildContext context) async {
    final session = await Navigator.of(context).push<PairedSession>(
      MaterialPageRoute(
        builder: (_) => NearbyScreen(
          userName: widget.userName,
          onOpenSettings: widget.onOpenSettings,
          // Popped with the session rather than calling `onPaired` from inside
          // the screen: the route has to come off the stack either way, and
          // routing the result through the pop keeps one exit path instead of
          // two that have to agree.
          onPaired: (s) => Navigator.of(context).pop(s),
        ),
      ),
    );
    if (session != null) widget.onPaired(session);
  }
}

/// One paired friend, and the tap that goes and finds them.
class _PeerRow extends StatelessWidget {
  final PairedSession peer;
  final VoidCallback? onTap;

  const _PeerRow({required this.peer, this.onTap});

  @override
  Widget build(BuildContext context) {
    return ListTile(
      leading: Avatar(name: peer.peerName, size: 36),
      title: Text(peer.peerName),
      trailing: const Icon(Icons.chevron_right),
      onTap: onTap,
    );
  }
}

/// Shown only when a permission is missing or refused.
///
/// The full readiness list this replaces was always on screen, and most of it
/// was always green. Something that is correct on every launch is something
/// people stop reading, which is exactly the wrong habit for the one surface
/// that explains why the app is not working.
class _ReadinessBanner extends StatelessWidget {
  final PermissionStatus status;
  final VoidCallback onFix;

  const _ReadinessBanner({required this.status, required this.onFix});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.error_outline, size: 20, color: theme.colorScheme.error),
              const SizedBox(width: Spacing.xs),
              Expanded(
                child: Text(
                  _headline,
                  style: theme.textTheme.titleSmall,
                ),
              ),
            ],
          ),
          const SizedBox(height: Spacing.xs),
          Text(
            _detail,
            style:
                theme.textTheme.bodySmall?.copyWith(color: context.mutedColor),
          ),
          const SizedBox(height: Spacing.sm),
          FilledButton(
            onPressed: onFix,
            child: Text(status.canRequest ? 'Allow' : 'Open settings'),
          ),
        ],
      ),
    );
  }

  bool get _bluetoothMissing => !_ok(status.bluetooth);
  bool get _locationMissing => !_ok(status.location);

  static bool _ok(PermissionState s) =>
      s == PermissionState.granted || s == PermissionState.unknown;

  String get _headline {
    if (_bluetoothMissing && _locationMissing) return 'Two things are missing';
    return _bluetoothMissing ? 'Bluetooth is not allowed' : 'Location is not '
        'allowed';
  }

  /// Says what breaks, not what the permission is called. "Location" sounds
  /// like tracking; on Android below 12 it is simply the price of scanning at
  /// all, and someone refusing it because of the name ends up with an app that
  /// silently finds nobody.
  String get _detail {
    if (_bluetoothMissing && _locationMissing) {
      return 'Bluetooth is how the two phones talk, and Android needs location '
          'permission before it will let anything scan for them.';
    }
    if (_bluetoothMissing) {
      return 'Without it the phones cannot find or reach each other at all.';
    }
    return 'Android needs this before it will let anything scan for '
        'Bluetooth, and it is what the satellite fallback uses outdoors.';
  }
}
