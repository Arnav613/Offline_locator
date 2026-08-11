import 'dart:async';

import 'package:flutter/material.dart';

import '../../platform/permissions.dart';
import '../../session/app_settings.dart';
import '../../session/paired_session.dart';
import '../design/brand_mark.dart';
import '../design/design.dart';

/// The session hub: the screen the app opens on.
///
/// ## Why this exists at all
///
/// Until now the app launched straight into the radar whenever a pairing
/// existed, and the argument for that was good — a process death already loses
/// the position estimate, and making someone re-pair on top of it is adding
/// insult to injury. That argument is preserved: the pairing still survives a
/// kill and nothing here can lose it.
///
/// What jumping to the radar could not do is answer "why isn't this working".
/// The radar has one job, which is to point, and every precondition behind that
/// — Bluetooth on, permissions granted, sensors alive, stride calibrated,
/// pairing unexpired — was either invisible or crammed into a banner competing
/// with four other banners. Five failure modes were being reported through one
/// channel that holds two.
///
/// So the hub is the screen that answers questions about the *setup*, and the
/// radar is the screen that answers the one question about the *world*. The
/// cost is a tap before the answer, which is real and is why "Find them" is the
/// largest thing here.
class HomeScreen extends StatefulWidget {
  final PairedSession session;
  final AppSettings settings;

  /// Opens the radar. The only thing on this screen that starts a session.
  final VoidCallback onStart;

  /// Runs the calibration walk again.
  final VoidCallback onRecalibrate;

  final VoidCallback onOpenSettings;

  /// Ends the pairing and destroys the key. Confirmed before it is called.
  final VoidCallback onEndSession;

  const HomeScreen({
    super.key,
    required this.session,
    required this.settings,
    required this.onStart,
    required this.onRecalibrate,
    required this.onOpenSettings,
    required this.onEndSession,
  });

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  PermissionStatus _permissions = const PermissionStatus();

  /// Drives the expiry countdown.
  ///
  /// A wall clock, and legitimately: a pairing's lifetime is measured in hours
  /// a human would recognise and has nothing to do with the sensor clock the
  /// engine is forbidden from reading. See the note on [PairedSession].
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
    // Once a minute. The countdown is displayed to the minute, so anything
    // faster is a rebuild nobody can see.
    _tick = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // The user may have granted something in the Settings app, or turned
    // Bluetooth on from the shade. Nothing tells us that happened.
    if (state == AppLifecycleState.resumed) _refresh();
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
    final session = widget.session;
    final ready = _permissions.ready;

