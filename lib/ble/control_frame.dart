/// Out-of-band control messages carried on the same BLE characteristic as the
/// state packet.
///
/// ## Why this exists
///
/// UWB ranging cannot bootstrap itself. Before any radio energy is spent, the
/// two devices must agree on session parameters that neither can guess:
///
///   * **Android** — the controller picks a session id, a complex channel
///     (channel + preamble index) and a session key, and both sides must know
///     each other's `UwbAddress`.
///   * **iOS** — each side creates an `NISession`, and must hand the peer its
///     `NIDiscoveryToken` before `NINearbyPeerConfiguration` can be built.
///
/// Every one of those is an opaque platform blob, and the only channel the pair
/// already share is the BLE link. So the link has to carry two kinds of traffic,
/// and the receiver has to be able to tell them apart with certainty.
///
/// ## How they are told apart, and why it is a hazard
///
/// [StatePacket] spends the low nibble of byte 0 on its layout version and bit
/// 0x10 on the barometer flag, leaving 0x20, 0x40 and 0x80 free. Bit **0x80**
/// marks a control frame.
///
/// That choice is load-bearing and easy to get wrong. A control frame of type 1
/// has a header byte of 0x81, whose low nibble is `1` — exactly the value
/// `StatePacket.decode` accepts as its version. Routed carelessly, a handshake
/// fragment decodes into a perfectly plausible peer position, and the user walks
/// in that direction. `StatePacket.decode` therefore rejects the control bit
/// explicitly rather than relying on the version nibble to catch it, and
/// `LinkManager` routes on [isControlFrame] *before* attempting either decode.
///
/// ## Fragmentation
///
/// The default BLE MTU of 23 bytes leaves a 20-byte payload, and the link is
/// built to work before MTU negotiation completes — the state packet is 16 bytes
/// precisely so it always fits. An archived `NIDiscoveryToken` is roughly 100
/// bytes and cannot. So control frames fragment.
///
/// Three header bytes leave 17 payload bytes per fragment at the MTU floor, and
/// the 4-bit index gives 16 fragments: **272 bytes** per message. Comfortably
/// over the largest handshake either platform produces, and small enough that a
/// malformed count cannot make the reassembler allocate anything alarming.
library;

import 'dart:typed_data';

/// What a control frame carries.
///
/// Zero is deliberately not a valid type: a run of zero bytes from a truncating
/// or misbehaving stack would otherwise reassemble into a well-formed message of
/// whatever type happened to sit at 0.
enum ControlFrameType {
  uwbHandshake(1),

  /// "Align now" — the peer should adopt its current facing as local north.
  ///
  /// Carries no payload: the message *is* the instant. Sending a timestamp
  /// would be worse than useless, because the two phones share no clock base —
  /// each stamps events with its own monotonic uptime.
  ///
  /// Latency therefore sets the accuracy of the shared frame. At BLE
  /// notification speed that is single-digit milliseconds, over which two phones
  /// held still by hand move immeasurably; it is the humans' aim, not the link,
  /// that dominates the error budget here.
  align(2),

  /// One GNSS fix, in absolute coordinates. See [GnssFrame].
  ///
  /// A control frame rather than a field on the state packet, and the reason is
  /// the MTU floor: the state packet is 16 bytes precisely so it survives a link
  /// whose MTU negotiation failed, and latitude and longitude at any useful
  /// resolution are eight bytes on their own. They also do not need the state
  /// packet's rate — a fix arrives at 1 Hz and matters for as long as it is
  /// fresh, where the dead-reckoned position is sent twice a second because it
  /// is the input to a filter.
  gnssFix(3),

