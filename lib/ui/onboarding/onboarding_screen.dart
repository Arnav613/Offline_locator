import 'package:flutter/material.dart';

import '../../platform/permissions.dart';
import '../design/brand_mark.dart';
import '../design/design.dart';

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
///
/// ## Why there are pages now
///
/// It used to be one screen: a title, a paragraph, two permission rows, a
/// button. That put the hardest thing to believe about this app — that it works
/// with no signal — in the third sentence of a block of text nobody reads
/// before tapping Allow, and it made the permission request the first
/// interaction rather than the last.
///
/// One line, the name, then the ask.
///
/// It used to be four explanatory pages — peer-to-peer, dead reckoning,
/// rendezvous — each with its own drawing. All three were true and none of them
/// was being read: nobody installs an app to learn how it works, and three
/// swipes of technical argument before the first useful screen is a toll, not
/// an introduction. The explanations still exist where they are actually wanted,
/// on the hub's readiness list and in the radar's detail sheet, next to the
/// numbers they are about.
///
/// What survives is the single claim worth making up front, which is also the
/// only one that is hard to believe. The drawings those pages used are still in
/// `illustrations.dart`, unreferenced, rather than deleted along with the
/// argument they illustrated.
class OnboardingScreen extends StatefulWidget {
  /// Called once the permissions are in hand, or once the user has chosen to
  /// carry on without them.
  final VoidCallback onDone;

  /// Called when the user names themselves, which onboarding asks once.
  ///
  /// Fires as the name page is left rather than at the end, so a user who backs
  /// out of the permission ask still keeps what they typed.
  final ValueChanged<String> onName;

  /// What the name field starts with — non-empty only if onboarding is being
  /// shown again to someone who has already been through it.
  final String userName;

  const OnboardingScreen({
    super.key,
    required this.onDone,
    required this.onName,
    this.userName = '',
  });

  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends State<OnboardingScreen>
    with WidgetsBindingObserver {
  final PageController _pages = PageController();

  PermissionStatus _status = const PermissionStatus();
  bool _asking = false;
  int _page = 0;

  late final TextEditingController _name =
      TextEditingController(text: widget.userName);

  /// The one page before the name and the ask.
  static const List<_Page> _intro = [
    _Page(
      title: 'Find your friend',
      body: 'Even when there is no signal.',
      welcome: true,
    ),
  ];

  /// The intro pages, then the name, then the permission ask.
  int get _pageCount => _intro.length + 2;

  /// Index of the page that asks for a name.
  int get _namePage => _intro.length;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
  }

  @override
  void dispose() {
    _pages.dispose();
    _name.dispose();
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
    if (status.ready) {
      widget.onName(_name.text.trim());
      widget.onDone();
    }
  }

  void _next() {
    _pages.nextPage(duration: Motion.moderate, curve: Motion.standard);
  }

  @override
  Widget build(BuildContext context) {
    final onLastPage = _page == _pageCount - 1;

    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            Align(
              alignment: Alignment.centerRight,
              child: AnimatedOpacity(
                duration: Motion.quick,
                opacity: onLastPage ? 0 : 1,
                child: TextButton(
                  // Skips to the permission page, never past it. There is
                  // nothing worth skipping *to* on the other side of the ask —
                  // the app does not function without it — so this is a
                  // shortcut through the explanation and not an escape.
                  onPressed: onLastPage
                      ? null
                      : () => _pages.animateToPage(
                            _pageCount - 1,
                            duration: Motion.moderate,
                            curve: Motion.standard,
                          ),
                  child: const Text('Skip'),
                ),
              ),
            ),
            Expanded(
              child: PageView.builder(
                controller: _pages,
                itemCount: _pageCount,
                onPageChanged: (i) {
                  // Committed on the way past rather than on finishing, so a
                  // user who abandons the permission ask still keeps their name.
                  if (_page == _namePage && i != _namePage) {
                    widget.onName(_name.text.trim());
                  }
                  setState(() => _page = i);
                },
                itemBuilder: (context, i) => switch (i) {
                  _ when i < _intro.length => _IntroPage(page: _intro[i]),
                  _ when i == _namePage => _NamePage(controller: _name),
                  // The action lives in the persistent footer below rather
                  // than on the page, so the button does not move when the
                  // permission state changes the page's height.
                  _ => _PermissionsPage(status: _status, onFix: _request),
                },
              ),
            ),
            _ProgressRail(count: _pageCount, active: _page),
            const SizedBox(height: Spacing.md),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                  Spacing.lg, 0, Spacing.lg, Spacing.lg),
              child: onLastPage
                  ? _PermissionAction(
                      status: _status,
                      asking: _asking,
                      onRequest: _request,
                      onDone: () {
                        widget.onName(_name.text.trim());
                        widget.onDone();
                      },
                    )
                  : FilledButton(
                      onPressed: _next,
                      style: FilledButton.styleFrom(
                        minimumSize: const Size.fromHeight(52),
                      ),
                      child: const Text('Next'),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Page {
  final String title;
  final String body;

  /// Sets the page in the larger type. Only the opening page uses it, and it is
  /// kept as a flag rather than hard-coded so a second page can be added
  /// without the first one silently becoming ordinary.
  final bool welcome;

  const _Page({
    required this.title,
    required this.body,
    this.welcome = false,
  });
}

class _IntroPage extends StatelessWidget {
  final _Page page;

  const _IntroPage({required this.page});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: Spacing.xl),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const BrandMark(size: 128, animated: true),
          const SizedBox(height: Spacing.xl),
          Text(
            page.title,
            textAlign: TextAlign.center,
            style: page.welcome
                ? theme.textTheme.displaySmall
                : theme.textTheme.headlineMedium,
          ),
          const SizedBox(height: Spacing.sm),
          Text(
            page.body,
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: context.mutedColor),
          ),
        ],
      ),
    );
  }
}

