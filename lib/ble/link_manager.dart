import 'dart:typed_data';

import '../core/events.dart';
import '../core/model.dart';
import '../core/types.dart';
import 'ble_transport.dart';
import 'control_frame.dart';
import 'packet_codec.dart';
import 'rssi_report_frame.dart';

/// Tunables for the link. Separate from [EngineConfig] because none of these
/// affect the estimate — they are radio policy, and changing them must never
/// invalidate a recorded log.
class LinkConfig {
  /// How often to push our state to the peer. 2 Hz is the plan's upper bound:
  /// the estimate does not change meaningfully faster than that, and every
  /// packet costs radio time across a six-hour night.
  final Duration sendInterval;

  /// How often our own GNSS fix is pushed to the peer.
  ///
  /// Slower than [sendInterval] on purpose. A fix changes at 1 Hz at best, and
  /// the receiving end ages what it holds rather than needing it refreshed — so
  /// the only thing a faster rate would buy is a slightly smaller age on the
  /// fix, at the cost of radio time across a six-hour night.
  final Duration gnssBroadcastInterval;

  /// How often to sample RSSI.
  ///
  /// Sets the floor on how fast the pair can be declared together, which is the
  /// only thing this number really controls. `BleRangeEstimator` will not call
  /// itself stable until it holds `minSamples` readings, and
  /// `Engine._applyAutoTogether` will not fire until it does — so the earliest
  /// possible detection is `minSamples * rssiInterval`, whatever the rendezvous
  /// still-duration is set to. At the old two seconds that floor was six, which
  /// silently outranked a five-second still-duration and made the pair stand
  /// around waiting for a reset that was gated on something else entirely.
  ///
  /// Matched to [sendInterval] rather than made faster than it: a reading per
  /// packet is as fine-grained as the link itself, and going below that would
  /// spend radio time resolving a question — "are we touching?" — that does not
  /// move faster than a person can walk.
  final Duration rssiInterval;

  /// Reconnect backoff, doubling from [reconnectBackoffMin] to
  /// [reconnectBackoffMax].
  ///
  /// Capped rather than unbounded: the peer walking out of range and back is
  /// the *expected* case in a venue, not an error, so the retry interval must
  /// never grow to the point where returning to each other takes minutes to
  /// notice.
  final Duration reconnectBackoffMin;
  final Duration reconnectBackoffMax;

  /// How long a connection attempt may hang before it is abandoned. Android in
  /// particular will wait indefinitely on a device that has gone away.
  final Duration connectTimeout;

  /// How often the advertised ephemeral ID is refreshed.
  final Duration idRotation;

  /// How often to re-ask the radio whether it has become usable.
  ///
  /// Only applies while it has reported itself unavailable, so this is not a
  /// background poll — it is the recovery path for a session started with
  /// Bluetooth switched off. Slow enough to cost nothing, fast enough that
  /// turning Bluetooth on feels like it worked.
  final Duration availabilityRecheck;

  const LinkConfig({
    this.sendInterval = const Duration(milliseconds: 500),
    this.gnssBroadcastInterval = const Duration(seconds: 2),
    this.rssiInterval = const Duration(milliseconds: 500),
    this.reconnectBackoffMin = const Duration(seconds: 1),
    this.reconnectBackoffMax = const Duration(seconds: 20),
    this.connectTimeout = const Duration(seconds: 10),
    this.idRotation = const Duration(minutes: 15),
    this.availabilityRecheck = const Duration(seconds: 3),
  });
}

/// Drives the BLE transport and turns what it sees into engine [Event]s.
///
/// ## Why this has no clock
///
/// Every decision here — send now, retry now, give up on this connection
/// attempt — is made in [tick], which is handed the current sensor-clock time
/// by the session loop. The manager never reads a clock of its own and never
/// owns a `Timer`.
///
/// That is not stylistic. It means a recorded log replays identically, and it
/// means the reconnection state machine — the part most likely to be wrong, and
/// the part hardest to reproduce on real hardware in a crowded room — is
/// testable as a pure sequence of timestamps against a fake transport.
///
/// ## Dual role
///
/// Both phones advertise and scan simultaneously, because neither can know
/// which will spot the other first. Once they have seen each other, [_electRole]
/// breaks the tie deterministically so they do not both dial and end up holding
/// two links.
class LinkManager {
  final BleTransport transport;
  final LinkConfig config;

