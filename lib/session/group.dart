import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../ble/ephemeral_id.dart';

/// Who somebody is, to everyone in one group.
///
/// ## Why a pairing's id could not be used
///
/// `PairedSession.id` is the hash of a *pairwise* key, so the identifier I hold
/// for Bob and the identifier Carol holds for Bob are different strings for the
/// same person. That is harmless while the only question is "where is my one
/// friend" and fatal the moment a packet has to be forwarded: a relay that
/// cannot say who a position is *about* is a relay whose messages cannot be
/// de-duplicated, routed, or drawn.
///
/// ## Why it is random rather than derived from a key
///
/// There is no long-term device identity to derive from, and deliberately so —
/// [PairHandshake] mints a fresh X25519 pair for every pairing attempt
/// precisely so that watching two pairings cannot link them to one phone.
/// Deriving a member id from a device key would hand that property back.
///
/// So a phone mints eight random bytes when it creates or joins a group and
/// keeps them for the life of that group and no longer. The identifier links
/// its owner only to people already in the group with them, which is exactly
/// the set who can see their position anyway.
///
/// Eight bytes because a collision inside a group of ten would be one person
/// silently overwriting another, and the birthday bound at 64 bits puts that
/// far below the chance of every other failure in this app.
extension type const MemberId(String value) implements Object {
  static const int byteLength = 8;

  /// Mints a fresh identifier from the platform's cryptographic RNG.
  ///
  /// [Random.secure] for the same reason [SessionKey.generate] uses it: the
  /// default [Random] is a seeded PRNG, and predictable member ids would let
  /// somebody outside the group guess one and claim to be that person to a
  /// relay that has never met them.
  factory MemberId.generate() {
    final rng = Random.secure();
    return MemberId(
      _hex(List<int>.generate(byteLength, (_) => rng.nextInt(256))),
    );
  }

  factory MemberId.fromBytes(List<int> bytes) {
    if (bytes.length != byteLength) {
      throw ArgumentError(
        'member id must be $byteLength bytes, got ${bytes.length}',
      );
    }
    return MemberId(_hex(bytes));
  }

  Uint8List toBytes() => Uint8List.fromList([
        for (var i = 0; i < byteLength; i++)
          int.parse(value.substring(i * 2, i * 2 + 2), radix: 16),
      ]);

