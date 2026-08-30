import 'dart:async';
import 'dart:typed_data';

import '../core/events.dart';
import '../core/model.dart';
import '../core/relay.dart';
import '../core/types.dart';
import '../session/group.dart';
import 'ble_transport.dart';
import 'control_frame.dart';
import 'ephemeral_id.dart';
import 'link_manager.dart';
import 'relay_frame.dart';

/// A view of one shared radio that looks, to a [LinkManager], like a radio of
/// its own.
///
/// ## Why the link manager is not made multi-peer instead
///
/// [LinkManager] is the most safety-critical state machine in the app and the
/// hardest to reproduce on real hardware — reconnection backoff, role election,
/// MTU, a peer walking out of a room and back. It is also the best tested. So it
/// stays single-link and is instantiated once per link slot; this wrapper is
/// what makes that possible, by handing each instance only the events that
/// concern it and stamping its outgoing calls with the link it holds.
///
/// Discovery and errors are deliberately **not** filtered. Every slot sees every
/// advertisement — that is how a free slot finds a member to dial — and an error
/// is a fact about the radio rather than about one link.
///
/// Advertising and scanning are refcounted by [GroupLink], because they belong
/// to the radio and not to a link: two slots both scanning must not have the
/// second one's `stopScanning` end discovery for the first.
class _ScopedTransport implements BleTransport {
  final BleTransport inner;
  final GroupLink owner;

  /// The link this scope holds.
  ///
  /// Set when the manager dials, and otherwise synced from the manager before
  /// every dispatch — because only one of the two roles dials. The side that
  /// [LinkManager] elects *peripheral* never calls [connect] at all; it adopts
  /// the device when it sees the advertisement and then waits to be dialled. A
  /// scope that only learned its device from `connect` would therefore filter
  /// out every event belonging to the very link it owns, and a peripheral-role
  /// member would silently never come up.
  String? deviceId;

  _ScopedTransport(this.inner, this.owner);

  /// Never read. A [LinkManager] is *pumped* — the session loop hands it
  /// events through `onTransportEvent` rather than the manager subscribing —
  /// so this exists only to satisfy the interface, and [GroupLink] does the
  /// pumping. A stream here would be a stream with no listener, which is a
  /// quiet way to lose every event.
  @override
  Stream<BleTransportEvent> get events => const Stream<BleTransportEvent>.empty();

  /// Whether an event from the shared radio belongs to this link.
  ///
  /// Discovery and errors belong to everybody: the first is how a free slot
  /// finds somebody to dial, the second is a fact about the radio rather than
  /// about one link. An event that names no link belongs to whoever is the only
  /// one, which is the pairwise case and the case every existing test is
  /// written against.
  bool wants(BleTransportEvent e) => switch (e) {
        BlePeerDiscovered() || BleTransportError() => true,
        BleConnectionChanged(deviceId: final id) ||
        BlePacketReceived(deviceId: final id) ||
        BleRssiSample(deviceId: final id) =>
          id == null || id == deviceId,
      };

  @override
  Future<BleAvailability> availability() => inner.availability();

  @override
  Future<void> startAdvertising(Uint8List ephemeralId) =>
      owner._acquireAdvertising(ephemeralId);

  @override
  Future<void> stopAdvertising() => owner._releaseAdvertising();

  @override
  Future<void> startScanning() => owner._acquireScanning();

  @override
  Future<void> stopScanning() => owner._releaseScanning();

  @override
  Future<void> connect(String id) {
    deviceId = id;
    return inner.connect(id);
  }

  @override
  Future<void> disconnect({String? deviceId}) {
    final target = deviceId ?? this.deviceId;
    this.deviceId = null;
    // Never a bare disconnect: on this transport that means *every* link, and a
    // slot giving up on its own peer must not drop everybody else's.
    if (target == null) return Future<void>.value();
    return inner.disconnect(deviceId: target);
  }

  @override
  Future<void> send(Uint8List packet, {String? deviceId}) =>
      inner.send(packet, deviceId: deviceId ?? this.deviceId);

  @override
  Future<void> requestRssi({String? deviceId}) =>
      inner.requestRssi(deviceId: deviceId ?? this.deviceId);

  /// Does **not** dispose the shared radio. A slot being torn down is one friend
  /// going away, not the session ending.
  @override
  Future<void> dispose() async {}
}