  /// Our current advertised ephemeral ID.
  Uint8List _ephemeralId;

  /// Whether an observed advertisement belongs to our session partner.
  ///
  /// Injected rather than computed here so that the identity scheme — which
  /// needs a keyed hash the pair share — can land without reshaping the state
  /// machine around it.
  final bool Function(Uint8List ephemeralId) isOurPeer;

  /// Whether this manager may adopt [deviceId] as its peer.
  ///
  /// Exists for the group case and is a no-op without one. In a pairwise
  /// session there is one manager and one friend, and the ephemeral ID
  /// identifies them both — [isOurPeer] is the whole test.
  ///
  /// In a group every member advertises under the **same** key, so every
  /// advertisement passes [isOurPeer] and one manager cannot tell Bob's shout
  /// from Carol's. Identity is only knowable after connecting, when the peer
  /// says who they are. So a manager here is a *link slot* rather than a
  /// person, and this is what stops two slots racing for the same device and
  /// leaving a third member unreachable while both hold the same one.
  ///
  /// Null means "adopt anything", which is the pairwise behaviour and the
  /// default.
  final bool Function(String deviceId)? canAdopt;

  /// Our latest state, asked for at send time rather than pushed in, so a
  /// dropped or delayed packet always carries the freshest estimate rather than
  /// whatever was current when it was queued.
  final PeerState? Function() selfState;

  /// Called when a control message arrives fully reassembled.
  ///
  /// Optional because the link is complete without it: control frames carry the
  /// UWB handshake, and a pair with no UWB between them never exchanges one.
  final void Function(ControlMessage message)? onControlMessage;

  LinkManager({
    required this.transport,
    required this.isOurPeer,
    this.canAdopt,
    required this.selfState,
    required Uint8List ephemeralId,
    this.onControlMessage,
    this.config = const LinkConfig(),
  }) : _ephemeralId = ephemeralId;

  final ControlFrameReassembler _reassembler = ControlFrameReassembler();

  /// Wraps at 256. Only one control message is ever in flight, so the id exists
  /// to separate consecutive messages, not to count them.
  int _controlMessageId = 0;

  BleLinkPhase _phase = BleLinkPhase.idle;
  LinkState _reportedState = LinkState.idle;
  BleRole? _role;
  String? _peerDeviceId;

  Micros? _lastSend;
  Micros? _lastRssi;
  Micros? _connectStartedAt;
  Micros? _retryAt;
  Micros? _lastIdRotation;

  /// True while the radio reported itself unusable, so [tick] keeps re-asking.
  bool _radioUnavailable = false;
  Micros? _lastAvailabilityCheck;
  Duration _backoff = Duration.zero;

  int _sequence = 0;
  int _packetsSent = 0;
  int _packetsReceived = 0;
  int _packetsRejected = 0;
  int _reconnects = 0;

  BleLinkPhase get phase => _phase;
  BleRole? get role => _role;

  /// The device on the other end, once one has been adopted.
  ///
  /// Exposed so a group can bind a link to the member who turns out to be on
  /// it, which cannot be known before connecting. See [canAdopt].
  String? get peerDeviceId => _peerDeviceId;
  int get packetsSent => _packetsSent;
  int get packetsReceived => _packetsReceived;

  /// Packets that arrived but failed to decode. A non-zero count with a healthy
  /// link means a version mismatch or a truncating MTU — both invisible
  /// otherwise, because the symptom is simply that the peer never seems to move.
  int get packetsRejected => _packetsRejected;

  int get reconnects => _reconnects;