  static String _hex(List<int> bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

/// One person's entry in a group's roster.
///
/// ## Why an entry can be a tombstone rather than being deleted
///
/// Any member may invite, and there is no coordinator to arbitrate — so the
/// roster is merged, not owned, and a merge that only ever *adds* can never
/// express a removal. Deleting the entry outright does not work either: the
/// next gossip from somebody who has not heard yet puts it straight back, and
/// the person who was removed reappears for no reason anyone can see. So a
/// removal is written down as a fact about the member and travels like any
/// other fact.
class GroupMember {
  final MemberId id;

  /// What to call them on screen. Short by wire necessity — see
  /// [GroupRosterFrame.maxNameBytes].
  final String name;

  /// How many times this entry has been edited, by anybody.
  ///
  /// A counter and not a timestamp, because the phones share no clock: their
  /// sensor clocks have arbitrary origins and their wall clocks can differ by
  /// minutes with nothing to reconcile them. A counter needs no agreement about
  /// *when*, only about how many edits an entry has seen. See
  /// [Group.mergeMember] for how a tie is settled.
  final int version;

  /// Whether this member has been removed from the group.
  ///
  /// The key is **not** rotated when this is set, which is an accepted
  /// limitation rather than an oversight: rotating it would need every
  /// remaining member reachable at that moment, and a group whose membership
  /// cannot change while somebody is out of range is a group that cannot change
  /// at a concert. So a removed member keeps a key that still decrypts what the
  /// group sends, until the group is disbanded. They stop being drawn and they
  /// stop being relayed for; they do not stop being able to listen.
  final bool removed;

  const GroupMember({
    required this.id,
    this.name = '',
    this.version = 1,
    this.removed = false,
  });

  GroupMember copyWith({String? name, int? version, bool? removed}) =>
      GroupMember(
        id: id,
        name: name ?? this.name,
        version: version ?? this.version,
        removed: removed ?? this.removed,
      );

  Map<String, dynamic> toJson() => {
        'id': id.value,
        'name': name,
        'v': version,
        if (removed) 'x': true,
      };

  static GroupMember fromJson(Map<String, dynamic> j) => GroupMember(
        id: MemberId(j['id'] as String),
        name: j['name'] as String? ?? '',
        version: (j['v'] as num?)?.toInt() ?? 1,
        removed: j['x'] as bool? ?? false,
      );
}

/// A group of friends who can all see each other.
///
/// ## What a group is, and what it is not
///
/// It is one shared symmetric key and a roster of who holds it. That is enough
/// for a forwarded packet to be authenticated by anybody in the group without a
/// pairwise link to its author, which is the property that makes relaying
/// affordable — otherwise every hop would need its own key agreement with the
/// origin, and the mesh would be a full pairwise mesh with extra steps.
///
/// It is **not** a shared coordinate frame. Two people who have never stood
/// together have no common origin, and joining the same group does not give
/// them one. Indoors that means a remote joiner genuinely cannot be placed
/// until they meet somebody; outdoors `GlobalLocator` supplies the frame from
/// satellites and they can. See the project notes on the rendezvous anchor.
///
/// ## Why the roster merges instead of being owned
///
/// Any member may invite, so two people can add somebody at the same moment on
/// opposite sides of a venue with no link between them. A roster with an owner
/// would have to pick one of those as authoritative and discard the other, and
/// the discarded one is a person standing there wondering why nobody can see
/// them. So the roster is a grow-only set of entries with tombstones, merged on
/// contact, and it converges without anybody being in charge.
class Group {
  /// The shared secret. Distributed only over an already-authenticated pairwise
  /// link, and never advertised.
  final SessionKey key;

  /// What the group is called on screen.
  final String name;

  /// Who I am inside this group.
  final MemberId self;

  final DateTime createdAt;

  /// Everyone the roster knows about, tombstones included.
  final Map<MemberId, GroupMember> members;

  /// Invitations delivered but not yet visible as members, by pairing id.
  ///
  /// ## Why a sent invitation cannot simply become a member
  ///
  /// The two identities are in different spaces on purpose. A pairing is
  /// identified by the hash of a *pairwise* key; a member by a group-scoped
  /// [MemberId] that its owner mints when they accept. This phone therefore
  /// cannot say that the friend it invited is the member who later appears, and
  /// guessing — by name, by timing — would occasionally merge two people into
  /// one on a screen whose whole job is telling people apart.
  ///
  /// So this is a **log of what was sent**, not a roster of who is coming. It
  /// says the invitation was delivered, which is genuinely all this phone
  /// knows: whether the person then tapped accept happens on their phone, out
  /// of earshot. They appear as a member the first time a session actually sees
  /// them.
  ///
  /// Entries are dropped after [invitationTtl] rather than kept forever, since
  /// an invitation from last week is not news about anything.
  final Map<String, DateTime> invitations;

  /// The most members one group may hold.
  ///
  /// Ten, and the number comes from the radio rather than from the arithmetic.
  /// Android will hold roughly seven concurrent GATT links and iOS is no more
  /// generous, so past this a group depends entirely on relaying to stay
  /// connected at all, and the roster stops fitting in two control-frame pages.
  /// Neither is a cliff; both are points where the honest answer changes, and a
  /// limit set where the design stops being the design is better than one found
  /// later by a group that half works.
  static const int maxMembers = 10;

  const Group({
    required this.key,
    required this.self,
    required this.createdAt,
    this.name = '',
    this.members = const {},
    this.invitations = const {},
  });

  /// How long a delivered invitation stays on screen.
  ///
  /// A day. Long enough to cover "I invited them this afternoon and we are
  /// meeting tonight", short enough that a group does not accumulate a list of
  /// people who never came.
  static const Duration invitationTtl = Duration(days: 1);

  /// Starts a group with nobody in it but its creator.
  /// Joins a group somebody invited us into.
  ///
  /// The member id is minted here rather than handed over in the invitation:
  /// it is ours, and an identity somebody else chose for us is an identity they
  /// can hand to a third party. The others learn of it the first time a session
  /// sees us, over [ControlFrameType.groupHello] and the roster gossip.
  factory Group.join({
    required SessionKey key,
    required String name,
    required DateTime at,
    String selfName = '',
  }) {
    final self = MemberId.generate();
    return Group(
      key: key,
      self: self,
      name: name,
      createdAt: at,
      members: {self: GroupMember(id: self, name: selfName)},
    );
  }

  factory Group.create({
    required String name,
    required DateTime at,
    String creatorName = '',
  }) {
    final self = MemberId.generate();
    return Group(
      key: SessionKey.generate(),
      self: self,
      name: name,
      createdAt: at,
      members: {self: GroupMember(id: self, name: creatorName)},
    );
  }

  /// A stable handle, derived from the key the way `PairedSession.id` is.
  ///
  /// A truncated hash and never the key itself, for the same reason: the UI
  /// needs to name a group in a list, and a widget key holding raw key material
  /// is key material that eventually reaches a log.
  String get id => sha256.convert(key.bytes).toString().substring(0, 16);

  /// Everyone still in the group, tombstones excluded, me included.
  Iterable<GroupMember> get roster => members.values.where((m) => !m.removed);

  /// Everyone still in the group other than me — the people who get drawn.
  Iterable<GroupMember> get others => roster.where((m) => m.id != self);

  bool get isFull => roster.length >= maxMembers;

  /// Invitations still worth showing, newest first.
  List<({String peerId, DateTime sentAt})> pendingInvitations({DateTime? now}) {
    final cutoff = (now ?? DateTime.now()).subtract(invitationTtl);
    final live = [
      for (final e in invitations.entries)
        if (e.value.isAfter(cutoff)) (peerId: e.key, sentAt: e.value),
    ];
    live.sort((a, b) => b.sentAt.compareTo(a.sentAt));
    return live;
  }

  /// Records that an invitation reached a paired friend.
  ///
  /// Keyed by pairing id and not by name: two friends can share a name, and the
  /// pairing is the thing the invitation was actually sent over.
  Group invitationSent(String pairedPeerId, DateTime at) => Group(
        key: key,
        self: self,
        name: name,
        createdAt: createdAt,
        members: members,
        invitations: {...invitations, pairedPeerId: at},
      );

  /// Forgets one sent invitation, for a user who knows it came to nothing.
  Group invitationCleared(String pairedPeerId) => Group(
        key: key,
        self: self,
        name: name,
        createdAt: createdAt,
        members: members,
        invitations: {...invitations}..remove(pairedPeerId),
      );

  /// Folds one entry in, and returns the group that results.
  ///
  /// The merge rule, in full:
  ///
  ///   * An unknown member is added.
  ///   * A known member takes whichever entry has the higher [GroupMember.version].
  ///   * On a tie, **removal wins**.
  ///
  /// The tie rule is the only one with a choice in it. A tie means two people
  /// edited the same entry concurrently and neither saw the other, and the two
  /// outcomes are not symmetric: preferring the addition lets a removal be
  /// silently undone, leaving the person who was removed back on screen with
  /// nothing to explain it. Preferring the removal costs a re-invite, which is
  /// visible, deliberate, and carries a higher version — so it sticks.
  Group mergeMember(GroupMember incoming) {
    final existing = members[incoming.id];
    if (existing == null) {
      // A full group refuses new members rather than growing past what the
      // radio can carry. A tombstone is still accepted, because refusing a
      // removal is how a full group becomes one nobody can leave.
      if (isFull && !incoming.removed) return this;
      return _with({...members, incoming.id: incoming});
    }

    final GroupMember winner;
    if (incoming.version > existing.version) {
      winner = incoming;
    } else if (incoming.version < existing.version) {
      winner = existing;
    } else {
      winner = incoming.removed ? incoming : existing;
    }
    if (identical(winner, existing)) return this;
    return _with({...members, incoming.id: winner});
  }

  /// Folds a whole roster in. Order does not matter and repeats are harmless,
  /// which is what lets one page of gossip be applied the moment it arrives
  /// rather than waiting for the rest.
  Group merge(Iterable<GroupMember> incoming) {
    var group = this;
    for (final m in incoming) {
      group = group.mergeMember(m);
    }
    return group;
  }

  /// Adds somebody, or renames them if they are already known.
  ///
  /// The version is taken from what is already there rather than from a fresh
  /// count, so an invite always outranks the entry it replaces — including a
  /// tombstone, which is what makes re-inviting a removed member work.
  Group invite(MemberId id, {String name = ''}) {
    final existing = members[id];
    return mergeMember(GroupMember(
      id: id,
      name: name,
      version: (existing?.version ?? 0) + 1,
      removed: false,
    ));
  }

  /// Writes somebody out of the group.
  ///
  /// Removing yourself is how you leave: the tombstone gossips outward and the
  /// others stop drawing you. Note again that this does not rotate the key —
  /// see [GroupMember.removed].
  Group remove(MemberId id) {
    final existing = members[id];
    if (existing == null) return this;
    return mergeMember(
      existing.copyWith(version: existing.version + 1, removed: true),
    );
  }

  Group _with(Map<MemberId, GroupMember> next) => Group(
        key: key,
        self: self,
        name: name,
        createdAt: createdAt,
        members: next,
        invitations: invitations,
      );

  Map<String, dynamic> toJson() => {
        'v': 1,
        'key': key.toBase64(),
        'name': name,
        'self': self.value,
        'createdAt': createdAt.toIso8601String(),
        'members': [for (final m in members.values) m.toJson()],
        'invitations': {
          for (final e in invitations.entries) e.key: e.value.toIso8601String(),
        },
      };

  /// Every field falls back rather than throwing, like `AppSettings.fromJson`:
  /// a group that fails to load is a group whose members vanish, and a partial
  /// roster recovers on the next gossip while a thrown exception does not.
  static Group fromJson(Map<String, dynamic> j) {
    final members = <MemberId, GroupMember>{};
    for (final raw in (j['members'] as List<dynamic>? ?? const [])) {
      try {
        final m = GroupMember.fromJson(raw as Map<String, dynamic>);
        members[m.id] = m;
      } on Object {
        // One unreadable entry is one member missing until the next gossip,
        // which is recoverable. Refusing the whole file is not.
        continue;
      }
    }
    final invitations = <String, DateTime>{};
    final rawInvitations = j['invitations'];
    if (rawInvitations is Map) {
      for (final e in rawInvitations.entries) {
        final at = DateTime.tryParse(e.value as String? ?? '');
        if (at != null) invitations[e.key as String] = at;
      }
    }

    return Group(
      key: SessionKey.fromBase64(j['key'] as String),
      self: MemberId(j['self'] as String),
      name: j['name'] as String? ?? '',
      createdAt:
          DateTime.tryParse(j['createdAt'] as String? ?? '') ?? DateTime.now(),
      members: members,
      invitations: invitations,
    );
  }
}