    return Scaffold(
      appBar: AppBar(
        titleSpacing: Spacing.md,
        title: Row(
          children: [
            const BrandMark(size: 28),
            const SizedBox(width: Spacing.xs),
            const Text('Offline Location'),
          ],
        ),
        actions: [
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
          child: ListView(
            padding: const EdgeInsets.fromLTRB(
                Spacing.md, Spacing.xs, Spacing.md, Spacing.xl),
            children: [
              _PeerCard(session: session),
              const CardGap(),
              _StartButton(
                peerName: session.peerName,
                enabled: ready,
                onPressed: widget.onStart,
              ),
              if (!ready) ...[
                const SizedBox(height: Spacing.xs),
                Text(
                  'Grant the permissions below first — without them the two '
                  'phones cannot find each other at all.',
                  textAlign: TextAlign.center,
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: context.mutedColor),
                ),
              ],
              const SectionGap(),
              const SectionHeader(
                title: 'Before you set off',
                subtitle: 'Everything that has to be true for this to work.',
              ),
              AppCard(
                child: Column(
                  children: _readiness(context),
                ),
              ),
              const SectionGap(),
              const SectionHeader(title: 'This pairing'),
              AppCard(
                padding: const EdgeInsets.symmetric(vertical: Spacing.xs),
                child: Column(
                  children: [
                    ListTile(
                      leading: const Icon(Icons.straighten),
                      title: const Text('Measure your stride again'),
                      subtitle: Text(
                        session.isCalibrated
                            ? 'Walk outdoors for a few minutes to re-solve it.'
                            : 'Not measured yet. This is the single biggest '
                                'thing you can do for accuracy.',
                      ),
                      onTap: widget.onRecalibrate,
                    ),
                    ListTile(
                      leading: Icon(
                        Icons.link_off,
                        color: Theme.of(context).colorScheme.error,
                      ),
                      title: const Text('End this pairing'),
                      subtitle: const Text(
                        'Destroys the shared key. You would pair again from '
                        'scratch.',
                      ),
                      onTap: () => _confirmEnd(context),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// One row per precondition, each saying what is wrong and what fixes it.
  ///
  /// This is the list that used to be spread across a banner stack on the
  /// radar, a screen the user only reached after setup, and nowhere at all.
  List<Widget> _readiness(BuildContext context) {
    final session = widget.session;
    final p = _permissions;

    return [
      StatusRow(
        status: switch (p.bluetooth) {
          PermissionState.granted || PermissionState.unknown =>
            HealthStatus.ok,
          PermissionState.unavailable => HealthStatus.unsupported,
          PermissionState.blocked => HealthStatus.dead,
          _ => HealthStatus.degraded,
        },
        label: 'Bluetooth',
        detail: switch (p.bluetooth) {
          PermissionState.granted => 'Allowed. This is how the phones talk.',
          PermissionState.unknown => 'Could not check — we will find out when '
              'you start.',
          PermissionState.unavailable =>
            'This phone cannot do the kind of Bluetooth this needs.',
          PermissionState.blocked =>
            'Refused for good. Only the Settings app can undo this.',
          _ => 'Not allowed yet. Nothing can reach '
              '${session.peerName} without it.',
        },
        trailing: p.bluetooth.isGranted ||
                p.bluetooth == PermissionState.unavailable
            ? null
            : TextButton(
                onPressed: _fixPermissions,
                child: Text(p.bluetooth.isRequestable ? 'Allow' : 'Settings'),
              ),
      ),
      const Divider(),
      StatusRow(
        status: switch (p.location) {
          PermissionState.granted || PermissionState.unknown =>
            HealthStatus.ok,
          PermissionState.blocked => HealthStatus.dead,
          _ => HealthStatus.degraded,
        },
        label: 'Location',
        // Two unrelated reasons, and saying only one of them is what makes this
        // permission feel unjustified. Android needs it to scan for Bluetooth
        // at all, which has nothing to do with knowing where you are.
        detail: p.location.isGranted
            ? 'Allowed. Used to measure your stride, and by Android to scan '
                'for Bluetooth.'
            : 'Needed to measure your stride outdoors, and on Android to scan '
                'for Bluetooth at all.',
        trailing: p.location.isGranted
            ? null
            : TextButton(
                onPressed: _fixPermissions,
                child: Text(p.location.isRequestable ? 'Allow' : 'Settings'),
              ),
      ),
      const Divider(),
      StatusRow(
        status:
            session.isCalibrated ? HealthStatus.ok : HealthStatus.degraded,
        label: 'Your stride',
        detail: session.isCalibrated
            ? 'Measured over ${session.calibration!.distanceM.round()} m. '
                'Distances are tighter because of it.'
            : 'Not measured. The app assumes an average stride, which widens '
                'every estimate.',
        trailing: session.isCalibrated
            ? null
            : TextButton(
                onPressed: widget.onRecalibrate,
                child: const Text('Measure'),
              ),
      ),
      const Divider(),
      StatusRow(
        // Never a fault. The reference level is *learned* during a session
        // rather than configured, so having none is the correct state for a new
        // pairing and drawing it in red would be teaching the user to ignore
        // this list.
        status: (session.bleCalibration?.isUsable ?? false)
            ? HealthStatus.ok
            : HealthStatus.unknown,
        label: 'Signal calibration',
        detail: (session.bleCalibration?.isUsable ?? false)
            ? 'Learned from ${session.bleCalibration!.samples} meetups. '
                'Distances from signal strength are to scale.'
            : 'Learns itself. Every time you confirm you are together, this '
                'gets better.',
      ),
      const Divider(),
      StatusRow(
        status: switch (p.notifications) {
          PermissionState.granted || PermissionState.unknown =>
            HealthStatus.ok,
          PermissionState.unavailable => HealthStatus.unsupported,
          // Degraded at worst, never dead: Android runs the foreground service
          // and the wake lock regardless. Refusing this costs the visible
          // indicator, not the tracking.
          _ => HealthStatus.degraded,
        },
        label: 'Notifications',
        detail: p.notifications.isGranted
            ? 'Allowed. Tracking keeps running with the screen off.'
            : 'Optional. Tracking still works without it — you just will not '
                'see that it is running.',
      ),
    ];
  }

  Future<void> _confirmEnd(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('End the pairing?'),
        content: Text(
          'The shared key is destroyed and ${widget.session.peerName} drops '
          'off this phone. You would have to pair again from scratch.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Keep it'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('End it'),
          ),
        ],
      ),
    );
    if (confirmed == true) widget.onEndSession();
  }
}

/// Who this phone is paired with, and for how much longer.
class _PeerCard extends StatelessWidget {
  final PairedSession session;

  const _PeerCard({required this.session});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final remaining = session.remaining();
    // Under an hour is worth flagging, because re-pairing needs both phones in
    // the same place — which is exactly what you do not have when you are using
    // this app. Null means the pairing does not expire at all, which is the
    // ordinary case now and is the one thing that is never worth flagging.
    final expiringSoon =
        remaining != null && remaining < const Duration(hours: 1);

    return AppCard(
      padding: const EdgeInsets.all(Spacing.lg),
      child: Row(
        children: [
          Container(
            width: 52,
            height: 52,
            decoration: BoxDecoration(
              color: theme.colorScheme.primary.withValues(alpha: 0.15),
              shape: BoxShape.circle,
            ),
            alignment: Alignment.center,
            child: Text(
              _initial(session.peerName),
              style: theme.textTheme.headlineSmall
                  ?.copyWith(color: theme.colorScheme.primary),
            ),
          ),
          const SizedBox(width: Spacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Paired with', style: theme.textTheme.bodySmall
                    ?.copyWith(color: context.mutedColor)),
                Text(session.peerName, style: theme.textTheme.headlineSmall),
                const SizedBox(height: Spacing.xxs),
                Row(
                  children: [
                    Icon(
                      expiringSoon ? Icons.timer : Icons.schedule,
                      size: 13,
                      color: expiringSoon
                          ? context.appColors.statusDegraded
                          : context.mutedColor,
                    ),
                    const SizedBox(width: Spacing.xxs),
                    Text(
                      // A pairing that never expires says so plainly rather
                      // than hiding the row: "how long does this last" is a
                      // question the card is here to answer, and silence reads
                      // as an oversight.
                      remaining == null
                          ? 'Paired until you end it'
                          : 'Expires in ${_remaining(remaining)}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: expiringSoon
                            ? context.appColors.statusDegraded
                            : context.mutedColor,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// First letter, or a neutral glyph for the default "your friend" — an F in a
  /// circle for someone who never entered a name reads as a name they did not
  /// choose.
  static String _initial(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty || trimmed.toLowerCase() == 'your friend') return '•';
    return trimmed.characters.first.toUpperCase();
  }

  static String _remaining(Duration d) {
    if (d.inMinutes < 1) return 'under a minute';
    if (d.inHours < 1) return '${d.inMinutes} min';
    final hours = d.inHours;
    final mins = d.inMinutes % 60;
    return mins == 0 ? '${hours}h' : '${hours}h ${mins}m';
  }
}

/// The one thing this screen is for.
///
/// Oversized deliberately. The hub costs a tap that the old straight-to-radar
/// launch did not, and the way to pay that back is to make the tap impossible
/// to miss and impossible to mis-hit.
class _StartButton extends StatelessWidget {
  final String peerName;
  final bool enabled;
  final VoidCallback onPressed;

  const _StartButton({
    required this.peerName,
    required this.enabled,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return FilledButton(
      onPressed: enabled ? onPressed : null,
      style: FilledButton.styleFrom(
        minimumSize: const Size.fromHeight(68),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Radii.lg),
        ),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(Icons.my_location, size: 22),
          const SizedBox(width: Spacing.sm),
          Flexible(
            child: Text(
              'Find $peerName',
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.titleLarge
                  ?.copyWith(color: theme.colorScheme.onPrimary),
            ),
          ),
        ],
      ),
    );
  }
}
