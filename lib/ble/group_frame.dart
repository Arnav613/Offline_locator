import 'dart:convert';
import 'dart:typed_data';

import '../session/group.dart';
import 'control_frame.dart';
import 'ephemeral_id.dart';
import 'packet_codec.dart';

/// The invitation that puts somebody into a group: the shared key, the group's
/// name, and the sender's own member id.
///
/// **This is a wire format.** Same rules as [StatePacket] and its siblings:
/// [version] is checked on decode, so a mismatched build rejects the frame
/// rather than joining a group under a key it has misread.
///
/// ## Why sending the key like this is safe, and what it costs
///
/// This travels only inside an established pairwise connection to a peer that
/// has already authenticated against a key agreed by [PairHandshake] and
/// confirmed by two humans comparing a code. So the recipient is provably the
/// friend, which is the entire reason no new key agreement is needed here — a
/// group is bootstrapped out of trust that already exists.
///
/// What it costs is that the GATT link is plaintext, so somebody sniffing this
/// specific connection at this specific moment reads the group key. That is the
/// same exposure [PeerNameFrame] already accepts for a name, and it is a
/// materially bigger prize, so it is worth stating plainly: **an invitation is
/// the one moment a group's key is on the air.** Everything after it is
/// authenticated with a key the listener would have had to be present to catch.
///
/// ## Why the sender's member id rides along
///
/// The recipient needs to know who just invited them, and cannot work it out:
/// the pairwise identity they hold for the sender is a hash of the *pairwise*
/// key and means nothing to anybody else in the group. See [MemberId].
class GroupInviteFrame {
  /// Layout version. Bump on **any** change to what follows it.
  static const int version = 1;

  /// Longest group name carried, in UTF-8 bytes after encoding.
  ///
  /// Cut on a character boundary and measured in bytes, for the reason set out
  /// at length in [PeerNameFrame]: slicing UTF-8 at a byte offset lands
  /// mid-sequence for anything outside ASCII, and a group called something in
  /// Devanagari is not an edge case in an app about two friends in a city.
  static const int maxNameBytes = 32;

  const GroupInviteFrame._();

  static Uint8List encode({
    required SessionKey key,
    required MemberId sender,
    required String name,
  }) {
    final text = fitUtf8(name.trim(), maxNameBytes);
    final nameBytes = utf8.encode(text);

    final out = Uint8List(
      1 + SessionKey.length + MemberId.byteLength + nameBytes.length,
    );
    var i = 0;
    out[i++] = version;
    out.setRange(i, i + SessionKey.length, key.bytes);
    i += SessionKey.length;
    out.setRange(i, i + MemberId.byteLength, sender.toBytes());
    i += MemberId.byteLength;
    out.setRange(i, out.length, nameBytes);
    return out;
  }

  /// Reads a frame, or throws [PacketFormatException] if it cannot be trusted.
  ///
  /// Strict about length in a way [PeerNameFrame] is not, and the difference is
  /// what the two decode into. A mangled name is a label that looks wrong; a
  /// mangled key is a group nobody can talk to, diagnosable by no user, so a
  /// frame that is not exactly the right shape is refused outright.
  static ({SessionKey key, MemberId sender, String name}) decode(
    Uint8List data,
  ) {
    const fixed = 1 + SessionKey.length + MemberId.byteLength;
    if (data.length < fixed) {
      throw PacketFormatException(
        'group invite is ${data.length} bytes, the header alone is $fixed',
      );
    }
    if (data[0] != version) {
      throw PacketFormatException(
        'group invite version ${data[0]}, this build speaks $version',
      );
    }
    if (data.length > fixed + maxNameBytes) {
      throw PacketFormatException(
        'group invite carries ${data.length - fixed} name bytes, '
        'the limit is $maxNameBytes',
      );
    }

    var i = 1;
    final key = SessionKey(
      Uint8List.fromList(data.sublist(i, i + SessionKey.length)),
    );
    i += SessionKey.length;
    final sender = MemberId.fromBytes(data.sublist(i, i + MemberId.byteLength));
    i += MemberId.byteLength;

    return (
      key: key,
      sender: sender,
      name: fitUtf8(
        utf8.decode(data.sublist(i), allowMalformed: true).trim(),
        maxNameBytes,
      ),
    );
  }
}

/// One page of a group's roster, as gossiped between members on contact.
///
/// **This is a wire format.**
///
/// ## Why it is paged
///
/// A control message is capped at 272 bytes by the 4-bit fragment index — see
/// [ControlFrameCodec] — and a full roster does not fit. Ten members at
/// [maxEntryBytes] each is 430 bytes before the header, so the roster is sent as
/// however many pages it takes.
///
/// Each page stands alone. [Group.merge] is order-independent and idempotent, so
/// a page is folded in the moment it arrives and a page that never arrives costs
/// only the members it carried, until the next contact. That is deliberate: at a
/// concert the interesting failure is not corruption but a link that drops
/// halfway, and a roster that only applies once complete would leave a member
/// invisible for as long as one page kept being lost.
///
/// [pageCount] is carried anyway, so a receiver can tell "I have the whole
/// roster" from "I have some of it" — which is the difference between "nobody
/// else is here" and "I have not heard yet", and those must not look the same
/// on screen.
class GroupRosterFrame {
  /// Layout version. Bump on **any** change to what follows it.
  static const int version = 1;

