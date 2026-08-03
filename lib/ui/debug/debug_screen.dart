import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';

import '../../ble/channel_transport.dart';
import '../../ble/ephemeral_id.dart';
import '../../core/engine_config.dart';
import '../../session/live_session.dart';
import '../../session/paired_session.dart';
import '../../uwb/channel_uwb_transport.dart';
import 'charts_tab.dart';
import 'live_tab.dart';
import 'sensors_tab.dart';
import 'session_history.dart';
import 'synthetic_tab.dart';
import 'timeline_tab.dart';
import 'track_tab.dart';

/// A fixed key so two debug builds recognise each other with no pairing flow.
///
/// **Debug builds only, and enforced below rather than by convention.** Real
/// pairing is the QR exchange in `ui/pairing/`, which generates a fresh key per
/// session; this one means every install of this build is in the same session,
/// which is exactly what makes bench testing possible and exactly what must not
/// ship.
///
/// It used to be kept out of release by the fact that nothing could reach this
/// screen without `kDebugMode`. That is no longer true — diagnostics are
/// reachable from Settings on a release build, because the interesting failures
/// happen on real nights out and a diagnostic you cannot open during the
/// failure does not exist. So the guard moved to [_sessionKey], which never
/// returns this value outside a debug build.
final SessionKey _debugSessionKey = SessionKey(
  Uint8List.fromList(sha256.convert(utf8.encode('offline_location/debug')).bytes),
);

/// Developer screen.
///
/// ## The tabs
///
/// **Live** is the instrument panel and the recorder — the screen the go/no-go
/// measurements are taken with. **Charts** and **Timeline** are the same session
/// over time rather than at an instant, which is the reading almost every real
/// question about an estimator needs. **Track** is it in space. **Sensors** is
/// whether the hardware underneath any of it is behaving.
///
/// **Synthetic** runs the same engine against a generated walk with a known
/// answer, and the split from Live is the point: anything that behaves
/// differently between them is a fault in the native layer rather than in the
/// estimator, which is otherwise a genuinely hard thing to tell apart on a
/// dancefloor at 2am.
///
/// ## Why the session lives here
///
/// It used to be owned by the Live tab. With five tabs looking at it that would
/// mean five sets of radios and sensors, or four tabs showing nothing — so the
/// session, and the [SessionHistory] sampled from it, are owned once at this
/// level and handed down. A tab is a view; none of them starts anything.
class DebugScreen extends StatefulWidget {
  /// The real pairing, when there is one.
  ///
  /// Given one, diagnostics observe the actual session the user is in, which is
  /// the whole point of being able to open this during a real night out.
  final PairedSession? session;

  const DebugScreen({super.key, this.session});

  @override
  State<DebugScreen> createState() => _DebugScreenState();
}

class _DebugScreenState extends State<DebugScreen> {
  late final LiveSession _session = LiveSession(
    config: widget.session?.engineConfig() ?? const EngineConfig(),
    transport: ChannelBleTransport(),
    uwbTransport: ChannelUwbTransport(),
    sessionKey: _sessionKey(),
  );

  final SessionHistory _history = SessionHistory();

  /// Which key the diagnostic session runs on.
  ///
  /// Three cases, and the third is the one that matters:
  ///
  ///  - A real pairing exists: use it, so this screen is watching the session
  ///    the user is actually in rather than a parallel one.
  ///  - Debug build, no pairing: the fixed bench key, so two development
  ///    handsets link with no QR dance.
  ///  - Release build, no pairing: a fresh random key, used by nobody. A shared
  ///    constant here would mean every install in a room could link to every
  ///    other one by opening Settings, which is precisely the linkability the
  ///    rotating ephemeral ID exists to prevent.
  SessionKey _sessionKey() {
    final paired = widget.session;
    if (paired != null) return paired.key;
    if (kDebugMode) return _debugSessionKey;
    return SessionKey.generate();
  }

  @override
  void initState() {
    super.initState();
    _session.addListener(_onChange);
  }

  void _onChange() {
    final state = _session.state;
    if (state != null) {
      _history.add(state, uwbState: _session.uwb?.state);
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _session.removeListener(_onChange);
    _session.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 6,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Diagnostics'),
          bottom: const TabBar(
            isScrollable: true,
            tabAlignment: TabAlignment.start,
            tabs: [
              Tab(text: 'Live', icon: Icon(Icons.sensors, size: 18)),
              Tab(text: 'Charts', icon: Icon(Icons.show_chart, size: 18)),
              Tab(
                  text: 'Timeline',
                  icon: Icon(Icons.view_timeline, size: 18)),
              Tab(text: 'Track', icon: Icon(Icons.route, size: 18)),
              Tab(text: 'Sensors', icon: Icon(Icons.memory, size: 18)),
              Tab(text: 'Synthetic', icon: Icon(Icons.science, size: 18)),
            ],
          ),
        ),
        body: TabBarView(
          children: [
            LiveTab(session: _session, history: _history),
            ChartsTab(session: _session, history: _history),
            TimelineTab(session: _session, history: _history),
            TrackTab(session: _session),
            SensorsTab(session: _session, history: _history),
            const SyntheticTab(),
          ],
        ),
      ),
    );
  }
}
