import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../core/types.dart';
import '../session/group.dart';
import 'ephemeral_id.dart';
import 'packet_codec.dart';

/// One member's position, forwarded by somebody else who can see them.
///
/// **This is a wire format.** [version] is checked on decode, so a mismatched
/// build rejects the frame rather than drawing a friend somewhere they are not.
///
/// ## What is actually forwarded, and why it is not the original packet
///
/// The obvious design — Bob passes along the bytes Carol sent him — cannot work.
/// Carol's [StatePacket] states her position in *Carol's own local frame*, whose
/// origin is on Carol's phone and means nothing to anybody who has not stood
/// beside her. Relaying it verbatim would hand me a vector I have no transform
/// for.
///
/// So Bob relays **his own estimate of Carol, expressed in Bob's frame**. I
/// already hold Bob's frame — that is what my pairwise filter with Bob is — so
/// placing Carol costs me one composition:
///
///     carol_from_me = bob_from_me + rotate(carol_from_bob, theta_bob)
///
/// One composition per hop, no transforms on the wire, and the accumulated drift
/// is exactly the sum of the drifts along the path. That is the cost the design
/// accepts in exchange for seeing somebody a room away.
///
/// ## Why the origin's sequence number rides along
///
/// It is the de-duplication key, and it has to be authored by the person the
/// message is *about* rather than by whoever forwarded it. Two relays who both
/// heard Carol's packet 41 both forward "Carol, seq 41", and a receiver who has
/// already applied that one drops the second — no clock, no agreement, and no
/// need for the relays to know about each other. A key minted by the relay
/// instead would make the same observation look like two, and Carol would be
/// fused into her own position twice.
///
/// ## Why it is authenticated but not encrypted
///
/// A tag over the group key means only a member could have written the frame,
/// which is the property that matters: without it, anybody in radio range could
/// inject a position for a member they have never met and move a dot on
/// somebody's screen. It is not encrypted, for the same reason nothing else on
/// this link is — the GATT connection is plaintext and a sniffer who is present
/// for the whole session learns positions either way. Forgery is the attack
/// worth spending bytes on; eavesdropping on a relative vector is not.
class RelayFrame {
  /// Layout version. Bump on **any** change to field order, width or scale.
  static const int version = 1;

  /// Truncated HMAC-SHA256 over the frame body, under the group key.
  ///
  /// Eight bytes. Not a full 32-byte tag, because this frame is sent for every
  /// member at every relay hop and the control channel is 272 bytes: a full tag
  /// would cost more than the payload it protects. Sixty-four bits is far past
  /// enough for a live forgery attempt against a link that reads a few frames a
  /// second and has no offline oracle.
  static const int tagLength = 8;

  /// Position is int16 centimetres, the same scale [StatePacket] uses, and
  /// clamped rather than wrapped for the same reason: a peer pinned at the edge
  /// of the range reads as "far away in that direction", which is degraded but
  /// true, where a wrapped int16 would put them behind you.
  static const double positionScale = 100.0;
  static const double positionMaxM = 327.67;

  /// Sigma is uint8 in 0.25 m steps, saturating at 63.75 m. Past that the
  /// estimate is worthless and the tier has degraded anyway.
  static const double sigmaScale = 4.0;
  static const double sigmaMaxM = 63.75;

  /// Age is uint16 milliseconds, saturating at 65.5 seconds.
  ///
  /// Elapsed time since the observation, accumulated hop by hop — never an
  /// absolute timestamp, because the phones share no clock base at all. Each
  /// relay adds however long it sat on the frame before passing it on.
  /// Saturation is harmless: anything older than a minute is far past
  /// [staleAfter] and will be refused on arrival regardless.
  static const int ageMaxMs = 65535;

  /// Body: version, origin id, sequence, hops, age, x, y, sigma.
  static const int bodyLength = 1 + MemberId.byteLength + 2 + 1 + 2 + 2 + 2 + 1;

  static const int length = bodyLength + tagLength;

  const RelayFrame._();

  static Uint8List encode({
    required SessionKey groupKey,
    required MemberId origin,
    required int sequence,
    required int hops,
    required Duration age,
    required Vec2 position,
    required double sigmaM,
  }) {
    final body = ByteData(bodyLength);
    var i = 0;
    body.setUint8(i++, version);

    final id = origin.toBytes();
    for (final b in id) {
      body.setUint8(i++, b);
    }

    body.setUint16(i, sequence & 0xFFFF);
    i += 2;
    body.setUint8(i++, hops.clamp(0, 255));
    body.setUint16(i, age.inMilliseconds.clamp(0, ageMaxMs));
    i += 2;

    body.setInt16(i, _quantise(position.x));
    i += 2;
    body.setInt16(i, _quantise(position.y));
    i += 2;
    body.setUint8(i++, (sigmaM.clamp(0, sigmaMaxM) * sigmaScale).round());

    final bytes = body.buffer.asUint8List();
    final out = Uint8List(length);
    out.setRange(0, bodyLength, bytes);
    out.setRange(bodyLength, length, _tag(groupKey, bytes));
    return out;
  }

  /// Reads a frame, or throws [PacketFormatException] if it cannot be trusted.
  ///
  /// The tag is checked before anything is decoded from the body, and a bad one
  /// is refused outright. This is the frame that lets a stranger's radio put a
  /// friend on your screen, so it is the one place in the app where "decode
  /// leniently and let the estimator gate it" would be the wrong instinct.
  static ({
    MemberId origin,
    int sequence,
    int hops,
    Duration age,
    Vec2 position,
    double sigmaM,
  }) decode(Uint8List data, {required SessionKey groupKey}) {
    if (data.length != length) {
      throw PacketFormatException(
        'relay frame is ${data.length} bytes, expected $length',
      );
    }

    final body = data.sublist(0, bodyLength);
    if (!_constantTimeEquals(_tag(groupKey, body), data.sublist(bodyLength))) {
      throw const PacketFormatException(
        'relay frame is not authenticated by this group key',
      );
    }
    if (body[0] != version) {
      throw PacketFormatException(
        'relay frame version ${body[0]}, this build speaks $version',
      );
    }

    final view = ByteData.sublistView(body);
    var i = 1;
    final origin = MemberId.fromBytes(body.sublist(i, i + MemberId.byteLength));
    i += MemberId.byteLength;

    final sequence = view.getUint16(i);
    i += 2;
    final hops = view.getUint8(i++);
    final ageMs = view.getUint16(i);
    i += 2;
    final x = view.getInt16(i) / positionScale;
    i += 2;
    final y = view.getInt16(i) / positionScale;
    i += 2;
    final sigma = view.getUint8(i) / sigmaScale;

    return (
      origin: origin,
      sequence: sequence,
      hops: hops,
      age: Duration(milliseconds: ageMs),
      position: Vec2(x, y),
      sigmaM: sigma,
    );
  }

  static int _quantise(double metres) =>
      (metres.clamp(-positionMaxM, positionMaxM) * positionScale).round();

  static Uint8List _tag(SessionKey key, Uint8List body) => Uint8List.fromList(
        Hmac(sha256, key.bytes).convert(body).bytes.sublist(0, tagLength),
      );

  /// Compares in time independent of where the first difference falls.
  ///
  /// A short-circuiting comparison leaks which byte failed, and a forger who can
  /// send frames as fast as the radio allows can walk a tag out one byte at a
  /// time. The loop is trivial and the property is not obvious to whoever edits
  /// this next, which is why it is spelled out rather than written as `==`.
  static bool _constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }
}
