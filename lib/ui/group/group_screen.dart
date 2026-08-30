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

  final void Function(String name)? onCreate;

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
    final name = await showDialog<String>(
      context: context,
      builder: (_) => const _NameDialog(),
    );
    if (name == null || name.trim().isEmpty) return;
    onCreate?.call(name.trim());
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
              onPressed: () => onStart!(group),
              icon: const Icon(Icons.my_location),
              label: const Text('Find everyone'),
            ),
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

class _NameDialog extends StatefulWidget {
  const _NameDialog();

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Name this group'),
      content: TextField(
        controller: _controller,
        autofocus: true,
        textCapitalization: TextCapitalization.sentences,
        decoration: const InputDecoration(hintText: 'The pub'),
        onSubmitted: (v) => Navigator.of(context).pop(v),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_controller.text),
          child: const Text('Create'),
        ),
      ],
    );
  }
}