  /// The most recent availability reading, including the ones taken by the
  /// periodic recheck rather than by [start].
  ///
  /// Without this the UI could only ever show the reading from session start:
  /// [_maybeRecheckAvailability] discarded what [start] returned, so a radio
  /// that became available later stayed labelled unavailable on screen even
  /// though the link itself had come up.
  BleAvailability? get lastAvailability => _lastAvailability;
  BleAvailability? _lastAvailability;

  /// Engine events produced by the link, in the order they occurred.
  ///
  /// Drained by the session loop and fed to the engine alongside sensor events,
  /// so they are recorded into the `.olog` and replay identically.
  final List<Event> _pending = [];

  List<Event> drainEvents() {
    if (_pending.isEmpty) return const [];
    final out = List<Event>.of(_pending);
    _pending.clear();
    return out;
  }

  /// Starts dual-role discovery. Returns the availability so the caller can tell
  /// the user *why* nothing is happening when it cannot.
  Future<BleAvailability> start(Micros now) async {
    final availability = await transport.availability();
    _lastAvailabilityCheck = now;
    _lastAvailability = availability;
    if (!availability.ready) {
      // Not fatal and not final: [tick] keeps asking, so a radio switched on
      // later still joins the session.
      _radioUnavailable = true;
      _setState(now, LinkState.idle);
      return availability;
    }

    _radioUnavailable = false;
    _lastIdRotation = now;
    _canAdvertise = availability.canAdvertise;
    if (availability.canAdvertise) {
      await transport.startAdvertising(_ephemeralId);
    }
    await transport.startScanning();
    _phase = BleLinkPhase.scanning;
    _setState(now, LinkState.scanning);
    return availability;
  }

  /// Re-checks a radio that was unavailable when the session began.
  ///
  /// Availability used to be sampled exactly once, in [start]. A user who
  /// started the session with Bluetooth off and switched it on a minute later
  /// stayed dark for the rest of the night, with no way back short of restarting
  /// the session and losing the recording. iOS surfaces the state change as a
  /// transport event; Android does not, so it is polled here.
  Future<void> _maybeRecheckAvailability(Micros now) async {
    if (!_radioUnavailable) return;
    final last = _lastAvailabilityCheck;
    if (last != null && now - last < config.availabilityRecheck.inMicroseconds) {
      return;
    }
    await start(now);
  }

  /// Feeds one native event through the state machine.
  void onTransportEvent(BleTransportEvent event) {
    switch (event) {
      case BlePeerDiscovered():
        _onDiscovered(event);
      case BleConnectionChanged():
        _onConnectionChanged(event);
      case BlePacketReceived():
        _onPacket(event);
      case BleRssiSample():
        // Recorded as a link event so the rendezvous gate can replay exactly.
        _pending.add(LinkEvent(event.t, state: _reportedState, rssi: event.rssi));
        // Only we can measure this, so the peer is relying on us to pass it on.
        // See [ControlFrameType.rssiReport]. Latched rather than sent from here
        // because this path is synchronous and sending is not; [tick] posts it.
        if (_role == BleRole.central) _rssiToRelay = event.rssi;
      case BleTransportError():
        _onError(event);
    }
  }

  /// The heartbeat. Sends, samples RSSI, times out stalled connections and
  /// fires reconnects — all relative to [now], never to a wall clock.
  Future<void> tick(Micros now) async {
    if (_radioUnavailable) {
      await _maybeRecheckAvailability(now);
      return;
    }
    await _maybeRotateId(now);

    if (_phase == BleLinkPhase.connecting) {
      final started = _connectStartedAt;
      if (started != null && now - started > config.connectTimeout.inMicroseconds) {
        // Abandon rather than wait: Android will hang on a device that has
        // walked away, and while it hangs we are not scanning for the one that
        // came back.
        await _abandonConnection(now);
      }
      return;
    }

    if (_phase == BleLinkPhase.ready) {
      await _maybeSend(now);
      await _maybeSampleRssi(now);
      // After the request, so a reading that landed since the last tick goes
      // out on this one rather than waiting for the next.
      await _maybeRelayRssi();
      return;
    }

    final retryAt = _retryAt;
    if (retryAt != null && now >= retryAt) {
      _retryAt = null;
      await _reconnect(now);
    }
  }