/// The ask, with each permission's reason next to it.
/// Asks for the user's name, once, and never again.
///
/// A whole page for one text field, and it earns it. This is the string the
/// other phone shows for the rest of the pairing's life, and burying it in
/// Settings would mean almost nobody sets it — leaving every pair looking at
/// "your friend" and typing names by hand at each pairing, which is the state
/// this replaces.
///
/// Skippable. An unnamed user gets a working app and a friend who sees the
/// fallback, which is a much better outcome than a wall between them and the
/// thing they installed the app to do.
class _NamePage extends StatelessWidget {
  final TextEditingController controller;

  const _NamePage({required this.controller});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: Spacing.xl),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('What should we call you?', style: theme.textTheme.headlineSmall),
          const SizedBox(height: Spacing.sm),
          Text(
            'Your friend\'s phone shows this instead of "your friend". It is '
            'sent to them once you are connected, and to nobody else.',
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: context.mutedColor),
          ),
          const SizedBox(height: Spacing.xl),
          TextField(
            controller: controller,
            textCapitalization: TextCapitalization.words,
            textInputAction: TextInputAction.done,
            autofocus: false,
            // Matches the truncation in the wire format, so what is typed is
            // what arrives.
            maxLength: 24,
            decoration: const InputDecoration(
              labelText: 'Your name',
              counterText: '',
            ),
          ),
          const SizedBox(height: Spacing.sm),
          Text(
            'You can skip this and set it later in Settings.',
            style:
                theme.textTheme.bodySmall?.copyWith(color: context.mutedColor),
          ),
        ],
      ),
    );
  }
}

class _PermissionsPage extends StatelessWidget {
  final PermissionStatus status;

  /// Grants from the row itself, rather than only from the footer.
  ///
  /// The footer button asks for everything at once, which is right when nothing
  /// has been granted yet and useless in the state that actually strands
  /// people: one of the two allowed, the other refused, and a single button
  /// that does not say which one it is about.
  final VoidCallback onFix;

