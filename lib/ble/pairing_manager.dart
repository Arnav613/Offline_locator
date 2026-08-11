import 'dart:async';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../core/types.dart';
import 'ble_transport.dart';
import 'control_frame.dart';
import 'discovery_payload.dart';
import 'packet_codec.dart';
import 'pair_handshake.dart';

/// Where a pairing attempt has got to.
enum PairingPhase {
  /// Nothing running. The transport is not held.
  idle,

  /// Advertising a name and listening for others doing the same.
  discovering,

  /// A phone has been chosen and the radio is opening a link to it.
  connecting,

  /// Connected, public keys in flight.
  exchanging,

  /// Both keys are in, a code is on screen, and the humans have to agree.
  confirming,

  /// Both sides confirmed. [PairingManager.result] holds the key.
  paired,

  /// Gave up. [PairingManager.failure] says why, in words for a user.
  failed,
}

/// A phone currently advertising itself as available to pair.
class DiscoveredPhone {
  /// Platform handle to connect to. Not stable across reboots and never an
  /// identity — see [BlePeerDiscovered.deviceId].
  final String deviceId;

  /// What it is calling itself, possibly truncated by the advertisement's
  /// budget and possibly empty. See [DiscoveryPayload].
  final String name;

  /// Most recent signal strength, dBm. Drives the ordering.
  final int rssi;

  /// When it was last heard from, on the sensor clock.
  final Micros lastSeen;

  const DiscoveredPhone({
    required this.deviceId,
    required this.name,
    required this.rssi,
    required this.lastSeen,
  });

  DiscoveredPhone seenAgain({required int rssi, required Micros t, String? name}) =>
      DiscoveredPhone(
        deviceId: deviceId,
        // A later advertisement with an empty name does not erase a name
        // already heard: the two encodings differ across platforms and a single
        // malformed sighting should not blank a row the user is reading.
        name: (name == null || name.isEmpty) ? this.name : name,
        rssi: rssi,
        lastSeen: t,
      );
}

/// Discovers nearby phones and runs the key agreement with the one chosen.
///
/// ## Why this is not part of `LinkManager`
///
/// `LinkManager` cannot do this, structurally. Its entire notion of "is this my
/// peer" is the injected `isOurPeer` predicate, which authenticates an
/// advertisement against the shared key — and pairing is the process of not
/// having one yet. The two also want opposite things from a scan: the link
/// wants exactly one device and ignores the room, while this wants the room and
/// has no idea which device matters until a human points at one.
///
/// So they take turns rather than coexist. This one owns the transport from
/// [start] until [dispose], hands back a [SessionKey], and `LiveSession` builds
/// a `LinkManager` with it afterwards exactly as it does after a scanned QR
/// code.
///
/// ## The same discipline as the link
///
/// No clock and no `Timer` — everything happens in [tick], driven by the
/// screen. Timeouts are therefore expressed against the caller's clock and are
/// as testable as everything else here.
class PairingManager {
  final BleTransport transport;

  /// What to advertise as. Truncated into the advertisement by
  /// [DiscoveryPayload]; the full string travels later over the link.
  final String userName;

  /// How long to wait for a connection before giving up on a chosen phone.
  ///
  /// Matches `LinkConfig.connectTimeout` and exists for the same reason:
  /// Android will hang indefinitely on a device that has walked away.
  final Duration connectTimeout;

  /// How long to wait for the peer's public key once connected.
  final Duration exchangeTimeout;

  /// How long a sighting stands before the row is dropped from the list.
  ///
  /// Long enough to survive a few missed advertising intervals, short enough
  /// that a phone carried out of the room does not stay tappable — tapping a
  /// row that is no longer there produces a connect timeout, which reads as the
  /// app being broken rather than as the friend having left.
  final Duration sightingValidity;

  PairingManager({
    required this.transport,
    required this.userName,
    this.connectTimeout = const Duration(seconds: 10),
    this.exchangeTimeout = const Duration(seconds: 10),
    this.sightingValidity = const Duration(seconds: 8),
  });

