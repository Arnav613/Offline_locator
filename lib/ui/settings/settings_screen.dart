import 'package:flutter/material.dart';

import '../../session/app_settings.dart';
import '../../session/paired_session.dart';
import '../debug/debug_screen.dart';
import '../design/brand_mark.dart';
import '../design/design.dart';

/// Preferences, and the door to the developer surface.
///
/// Every change is applied and persisted immediately — there is no Save button,
/// because there is nothing here whose effect is not visible the instant it is
/// toggled, and a Save button on a screen with live previews is a button that
/// only ever confuses.
class SettingsScreen extends StatelessWidget {
  final AppSettings settings;
  final ValueChanged<AppSettings> onChanged;

  /// Everyone this phone has paired with, newest first. May be empty.
  final List<PairedSession> peers;

  /// Renames a friend on this phone.
  ///
  /// Their own phone keeps calling them whatever they called themselves; this
  /// is the label on your list, and the two are allowed to disagree — which is
  /// the point, since "Sam" and "Sam from work" are the same person to them and
  /// two different problems to you.
  ///
  /// The name then holds against everything the peer announces, until the two
  /// phones pair again — see [PairedSession.nameChosenHere].
  final void Function(String id, String name)? onRenamePeer;

  /// Forgets a friend and destroys the key shared with them. Confirmed here
  /// before it is called.
  final ValueChanged<String>? onRemovePeer;

  /// Goes off to pair with somebody new.
  final VoidCallback? onAddFriend;

  /// App version string, shown at the bottom. Passed in rather than read here
  /// so this screen stays a pure function of its inputs.
  final String version;

  /// The way back to the hub.
  ///
  /// Has to be an explicit button rather than the one `AppBar` puts there for
  /// free, because this screen is a *stage* and not a pushed route — see the
  /// stage machine in `ui/app.dart`. With no `Navigator` entry underneath it
  /// there is nothing for `AppBar` to offer to pop, so it draws no leading
  /// widget at all.
  ///
  /// On Android that was survivable: the system back gesture reaches `PopScope`,
  /// which sends the stage home. iOS has no system back at all here — the
  /// edge-swipe only pops real routes, and there are none — so without this the
  /// only way out of Settings on an iPhone was to kill the app.
  final VoidCallback? onBack;

  const SettingsScreen({
    super.key,
    required this.settings,
    required this.onChanged,
    this.peers = const [],
    this.onRenamePeer,
    this.onRemovePeer,
    this.onAddFriend,
    this.version = '1.0.0',
    this.onBack,
  });

