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
///
/// It also now answers *who*. A phone can know several people, and picking
/// between them is a decision that belongs on the screen before the radar
/// rather than on the radar itself, which has one job and should not grow a
/// second one.
class HomeScreen extends StatefulWidget {
  /// Everyone this phone knows, newest first. May be empty: a fresh install
  /// opens here rather than on pairing, because this is the only way in to
  /// groups and a screen the user cannot get past hides them.
  final List<PairedSession> peers;

  /// The one the screen is currently about, or null to fall back to the first.
  final PairedSession? active;

  final AppSettings settings;

  /// Changes who the screen is about without starting anything.
  final ValueChanged<PairedSession> onSelect;

  /// Opens the radar on a peer. The only thing here that starts a session.
  final ValueChanged<PairedSession> onStart;

  /// Goes off to pair with somebody new.
  final VoidCallback onAddFriend;

  final VoidCallback onOpenSettings;

  /// Opens the groups screen. Optional so the hub still builds in a test that
  /// does not care about groups.
  final VoidCallback? onOpenGroups;

  /// How many groups this phone belongs to, for the entry point's subtitle.
  /// Zero is not hidden: a group is the thing somebody who has not made one
  /// most needs to be told exists.
  final int groupCount;

  const HomeScreen({
    super.key,
    required this.peers,
    required this.active,
    required this.settings,
    required this.onSelect,
    required this.onStart,
    required this.onAddFriend,
    this.onOpenGroups,
    this.groupCount = 0,
    required this.onOpenSettings,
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

  /// The peer the screen is about, or null when this phone knows nobody.
  ///
  /// Falls back to the first when `active` is unset, which happens on the frame
  /// after a removal. Null only when the list is genuinely empty.
  PairedSession? get _peer =>
      widget.active ?? (widget.peers.isEmpty ? null : widget.peers.first);

  @override
  Widget build(BuildContext context) {
    final session = _peer;
    final ready = _permissions.ready;
    final theme = Theme.of(context);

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
              if (session == null)
                _NobodyCard(onAddFriend: widget.onAddFriend)
              else ...[
                _PeerCard(session: session),
                const CardGap(),
                _StartButton(
                  peerName: session.peerName,
                  enabled: ready,
                  onPressed: () => widget.onStart(session),
                ),
              ],
              if (!ready) ...[
                const SizedBox(height: Spacing.xs),
                Text(
                  'Grant the permissions below first — without them the two '
                  'phones cannot find each other at all.',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: context.mutedColor),
                ),
              ],
              // The switcher only appears when there is something to switch
              // between. One friend is the common case and does not need a list
              // of one above the button that already names them.
              if (widget.peers.length > 1) ...[
                const SectionGap(),
                const SectionHeader(
                  title: 'Looking for',
                  subtitle: 'Pick who this is about.',
                ),
                AppCard(
                  padding: const EdgeInsets.symmetric(vertical: Spacing.xs),
                  child: Column(
                    children: [
                      for (final peer in widget.peers)
                        _PeerRow(
                          peer: peer,
                          selected: peer.id == session?.id,
                          onTap: () => widget.onSelect(peer),
                        ),
                    ],
                  ),
                ),
              ],
              const SectionGap(),
              const SectionHeader(
                title: 'Before you set off',
                subtitle: 'Everything that has to be true for this to work.',
              ),
              AppCard(child: Column(children: _readiness(context))),
              const SectionGap(),
              // Pairing is no longer a one-time event, so the way to it lives
              // on the screen you are on when you think of it. Removing a
              // friend does not: that is a destructive action about a list, and
              // it belongs with the list, in settings.
              // Only once there is somebody. With an empty list the card at the
              // top is already asking for exactly this, and two buttons for one
              // action makes the screen look like it is pleading.
              if (session != null)
                OutlinedButton.icon(
                  onPressed: widget.onAddFriend,
                  icon: const Icon(Icons.person_add_alt_1_outlined, size: 20),
                  label: const Text('Pair with someone new'),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size.fromHeight(52),
                  ),
                ),
              if (widget.onOpenGroups != null) ...[
                const SizedBox(height: Spacing.sm),
                OutlinedButton.icon(
                  onPressed: widget.onOpenGroups,
                  icon: const Icon(Icons.group_outlined, size: 20),
                  label: Text(
                    // Named for what it does when there are none, because that
                    // is the state where the entry point has to teach as well
                    // as navigate.
                    widget.groupCount == 0
                        ? 'Make a group'
                        : 'Groups (${widget.groupCount})',
                  ),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size.fromHeight(52),
                  ),
                ),
              ],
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
    final session = _peer;
    // Nobody paired yet is a legitimate state for this list: the permissions
    // and sensors it checks are exactly what somebody should fix *before*
    // pairing, so it names a friend only when there is one to name.
    final who = session?.peerName ?? 'a friend';
    final calibration = session?.bleCalibration;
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
              '$who without it.',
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
        // Never a fault, and deliberately not drawn as one. An assumed stride
        // is now the only state there is — the outdoor walk that used to
        // measure it is gone — and a permanently amber row for something the
        // user cannot act on is how a status list teaches people to stop
        // reading it. It stays on the list because the number it describes is
        // the one that scales every distance the app reports, and the user is
        // owed the knowledge that it was assumed rather than measured.
        status: HealthStatus.unknown,
        label: 'Your stride',
        detail: 'Assumed, not measured — an average adult step. Distances '
            'carry roughly a fifth of their value as error because of it, '
            'which the confidence ring already shows. Direction is '
            'unaffected, and meeting up resets the rest.',
      ),
      const Divider(),
      StatusRow(
        // Never a fault. The reference level is *learned* during a session
        // rather than configured, so having none is the correct state for a new
        // pairing and drawing it in red would be teaching the user to ignore
        // this list.
        status: (calibration?.isUsable ?? false)
            ? HealthStatus.ok
            : HealthStatus.unknown,
        label: 'Signal calibration',
        detail: (calibration?.isUsable ?? false)
            ? 'Learned from ${calibration!.samples} meetups. '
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
}

