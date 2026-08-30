import 'package:flutter/material.dart';

import '../../session/group.dart';
import '../../session/paired_session.dart';
import '../design/design.dart';

/// The groups this phone belongs to.
///
/// ## What a group screen is for, and what it deliberately is not
///
/// A group is a key and a roster. This screen creates one, shows who is in it,
/// and gets you out of one. It does **not** show where anybody is — that is the
/// radar, and duplicating a live position here would be a second answer to the
/// question the whole app exists to answer, updating at a different rate.
///
/// So the roster here says who, and how they reach you, and nothing about metres.
class GroupScreen extends StatelessWidget {
  /// Every group this phone belongs to, newest first.
  final List<Group> groups;

  /// Whether the store has been read yet.
  ///
  /// An install with three groups must not flash "no groups yet" on every
  /// launch, so the empty state waits for this rather than inferring emptiness
  /// from a list that has not been filled in.
  final bool loaded;

  /// Everyone this phone has paired with. The pool an invitation can be sent
  /// to, because an invitation travels over an already-authenticated pairwise
  /// link — see `GroupInviteFrame`.
  final List<PairedSession> peers;

  /// Makes a group and invites the friends chosen in the same breath.
  ///
  /// A group of one has nothing to find, so the two are one action rather than
  /// two: [peerIds] is never empty, and the create flow will not complete
  /// without it.
  final void Function(String name, List<String> peerIds)? onCreate;

  /// Sends an invitation to a paired friend, over the link this phone already
  /// has with them.
  final void Function(String groupId, String peerId)? onInvite;

  /// Leaves a group: announce, then destroy the key. The order is not the
  /// screen's to choose — see [GroupManager.leave].
  final void Function(String groupId)? onLeave;

  /// Goes and finds everybody — the same act as tapping a friend on the hub.
  final void Function(Group group)? onStart;

  final VoidCallback? onBack;

  const GroupScreen({
    super.key,
    required this.groups,
    this.loaded = true,
    this.peers = const [],
    this.onCreate,
    this.onInvite,
    this.onLeave,
    this.onStart,
    this.onBack,
  });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Groups'),
        leading: onBack == null
            ? null
            // Wired explicitly, because a stage is not a route and iOS has no
            // back gesture to offer here. Same reasoning as the settings screen.
            : IconButton(
                onPressed: onBack,
                icon: const Icon(Icons.arrow_back),
              ),
      ),
      floatingActionButton: groups.isEmpty
          ? null
          : FloatingActionButton.extended(
              onPressed: () => _create(context),
              icon: const Icon(Icons.group_add_outlined),
              label: const Text('New group'),
            ),
      body: _body(context),
    );
  }

  Widget _body(BuildContext context) {
    // Nothing at all until the file has been read. A spinner would be worse
    // than blank here: the read is a few milliseconds and a spinner that
    // flashes on every launch reads as the app struggling.
    if (!loaded) return const SizedBox.shrink();

    if (groups.isEmpty) {
      return EmptyState(
        icon: Icons.group_outlined,
        title: 'No groups yet',
        message: 'A group lets everyone see each other at once, and lets a '
            'friend too far away to reach you be passed along by someone in '
            'between.',
        action: onCreate == null ? null : ('Make a group', () => _create(context)),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.all(Spacing.lg),
      itemCount: groups.length,
      separatorBuilder: (_, _) => const CardGap(),
      itemBuilder: (context, i) => _GroupCard(
        group: groups[i],
        peers: peers,
        onInvite: onInvite,
        onLeave: onLeave,
        onStart: onStart,
      ),
    );
  }

  Future<void> _create(BuildContext context) async {
    final result = await showDialog<_NewGroup>(
      context: context,
      builder: (_) => _NewGroupDialog(peers: peers),
    );
    if (result == null) return;
    onCreate?.call(result.name, result.peerIds);
  }
}

class _GroupCard extends StatelessWidget {
  final Group group;
  final List<PairedSession> peers;
  final void Function(String groupId, String peerId)? onInvite;
  final void Function(String groupId)? onLeave;
  final void Function(Group group)? onStart;