  /// The pairing the diagnostics screen runs against.
  ///
  /// The first, which is the most recent. Diagnostics needs *a* real session
  /// key or it reports on a parallel session rather than the one the user is
  /// in — which is exactly backwards for the case it exists to serve, opening
  /// it while something is going wrong on a real night out. Which peer is the
  /// wrong question to put to someone who is already debugging.
  PairedSession? get _diagnosticSession => peers.firstOrNull;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Settings'),
        leading: onBack == null
            ? null
            : IconButton(
                onPressed: onBack,
                // The platform's own idiom: a chevron on iOS, an arrow on
                // Android. `Icons.adaptive.arrow_back` is exactly this and
                // costs nothing.
                icon: Icon(Icons.adaptive.arrow_back),
                tooltip: 'Back',
              ),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(
            Spacing.md, Spacing.xs, Spacing.md, Spacing.xl),
        children: [
          const SectionHeader(
            title: 'Profile',
            subtitle: 'What the other phone calls you.',
          ),
          AppCard(
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                      Spacing.md, Spacing.md, Spacing.md, 0),
                  child: Row(
                    children: [
                      Avatar(name: settings.userName, size: 56),
                      const SizedBox(width: Spacing.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              settings.userName.trim().isEmpty
                                  ? 'Unnamed'
                                  : settings.userName,
                              style: theme.textTheme.titleLarge,
                            ),
                            const SizedBox(height: 2),
                            Text(
                              'This phone',
                              style: theme.textTheme.bodySmall
                                  ?.copyWith(color: context.mutedColor),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                _NameField(
                  name: settings.userName,
                  onChanged: (v) => onChanged(settings.copyWith(userName: v)),
                ),
              ],
            ),
          ),
          const SectionGap(),
          SectionHeader(
            title: 'Friends',
            subtitle: peers.isEmpty
                ? null
                : 'Phones you can find. Each one is a separate key.',
            action: onAddFriend == null
                ? null
                : TextButton(onPressed: onAddFriend, child: const Text('Add')),
          ),
          if (peers.isEmpty)
            AppCard(
              child: EmptyState(
                icon: Icons.people_outline,
                title: 'Nobody yet',
                message: 'Pair with a phone that is next to you right now. '
                    'After that you can find each other with no signal at all.',
                action: onAddFriend == null
                    ? null
                    : ('Pair a phone', onAddFriend!),
              ),
            )
          else
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Spacing.xs),
              child: Column(
                children: [
                  for (final peer in peers)
                    _FriendRow(
                      peer: peer,
                      onRename: onRenamePeer,
                      onRemove: onRemovePeer,
                    ),
                ],
              ),
            ),
          const SectionGap(),
          const SectionHeader(title: 'Readouts'),
          AppCard(
            padding: const EdgeInsets.symmetric(vertical: Spacing.xxs),
            child: Column(
              children: [
                SwitchListTile(
                  value: settings.useImperial,
                  onChanged: (v) =>
                      onChanged(settings.copyWith(useImperial: v)),
                  title: const Text('Feet and miles'),
                  subtitle: Text(
                    settings.useImperial
                        ? 'Distances shown in feet.'
                        : 'Distances shown in metres.',
                  ),
                  secondary: const Icon(Icons.straighten),
                ),
                SwitchListTile(
                  value: settings.haptics,
                  onChanged: (v) => onChanged(settings.copyWith(haptics: v)),
                  title: const Text('Vibrate'),
                  subtitle: const Text(
                    'When you find each other, and when the tracking quality '
                    'changes. Often the only channel that works in a loud room.',
                  ),
                  secondary: const Icon(Icons.vibration),
                ),
              ],
            ),
          ),
          const SectionGap(),
          const SectionHeader(
            title: 'Tracking',
            subtitle: 'How the two phones work out where each other are.',
          ),
          AppCard(
            padding: const EdgeInsets.symmetric(vertical: Spacing.xxs),
            child: SwitchListTile(
              value: settings.useSatellites,
              onChanged: (v) => onChanged(settings.copyWith(useSatellites: v)),
              title: const Text('Use satellites outdoors'),
              subtitle: Text(
                settings.useSatellites
                    // The property worth naming, because it is the one thing no
                    // other source in the app has: it does not get worse.
                    ? 'When you can both see the sky, the distance between you '
                        'is measured rather than counted from your steps — so '
                        'it does not drift the longer the night goes on. Turn '
                        'off to save battery on a night entirely indoors. Both '
                        'phones need this on.'
                    : 'Off. Everything comes from your steps and the radio, '
                        'which drifts further from the last time you met.',
              ),
              secondary: const Icon(Icons.satellite_alt),
            ),
          ),
          const SectionGap(),

          const SectionHeader(
            title: 'Developer',
            subtitle: 'What the estimator is actually doing.',
          ),
          AppCard(
            padding: const EdgeInsets.symmetric(vertical: Spacing.xxs),
            child: Column(
              children: [
                SwitchListTile(
                  value: settings.showDiagnostics,
                  onChanged: (v) =>
                      onChanged(settings.copyWith(showDiagnostics: v)),
                  title: const Text('Show diagnostics'),
                  subtitle: const Text(
                    'Live plots, session timeline, sensor health and the '
                    'recorder. Nothing here is needed to use the app.',
                  ),
                  secondary: const Icon(Icons.insights),
                ),
                if (settings.showDiagnostics)
                  ListTile(
                    leading: const Icon(Icons.terminal),
                    title: const Text('Open diagnostics'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) =>
                            DebugScreen(session: _diagnosticSession),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SectionGap(),
          _About(version: version),
        ],
      ),
    );
  }
}

/// One remembered friend, with the two things you can do about them.
///
/// Rename and remove sit behind a menu rather than as two trailing buttons.
/// A row whose destructive action is one mis-tap from its harmless one is a row
/// that will eventually destroy a key somebody wanted, and this key cannot be
/// recovered — the other phone is not carrying a copy you can ask for.
class _FriendRow extends StatelessWidget {
  final PairedSession peer;
  final void Function(String id, String name)? onRename;
  final ValueChanged<String>? onRemove;

  const _FriendRow({required this.peer, this.onRename, this.onRemove});

