import 'dart:async';
import 'dart:typed_data';

import '../core/types.dart';
import '../session/group.dart';
import 'ble_transport.dart';
import 'control_frame.dart';
import 'ephemeral_id.dart';
import 'group_frame.dart';
import 'link_manager.dart';

/// How an invitation attempt ended.
enum InviteOutcome {
  /// The frame went down an established link. All this phone can know — whether
  /// the person then tapped accept happens on their phone, out of earshot.
  delivered,

  /// Nobody answered in time. Overwhelmingly the ordinary case rather than a
  /// fault: the friend is out of range, or their phone is in a pocket with the
  /// app closed and therefore not advertising at all.
  notFound,

  /// The radio could not be used — off, or permission refused.
  radioUnavailable,

  /// Something threw. Kept distinct from [notFound] so a bug does not spend
  /// months disguised as a friend who is never around.
  failed,
}

class InviteResult {
  final InviteOutcome outcome;
  final String? detail;
  const InviteResult(this.outcome, {this.detail});

  bool get delivered => outcome == InviteOutcome.delivered;
}

/// Brings a link up with one paired friend, hands over a group key, and drops
/// it again.
///
/// ## Why this is not part of a session
///
/// An invitation has to reach somebody you are not currently walking towards,
/// and a pairwise link only exists inside a running session. So this borrows the
/// radio for a few seconds, on its own, and gives it straight back.
///
/// ## What the recipient has to be doing
///
/// **Their app has to be open and in a session or pairing.** Nothing in this app
/// advertises while idle — see `LinkManager.start` and `PairingManager` — so a
/// phone in a pocket with the app closed cannot be found, and the honest result
/// is [InviteOutcome.notFound] rather than a retry that will never succeed. The
/// screen says so; a spinner that never resolves would not.
///
/// ## Why this one may read a wall clock
///
/// Everything downstream of the estimator is driven by the sensor clock, so a
/// recorded night replays identically. This is not downstream of the estimator:
/// it produces no events, touches no filter and is never recorded. It runs when
/// no session is running at all, so there is no sensor clock to read — and
/// inventing one would be pretending this is part of a recording when it is not.
class GroupInviter {
  final BleTransport transport;

  /// How long to look before giving up.
  ///
  /// Ten seconds. Long enough for discovery, role election and a connection on a
  /// phone that is already advertising; short enough that a friend who is not
  /// there is reported as not there while the user is still looking at the
  /// screen.
  final Duration timeout;

  /// How often to drive the link's heartbeat.
  final Duration tickInterval;

  GroupInviter({
    required this.transport,
    this.timeout = const Duration(seconds: 10),
    this.tickInterval = const Duration(milliseconds: 100),
  });

  /// Delivers [group]'s key to the holder of [peerKey].
  ///
  /// [peerKey] is the *pairwise* secret shared with that one friend, which is
  /// what makes handing over a group key acceptable without a second key
  /// agreement: only they can answer to it, and two humans compared a code to
  /// establish that. See [GroupInviteFrame].
  Future<InviteResult> invite({
    required SessionKey peerKey,
    required Group group,
  }) async {
    LinkManager? manager;
    StreamSubscription<BleTransportEvent>? subscription;
    final started = DateTime.now();

    Micros elapsed() =>
        DateTime.now().difference(started).inMicroseconds;

    try {
      manager = LinkManager(
        transport: transport,
        isOurPeer: (candidate) => EphemeralId.matches(peerKey, candidate),
        // Nothing to say about our own position: this link exists to carry one
        // control frame and is gone before any estimate would matter.
        selfState: () => null,
        ephemeralId: EphemeralId.generate(peerKey),
      );

      subscription = transport.events.listen(
        manager.onTransportEvent,
        onError: (Object _) {},
        cancelOnError: false,
      );

      final availability = await manager.start(elapsed());
      if (!availability.ready) {
        return const InviteResult(InviteOutcome.radioUnavailable);
      }

      final deadline = started.add(timeout);
      while (DateTime.now().isBefore(deadline)) {
        await manager.tick(elapsed());
        if (manager.phase == BleLinkPhase.ready) {
          await manager.sendControl(
            ControlFrameType.groupInvite,
            GroupInviteFrame.encode(
              key: group.key,
              sender: group.self,
              name: group.name,
            ),
          );
          // Sent, not acknowledged, and the naming everywhere says so. A BLE
          // notification is unacknowledged at this layer, and waiting for a
          // reply would mean waiting on a human to look at their phone.
          return const InviteResult(InviteOutcome.delivered);
        }
        await Future<void>.delayed(tickInterval);
      }

      return const InviteResult(InviteOutcome.notFound);
    } catch (e) {
      return InviteResult(InviteOutcome.failed, detail: '$e');
    } finally {
      // Always, on every path. The radio is shared with the session the user is
      // about to start, and a link left open here is a slot that session cannot
      // have.
      await subscription?.cancel();
      await manager?.stop(elapsed());
    }
  }

  /// Reads an invitation off the wire, or returns null if it cannot be trusted.
  ///
  /// Null rather than a throw, because the caller is a control-message handler
  /// that must keep running: one malformed frame is one invitation lost, and
  /// tearing down the link over it would lose the session it arrived on.
  static ({SessionKey key, MemberId sender, String name})? decode(
    Uint8List payload,
  ) {
    try {
      final frame = GroupInviteFrame.decode(payload);
      return (key: frame.key, sender: frame.sender, name: frame.name);
    } on Object {
      return null;
    }
  }
}
