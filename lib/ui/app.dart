import 'package:flutter/material.dart';

import '../session/app_settings.dart';
import '../session/paired_session.dart';
import 'calibration/calibration_screen.dart';
import 'design/design.dart';
import 'home/home_screen.dart';
import 'onboarding/onboarding_screen.dart';
import 'pairing/pair_screen.dart';
import 'radar/radar_screen.dart';
import 'settings/settings_screen.dart';

/// Where the app is in its own setup.
///
/// A plain state machine rather than a named-route table: the stages are
/// strictly ordered, each one produces the thing the next one needs, and none
/// of them is reachable by deep link. A router would add a way to arrive at the
/// radar with no session, which is a state that must not exist.
///
/// The hub and the settings screen were added to it rather than being pushed as
/// routes, for the same reason. [home] is only ever entered holding a session,
/// so the invariant "you cannot see the radar without a pairing" is still
/// enforced by the type of [_FlowState._session] being checked once, here,
/// rather than by every route guarding itself.
enum _Stage {
  /// Reading the stored pairing and settings off disk. Brief, but not
  /// instantaneous, and flashing the pairing screen at someone who is already
  /// paired is worse than a spinner.
  loading,

  onboarding,
  pairing,

  /// The stride walk. Reachable both as part of first-run setup and from the
  /// hub, which is why [_FlowState._calibrationReturnsHome] exists.
  calibrating,

  /// The session hub. The launch destination whenever a pairing exists.
  home,

  settings,

  radar,
}

class OfflineLocationApp extends StatelessWidget {
  const OfflineLocationApp({super.key});

  @override
  Widget build(BuildContext context) => const _Root();
}

/// Owns the theme choice, because [MaterialApp] is above every screen that can
/// change it.
class _Root extends StatefulWidget {
  const _Root();

  @override
  State<_Root> createState() => _RootState();
}

class _RootState extends State<_Root> {
  final SettingsStore _store = SettingsStore();

  AppSettings _settings = const AppSettings();

  @override
  void initState() {
    super.initState();
    _restore();
  }

  Future<void> _restore() async {
    final settings = await _store.load();
    if (mounted) setState(() => _settings = settings);
  }

  Future<void> _update(AppSettings settings) async {
    setState(() => _settings = settings);
    await _store.save(settings);
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Offline Location',
      debugShowCheckedModeBanner: false,
      // Dark by default, and the reason has not changed: this is used at night,
      // in a dark room, often by someone who has been drinking, and a bright
      // screen is both hostile and conspicuous.
      //
      // What has changed is that dark is now a default rather than the only
      // option. The setup half of the app — onboarding, pairing, the
      // calibration walk — happens in daylight before the night it was built
      // for, and there is no reason that has to be done on a black screen.
      themeMode: _settings.themeMode,
      theme: AppTheme.light(),
      darkTheme: AppTheme.dark(),
      home: _Flow(settings: _settings, onSettingsChanged: _update),
    );
  }
}

class _Flow extends StatefulWidget {
  final AppSettings settings;
  final ValueChanged<AppSettings> onSettingsChanged;

  const _Flow({required this.settings, required this.onSettingsChanged});

  @override
  State<_Flow> createState() => _FlowState();
}

class _FlowState extends State<_Flow> {
  final SessionStore _store = SessionStore();

  _Stage _stage = _Stage.loading;
  PairedSession? _session;

  /// Where the calibration walk goes when it finishes.
  ///
  /// It is reached from two places with different meanings. During first-run
  /// setup it is the last step before the app is usable, and finishing it
  /// should land on the hub. Re-run later from the hub it is an errand, and
  /// finishing it should return to where it was started from — which happens to
  /// be the same screen, but the distinction matters if that ever stops being
  /// true.
  bool _calibrationFromHome = false;

  @override
  void initState() {
    super.initState();
    _restore();
  }