  // --- Transport event handling ---------------------------------------------

  void _onDiscovered(BlePeerDiscovered e) {
    if (!isOurPeer(e.ephemeralId)) return;

    // Some Android stacks report this device's *own* advertisement back to its
    // own scan. It authenticates perfectly — same session key — so `isOurPeer`
    // waves it through, and because the IDs are then byte-identical the role
    // election returns `peripheral` for both sides of a comparison with itself.
    // The device settles into waiting to be dialled by itself and never
    // connects to the real peer. Observed on an A55, not theorised.
    if (_compare(e.ephemeralId, _ephemeralId) == 0) return;

    if (_phase == BleLinkPhase.ready || _phase == BleLinkPhase.connecting) return;

    // Another slot may already be holding this device. Checked before the role
    // election rather than after, because electing a role commits this manager
    // to a peer it may not be allowed to have.
    if (canAdopt != null && !canAdopt!(e.deviceId)) return;

    _peerDeviceId = e.deviceId;

    if (_electRole(e.ephemeralId) == BleRole.peripheral) {
      // They will dial us. Keep advertising and simply wait — dialling back
      // would race and leave two half-open links.
      _role = BleRole.peripheral;
      return;
    }

    _role = BleRole.central;
    _connect(e.t, e.deviceId);
  }

  void _onConnectionChanged(BleConnectionChanged e) {
    _phase = e.phase;
    if (e.role != null) _role = e.role;

    switch (e.phase) {
      case BleLinkPhase.ready:
        _connectStartedAt = null;
        _backoff = Duration.zero;
        _retryAt = null;
        // Force the first packet out immediately rather than waiting out a
        // send interval — the user is most likely staring at the screen right
        // at the moment the link comes up.
        _lastSend = null;
        _lastRssi = null;
        _setState(e.t, LinkState.connected);

      case BleLinkPhase.connecting:
        _connectStartedAt = e.t;
        _setState(e.t, LinkState.connecting);

      case BleLinkPhase.disconnected:
        _connectStartedAt = null;
        _reconnects++;
        // A handshake half-received before the drop must not complete against
        // fragments from the connection after it: the discovery token in the
        // first half belongs to a session the peer has already torn down.
        _reassembler.reset();
        // A reading measured on the connection that just dropped describes a
        // channel that no longer exists. Relaying it after the reconnect would
        // hand the peer a strong sample from a moment the pair may since have
        // walked apart in — and a strong sample is precisely what triggers a
        // rendezvous reset.
        _rssiToRelay = null;
        _scheduleRetry(e.t);
        _setState(e.t, LinkState.disconnected);

      case BleLinkPhase.scanning || BleLinkPhase.advertising:
        _setState(e.t, LinkState.scanning);

      case BleLinkPhase.idle:
        _setState(e.t, LinkState.idle);
    }
  }

  void _onPacket(BlePacketReceived e) {
    _packetsReceived++;

    // Routed on the control bit before either decode is attempted. See
    // [StatePacket.decode]: a handshake fragment whose type happens to equal the
    // layout version passes the version check and decodes into a plausible,
    // entirely fictional peer position.
    if (ControlFrameCodec.isControlFrame(e.data)) {
      final message = _reassembler.add(e.data);
      if (message == null) return;
      // Handled here rather than passed up, because it is not a message about
      // the session at all — it is this layer patching a hole in its own
      // transport, and the layers above should go on seeing signal strength
      // arrive exactly as they do on the phone that can measure it.
      if (message.type == ControlFrameType.rssiReport) {
        _onRelayedRssi(e.t, message.payload);
        return;
      }
      onControlMessage?.call(message);
      return;
    }

    try {
      final state = StatePacket.decode(e.data);
      _pending.add(PeerPacketEvent(e.t, state: state));
    } on PacketFormatException {
      // Dropped deliberately and counted. A packet we cannot decode is a packet
      // whose position field we must not guess at.
      _packetsRejected++;
    }
  }