  StreamSubscription<BleTransportEvent>? _events;
  final ControlFrameReassembler _reassembler = ControlFrameReassembler();

  PairingPhase _phase = PairingPhase.idle;
  String? _failure;
  PairResult? _result;

  SimpleKeyPair? _keyPair;
  String? _chosenName;

  bool _confirmedHere = false;
  bool _confirmedThere = false;

  Micros? _connectStarted;
  Micros? _exchangeStarted;
  Micros _now = 0;

  int _controlMessageId = 0;

  final Map<String, DiscoveredPhone> _seen = {};

  /// Distinguishes our own advertisement from an identical-looking one
  /// belonging to somebody who happens to share a name. See
  /// [DiscoveryPayload.tokenBytes].
  final Uint8List _selfToken = DiscoveryPayload.newToken();

  PairingPhase get phase => _phase;

  /// Why the attempt failed, phrased for a user rather than a log.
  String? get failure => _failure;

  /// The agreed key and the code, once [phase] is [PairingPhase.paired].
  PairResult? get result => _result;

  /// The code both users are being asked to compare, or null before there is
  /// one.
  String? get code => _result?.code;

  /// The name the chosen phone advertised, for the confirmation screen.
  String? get chosenName => _chosenName;

  /// Everything currently visible, closest first.
  ///
  /// Sorted by signal strength rather than by name or by first-seen. In a room
  /// with three people pairing, the one you are standing next to is the one you
  /// mean, and RSSI is the only thing here that knows that. It is a poor
  /// distance and an excellent *ordering*, which is all this asks of it.
  List<DiscoveredPhone> get nearby {
    final live = _seen.values
        .where((p) => _now - p.lastSeen <= sightingValidity.inMicroseconds)
        .toList();
    live.sort((a, b) => b.rssi.compareTo(a.rssi));
    return live;
  }

  /// Something changed that a screen would want to redraw for.
  void Function()? onChanged;

  /// Begins advertising and scanning.
  Future<void> start() async {
    if (_phase != PairingPhase.idle) return;

    final availability = await transport.availability();
    if (!availability.ready) {
      _fail('Bluetooth is not available. Check it is switched on.');
      return;
    }

    _events ??= transport.events.listen(_onEvent);
    _phase = PairingPhase.discovering;
    _notify();

    // Advertising is what makes *this* phone findable, and it is not optional
    // even though the user is looking at a list: pairing is symmetric, and a
    // pair where both are only scanning would sit staring at two empty screens.
    // A device that cannot advertise still works — it has to be the one that
    // taps — which is why this is not treated as a failure.
    if (availability.canAdvertise) {
      await transport.startAdvertising(_advertisement());
    }
    await transport.startScanning();
  }

  /// Commits to one of the phones in [nearby] and begins the handshake.
  Future<void> choose(String deviceId) async {
    if (_phase != PairingPhase.discovering) return;

    _chosenName = _seen[deviceId]?.name;
    _phase = PairingPhase.connecting;
    _connectStarted = _now;
    _notify();

    // Both stopped before connecting. Scanning slows the connection measurably,
    // and continuing to advertise would invite a third phone to connect to us
    // in the middle of agreeing a key with this one.
    await transport.stopScanning();
    await transport.stopAdvertising();
    await transport.connect(deviceId);
  }

  /// The local user has said the two codes match.
  ///
  /// Does not complete the pairing on its own — [PairingPhase.paired] needs the
  /// peer to have said the same. A one-sided confirmation would let the phone
  /// nobody looked at adopt a key agreed with an impostor, which is precisely
  /// what the code is for.
  Future<void> confirm() async {
    if (_phase != PairingPhase.confirming || _confirmedHere) return;
    _confirmedHere = true;
    _notify();
    await _send(ControlFrameType.pairConfirm, Uint8List(0));
    _maybeComplete();
  }

