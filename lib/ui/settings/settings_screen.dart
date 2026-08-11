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

  /// The live pairing, handed straight to the diagnostics screen.
  ///
  /// Without it the diagnostic session would run on its own key and report on a
  /// parallel session rather than the one the user is in — which is exactly
  /// backwards for the case this screen exists to serve, opening diagnostics
  /// while something is going wrong on a real night out.
  final PairedSession? session;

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
    this.session,
    this.version = '1.0.0',
    this.onBack,
  });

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
            title: 'You',
            subtitle: 'What your friend\'s phone calls you.',
          ),
          AppCard(
            child: _NameField(
              name: settings.userName,
              onChanged: (v) => onChanged(settings.copyWith(userName: v)),
            ),
          ),
          const SizedBox(height: Spacing.lg),
          const SectionHeader(title: 'Appearance'),
          AppCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Theme', style: theme.textTheme.titleSmall),
                const SizedBox(height: Spacing.xxs),
                Text(
                  // Says why the default is what it is, rather than leaving the
                  // user to wonder why an app ignores their phone's setting.
                  'Dark by default: this gets used at night, and a bright '
                  'screen in a dark room is both hard to look at and hard to '
                  'be discreet with.',
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: context.mutedColor),
                ),
                const SizedBox(height: Spacing.sm),
                SegmentedButton<ThemeMode>(
                  segments: const [
                    ButtonSegment(
                      value: ThemeMode.system,
                      label: Text('System'),
                      icon: Icon(Icons.brightness_auto, size: 16),
                    ),
                    ButtonSegment(
                      value: ThemeMode.light,
                      label: Text('Light'),
                      icon: Icon(Icons.light_mode, size: 16),
                    ),
                    ButtonSegment(
                      value: ThemeMode.dark,
                      label: Text('Dark'),
                      icon: Icon(Icons.dark_mode, size: 16),
                    ),
                  ],
                  selected: {settings.themeMode},
                  showSelectedIcon: false,
                  onSelectionChanged: (s) =>
                      onChanged(settings.copyWith(themeMode: s.first)),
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
                      MaterialPageRoute(builder: (_) => DebugScreen(session: session)),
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