/// One link slot per friend we can hold at once, and the forwarding that makes a
/// friend of a friend visible.
///
/// ## A slot is not a person
///
/// This is the part that is easy to get wrong, and getting it wrong is silent.
///
/// Outside a group, a phone finds its friend by the ephemeral ID in the
/// advertisement, which is derived from a key exactly two phones hold. Inside a
/// group everybody advertises under the **same** key — they have to, because
/// members can join without ever having paired with each other — so every
/// advertisement authenticates and none of them says who it came from.
///
/// So a slot dials whatever group member it finds, and only afterwards does the
/// peer say who they are, over [ControlFrameType.groupHello]. Until that frame
/// lands the slot is a link with somebody unknown on it, and **nothing arriving
/// on it may be attributed to anybody**. A packet filed under the wrong member
/// is a friend drawn in the wrong place, with nothing on screen to say so.
///
/// [LinkManager.canAdopt] is what stops two slots racing for the same device and
/// leaving a third member unreachable while both hold the same one.
class GroupLink {
  /// How many links to hold at once.
  ///
  /// Six, against a platform ceiling of about seven on Android and no more on
  /// iOS. One under, deliberately: that ceiling is not a documented contract but
  /// an observed limit that varies by chipset and by whatever else on the phone
  /// is using Bluetooth, and a connection that fails because the stack is full
  /// looks exactly like a friend who walked away. Leaving one spare keeps the
  /// failure mode "we chose not to" rather than "the radio refused and we cannot
  /// tell you why".
  ///
  /// A group larger than this is not broken by it — the members past the cap are
  /// reached through the ones inside it, which is what the relay is for.
  static const int maxDirectLinks = 6;

  final BleTransport transport;

  /// The group we are linking into. Read on each tick rather than captured,
  /// because the roster gossips and changes underneath us.
  final Group Function() group;

  /// Our own state, asked for at send time so a delayed packet carries the
  /// freshest estimate rather than the one current when it was queued.
  final PeerState? Function() selfState;

  /// What we currently believe about one member, for forwarding onward.
  ///
  /// Null for a member we cannot place, and null is the right thing to forward
  /// nothing about: relaying a position we do not have would be inventing one.
  final RelayEstimate? Function(MemberId) estimateOf;

  final LinkConfig config;

  GroupLink({
    required this.transport,
    required this.group,
    required this.selfState,
    required this.estimateOf,
    LinkConfig? config,
  })  : config = config ?? const LinkConfig(),
        router = RelayRouter(self: group().self);

  final RelayRouter router;

  final List<_Slot> _slots = [];
  StreamSubscription<BleTransportEvent>? _subscription;

  /// Which member is on which slot, once they have said so.
  final Map<String, MemberId> _identified = {};

  /// Members we are hearing from first-hand right now.
  ///
  /// A slot that is connected but has not been identified counts for nobody —
  /// which is deliberate, and is why this is derived rather than latched.
  Set<MemberId> get directPeers => {
        for (final slot in _slots)
          if (slot.manager.phase == BleLinkPhase.ready)
            ?_identified[slot.scope.deviceId ?? ''],
      };

  /// How many links are open, identified or not.
  int get openLinks =>
      _slots.where((s) => s.manager.phase == BleLinkPhase.ready).length;

  final List<Event> _pending = [];

  List<Event> drainEvents() {
    if (_pending.isEmpty) return const [];
    final out = List<Event>.of(_pending);
    _pending.clear();
    return out;
  }

  Micros _now = 0;

  Future<BleAvailability> start(Micros now) async {
    _now = now;
    _subscription = transport.events.listen(_dispatch);

    // Every slot up front rather than one per member as the roster grows. A
    // slot with nothing to dial costs a scan it would be doing anyway, and
    // spawning them lazily would mean a member who appears while we are busy
    // waits for the next reconcile to be looked for at all.
    final wanted = _wantedSlots();
    for (var i = 0; i < wanted; i++) {
      _slots.add(_spawn());
    }
    for (final slot in _slots) {
      await slot.manager.start(now);
    }
    return transport.availability();
  }

  /// Hands one event from the shared radio to the slot it belongs to.
  ///
  /// ## Why an unclaimed link gets adopted
  ///
  /// The obvious rule — a slot takes the events naming the device it dialled —
  /// covers the central role and misses the other one entirely, and the reason
  /// is a platform asymmetry worth stating plainly.
  ///
  /// On Android a device is its MAC address whichever way the link was made. On
  /// iOS it is not: the same phone is a `CBPeripheral` with one identifier when
  /// you scan it, and a `CBCentral` with a **different** identifier when it
  /// subscribes to you. So a slot that elected peripheral adopted a device id
  /// from the advertisement it saw, and the "ready" that follows names an id it
  /// has never heard of. Filtering on the id alone would drop every event
  /// belonging to the very link that slot owns, and a peripheral-role member
  /// would silently never come up on iOS while working perfectly on Android.
  ///
  /// So a connection event naming a device no slot holds is given to the first
  /// slot that holds none — which is exactly the slot waiting to be dialled.
  /// That is deterministic rather than a guess, and it is why identity is
  /// established afterwards by [ControlFrameType.groupHello] rather than by any
  /// identifier the radio hands out.
  void _dispatch(BleTransportEvent e) {
    for (final slot in _slots) {
      // The manager is the authority on the device it dialled.
      slot.scope.deviceId ??= slot.manager.peerDeviceId;
    }

    final id = _deviceOf(e);
    if (id != null && !_slots.any((s) => s.scope.deviceId == id)) {
      final free = _slots.where((s) => s.scope.deviceId == null).firstOrNull;
      free?.scope.deviceId = id;
    }

    for (final slot in _slots) {
      if (slot.scope.wants(e)) slot.manager.onTransportEvent(e);
      // Re-synced afterwards too: a discovery event is what makes a manager
      // adopt a device in the first place, and the events that follow it must
      // not be filtered out for belonging to a link the scope has not yet
      // noticed it holds.
      slot.scope.deviceId ??= slot.manager.peerDeviceId;
    }
  }