  /// The local user has said the codes differ, or backed out.
  ///
  /// Fails loudly rather than returning to the list. Two codes that disagree
  /// mean either a bug or somebody in the middle, and neither is a good reason
  /// to quietly offer another go at the same screen.
  Future<void> reject() async {
    if (_phase == PairingPhase.idle) return;
    _fail(
      'Those codes did not match. Nothing has been paired — try again, and if '
      'it happens twice, do it somewhere else.',
    );
    await transport.disconnect();
  }

  /// Abandons the attempt without treating it as a failure.
  Future<void> cancel() async {
    if (_phase == PairingPhase.idle) return;
    _phase = PairingPhase.idle;
    _reset();
    _notify();
    await _stopRadio();
  }

  /// The heartbeat. Timeouts live here so nothing in this class owns a clock.
  void tick(Micros now) {
    _now = now;

    switch (_phase) {
      case PairingPhase.discovering:
        // Rows expiring is a visible change even though nothing arrived.
        _notify();
      case PairingPhase.connecting:
        final started = _connectStarted;
        if (started != null &&
            now - started > connectTimeout.inMicroseconds) {
          _fail('Could not reach that phone. It may have moved out of range.');
          unawaited(transport.disconnect());
        }
      case PairingPhase.exchanging:
        final started = _exchangeStarted;
        if (started != null &&
            now - started > exchangeTimeout.inMicroseconds) {
          _fail('That phone connected but did not answer. Try again.');
          unawaited(transport.disconnect());
        }
      case _:
        break;
    }
  }

  Future<void> dispose() async {
    await _events?.cancel();
    _events = null;
    await _stopRadio();
    _phase = PairingPhase.idle;
    _reset();
  }

  // --- Events ---------------------------------------------------------------

  void _onEvent(BleTransportEvent event) {
    switch (event) {
      case BlePeerDiscovered():
        _onDiscovered(event);
      case BleConnectionChanged():
        _onConnectionChanged(event);
      case BlePacketReceived():
        _onPacket(event.data);
      case BleTransportError():
        if (event.fatal) _fail('The radio stopped: ${event.message}');
      case _:
        break;
    }
  }

  void _onDiscovered(BlePeerDiscovered e) {
    if (_phase != PairingPhase.discovering) return;

    // Every device in the room arrives here, including paired phones running
    // their rotating tag and this phone's own advertisement bounced back by
    // some Android scanners. `decode` returning null is the ordinary case.
    final payload = DiscoveryPayload.decode(e.ephemeralId);
    if (payload == null) return;

    // Our own advertisement, reflected. Observed on Android, and the same guard
    // `LinkManager` carries for the same reason — without it the user is
    // offered themselves as a person to pair with. Matched on the random token
    // rather than on the whole payload, so two friends who share a name do not
    // become invisible to each other.
    if (payload.isFrom(_selfToken)) return;

    final existing = _seen[e.deviceId];
    _seen[e.deviceId] = existing == null
        ? DiscoveredPhone(
            deviceId: e.deviceId,
            name: payload.name,
            rssi: e.rssi,
            lastSeen: e.t,
          )
        : existing.seenAgain(rssi: e.rssi, t: e.t, name: payload.name);
    _notify();
  }

  Uint8List _advertisement() =>
      DiscoveryPayload(token: _selfToken, name: userName).encode();