  /// One signal-strength reading, measured by the central and handed to the
  /// peripheral. One byte, signed dBm. See [RssiReportFrame].
  ///
  /// ## Why this has to exist
  ///
  /// Only the central can measure RSSI on a connected link. That is not a
  /// shortcut in this app but the shape of both platform APIs:
  /// `CBPeripheral.readRSSI` needs a `CBPeripheral`, which the peripheral-role
  /// device does not have, and `BluetoothGatt.readRemoteRssi` needs a `gatt`,
  /// likewise. `CBPeripheralManager` offers no equivalent at all — there is no
  /// native call to add.
  ///
  /// So without this frame the peripheral-role phone reads no signal strength
  /// whatsoever, and everything downstream of it silently does nothing: no BLE
  /// distance, and no automatic "you have found each other", because
  /// `RendezvousDetector` is handed a null RSSI forever. Half the pair had a
  /// feature the other half did not, decided by a role election neither user
  /// can see.
  ///
  /// ## Why relaying is sound rather than a bodge
  ///
  /// Path loss is reciprocal: the attenuation between two antennas is the same
  /// in both directions, so the peer's reading describes our channel as well as
  /// theirs. What does not transfer is the transmit power and the antenna gain,
  /// which differ between handsets — so the relayed number carries a few dB of
  /// offset the local one would not.
  ///
  /// That is tolerable precisely because of what this number is used for. RSSI
  /// is trusted for exactly one question, "are we practically touching", and at
  /// arm's length the received strength is tens of dB above the threshold. A
  /// systematic offset of a few dB does not move that verdict. It would matter
  /// if RSSI were being read as a distance at range, which is the one thing
  /// this app already refuses to do.
  rssiReport(4),

  /// What the sender's owner is called, as UTF-8. See [PeerNameFrame].
  ///
  /// ## Why a name is on the wire at all now
  ///
  /// It was not, and the old comment on `PairedSession.peerName` said flatly
  /// that it never would be. The reasoning behind that is still right about the
  /// thing it was about — an *advertisement* must never carry an identity, or
  /// the rotating ephemeral ID is pointless — and it was being applied to a
  /// case it does not cover.
  ///
  /// This travels inside an established connection to a peer that has already
  /// authenticated against the shared key. There is no one on the other end who
  /// could learn a name here without already being the friend. What it costs is
  /// that the GATT link is plaintext, so someone sniffing this specific
  /// connection reads it; what it buys is that two people stop typing each
  /// other's names in by hand at every pairing, and a name typed once follows
  /// the person who owns it.
  ///
  /// ## Why it is sent on connect rather than carried in the state packet
  ///
  /// The state packet is 16 bytes precisely so it survives a failed MTU
  /// negotiation, and it goes out twice a second forever. A name changes about
  /// once in the life of an install. Putting it there would spend the packet's
  /// entire budget re-sending a constant.
  peerName(5),

  /// One side's X25519 public key, 32 bytes. See [PairHandshake].
  ///
  /// Sent by **both** phones as soon as the link is ready, without waiting to
  /// be asked. A request/response shape would need one of them to be the
  /// initiator, and the two ends of a pairing connection genuinely have no
  /// reason to differ — whoever tapped a name in the list is the central, but
  /// that is a fact about the radio, not about the key agreement.
  ///
  /// Thirty-two bytes is two fragments at the MTU floor, well inside the
  /// sixteen the 4-bit index allows.
  pairHello(6),

  /// "The code on my screen matches." Carries no payload — like [align], the
  /// message is the event.
  ///
  /// Both sides must send one before the pairing is kept. A single-sided
  /// confirmation would let the phone that never looked at its screen adopt a
  /// key agreed with an impostor, which is the entire thing the code exists to
  /// prevent.
  pairConfirm(7),

  /// The shared key of a group, plus the sender's member id and the group's
  /// name. See [GroupInviteFrame].
  ///
  /// Sent only over a pairwise link that has already authenticated, which is
  /// what makes handing over a key acceptable without a second key agreement —
  /// the recipient is provably the friend. It is also the one moment a group's
  /// key is on the air; everything after it is authenticated with a key a
  /// listener would have had to be present to catch.
  groupInvite(8),

  /// One page of who is in the group. See [GroupRosterFrame].
  ///
  /// Gossiped on contact rather than requested, and paged because a full roster
  /// does not fit in the 272 bytes the 4-bit fragment index allows. Each page
  /// is applied on arrival: the merge is order-independent and idempotent, so a
  /// page that never lands costs only the members it carried and only until the
  /// next contact.
  groupRoster(9),

  /// One member's position, forwarded by somebody who can see them. See
  /// [RelayFrame].
  ///
  /// The frame carries the *relayer's* estimate expressed in the relayer's own
  /// frame, not the original packet — a packet states its author's position in
  /// their own local frame, which means nothing to anybody who has not stood
  /// beside them.
  relayedState(10),