  const _GroupCard({
    required this.group,
    required this.peers,
    this.onInvite,
    this.onLeave,
    this.onStart,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final others = group.others.toList();
    final pending = group.pendingInvitations();

    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  group.name.isEmpty ? 'Untitled group' : group.name,
                  style: theme.textTheme.titleMedium,
                ),
              ),
              if (onLeave != null)
                IconButton(
                  onPressed: () => _confirmLeave(context),
                  icon: const Icon(Icons.logout),
                  tooltip: 'Leave',
                ),
            ],
          ),
          const SizedBox(height: Spacing.xs),
          Text(
            others.isEmpty
                // Not "empty": you are in it, and the thing to do about it is
                // obvious and is offered below.
                ? 'Just you so far'
                : '${others.length + 1} people',
            style: theme.textTheme.bodySmall?.copyWith(
              color: context.mutedColor,
            ),
          ),
          if (others.isNotEmpty) ...[
            const SizedBox(height: Spacing.md),
            for (final member in others)
              Padding(
                padding: const EdgeInsets.only(bottom: Spacing.sm),
                child: Row(
                  children: [
                    Avatar(name: member.name, size: 28),
                    const SizedBox(width: Spacing.sm),
                    Expanded(
                      child: Text(
                        member.name.isEmpty ? 'A friend' : member.name,
                        style: theme.textTheme.bodyMedium,
                      ),
                    ),
                  ],
                ),
              ),
          ],
          if (pending.isNotEmpty) ...[
            const SizedBox(height: Spacing.md),
            Text(
              'Invitations sent',
              style: theme.textTheme.labelMedium
                  ?.copyWith(color: context.mutedColor),
            ),
            const SizedBox(height: Spacing.xs),
            for (final invite in pending)
              Padding(
                padding: const EdgeInsets.only(bottom: Spacing.xs),
                child: Text(
                  '${_peerName(invite.peerId)} — delivered',
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: context.mutedColor),
                ),
              ),
            Text(
              // Says what the phone actually knows. Whether they tapped accept
              // happened on their phone, out of earshot.
              'They appear above once you are in the same place.',
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: context.mutedColor),
            ),
          ],
          if (onStart != null) ...[
            const SizedBox(height: Spacing.md),
            FilledButton.icon(
              // Off until somebody else is actually in the roster. A delivered
              // invitation is not a member: whether they tapped accept happened
              // on their phone, and starting a hunt for nobody would draw an
              // empty radar and read as the estimator failing.
              onPressed: others.isEmpty ? null : () => onStart!(group),
              icon: const Icon(Icons.my_location),
              label: const Text('Find everyone'),
            ),
            if (others.isEmpty) ...[
              const SizedBox(height: Spacing.xs),
              Text(
                pending.isEmpty
                    ? 'Invite somebody first — there is nobody to find yet.'
                    : 'Waiting for somebody to accept. There is nobody to '
                        'find until one of them does.',
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: context.mutedColor),
              ),
            ],
          ],
          if (_invitable.isNotEmpty && onInvite != null) ...[
            const SizedBox(height: Spacing.sm),
            TextButton.icon(
              onPressed: () => _invite(context),
              icon: const Icon(Icons.person_add_outlined),
              label: const Text('Invite a friend'),
            ),
          ] else if (group.isFull) ...[
            const SizedBox(height: Spacing.sm),
            Text(
              // The cap is the radio's, not a product decision, and saying so
              // is the difference between a limit and a bug.
              'Full — a group holds ${Group.maxMembers}, which is as many as '
              'the radio can keep track of.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: context.mutedColor,
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// What to call a pairing an invitation went to.
  ///
  /// By id rather than by name, because two friends can share a name and the
  /// invitation was sent over a particular pairing. A pairing since removed
  /// falls back rather than vanishing: the invitation still happened.
  String _peerName(String peerId) {
    for (final p in peers) {
      if (p.id == peerId) return p.peerName;
    }
    return 'a friend';
  }

  /// Friends who can be invited: everyone paired, since an invitation needs a
  /// link that has already authenticated.
  ///
  /// Not filtered against the roster, because the two are keyed differently on
  /// purpose — a pairing is identified by a pairwise hash and a member by a
  /// group-scoped id, and this phone cannot tell that a given pairing *is* a
  /// given member until they have said so over the link. Re-inviting somebody
  /// already in the group is harmless: it merges as a rename.
  List<PairedSession> get _invitable => group.isFull ? const [] : peers;

  Future<void> _invite(BuildContext context) async {
    final chosen = await showModalBottomSheet<String>(
      context: context,
      builder: (_) => _InviteSheet(peers: _invitable),
    );
    if (chosen == null) return;
    onInvite?.call(group.id, chosen);
  }

  Future<void> _confirmLeave(BuildContext context) async {
    final go = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Leave this group?'),
        content: const Text(
          'The others stop seeing you, and the key is destroyed on this phone. '
          'You would need a fresh invitation to come back.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Stay'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Leave'),
          ),
        ],
      ),
    );
    if (go ?? false) onLeave?.call(group.id);
  }
}