/// Who this phone is paired with, and for how much longer.
/// The hub with nobody on it.
///
/// Takes the place of the peer card and the start button rather than sitting
/// alongside them, so the screen has exactly one thing to do. It does not take
/// the place of the whole hub: the readiness list is still worth reading before
/// you pair, and the way into groups is below it.
class _NobodyCard extends StatelessWidget {
  final VoidCallback onAddFriend;

  const _NobodyCard({required this.onAddFriend});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Nobody yet', style: theme.textTheme.titleMedium),
          const SizedBox(height: Spacing.xs),
          Text(
            // Says the thing that catches everyone: this is not an app you can
            // set up alone in advance. Both phones have to be in the same place
            // once, because that meeting is what the estimate is measured from.
            'Pairing happens with both phones together — that meeting is what '
            'everything afterwards is measured from.',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: context.mutedColor,
            ),
          ),
          const SizedBox(height: Spacing.md),
          FilledButton.icon(
            onPressed: onAddFriend,
            icon: const Icon(Icons.person_add_alt_1_outlined, size: 20),
            label: const Text('Pair with someone'),
            style: FilledButton.styleFrom(
              minimumSize: const Size.fromHeight(52),
            ),
          ),
        ],
      ),
    );
  }
}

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
          Avatar(name: session.peerName, size: 52),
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

  static String _remaining(Duration d) {
    if (d.inMinutes < 1) return 'under a minute';
    if (d.inHours < 1) return '${d.inMinutes} min';
    final hours = d.inHours;
    final mins = d.inMinutes % 60;
    return mins == 0 ? '${hours}h' : '${hours}h ${mins}m';
  }
}

/// One switchable friend.
///
/// A radio-button row rather than a chip strip: names are of unpredictable
/// length, and a horizontal strip of them either scrolls — hiding the person
/// you are looking for off the right edge — or truncates the one name on the
/// screen that has to stay readable.
class _PeerRow extends StatelessWidget {
  final PairedSession peer;
  final bool selected;
  final VoidCallback onTap;

  const _PeerRow({
    required this.peer,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListTile(
      onTap: onTap,
      leading: Icon(
        selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
        color: selected ? theme.colorScheme.primary : context.mutedColor,
      ),
      title: Text(
        peer.peerName,
        style: selected
            ? theme.textTheme.titleMedium
                ?.copyWith(color: theme.colorScheme.primary)
            : theme.textTheme.titleMedium,
      ),
      subtitle: Text('Paired ${_ago(peer.pairedAt)}'),
    );
  }
}

/// How long ago, to the coarsest unit that is still true.
///
/// Top-level so the hub and the settings list describe the same pairing with
/// the same words; two screens disagreeing about whether something happened
/// "yesterday" or "1 day ago" is the kind of seam that makes an app feel
/// assembled rather than built.
String _ago(DateTime then) {
  final d = DateTime.now().difference(then);
  if (d.inMinutes < 1) return 'just now';
  if (d.inMinutes < 60) return '${d.inMinutes} min ago';
  if (d.inHours < 24) return '${d.inHours}h ago';
  if (d.inDays == 1) return 'yesterday';
  if (d.inDays < 30) return '${d.inDays} days ago';
  final months = d.inDays ~/ 30;
  return months == 1 ? 'a month ago' : '$months months ago';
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