  /// The link an event is about, or null when it is about the radio.
  static String? _deviceOf(BleTransportEvent e) => switch (e) {
        BleConnectionChanged(:final deviceId) ||
        BlePacketReceived(:final deviceId) ||
        BleRssiSample(:final deviceId) =>
          deviceId,
        _ => null,
      };

  /// One slot per member we could hold a link to, capped.
  int _wantedSlots() {
    final others = group().others.length;
    return others < maxDirectLinks ? others : maxDirectLinks;
  }

  /// The heartbeat. Ticks every slot, and sends what each of them owes.
  ///
  /// Driven by the sensor clock like everything else here — no timers, no wall
  /// clock — so a recorded session replays identically.
  Future<void> tick(Micros now) async {
    _now = now;

    // The roster can grow, so the slot pool can. It is never shrunk on a member
    // leaving: dropping a working link to free a slot is a friend blinking off
    // somebody's screen to gamble on a friend who may not be in range at all.
    while (_slots.length < _wantedSlots()) {
      final slot = _spawn();
      _slots.add(slot);
      await slot.manager.start(now);
    }

    for (final slot in _slots) {
      await slot.manager.tick(now);
      _pending.addAll(slot.manager.drainEvents());
      await _maybeAnnounce(slot);
    }

    await _forward();
  }

  _Slot _spawn() {
    final g = group();
    final scope = _ScopedTransport(transport, this);
    final slot = _Slot(scope: scope);
    slot.manager = LinkManager(
      transport: scope,
      // Membership of the group is the whole test an advertisement can pass.
      // Which member it is cannot be known until the link is up — see the class
      // comment.
      isOurPeer: (advertised) => EphemeralId.matches(g.key, advertised),
      canAdopt: (deviceId) => !_isHeldElsewhere(slot, deviceId),
      selfState: selfState,
      ephemeralId: EphemeralId.generate(g.key),
      onControlMessage: (m) => _onControlMessage(slot, m),
      config: config,
    );
    return slot;
  }

  bool _isHeldElsewhere(_Slot me, String deviceId) => _slots.any(
        (s) => !identical(s, me) && s.manager.peerDeviceId == deviceId,
      );

  // --- Saying who we are -----------------------------------------------------

  /// Announces our own member id once per link, as soon as it is ready.
  ///
  /// Unprompted from both ends, like the pairing hello: neither side of a group
  /// link has a reason to be the one who asks.
  Future<void> _maybeAnnounce(_Slot slot) async {
    if (slot.manager.phase != BleLinkPhase.ready) {
      // A dropped link is a link whose next occupant may be somebody else
      // entirely, so the announcement has to happen again and the identity it
      // established has to go.
      if (slot.announced) {
        slot.announced = false;
        _identified.remove(slot.lastDevice);
      }
      slot.lastDevice = null;
      return;
    }

    slot.lastDevice = slot.scope.deviceId;
    if (slot.announced) return;
    slot.announced = true;
    await _send(slot, ControlFrameType.groupHello, group().self.toBytes());
  }

  // --- Forwarding ------------------------------------------------------------

  /// Tells everybody we can reach what we know about everybody else.
  ///
  /// Sent per member rather than as one bundle, because the members move at
  /// different rates and a bundle would be rebuilt whenever its freshest part
  /// changed. Never sent back to the member it is about: a friend does not need
  /// telling where they are, and that is the shortest possible loop.
  Future<void> _forward() async {
    final g = group();
    for (final member in g.others) {
      final estimate = estimateOf(member.id);
      if (estimate == null) continue;

      final frame = RelayFrame.encode(
        groupKey: g.key,
        origin: member.id,
        sequence: estimate.sequence,
        hops: estimate.hops + 1,
        age: estimate.age,
        position: estimate.position,
        sigmaM: estimate.sigmaM,
      );

      for (final slot in _slots) {
        if (slot.manager.phase != BleLinkPhase.ready) continue;
        final who = _identified[slot.scope.deviceId];
        // An unidentified link is not forwarded to. It costs a little
        // freshness for the second or two before the hello lands, and it
        // guarantees we never send a member their own position back.
        if (who == null || who == member.id) continue;
        await _send(slot, ControlFrameType.relayedState, frame);
      }
    }
  }