  /// "I am this member of the group." Eight bytes: a [MemberId].
  ///
  /// ## Why identity has to arrive after the connection, not before it
  ///
  /// Outside a group, the ephemeral ID in the advertisement identifies the
  /// peer, because it is derived from a key exactly two phones hold. Inside a
  /// group every member advertises under the *same* key — they must, since
  /// people can join without ever having paired with each other — so every
  /// advertisement authenticates and none of them says who it came from.
  ///
  /// So a link is opened first and identified second. Until this frame arrives
  /// the link is a slot with somebody on the end of it, and nothing that
  /// arrives on it may be attributed to anybody: a packet filed under the wrong
  /// member is a friend drawn in the wrong place, with no error and nothing to
  /// notice.
  ///
  /// Sent unprompted by both sides as soon as the link is ready, like
  /// [pairHello], because neither end has a reason to be the one who asks.
  groupHello(11);

  const ControlFrameType(this.wireValue);
  final int wireValue;

  static ControlFrameType? fromWire(int value) {
    for (final t in ControlFrameType.values) {
      if (t.wireValue == value) return t;
    }
    return null;
  }
}

/// A reassembled control message.
class ControlMessage {
  final ControlFrameType type;
  final Uint8List payload;

  const ControlMessage({required this.type, required this.payload});

  @override
  String toString() => 'ControlMessage(${type.name}, ${payload.length} bytes)';
}

/// Splits messages into fragments and puts them back together.
class ControlFrameCodec {
  /// Marks byte 0 as a control frame rather than a [StatePacket].
  static const int controlFlag = 0x80;

  static const int _typeMask = 0x0F;
  static const int headerLength = 3;

  /// Payload bytes per fragment at the 20-byte BLE payload floor.
  static const int defaultFragmentPayload = 20 - headerLength;

  /// 4 bits of index.
  static const int maxFragments = 16;

  /// The largest message that can be sent at the default fragment size.
  static const int maxMessageLength = defaultFragmentPayload * maxFragments;

  const ControlFrameCodec._();

  /// True if [data] is a control frame rather than a state packet.
  ///
  /// An empty buffer is not a control frame — it is not anything, and saying so
  /// here keeps the caller from having to bounds-check before routing.
  static bool isControlFrame(Uint8List data) =>
      data.isNotEmpty && (data[0] & controlFlag) != 0;

  /// Splits [payload] into fragments ready for `BleTransport.send`.
  ///
  /// [messageId] distinguishes one message from the next; the reassembler drops
  /// a partial message the moment a fragment from a newer one arrives. Wrapping
  /// at 256 is harmless because only one handshake is ever in flight.
  ///
  /// Throws [ArgumentError] on a payload too large to address, rather than
  /// silently truncating — a half-sent discovery token would fail during ranging
  /// setup, far from the cause.
  static List<Uint8List> encode(
    ControlFrameType type,
    Uint8List payload, {
    required int messageId,
    int fragmentPayload = defaultFragmentPayload,
  }) {
    if (fragmentPayload < 1) {
      throw ArgumentError.value(
        fragmentPayload,
        'fragmentPayload',
        'must carry at least one byte',
      );
    }

    // A zero-length payload still produces exactly one fragment. Losing an empty
    // message entirely would be worse than sending three header bytes: the peer
    // would wait for a handshake that was, as far as this side is concerned,
    // already sent.
    final fragmentCount =
        payload.isEmpty ? 1 : (payload.length + fragmentPayload - 1) ~/ fragmentPayload;

    if (fragmentCount > maxFragments) {
      throw ArgumentError.value(
        payload.length,
        'payload',
        'needs $fragmentCount fragments, the 4-bit index allows $maxFragments '
            '(${fragmentPayload * maxFragments} bytes at this fragment size)',
      );
    }

    final frames = <Uint8List>[];
    for (var i = 0; i < fragmentCount; i++) {
      final start = i * fragmentPayload;
      final end = (start + fragmentPayload).clamp(0, payload.length);
      final slice = payload.sublist(start, end);

      final frame = Uint8List(headerLength + slice.length);
      frame[0] = controlFlag | (type.wireValue & _typeMask);
      frame[1] = messageId & 0xFF;
      // Index in the high nibble, count-1 in the low nibble so that a
      // single-fragment message reads 0x00 and the common case is obvious in a
      // hex dump.
      frame[2] = ((i & 0x0F) << 4) | ((fragmentCount - 1) & 0x0F);
      frame.setRange(headerLength, frame.length, slice);
      frames.add(frame);
    }
    return frames;
  }
}

