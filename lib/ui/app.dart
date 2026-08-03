import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';

import '../session/paired_session.dart';
import 'calibration/calibration_screen.dart';
import 'debug/debug_screen.dart';
import 'onboarding/onboarding_screen.dart';
import 'pairing/pair_screen.dart';
import 'radar/radar_screen.dart';

/// Where the app is in its own setup.
///
/// A plain state machine rather than a named-route table: the stages are
/// strictly ordered, each one produces the thing the next one needs, and none
/// of them is reachable by deep link. A router would add a way to arrive at the
/// radar with no session, which is a state that must not exist.
enum _Stage {
  /// Reading the stored pairing off disk. Brief, but not instantaneous, and
  /// flashing the pairing screen at someone who is already paired is worse than
  /// a spinner.
  loading,

  onboarding,
  pairing,
  calibrating,
  radar,
}

class OfflineLocationApp extends StatelessWidget {
  const OfflineLocationApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Offline Location',
      debugShowCheckedModeBanner: false,
      // Dark by default: this is used at night, in a dark room, often by someone
      // who has been drinking. A bright screen is both hostile and conspicuous.
      themeMode: ThemeMode.dark,
      darkTheme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF7C5CFF),
          brightness: Brightness.dark,
        ),
      ),
      home: const _Flow(),
    );
  }
}

class _Flow extends StatefulWidget {
  const _Flow();

  @override
  State<_Flow> createState() => _FlowState();
}

class _FlowState extends State<_Flow> {
  final SessionStore _store = SessionStore();

  _Stage _stage = _Stage.loading;
  PairedSession? _session;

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
      // A phone that is already paired goes straight to the radar. The session
      // survives the app being killed, which matters: the process dying is the
      // one failure that loses the position estimate outright, and making the
      // user re-pair on top of that would be adding insult to it.
      _stage = session == null ? _Stage.onboarding : _Stage.radar;
    });
  }

  Future<void> _onPaired(PairedSession session) async {
    await _store.save(session);
    if (!mounted) return;
    setState(() {
      _session = session;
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
      _stage = _Stage.radar;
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

  void _openDebug() {
    Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const DebugScreen()),
    );
  }

  @override
  Widget build(BuildContext context) {
    return switch (_stage) {
      _Stage.loading => const Scaffold(
          body: Center(child: CircularProgressIndicator()),
        ),
      _Stage.onboarding => _withDebugEscape(
          OnboardingScreen(
            onDone: () => setState(() => _stage = _Stage.pairing),
          ),
        ),
      _Stage.pairing => _withDebugEscape(PairScreen(onPaired: _onPaired)),
      _Stage.calibrating => CalibrationScreen(
          session: _session!,
          onDone: _onCalibrated,
        ),
      _Stage.radar => RadarScreen(
          session: _session!,
          onEnd: _onEnd,
          onOpenDebug: kDebugMode ? _openDebug : null,
          onSessionUpdated: _onSessionUpdated,
        ),
    };
  }

  /// A way into the developer screen from the setup stages, in debug builds.
  ///
  /// Without it the engine readouts sit behind pairing and a calibration walk,
  /// and the single-phone measurements those screens exist to support — drift,
  /// step detection, sensor health — need neither. The radar has its own entry
  /// in the overflow menu.
  Widget _withDebugEscape(Widget child) {
    if (!kDebugMode) return child;
    return Stack(
      children: [
        child,
        Positioned(
          right: 8,
          bottom: 8,
          child: SafeArea(
            child: TextButton(
              onPressed: _openDebug,
              child: const Text('Developer'),
            ),
          ),
        ),
      ],
    );
  }
}
