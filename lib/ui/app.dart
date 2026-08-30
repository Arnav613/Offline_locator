import 'package:flutter/material.dart';

import '../session/app_settings.dart';
import '../session/paired_session.dart';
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
/// routes, for the same reason. The invariant "you cannot see the radar without
/// a pairing" is enforced by [_FlowState._active] being set in the same
/// `setState` as every transition into [radar], rather than by every route
/// guarding itself.
enum _Stage {
  /// Reading the stored pairings and settings off disk. Brief, but not
  /// instantaneous, and flashing the pairing screen at someone who is already
  /// paired is worse than a spinner.
  loading,

  onboarding,
  pairing,

  /// The hub: who this phone knows, and the button that goes and finds one of
  /// them. The launch destination whenever any pairing exists.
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

  /// Whether the file has been read yet.
  ///
  /// [_Flow] decides on its first frame whether to show onboarding, and that
  /// decision now comes out of the settings file — so it must not be built
  /// against the defaults and then corrected, which would flash the
  /// introduction at everybody who already has an install.
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _restore();
  }

  Future<void> _restore() async {
    final settings = await _store.load();
    if (mounted) {
      setState(() {
        _settings = settings;
        _loaded = true;
      });
    }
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
      // One theme, and the reason has not changed: this is used at night, in a
      // dark room, often by someone who has been drinking, and a bright screen
      // is both hostile and conspicuous. The light theme that briefly existed
      // for the daylight half of the app — onboarding and pairing — was a
      // second copy of every surface in the product to serve twenty minutes of
      // its life, and it is gone.
      theme: AppTheme.dark(),
      home: _loaded
          ? _Flow(settings: _settings, onSettingsChanged: _update)
          : const Scaffold(body: Center(child: CircularProgressIndicator())),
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
  final PeerStore _store = PeerStore();

  _Stage _stage = _Stage.loading;

  /// Everyone this phone has paired with, newest first.
  List<PairedSession> _peers = const [];

  /// The one being located, or about to be.
  ///
  /// Separate from [_peers] rather than an index into it because it is the
  /// thing the invariant is about: the radar takes exactly one pairing, and a
  /// null here is what stops the app reaching it without one. The list can
  /// change under a running session — a friend removed from settings — and this
  /// deliberately does not follow, since tearing a live session down from a
  /// screen the user is not looking at is worse than the stale entry.
  PairedSession? _active;

  /// Where leaving settings goes back to.
  ///
  /// Settings is reachable from the hub and from the pairing screen, and those
  /// are different places. Sending everyone to the hub would strand the case
  /// this exists for: a fresh install has no friends, so the hub has nothing to
  /// show and would be a screen with no way off it.
  _Stage _settingsFrom = _Stage.home;

  /// The name onboarding last reported, held until it leaves.
  ///
  /// Onboarding writes the name and then finishes, both synchronously, and
  /// `widget.settings` does not update between the two — so the second write
  /// would be built on settings that predate the first and would drop the name
  /// on the floor. Kept here and folded into the final write instead.
  String? _pendingName;

  @override
  void initState() {
    super.initState();
    _restore();
  }

  /// Picks up where the last launch left off.
  ///
  /// Expired and unreadable pairings are dropped by [PeerStore.load] rather
  /// than surfaced, so the only two outcomes here are "this phone knows
  /// somebody" and "it does not".
  Future<void> _restore() async {
    final peers = await _store.load();
    if (!mounted) return;
    setState(() {
      _peers = peers;
      // Onboarding is shown once per install and never again, off a stored
      // flag rather than off "this phone knows nobody" — which was the same
      // answer for a fresh install and for someone who has just removed their
      // last friend, and only one of those wants the introduction.
      //
      // A phone that knows somebody lands on the hub, not on the radar.
      //
      // Pairings still survive the app being killed, which was the point of the
      // old straight-to-radar launch: the process dying is the one failure that
      // loses the position estimate outright, and making the user re-pair on
      // top of that would be adding insult to it. What changed is that the
      // radar starts when the user asks for it, because starting a session —
      // radios, sensors, wake lock — should happen because someone wanted it
      // and not because they opened an app.
      _stage = !widget.settings.onboarded
          ? _Stage.onboarding
          : peers.isEmpty
              ? _Stage.pairing
              : _Stage.home;
    });
  }

  Future<void> _onPaired(PairedSession session) async {
    final peers = await _store.add(session);
    if (!mounted) return;
    setState(() {
      _peers = peers;
      // Pre-selected, because someone who just finished a handshake is standing
      // next to the person they did it with and is about to walk away from
      // them.
      _active = session;
      _stage = _Stage.home;
    });
  }

  /// Persists something the running session learnt about itself.
  ///
  /// Deliberately does not rebuild the radar. The learnt value is read when the
  /// engine is *constructed*, so it takes effect on the next session rather than
  /// mid-flight — swapping a filter's measurement model out from under it in the
  /// middle of a night is not worth the two decibels it would buy.
  Future<void> _onSessionUpdated(PairedSession session) async {
    final peers = await _store.update(session);
    if (!mounted) return;
    _peers = peers;
    _active = session;
  }

  /// Renames a friend on this phone.
  ///
  /// Marks the name as chosen here, which is what stops the peer's next
  /// connection announcing its own name over the top of it. It stays that way
  /// until these two pair again, at which point the handshake produces a new
  /// entry that has never been renamed and takes the announced name.
  Future<void> _onRename(String id, String name) async {
    final peer = _peers.where((p) => p.id == id).firstOrNull;
    if (peer == null) return;
    final peers = await _store.update(
      peer.copyWith(peerName: name, nameChosenHere: true),
    );
    if (!mounted) return;
    setState(() {
      _peers = peers;
      // The running session holds its own copy, so it needs the flag too —
      // otherwise the rename sticks on disk and is overwritten in memory by the
      // next announcement on the link that is open right now.
      if (_active?.id == id) {
        _active = _active!.copyWith(peerName: name, nameChosenHere: true);
      }
    });
  }

  /// Forgets one friend, destroying the key shared with them.
  ///
  /// Where it leaves the user depends on who is left. Dropping someone back to
  /// the pairing screen because they tidied up a list of three is the wrong
  /// answer; dropping them there when the list is now empty is the only one,
  /// since the hub has nothing left to show.
  Future<void> _onRemove(String id) async {
    final peers = await _store.remove(id);
    if (!mounted) return;
    setState(() {
      _peers = peers;
      if (_active?.id == id) _active = null;
      if (peers.isEmpty) _stage = _Stage.pairing;
    });
  }

  void _openSettings({required _Stage from}) {
    setState(() {
      _settingsFrom = from;
      _stage = _Stage.settings;
    });
  }

  /// Leaves settings for wherever it was opened from.
  ///
  /// Re-checks the peer list rather than trusting [_settingsFrom], because
  /// settings is the one screen that can empty it: forgetting your last friend
  /// while standing on it would otherwise send you back to a hub with nobody on
  /// it, and `HomeScreen` is written on the promise that it always has at least
  /// one.
  void _leaveSettings() {
    setState(() {
      _stage = _peers.isEmpty ? _Stage.pairing : _settingsFrom;
    });
  }

  @override
  Widget build(BuildContext context) {
    // Back gestures move through the stage machine rather than popping routes,
    // because none of these stages is a route. Without this, a back press on
    // the radar leaves the app entirely while a session is running.
    return PopScope(
      canPop: _stage == _Stage.onboarding ||
          (_stage == _Stage.pairing && _peers.isEmpty),
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        switch (_stage) {
          case _Stage.settings:
            _leaveSettings();
          case _Stage.radar:
            setState(() => _stage = _Stage.home);
          // Pairing is reachable from the hub now that a phone can add a second
          // friend, so backing out of it has somewhere to go — unless it was
          // entered with nobody known, which is the case `canPop` lets through.
          case _Stage.pairing:
            setState(() => _stage = _Stage.home);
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
          onName: (name) {
            _pendingName = name;
            widget.onSettingsChanged(
                widget.settings.copyWith(userName: name));
          },
          onDone: () {
            // Marked done on the way out rather than on the way in, so a user
            // who kills the app mid-introduction still gets it next launch.
            widget.onSettingsChanged(widget.settings.copyWith(
              userName: _pendingName,
              onboarded: true,
            ));
            setState(() => _stage = _Stage.pairing);
          },
        ),
      _Stage.pairing => PairScreen(
          onPaired: _onPaired,
          userName: widget.settings.userName,
          onOpenSettings: () => _openSettings(from: _Stage.pairing),
        ),
      _Stage.home => HomeScreen(
          peers: _peers,
          active: _active,
          settings: widget.settings,
          onSelect: (peer) => setState(() => _active = peer),
          onStart: (peer) => setState(() {
            _active = peer;
            _stage = _Stage.radar;
          }),
          onAddFriend: () => setState(() => _stage = _Stage.pairing),
          onOpenSettings: () => _openSettings(from: _Stage.home),
        ),
      _Stage.settings => SettingsScreen(
          settings: widget.settings,
          onChanged: widget.onSettingsChanged,
          peers: _peers,
          onRenamePeer: _onRename,
          onRemovePeer: _onRemove,
          onAddFriend: () => setState(() => _stage = _Stage.pairing),
          // Same destination the back gesture takes, wired explicitly because
          // iOS has no back gesture to offer here — a stage is not a route.
          onBack: _leaveSettings,
        ),
      // The `!` is the invariant this whole enum exists to hold: every path into
      // [_Stage.radar] sets `_active` in the same `setState`.
      _Stage.radar => RadarScreen(
          session: _active!,
          settings: widget.settings,
          onEnd: () => _onRemove(_active!.id),
          onExit: () => setState(() => _stage = _Stage.home),
          onSessionUpdated: _onSessionUpdated,
        ),
    };
  }
}
