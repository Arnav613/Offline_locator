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

  const SettingsScreen({
    super.key,
    required this.settings,
    required this.onChanged,
    this.session,
    this.version = '1.0.0',
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(
            Spacing.md, Spacing.xs, Spacing.md, Spacing.xl),
        children: [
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