  /// Sends a control message to the peer, fragmenting it to fit the MTU floor.
  ///
  /// Fire and forget, like [_maybeSend]: control frames are BLE notifications
  /// and are not acknowledged at this layer. The caller re-sends if the answer
  /// it is waiting for does not arrive — which for the UWB handshake is the
  /// coordinator's retry, not a queue here.
  ///
  /// Does nothing unless the link is ready. Queueing instead would mean a
  /// handshake built against one connection arriving on the next, carrying a
  /// discovery token the peer has already discarded.
  Future<void> sendControl(ControlFrameType type, Uint8List payload) async {
    if (_phase != BleLinkPhase.ready) return;

    _controlMessageId = (_controlMessageId + 1) & 0xFF;
    final frames = ControlFrameCodec.encode(
      type,
      payload,
      messageId: _controlMessageId,
    );
    for (final frame in frames) {
      await transport.send(frame);
    }
  }

  void _onError(BleTransportError e) {
    if (e.fatal) {
      _phase = BleLinkPhase.idle;
      _setState(e.t, LinkState.idle);
      return;
    }
    if (_phase != BleLinkPhase.ready) _scheduleRetry(e.t);
  }

  // --- Policy ----------------------------------------------------------------

  /// Deterministic, symmetric role assignment.
  ///
  /// Both phones run this with the same two IDs and must reach opposite
  /// answers, so the comparison has to be a total order on the pair. Whoever
  /// advertises the larger ID dials; the other waits.
  ///
  /// If we cannot advertise at all we must be central regardless — otherwise
  /// two devices both waiting to be dialled never connect.
  BleRole _electRole(Uint8List peerId) {
    if (!_canAdvertise) return BleRole.central;
    return _compare(_ephemeralId, peerId) > 0 ? BleRole.central : BleRole.peripheral;
  }

  bool _canAdvertise = true;

  static int _compare(Uint8List a, Uint8List b) {
    final shared = a.length < b.length ? a.length : b.length;
    for (var i = 0; i < shared; i++) {
      if (a[i] != b[i]) return a[i] - b[i];
    }
    return a.length - b.length;
  }

  Future<void> _maybeSend(Micros now) async {
    final last = _lastSend;
    if (last != null && now - last < config.sendInterval.inMicroseconds) return;

    final state = selfState();
    if (state == null) return;

    _lastSend = now;
    final packet = StatePacket.encode(
      _withSequence(state, _sequence++ & 0xFF),
    );
    await transport.send(packet);
    _packetsSent++;
  }

  Future<void> _maybeSampleRssi(Micros now) async {
    final last = _lastRssi;
    if (last != null && now - last < config.rssiInterval.inMicroseconds) return;
    _lastRssi = now;
    await transport.requestRssi();
  }

  /// The last reading the central measured but has not yet passed on, or null
  /// when there is nothing new to send. See [ControlFrameType.rssiReport].
  int? _rssiToRelay;

  /// Hands our measured signal strength to the peer, which cannot measure it.
  ///
  /// Sends each reading at most once — the latch is cleared here, not on a
  /// timer — so the peer's sample rate matches ours rather than the tick rate,
  /// and a link that stops producing readings stops producing relays instead of
  /// repeating a stale one as though it were fresh.
  ///
  /// Fire and forget, like every other control frame. A dropped relay costs the
  /// peer one sample out of the several its stability window needs, which the
  /// next one replaces.
  Future<void> _maybeRelayRssi() async {
    final rssi = _rssiToRelay;
    if (rssi == null) return;
    _rssiToRelay = null;
    await sendControl(ControlFrameType.rssiReport, RssiReportFrame.encode(rssi));
  }