  void _onConnectionChanged(BleConnectionChanged e) {
    if (e.phase == BleLinkPhase.ready) {
      if (_phase != PairingPhase.connecting &&
          _phase != PairingPhase.discovering) {
        return;
      }
      // Reached here as the *peripheral* when the phase was still discovering:
      // the other person tapped first. Symmetric by design — whoever tapped is
      // the central, and the key agreement does not care.
      //
      // The radio still has to be quietened either way. The phone that tapped
      // did it in `choose`; this one never did, and leaving it advertising
      // invites a third phone to connect in the middle of a key agreement.
      if (_phase == PairingPhase.discovering) {
        unawaited(transport.stopScanning());
        unawaited(transport.stopAdvertising());
      }
      _phase = PairingPhase.exchanging;
      _exchangeStarted = _now;
      _notify();
      unawaited(_sendHello());
      return;
    }

    if (e.phase == BleLinkPhase.idle || e.phase == BleLinkPhase.disconnected) {
      // A drop after both sides confirmed is not a failure — it is the link
      // going down a moment after the pairing was already agreed, and the key
      // is good.
      if (_phase == PairingPhase.paired || _phase == PairingPhase.idle) return;
      if (_phase == PairingPhase.discovering) return;
      _fail('That phone disconnected before the pairing finished.');
    }
  }

  Future<void> _sendHello() async {
    final pair = _keyPair ??= await PairHandshake.generateKeyPair();
    await _send(
      ControlFrameType.pairHello,
      await PairHandshake.publicKeyBytes(pair),
    );
  }

  void _onPacket(Uint8List packet) {
    if (!ControlFrameCodec.isControlFrame(packet)) return;

    final ControlMessage? message;
    try {
      message = _reassembler.add(packet);
    } on PacketFormatException {
      return;
    }
    if (message == null) return;

    switch (message.type) {
      case ControlFrameType.pairHello:
        unawaited(_onHello(message.payload));
      case ControlFrameType.pairConfirm:
        _confirmedThere = true;
        _maybeComplete();
      case _:
        // Anything else on a pairing connection is a peer that thinks it is
        // already paired with us. Ignored rather than treated as an error.
        break;
    }
  }

  Future<void> _onHello(Uint8List theirPublicKey) async {
    if (_phase != PairingPhase.exchanging) return;

    final pair = _keyPair;
    if (pair == null) return;

    try {
      _result = await PairHandshake.derive(
        ours: pair,
        theirPublicKey: theirPublicKey,
      );
    } on PacketFormatException catch (e) {
      // Covers both a truncated key and the all-zero one, and the second is an
      // attack rather than a glitch — so this says so plainly instead of
      // offering a retry that would walk into it again.
      _fail('That phone sent something this app cannot pair with ($e).');
      unawaited(transport.disconnect());
      return;
    }

    _phase = PairingPhase.confirming;
    _notify();
  }

  void _maybeComplete() {
    if (_phase != PairingPhase.confirming) return;
    if (!_confirmedHere || !_confirmedThere) return;
    _phase = PairingPhase.paired;
    _notify();
  }

  // --- Plumbing -------------------------------------------------------------

  Future<void> _send(ControlFrameType type, Uint8List payload) async {
    _controlMessageId = (_controlMessageId + 1) & 0xFF;
    final frames = ControlFrameCodec.encode(
      type,
      payload,
      messageId: _controlMessageId,
    );
    try {
      for (final frame in frames) {
        await transport.send(frame);
      }
    } catch (_) {
      // A refused frame during pairing is fatal to *this attempt* and to
      // nothing else: there is no state worth keeping and the user is looking
      // at the screen, so failing is better than a silent stall.
      _fail('The connection dropped mid-handshake. Try again.');
    }
  }

  Future<void> _stopRadio() async {
    try {
      await transport.stopScanning();
      await transport.stopAdvertising();
      await transport.disconnect();
    } catch (_) {
      // Tearing down is best-effort. A transport that refuses to stop is not
      // something the pairing screen can do anything about.
    }
  }

  void _fail(String reason) {
    if (_phase == PairingPhase.failed) return;
    _phase = PairingPhase.failed;
    _failure = reason;
    _notify();
  }

  void _reset() {
    _seen.clear();
    _reassembler.reset();
    _keyPair = null;
    _result = null;
    _failure = null;
    _chosenName = null;
    _confirmedHere = false;
    _confirmedThere = false;
    _connectStarted = null;
    _exchangeStarted = null;
  }

  void _notify() => onChanged?.call();
}