  Future<void> _send(
    _Slot slot,
    ControlFrameType type,
    Uint8List payload,
  ) async {
    for (final fragment in ControlFrameCodec.encode(
      type,
      payload,
      messageId: _controlMessageId,
    )) {
      await slot.scope.send(fragment);
    }
    _controlMessageId = (_controlMessageId + 1) & 0xFF;
  }

  int _controlMessageId = 0;

  /// A control message off one link, which may be about somebody else entirely.
  void _onControlMessage(_Slot slot, ControlMessage message) {
    switch (message.type) {
      case ControlFrameType.groupHello:
        _onHello(slot, message.payload);
      case ControlFrameType.relayedState:
        _onRelayed(slot, message.payload);
      default:
        // Everything else belongs to the pairwise layer and is not ours to read.
        break;
    }
  }

  void _onHello(_Slot slot, Uint8List payload) {
    // The scope, not the manager: a slot that was dialled rather than dialling
    // has no device of its own from discovery, and on iOS the id it would have
    // had is a different one anyway. See [_dispatch].
    final device = slot.scope.deviceId;
    if (device == null) return;
    if (payload.length != MemberId.byteLength) return;

    final who = MemberId.fromBytes(payload);
    // Somebody claiming to be us is either a stack echoing our own frame back
    // or something worse; either way it is not a friend and adopting it would
    // put our own position on our own screen.
    if (who == group().self) return;

    _identified[device] = who;
  }

  void _onRelayed(_Slot slot, Uint8List payload) {
    final via = _identified[slot.scope.deviceId];
    // A relayed position from a link we cannot name is unusable: the position
    // is expressed in the frame of whoever sent it, and we would not know whose
    // frame that is.
    if (via == null) return;

    final RelayFrameData decoded;
    try {
      decoded = RelayFrame.decode(payload, groupKey: group().key);
    } on Object {
      // Not authenticated by this group's key, or malformed. Dropped in
      // silence: this is the frame a stranger's radio would use to move a dot
      // on somebody's screen, so refusing is the whole point.
      return;
    }

    final fix = RelayedFix(
      origin: decoded.origin,
      sequence: decoded.sequence,
      hops: decoded.hops,
      age: decoded.age,
      position: decoded.position,
      sigmaM: decoded.sigmaM,
    );
    if (!router.accept(fix, directPeers: directPeers)) return;

    _pending.add(RelayedPeerEvent(
      _now,
      peerId: PeerId(decoded.origin.value),
      viaPeerId: PeerId(via.value),
      sequence: decoded.sequence,
      hops: decoded.hops,
      position: decoded.position,
      sigmaM: decoded.sigmaM,
      ageMicros: decoded.age.inMicroseconds,
    ));
  }

  // --- Radio, shared ---------------------------------------------------------
  //
  // Refcounted, because advertising and scanning belong to the radio rather than
  // to any one slot. Without this the second slot to stop scanning would end
  // discovery for every slot still looking.

  int _advertisers = 0;
  int _scanners = 0;

  Future<void> _acquireAdvertising(Uint8List ephemeralId) async {
    _advertisers++;
    if (_advertisers == 1) await transport.startAdvertising(ephemeralId);
  }

  Future<void> _releaseAdvertising() async {
    if (_advertisers == 0) return;
    _advertisers--;
    if (_advertisers == 0) await transport.stopAdvertising();
  }

  Future<void> _acquireScanning() async {
    _scanners++;
    if (_scanners == 1) await transport.startScanning();
  }

  Future<void> _releaseScanning() async {
    if (_scanners == 0) return;
    _scanners--;
    if (_scanners == 0) await transport.stopScanning();
  }

  Future<void> stop(Micros now) async {
    await _subscription?.cancel();
    _subscription = null;
    for (final slot in _slots) {
      await slot.manager.stop(now);
      await slot.scope.dispose();
    }
    _slots.clear();
    _identified.clear();
  }
}

/// What we believe about one member, ready to be forwarded.
typedef RelayEstimate = ({
  Vec2 position,
  double sigmaM,
  int sequence,
  int hops,
  Duration age,
});

/// What [RelayFrame.decode] hands back.
typedef RelayFrameData = ({
  MemberId origin,
  int sequence,
  int hops,
  Duration age,
  Vec2 position,
  double sigmaM,
});

class _Slot {
  final _ScopedTransport scope;
  late final LinkManager manager;

  /// Whether we have told this link who we are.
  bool announced = false;

  /// The device we last announced to, so the identity can be dropped when the
  /// link goes and the slot is reused for somebody else.
  String? lastDevice;

  _Slot({required this.scope});
}