  /// Takes the central's reading as our own.
  ///
  /// Guarded on the role so the two phones cannot relay to each other: a
  /// central that accepted these would feed its own measurement back through
  /// the peer and count it twice, and the stability window would then be
  /// looking at two views of one sample and calling the agreement evidence.
  ///
  /// A frame that will not decode is dropped rather than guessed at. A
  /// fabricated strong reading here is not cosmetic — it is what makes two
  /// phones across a venue decide they have met and zero the estimate that was
  /// correctly telling them otherwise.
  void _onRelayedRssi(Micros t, Uint8List payload) {
    if (_role == BleRole.central) return;
    try {
      final rssi = RssiReportFrame.decode(payload);
      _rssiRelaysReceived++;
      _pending.add(LinkEvent(t, state: _reportedState, rssi: rssi));
    } on PacketFormatException {
      _packetsRejected++;
    }
  }

  /// How many relayed readings this phone has accepted. Zero on the central,
  /// and zero on a peripheral whose peer is running a build without the frame —
  /// which is the tell for the failure this was written to fix.
  int get rssiRelaysReceived => _rssiRelaysReceived;
  int _rssiRelaysReceived = 0;

  Future<void> _maybeRotateId(Micros now) async {
    final last = _lastIdRotation;
    if (last == null) return;
    if (now - last < config.idRotation.inMicroseconds) return;
    _lastIdRotation = now;
    _ephemeralId = nextEphemeralId(now);
    if (_canAdvertise && _phase != BleLinkPhase.ready) {
      // Only while not connected. Restarting the advertisement drops the GATT
      // link on some Android stacks, and an established link has no need of the
      // advertisement anyway.
      await transport.stopAdvertising();
      await transport.startAdvertising(_ephemeralId);
    }
  }

  /// Supplies the next rotating ID. Overridden by the session once the keyed
  /// derivation exists; by default the ID simply does not rotate.
  Uint8List Function(Micros now) nextEphemeralId = (_) => Uint8List(0);

  void _connect(Micros t, String deviceId) {
    _phase = BleLinkPhase.connecting;
    _connectStartedAt = t;
    _setState(t, LinkState.connecting);
    transport.connect(deviceId);
  }

  Future<void> _reconnect(Micros now) async {
    final deviceId = _peerDeviceId;
    if (deviceId == null || _role != BleRole.central) {
      // Nothing to dial, or it is their turn to dial us. Go back to looking.
      _phase = BleLinkPhase.scanning;
      _setState(now, LinkState.scanning);
      await transport.startScanning();
      return;
    }
    _connect(now, deviceId);
  }

  Future<void> _abandonConnection(Micros now) async {
    await transport.disconnect();
    _connectStartedAt = null;
    _scheduleRetry(now);
    _phase = BleLinkPhase.disconnected;
    _setState(now, LinkState.disconnected);
  }

  void _scheduleRetry(Micros now) {
    _backoff = _backoff == Duration.zero
        ? config.reconnectBackoffMin
        : Duration(
            microseconds: (_backoff.inMicroseconds * 2)
                .clamp(0, config.reconnectBackoffMax.inMicroseconds),
          );
    _retryAt = now + _backoff.inMicroseconds;
  }

  /// Emits a [LinkEvent] only on an actual transition, so the log is not filled
  /// with restatements of a link that has not changed.
  void _setState(Micros t, LinkState state) {
    if (_reportedState == state) return;
    _reportedState = state;
    _pending.add(LinkEvent(t, state: state));
  }

  static PeerState _withSequence(PeerState s, int sequence) => PeerState(
        sequence: sequence,
        peerTime: s.peerTime,
        position: s.position,
        positionSigma: s.positionSigma,
        heading: s.heading,
        headingSigma: s.headingSigma,
        pressurePa: s.pressurePa,
        stepCount: s.stepCount,
        motionState: s.motionState,
        capabilities: s.capabilities,
        batteryFraction: s.batteryFraction,
      );

  Future<void> stop(Micros now) async {
    await transport.stopScanning();
    await transport.stopAdvertising();
    await transport.disconnect();
    _phase = BleLinkPhase.idle;
    _setState(now, LinkState.idle);
  }
}