  @override
  Widget build(BuildContext context) {
    final calibration = peer.bleCalibration;
    final calibrated = calibration?.isUsable ?? false;

    return ListTile(
      leading: Avatar(name: peer.peerName),
      title: Text(peer.peerName),
      subtitle: Text(
        // Two facts, in the order someone scanning the list wants them: which
        // of several pairings this is, then whether it has learnt anything.
        calibrated
            ? 'Paired ${_ago(peer.pairedAt)} · calibrated over '
                '${calibration!.samples} meetups'
            : 'Paired ${_ago(peer.pairedAt)} · not calibrated yet',
      ),
      trailing: onRename == null && onRemove == null
          ? null
          : PopupMenuButton<String>(
              icon: const Icon(Icons.more_horiz),
              onSelected: (choice) => switch (choice) {
                'rename' => _rename(context),
                _ => _confirmRemove(context),
              },
              itemBuilder: (context) => [
                if (onRename != null)
                  const PopupMenuItem(value: 'rename', child: Text('Rename')),
                if (onRemove != null)
                  const PopupMenuItem(
                    value: 'remove',
                    child: Text('Forget this friend'),
                  ),
              ],
            ),
    );
  }

  Future<void> _rename(BuildContext context) async {
    final controller = TextEditingController(text: peer.peerName);
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Rename'),
        content: TextField(
          controller: controller,
          autofocus: true,
          textCapitalization: TextCapitalization.words,
          maxLength: 24,
          decoration: const InputDecoration(
            labelText: 'Name',
            helperText: 'On this phone, until you pair again.',
            counterText: '',
          ),
          onSubmitted: (v) => Navigator.of(context).pop(v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(controller.text),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    controller.dispose();
    final trimmed = name?.trim() ?? '';
    if (trimmed.isNotEmpty && trimmed != peer.peerName) {
      onRename?.call(peer.id, trimmed);
    }
  }

  Future<void> _confirmRemove(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Forget ${peer.peerName}?'),
        content: const Text(
          'The key the two phones share is destroyed. Finding each other again '
          'means pairing again, which needs you both in the same place.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Keep'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Forget'),
          ),
        ],
      ),
    );
    if (confirmed == true) onRemove?.call(peer.id);
  }
}

/// How long ago, to the coarsest unit that is still true.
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

/// The one editable string in the app.
///
/// A [StatefulWidget] rather than a bare [TextField] wired straight to
/// [onChanged], because the field owns a controller and a controller rebuilt on
/// every keystroke resets the cursor to the start — which makes the field
/// unusable in exactly the way that is easy to miss when typing short names in
/// a simulator.
///
/// Committed on blur and on submit rather than per keystroke, so a half-typed
/// name is never the one written to disk or announced to the peer.
class _NameField extends StatefulWidget {
  final String name;
  final ValueChanged<String> onChanged;

  const _NameField({required this.name, required this.onChanged});

  @override
  State<_NameField> createState() => _NameFieldState();
}

class _NameFieldState extends State<_NameField> {
  late final TextEditingController _controller =
      TextEditingController(text: widget.name);
  final FocusNode _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (!_focus.hasFocus) _commit();
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _commit() {
    final trimmed = _controller.text.trim();
    if (trimmed != widget.name) widget.onChanged(trimmed);
  }

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.all(Spacing.md),
        child: TextField(
          controller: _controller,
          focusNode: _focus,
          textCapitalization: TextCapitalization.words,
          textInputAction: TextInputAction.done,
          // The wire format truncates anyway (see PeerNameFrame); stopping the
          // typing at the same place means what you see is what they get.
          maxLength: 24,
          onSubmitted: (_) => _commit(),
          decoration: const InputDecoration(
            labelText: 'Your name',
            hintText: 'Arnav',
            helperText: 'Sent to your friend once you are connected.',
            counterText: '',
          ),
        ),
      );
}

class _About extends StatelessWidget {
  final String version;

  const _About({required this.version});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      children: [
        const BrandMark(size: 44),
        const SizedBox(height: Spacing.sm),
        Text('Offline Location', style: theme.textTheme.titleMedium),
        const SizedBox(height: 2),
        Text(
          'Version $version',
          style: AppTextStyles.numericSmall.copyWith(color: context.mutedColor),
        ),
        const SizedBox(height: Spacing.sm),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: Spacing.lg),
          child: Text(
            'Works with no signal, no network and no map. Two phones, a '
            'Bluetooth link, and counting your steps.',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall
                ?.copyWith(color: context.mutedColor),
          ),
        ),
      ],
    );
  }
}