  /// Picks up where the last launch left off.
  ///
  /// An expired or unreadable pairing is deleted by [SessionStore.load] rather
  /// than surfaced, so the only two outcomes here are "there is a live session"
  /// and "there is not".
  Future<void> _restore() async {
    final session = await _store.load();
    if (!mounted) return;
    setState(() {
      _session = session;
      // A phone that is already paired lands on the hub, not on the radar.
      //
      // The pairing still survives the app being killed, which was the point of
      // the old straight-to-radar launch: the process dying is the one failure
      // that loses the position estimate outright, and making the user re-pair
      // on top of that would be adding insult to it. That is preserved. What
      // changed is that the radar now starts when the user asks for it, because
      // starting a session — radios, sensors, wake lock — is a thing that
      // should happen because someone wanted it and not because they opened an
      // app.
      //
      // The cost is one tap before the answer. It is paid for by the hub being
      // the only screen that can say *why* there is no answer.
      _stage = session == null ? _Stage.onboarding : _Stage.home;
    });
  }

  Future<void> _onPaired(PairedSession session) async {
    await _store.save(session);
    if (!mounted) return;
    setState(() {
      _session = session;
      _calibrationFromHome = false;
      _stage = _Stage.calibrating;
    });
  }

  Future<void> _onCalibrated(PairedSession session) async {
    // Saved whether or not a gain was solved. A skipped calibration is a real
    // outcome and the session is still valid without one — it simply runs on an
    // assumed stride, with the wider confidence band that implies.
    await _store.save(session);
    if (!mounted) return;
    setState(() {
      _session = session;
      _stage = _Stage.home;
      _calibrationFromHome = false;
    });
  }

  /// Persists something the running session learnt about itself.
  ///
  /// Deliberately does not rebuild the radar. The learnt value is read when the
  /// engine is *constructed*, so it takes effect on the next session rather than
  /// mid-flight — swapping a filter's measurement model out from under it in the
  /// middle of a night is not worth the two decibels it would buy.
  Future<void> _onSessionUpdated(PairedSession session) async {
    await _store.save(session);
    if (!mounted) return;
    _session = session;
  }

  Future<void> _onEnd() async {
    await _store.clear();
    if (!mounted) return;
    setState(() {
      _session = null;
      _stage = _Stage.pairing;
    });
  }

  @override
  Widget build(BuildContext context) {
    // Back gestures move through the stage machine rather than popping routes,
    // because none of these stages is a route. Without this, a back press on
    // the radar leaves the app entirely while a session is running.
    return PopScope(
      canPop: _stage == _Stage.onboarding || _stage == _Stage.pairing,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        switch (_stage) {
          case _Stage.radar:
          case _Stage.settings:
            setState(() => _stage = _Stage.home);
          case _Stage.calibrating when _calibrationFromHome:
            setState(() {
              _stage = _Stage.home;
              _calibrationFromHome = false;
            });
          case _:
            break;
        }
      },
      child: _buildStage(),
    );
  }

  Widget _buildStage() {
    return switch (_stage) {
      _Stage.loading => const Scaffold(
          body: Center(child: CircularProgressIndicator()),
        ),
      _Stage.onboarding => OnboardingScreen(
          userName: widget.settings.userName,
          onName: (name) =>
              widget.onSettingsChanged(widget.settings.copyWith(userName: name)),
          onDone: () => setState(() => _stage = _Stage.pairing),
        ),
      _Stage.pairing =>
        PairScreen(onPaired: _onPaired, userName: widget.settings.userName),
      _Stage.calibrating => CalibrationScreen(
          session: _session!,
          onDone: _onCalibrated,
        ),
      _Stage.home => HomeScreen(
          session: _session!,
          settings: widget.settings,
          onStart: () => setState(() => _stage = _Stage.radar),
          onRecalibrate: () => setState(() {
            _calibrationFromHome = true;
            _stage = _Stage.calibrating;
          }),
          onOpenSettings: () => setState(() => _stage = _Stage.settings),
          onEndSession: _onEnd,
        ),
      _Stage.settings => SettingsScreen(
          settings: widget.settings,
          onChanged: widget.onSettingsChanged,
          session: _session,
          // Same destination the back gesture takes, wired explicitly because
          // iOS has no back gesture to offer here — a stage is not a route.
          onBack: () => setState(() => _stage = _Stage.home),
        ),
      _Stage.radar => RadarScreen(
          session: _session!,
          settings: widget.settings,
          onEnd: _onEnd,
          onExit: () => setState(() => _stage = _Stage.home),
          onSessionUpdated: _onSessionUpdated,
        ),
    };
  }
}
