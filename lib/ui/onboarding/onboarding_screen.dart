import 'package:flutter/material.dart';

import '../../platform/permissions.dart';

/// The first thing a new user sees: what the app does, and the two permissions
/// it cannot work without.
///
/// The permissions are explained *before* the system prompt rather than after,
/// because both of them fail silently when refused — Bluetooth reports itself
/// unavailable forever, which looks exactly like the friend not being there,
/// and GNSS simply delivers no fixes, which looks exactly like being indoors.
/// On iOS a refusal can never be asked about again, so a prompt fired before
/// the app has said what it is for is the one prompt that cannot be recovered
/// from.
class OnboardingScreen extends StatefulWidget {
  /// Called once the permissions are in hand, or once the user has chosen to
  /// carry on without them.
  final VoidCallback onDone;

  const OnboardingScreen({super.key, required this.onDone});

  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends State<OnboardingScreen>
    with WidgetsBindingObserver {
  PermissionStatus _status = const PermissionStatus();
  bool _asking = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // The user may have gone to Settings and granted something there. Nothing
    // tells us that happened, so the status is re-read on the way back.
    if (state == AppLifecycleState.resumed) _refresh();
  }

  Future<void> _refresh() async {
    final status = await Permissions.status();
    if (mounted) setState(() => _status = status);
  }

  Future<void> _request() async {
    setState(() => _asking = true);
    final status = await Permissions.request();
    if (!mounted) return;
    setState(() {
      _status = status;
      _asking = false;
    });
    if (status.ready) widget.onDone();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final status = _status;

    return Scaffold(
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            const SizedBox(height: 24),
            Icon(Icons.explore_outlined,
                size: 56, color: theme.colorScheme.primary),
            const SizedBox(height: 24),
            Text('Find each other inside',
                style: theme.textTheme.headlineSmall),
            const SizedBox(height: 12),
            Text(
              'Pair outside, then walk in. Each phone works out where it has '
              'moved from its own motion sensors, and the two swap notes over '
              'Bluetooth. It keeps working with no signal at all.',
              style: theme.textTheme.bodyMedium?.copyWith(color: theme.hintColor),
            ),
            const SizedBox(height: 32),
            _PermissionRow(
              icon: Icons.bluetooth,
              title: 'Bluetooth',
              why: 'The only way the two phones reach each other once you are '
                  'inside. Nothing identifying is broadcast.',
              state: status.bluetooth,
            ),
            const SizedBox(height: 16),
            _PermissionRow(
              icon: Icons.my_location,
              title: 'Location',
              why: 'Used outside, before you go in, to work out your stride and '
                  'agree which way is north. It is never uploaded — there is '
                  'nowhere to upload it to.',
              state: status.location,
            ),
            const SizedBox(height: 32),
            if (status.ready)
              FilledButton(
                onPressed: widget.onDone,
                child: const Padding(
                  padding: EdgeInsets.symmetric(vertical: 12),
                  child: Text('Continue'),
                ),
              )
            else if (status.canRequest)
              FilledButton(
                onPressed: _asking ? null : _request,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Text(_asking ? 'Waiting…' : 'Allow and continue'),
                ),
              )
            else ...[
              Text(
                'These were turned down, and this phone will not ask again. '
                'They can be switched on in Settings.',
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: theme.colorScheme.error),
              ),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: Permissions.openSettings,
                child: const Padding(
                  padding: EdgeInsets.symmetric(vertical: 12),
                  child: Text('Open Settings'),
                ),
              ),
              const SizedBox(height: 8),
              // Deliberately available. Without Bluetooth there is no peer, but
              // the estimator still runs and still records, and locking the
              // user out of their own app over a permission they can grant
              // later is worse than letting them look around.
              TextButton(
                onPressed: widget.onDone,
                child: const Text('Carry on without them'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _PermissionRow extends StatelessWidget {
  final IconData icon;
  final String title;
  final String why;
  final PermissionState state;

  const _PermissionRow({
    required this.icon,
    required this.title,
    required this.why,
    required this.state,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final (badge, color) = switch (state) {
      PermissionState.granted => ('on', Colors.greenAccent),
      PermissionState.blocked => ('blocked', theme.colorScheme.error),
      PermissionState.denied => ('off', theme.colorScheme.error),
      PermissionState.unavailable => ('not on this phone', theme.hintColor),
      _ => (null, theme.hintColor),
    };

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, color: theme.colorScheme.primary),
        const SizedBox(width: 16),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text(title, style: theme.textTheme.titleSmall),
                  if (badge != null) ...[
                    const SizedBox(width: 8),
                    Text(badge,
                        style: theme.textTheme.labelSmall?.copyWith(color: color)),
                  ],
                ],
              ),
              const SizedBox(height: 4),
              Text(why,
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: theme.hintColor)),
            ],
          ),
        ),
      ],
    );
  }
}