/// Puts fragments back into messages.
///
/// Stateful and deliberately forgiving: BLE notifications are unacknowledged, so
/// a dropped fragment is expected rather than exceptional. A message that never
/// completes is abandoned when a newer one starts or when [timeout] passes,
/// and the coordinator above simply asks for the handshake again.
class ControlFrameReassembler {
  /// How long an incomplete message may sit before it is discarded.
  ///
  /// Not a correctness bound — it exists so a fragment lost mid-handshake cannot
  /// pair with a fragment of a *later* message that happens to reuse the id
  /// after a 256-message wrap, which would reassemble into a blob that is
  /// well-formed and wrong.
  final Duration timeout;

  ControlFrameReassembler({this.timeout = const Duration(seconds: 5)});

  int? _messageId;
  ControlFrameType? _type;
  int _expected = 0;
  DateTime? _startedAt;
  final Map<int, Uint8List> _fragments = {};

  int _dropped = 0;

  /// Fragments discarded because a message was abandoned. Non-zero with a
  /// healthy link means the handshake is racing something — worth surfacing,
  /// because the symptom otherwise is only that ranging never starts.
  int get droppedFragments => _dropped;

  /// True while fragments of an incomplete message are held.
  bool get isAssembling => _fragments.isNotEmpty;

  /// Feeds one frame in. Returns the message when [frame] completes it, and null
  /// while more fragments are outstanding or the frame is unusable.
  ///
  /// [now] is passed in rather than read from the clock so the timeout is
  /// testable and so replay stays deterministic.
  ControlMessage? add(Uint8List frame, {DateTime? now}) {
    final clock = now ?? DateTime.now();

    if (frame.length < ControlFrameCodec.headerLength) return null;
    if (!ControlFrameCodec.isControlFrame(frame)) return null;

    final type = ControlFrameType.fromWire(frame[0] & ControlFrameCodec._typeMask);
    // An unknown type is a newer build talking to an older one. Ignored, not
    // fatal: the state packet on the same characteristic keeps flowing, so the
    // pair degrade to no-UWB rather than losing the link entirely.
    if (type == null) return null;

    final messageId = frame[1];
    final index = (frame[2] >> 4) & 0x0F;
    final count = (frame[2] & 0x0F) + 1;

    if (index >= count) {
      // Index past the declared count: the frame is corrupt, and trusting the
      // count would size the message from a number the same byte just
      // contradicted.
      _dropped++;
      return null;
    }

    final stale = _startedAt != null && clock.difference(_startedAt!) > timeout;
    if (_messageId != messageId || _type != type || stale) {
      _dropped += _fragments.length;
      _fragments.clear();
      _messageId = messageId;
      _type = type;
      _expected = count;
      _startedAt = clock;
    }

    if (count != _expected) {
      // Fragments of the same message id disagreeing about how many there are.
      // Start over from this one rather than mixing two shapes.
      _dropped += _fragments.length;
      _fragments.clear();
      _expected = count;
      _startedAt = clock;
    }

    _fragments[index] = Uint8List.sublistView(frame, ControlFrameCodec.headerLength);

    if (_fragments.length < _expected) return null;

    final total = _fragments.values.fold<int>(0, (sum, f) => sum + f.length);
    final payload = Uint8List(total);
    var offset = 0;
    for (var i = 0; i < _expected; i++) {
      final f = _fragments[i]!;
      payload.setRange(offset, offset + f.length, f);
      offset += f.length;
    }

    reset();
    return ControlMessage(type: type, payload: payload);
  }

  /// Drops any partial message. Called when the link goes down, so a handshake
  /// half-received before a disconnect cannot complete against fragments from
  /// the session after it.
  void reset() {
    _fragments.clear();
    _messageId = null;
    _type = null;
    _expected = 0;
    _startedAt = null;
  }
}