  /// Longest member name carried, in UTF-8 bytes.
  ///
  /// Shorter than [PeerNameFrame.maxNameBytes], because this one is multiplied
  /// by the size of the group: every extra byte here costs ten across a roster,
  /// on a link that is also carrying everybody's position twice a second.
  /// Sixteen bytes is a first name in any script the app is likely to meet.
  static const int maxNameBytes = 16;

  /// Fixed part of one entry: id, version, flags, name length.
  static const int entryHeaderBytes = MemberId.byteLength + 3;

  static const int maxEntryBytes = entryHeaderBytes + maxNameBytes;

  /// Page header: layout version, page index, page count.
  static const int headerBytes = 3;

  /// Entries that fit in one page at the control channel's message cap.
  ///
  /// Computed rather than chosen, so it follows [ControlFrameCodec] if that ever
  /// changes rather than silently overflowing it.
  static int get entriesPerPage =>
      (ControlFrameCodec.maxMessageLength - headerBytes) ~/ maxEntryBytes;

  static const int _flagRemoved = 0x01;

  const GroupRosterFrame._();

  /// Splits [members] into as many pages as it takes. Always at least one page,
  /// so an empty roster is still a statement rather than silence.
  static List<Uint8List> encodePages(List<GroupMember> members) {
    final perPage = entriesPerPage;
    final pageCount =
        members.isEmpty ? 1 : (members.length + perPage - 1) ~/ perPage;
    if (pageCount > 255) {
      throw ArgumentError('roster needs $pageCount pages, the field holds 255');
    }

    return [
      for (var page = 0; page < pageCount; page++)
        _encodePage(
          members.skip(page * perPage).take(perPage).toList(),
          page,
          pageCount,
        ),
    ];
  }

  static Uint8List _encodePage(
    List<GroupMember> members,
    int page,
    int pageCount,
  ) {
    final out = BytesBuilder();
    out.addByte(version);
    out.addByte(page);
    out.addByte(pageCount);

    for (final m in members) {
      final nameBytes = utf8.encode(fitUtf8(m.name.trim(), maxNameBytes));
      out.add(m.id.toBytes());
      // Saturating rather than wrapping. A version that wrapped past 255 would
      // read as *older* than the entry it is meant to replace, and the roster
      // would quietly stop converging — the failure would look like a member
      // who cannot be renamed. Saturation instead makes very old entries merge
      // by the tie rule, which is defined and safe.
      out.addByte(m.version.clamp(0, 255));
      out.addByte(m.removed ? _flagRemoved : 0);
      out.addByte(nameBytes.length);
      out.add(nameBytes);
    }
    return out.toBytes();
  }

  /// Reads one page, or throws [PacketFormatException] if it cannot be trusted.
  ///
  /// A truncated entry aborts the page rather than being guessed at: an entry is
  /// a claim about who is in a group, and half of one decoded optimistically is
  /// a member with a wrong id, which is a person who exists on screen and can
  /// never be reached.
  static ({int page, int pageCount, List<GroupMember> members}) decode(
    Uint8List data,
  ) {
    if (data.length < headerBytes) {
      throw PacketFormatException(
        'roster page is ${data.length} bytes, the header alone is $headerBytes',
      );
    }
    if (data[0] != version) {
      throw PacketFormatException(
        'roster page version ${data[0]}, this build speaks $version',
      );
    }

    final page = data[1];
    final pageCount = data[2];
    if (pageCount == 0 || page >= pageCount) {
      throw PacketFormatException(
        'roster page $page of $pageCount is not a page that can exist',
      );
    }

    final members = <GroupMember>[];
    var i = headerBytes;
    while (i < data.length) {
      if (i + entryHeaderBytes > data.length) {
        throw const PacketFormatException('roster page ends mid-entry');
      }
      final id = MemberId.fromBytes(data.sublist(i, i + MemberId.byteLength));
      i += MemberId.byteLength;
      final entryVersion = data[i++];
      final flags = data[i++];
      final nameLength = data[i++];

      if (nameLength > maxNameBytes) {
        throw PacketFormatException(
          'roster entry claims a $nameLength byte name, '
          'the limit is $maxNameBytes',
        );
      }
      if (i + nameLength > data.length) {
        throw const PacketFormatException('roster entry ends mid-name');
      }

      members.add(GroupMember(
        id: id,
        name: utf8
            .decode(data.sublist(i, i + nameLength), allowMalformed: true)
            .trim(),
        version: entryVersion,
        removed: flags & _flagRemoved != 0,
      ));
      i += nameLength;
    }

    return (page: page, pageCount: pageCount, members: members);
  }
}

/// The longest prefix of [text] whose UTF-8 encoding fits in [maxBytes], cut
/// between characters.
///
/// Shared by every frame that carries display text. By runes rather than code
/// units, because a surrogate pair split down the middle is exactly the broken
/// output this exists to avoid and `String.substring` works in code units.
String fitUtf8(String text, int maxBytes) {
  if (utf8.encode(text).length <= maxBytes) return text;

  final runes = text.runes.toList();
  var end = runes.length;
  while (end > 0) {
    final candidate = String.fromCharCodes(runes.take(end));
    if (utf8.encode(candidate).length <= maxBytes) return candidate;
    end--;
  }
  return '';
}