class _InviteSheet extends StatelessWidget {
  final List<PairedSession> peers;

  const _InviteSheet({required this.peers});

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Padding(
            padding: EdgeInsets.all(Spacing.lg),
            child: SectionHeader(title: 'Invite a friend'),
          ),
          if (peers.isEmpty)
            const Padding(
              padding: EdgeInsets.all(Spacing.lg),
              child: Text(
                'You can only invite someone you have already paired with — '
                'that link is what carries the invitation safely.',
              ),
            ),
          for (final peer in peers)
            ListTile(
              leading: Avatar(name: peer.peerName, size: 32),
              title: Text(peer.peerName),
              onTap: () => Navigator.of(context).pop(peer.id),
            ),
          const SizedBox(height: Spacing.md),
        ],
      ),
    );
  }
}

/// What the create flow returns: a name, and the friends to invite into it.
class _NewGroup {
  final String name;
  final List<String> peerIds;

  const _NewGroup(this.name, this.peerIds);
}

/// Names a group and picks who is in it, in one step.
///
/// The two are not separable. A group with only you in it is a key with nothing
/// to say, and every question this app answers is about somebody else — so
/// Create stays off until at least one friend is ticked.
class _NewGroupDialog extends StatefulWidget {
  final List<PairedSession> peers;

  const _NewGroupDialog({required this.peers});

  @override
  State<_NewGroupDialog> createState() => _NewGroupDialogState();
}

class _NewGroupDialogState extends State<_NewGroupDialog> {
  final _controller = TextEditingController();
  final _chosen = <String>{};

  @override
  void initState() {
    super.initState();
    // So Create wakes up the moment there is a name, not on the next rebuild.
    _controller.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  bool get _ready => _controller.text.trim().isNotEmpty && _chosen.isNotEmpty;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return AlertDialog(
      title: const Text('New group'),
      content: SizedBox(
        width: double.maxFinite,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _controller,
              autofocus: true,
              textCapitalization: TextCapitalization.sentences,
              decoration: const InputDecoration(hintText: 'The pub'),
            ),
            const SizedBox(height: Spacing.md),
            if (widget.peers.isEmpty)
              // Not an error state — it is the one prerequisite, said plainly.
              // An invitation travels over an already-authenticated pairwise
              // link, so there is nothing to send one down yet.
              Text(
                'Pair with a friend first. A group is made of people you have '
                'already paired with — that link is what carries the '
                'invitation safely.',
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: context.mutedColor),
              )
            else ...[
              Text(
                'Who is in it?',
                style: theme.textTheme.labelMedium
                    ?.copyWith(color: context.mutedColor),
              ),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final peer in widget.peers)
                      CheckboxListTile(
                        value: _chosen.contains(peer.id),
                        onChanged: (on) => setState(() {
                          if (on ?? false) {
                            _chosen.add(peer.id);
                          } else {
                            _chosen.remove(peer.id);
                          }
                        }),
                        secondary: Avatar(name: peer.peerName, size: 32),
                        title: Text(peer.peerName),
                        contentPadding: EdgeInsets.zero,
                      ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _ready
              ? () => Navigator.of(context)
                  .pop(_NewGroup(_controller.text.trim(), _chosen.toList()))
              : null,
          child: const Text('Create'),
        ),
      ],
    );
  }
}
