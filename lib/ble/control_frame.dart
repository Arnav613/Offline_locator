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
  gnssFix(3);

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