  const _PermissionsPage({required this.status, required this.onFix});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListView(
      padding: const EdgeInsets.symmetric(horizontal: Spacing.lg),
      children: [
        const SizedBox(height: Spacing.md),
        Text(
          'Two things to allow',
          textAlign: TextAlign.center,
          style: theme.textTheme.headlineMedium,
        ),
        const SizedBox(height: Spacing.xs),
        Text(
          'Both fail quietly if you refuse them — the app would simply look '
          'like it never finds anyone. So: what they are for.',
          textAlign: TextAlign.center,
          style:
              theme.textTheme.bodyMedium?.copyWith(color: context.mutedColor),
        ),
        const SizedBox(height: Spacing.lg),
        AppCard(
          child: _PermissionRow(
            icon: Icons.bluetooth,
            title: 'Bluetooth',
            why: 'The only way the two phones reach each other once you are '
                'inside. Nothing identifying is broadcast.',
            state: status.bluetooth,
            onFix: onFix,
          ),
        ),
        const CardGap(),
        AppCard(
          child: _PermissionRow(
            icon: Icons.my_location,
            title: 'Location',
            why: 'Lets the two of you fall back on satellites while you can '
                'still see the sky. Android also requires it to scan for '
                'Bluetooth at all. It is never uploaded — there is nowhere to '
                'upload it to.',
            state: status.location,
            onFix: onFix,
          ),
        ),
        if (status.needsSettings) ...[
          const CardGap(),
          AppCard(
            accent: theme.colorScheme.error,
            child: Row(
              children: [
                Icon(Icons.block, size: 20, color: theme.colorScheme.error),
                const SizedBox(width: Spacing.sm),
                Expanded(
                  child: Text(
                    'These were turned down, and this phone will not ask '
                    'again. They can be switched on in Settings.',
                    style: theme.textTheme.bodySmall,
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: Spacing.md),
      ],
    );
  }
}

/// The button under the permission page, which is a different button in each of
/// the three states the permissions can be in.
class _PermissionAction extends StatelessWidget {
  final PermissionStatus status;
  final bool asking;
  final VoidCallback onRequest;
  final VoidCallback onDone;

  const _PermissionAction({
    required this.status,
    required this.asking,
    required this.onRequest,
    required this.onDone,
  });

  @override
  Widget build(BuildContext context) {
    if (status.ready) {
      return FilledButton(
        onPressed: onDone,
        style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
        child: const Text('Continue'),
      );
    }
    if (status.canRequest) {
      return FilledButton(
        onPressed: asking ? null : onRequest,
        style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
        child: Text(asking ? 'Waiting…' : 'Allow and continue'),
      );
    }
    return Column(
      children: [
        FilledButton(
          onPressed: Permissions.openSettings,
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
          child: const Text('Open Settings'),
        ),
        const SizedBox(height: Spacing.xs),
        // Deliberately available. Without Bluetooth there is no peer, but the
        // estimator still runs and still records, and locking the user out of
        // their own app over a permission they can grant later is worse than
        // letting them look around.
        TextButton(
          onPressed: onDone,
          child: const Text('Carry on without them'),
        ),
      ],
    );
  }
}

class _PermissionRow extends StatelessWidget {
  final IconData icon;
  final String title;
  final String why;
  final PermissionState state;

  /// Requests this permission, or opens Settings when it can no longer be
  /// asked for. Null on rows that have nothing to fix.
  final VoidCallback? onFix;

  const _PermissionRow({
    required this.icon,
    required this.title,
    required this.why,
    required this.state,
    this.onFix,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // Colours come from the theme extension, so this row and every status
    // readout elsewhere in the app agree about what "allowed" looks like.
    final (badge, health) = switch (state) {
      PermissionState.granted => ('Allowed', HealthStatus.ok),
      PermissionState.blocked => ('Blocked', HealthStatus.dead),
      PermissionState.denied => ('Not allowed', HealthStatus.degraded),
      PermissionState.unavailable =>
        ('Not on this phone', HealthStatus.unsupported),
      _ => (null, HealthStatus.unknown),
    };

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: theme.colorScheme.primary.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(Radii.sm),
          ),
          child: Icon(icon, size: 20, color: theme.colorScheme.primary),
        ),
        const SizedBox(width: Spacing.sm),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text(title, style: theme.textTheme.titleSmall),
                  if (badge != null) ...[
                    const SizedBox(width: Spacing.xs),
                    StatusDot(status: health, size: 8),
                    const SizedBox(width: Spacing.xxs),
                    Text(
                      badge,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: health.resolve(context),
                        letterSpacing: 0,
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: Spacing.xxs),
              Text(
                why,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: context.mutedColor),
              ),
              // Only where there is something the user can do. A granted
              // permission and one this phone does not have are both finished
              // states, and offering an action on either teaches people that
              // the buttons here do nothing.
              if (onFix != null &&
                  !state.isGranted &&
                  state != PermissionState.unavailable) ...[
                const SizedBox(height: Spacing.xxs),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    onPressed: state.isRequestable
                        ? onFix
                        : Permissions.openSettings,
                    style: TextButton.styleFrom(
                      padding: EdgeInsets.zero,
                      minimumSize: const Size(0, 32),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: Text(
                      state.isRequestable ? 'Allow' : 'Open Settings',
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

/// How far through setup you are.
///
/// A rail of equal segments rather than the row of dots this replaces. Dots say
/// which page you are on; they do not say how much is left, and "how much is
/// left" is the only question somebody five screens into an app's setup is
/// actually asking. Segments behind you stay filled, so the thing that grows is
/// progress rather than a marker sliding along.
class _ProgressRail extends StatelessWidget {
  final int count;
  final int active;

  const _ProgressRail({required this.count, required this.active});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: Spacing.lg),
      child: Row(
        children: [
          for (var i = 0; i < count; i++)
            Expanded(
              child: AnimatedContainer(
                duration: Motion.moderate,
                curve: Motion.standard,
                height: Strokes.thick,
                margin: const EdgeInsets.symmetric(horizontal: 3),
                decoration: BoxDecoration(
                  color: i <= active
                      ? theme.colorScheme.primary
                      : theme.colorScheme.outlineVariant
                          .withValues(alpha: 0.4),
                  borderRadius: Radii.pillRadius,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
