import 'package:flutter/material.dart';

import '../ble/channel_transport.dart';
import '../ble/group_inviter.dart';
import '../session/app_settings.dart';
import '../session/group.dart';
import '../session/group_manager.dart';
import '../session/live_session.dart';
import '../session/paired_session.dart';
import 'design/design.dart';
import 'group/group_screen.dart';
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

  /// The groups this phone belongs to. Its own stage rather than a section of
  /// the hub, because making and leaving a group is a different act from going
  /// to find somebody, and the hub's job is the second one.
  groups,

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
  final GroupManager _groups = GroupManager();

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

  /// The group being located, or about to be.
  ///
  /// The same invariant as [_active] and mutually exclusive with it: the radar
  /// locates exactly one pairing or exactly one group, and a phone has one
  /// radio to do it with.
  Group? _activeGroup;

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
    // Read alongside the pairings rather than when the groups screen opens, so
    // the hub can offer a group on the first frame instead of growing one a
    // moment later under the user's thumb.
    await _groups.load();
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
      // The hub, whether or not anybody is paired yet. It used to divert to
      // pairing on an empty list, which made sense when pairing was the only
      // thing the app did — but the hub now holds the way into groups, and a
      // fresh install that never reaches it cannot discover that groups exist
      // at all. An empty hub has something to say for itself; a screen the
      // user cannot get past does not.
      _stage =
          !widget.settings.onboarded ? _Stage.onboarding : _Stage.home;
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
  /// The user stays on the hub however many are left, including none. Being
  /// thrown onto the pairing screen for tidying up a list is a punishment for
  /// housekeeping, and the empty hub now says what to do about being empty.
  Future<void> _onRemove(String id) async {
    final peers = await _store.remove(id);
    if (!mounted) return;
    setState(() {
      _peers = peers;
      if (_active?.id == id) _active = null;
    });
  }

  /// Carries a group key to a paired friend, over a link brought up for it.
  ///
  /// The radio is borrowed for a few seconds and given straight back — see
  /// [GroupInviter]. Nothing is added to the roster: this phone cannot mint an
  /// identity for somebody else, so the friend becomes a member the first time
  /// a session actually sees them, and until then what is recorded is that the
  /// invitation was delivered.
  Future<void> _onInvite(String groupId, String peerId) async {
    final group = _groups.byId(groupId);
    PairedSession? peer;
    for (final p in _peers) {
      if (p.id == peerId) peer = p;
    }
    if (group == null || peer == null) return;

    final messenger = ScaffoldMessenger.of(context);
    final name = peer.peerName;

    final result = await GroupInviter(transport: ChannelBleTransport())
        .invite(peerKey: peer.key, group: group);

    if (result.delivered) {
      await _groups.recordInvitation(groupId, peerId);
    }
    if (!mounted) return;

    messenger.showSnackBar(SnackBar(
      content: Text(switch (result.outcome) {
        InviteOutcome.delivered => 'Invitation sent to $name.',
        // Says what to do about it. The commonest cause by far is that their
        // app is closed, and nothing in this app advertises while idle.
        InviteOutcome.notFound =>
          'Could not reach $name. They need the app open and to be nearby.',
        InviteOutcome.radioUnavailable => 'Bluetooth is off.',
        InviteOutcome.failed => 'Something went wrong inviting $name.',
      }),
    ));
  }

  /// Leaves a group: announce first, then destroy the key.
  ///
  /// The order is the whole of it and cannot be reversed — you cannot announce
  /// your departure with a key you have already destroyed. See
  /// [GroupManager.leave].
  Future<void> _onLeaveGroup(String groupId) async {
    await _groups.leave(groupId);
    await _groups.forget(groupId);
    if (!mounted) return;
    setState(() {
      if (_activeGroup?.id == groupId) {
        _activeGroup = null;
        if (_stage == _Stage.radar) _stage = _Stage.home;
      }
    });
  }

  /// Somebody we are paired with has invited us into a group.
  ///
  /// Asked rather than applied, because joining is consent: every member can
  /// see roughly where you are, including people you have never paired with.
  /// A friend being able to add you without asking would make the pairing a
  /// bigger promise than it was when you made it.
  Future<void> _onGroupInvite(GroupInvitation invitation) async {
    // Already in it — a second invitation to a group we hold is somebody who
    // has not heard yet, and re-joining would mint us a second identity and
    // put us on everybody's screen twice.
    for (final g in _groups.groups) {
      if (g.key.toBase64() == invitation.key.toBase64()) return;
    }

    final from = invitation.fromPeerName ?? 'A friend';
    final name = invitation.groupName.isEmpty
        ? 'a group'
        : '"${invitation.groupName}"';

    final join = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Join $name?'),
        content: Text(
          '$from invited you. Everyone in the group will be able to see '
          'roughly where you are, including people you have not paired with.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Not now'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Join'),
          ),
        ],
      ),
    );
    if (!(join ?? false)) return;

    await _groups.join(
      key: invitation.key,
      name: invitation.groupName,
      selfName: widget.settings.userName,
    );
  }

  void _openSettings({required _Stage from}) {
    setState(() {
      _settingsFrom = from;
      _stage = _Stage.settings;
    });
  }

  /// Leaves settings for wherever it was opened from.
  ///
  /// Goes back where settings was entered from, whatever the peer list did
  /// while the user was in there. It used to divert to pairing on an empty
  /// list, because the hub could not be drawn without at least one friend;
  /// [HomeScreen] now draws an empty state instead, so forgetting your last
  /// friend in settings simply returns you to a hub that says so.
  void _leaveSettings() {
    setState(() => _stage = _settingsFrom);
  }

  @override
  Widget build(BuildContext context) {
    // Back gestures move through the stage machine rather than popping routes,
    // because none of these stages is a route. Without this, a back press on
    // the radar leaves the app entirely while a session is running.
    return PopScope(
      // The hub is the root now, so backing out of it leaves the app — which is
      // what a back press on a root screen should do, and what the pairing
      // screen used to be responsible for.
      canPop: _stage == _Stage.onboarding || _stage == _Stage.home,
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
          case _Stage.groups:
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
          onBack: () => setState(() => _stage = _Stage.home),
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
          onOpenGroups: () => setState(() => _stage = _Stage.groups),
          groupCount: _groups.groups.length,
        ),
      _Stage.groups => ListenableBuilder(
          listenable: _groups,
          builder: (context, _) => GroupScreen(
            groups: _groups.groups,
            loaded: _groups.loaded,
            peers: _peers,
            onCreate: (name) => _groups.create(
              name: name,
              creatorName: widget.settings.userName,
            ),
            onInvite: _onInvite,
            onLeave: _onLeaveGroup,
            onStart: (group) => setState(() {
              _activeGroup = group;
              _active = null;
              _stage = _Stage.radar;
            }),
            onBack: () => setState(() => _stage = _Stage.home),
          ),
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
      // [_Stage.radar] sets exactly one of `_active` and `_activeGroup` in the
      // same `setState`, and `RadarScreen` asserts the same thing.
      _Stage.radar => RadarScreen(
          session: _activeGroup == null ? _active! : null,
          group: _activeGroup,
          settings: widget.settings,
          onEnd: _activeGroup != null
              ? () => _onLeaveGroup(_activeGroup!.id)
              : () => _onRemove(_active!.id),
          onExit: () => setState(() {
            _activeGroup = null;
            _stage = _Stage.home;
          }),
          onSessionUpdated: _onSessionUpdated,
          onGroupInvite: _onGroupInvite,
        ),
    };
  }
}
