import 'dart:math' as math;

import '../session/group.dart';
import 'types.dart';

/// One member's position as it reached us through somebody else.
class RelayedFix {
  /// Who this is about — never who forwarded it.
  final MemberId origin;

  /// The origin's own packet sequence number, which is the de-duplication key.
  final int sequence;

  /// How many links this crossed. One means a friend of a friend.
  final int hops;

  /// How long ago the observation was made, accumulated hop by hop.
  final Duration age;

  /// Where they are, in the frame of whoever handed it to us.
  final Vec2 position;

  final double sigmaM;

  const RelayedFix({
    required this.origin,
    required this.sequence,
    required this.hops,
    required this.age,
    required this.position,
    required this.sigmaM,
  });
}

/// Decides which forwarded positions to believe and which to pass on.
///
/// ## Why there is no hop limit
///
/// A group holds at most [Group.maxMembers] people, so the longest path through
/// it is nine links and the flood is bounded by the roster rather than by a
/// counter. Capping it lower would buy nothing and cost the case the relay
/// exists for: a friend at the far side of a venue, reachable only through two
/// or three people standing between you.
///
/// What grows with the hop count is not the risk of a loop but the **error**.
/// Each hop composes another frame transform and adds the drift of another
/// pair, so a friend four hops out is genuinely vaguer than one directly linked.
/// That is reported rather than prevented — see [RelayedFix.hops], which the
/// estimator turns into an inflated sigma and the screen turns into a bigger
/// ring. A distant friend should look like a distant friend, not like a
/// confident dot built on four people's accumulated error.
///
/// ## Why the de-duplication key is authored by the origin
///
/// Two relays who both heard Carol's packet 41 both forward "Carol, seq 41". A
/// key minted by the relay would make one observation look like two, and Carol
/// would be fused into her own position twice — which does not average out, it
/// makes the filter twice as sure of a number it heard once. Keying on the
/// origin's own sequence means the duplicate is recognisable without the relays
/// knowing anything about each other, and without a clock they do not share.
class RelayRouter {
  /// How old a forwarded observation may be before it is refused.
  ///
  /// Ten seconds. A relayed position is already second-hand and already carries
  /// somebody else's drift; past this it is describing where a walking person
  /// used to be, and a dot that is confidently ten metres stale is worse than no
  /// dot at all. Note this is measured in *accumulated* age — the time the
  /// observation spent waiting at every hop — never against a wall clock.
  final Duration staleAfter;

  /// Who we are, so our own position never comes back to us as news.
  final MemberId self;

  RelayRouter({required this.self, this.staleAfter = const Duration(seconds: 10)});

  final Map<MemberId, _Seen> _seen = {};

  int _accepted = 0;
  int _duplicates = 0;
  int _stale = 0;
  int _superseded = 0;

  int get accepted => _accepted;

  /// Forwarded frames dropped because this observation had already arrived by
  /// another path. The expected case in a dense group, not an error.
  int get duplicates => _duplicates;

  /// Dropped for age.
  int get stale => _stale;

  /// Dropped because a first-hand packet from the same member was already in
  /// hand. Counted separately from a duplicate because it means something
  /// different: the relay is doing redundant work that the direct link is
  /// already doing better.
  int get superseded => _superseded;

  /// Whether [fix] should be applied to the estimate.
  ///
  /// [directPeers] is who we are hearing from first-hand right now. A relayed
  /// position for somebody in that set is refused: their own packets are one
  /// composition closer to the truth and arrive more often, and mixing a
  /// second-hand copy in beside them would fold the same walk into the filter
  /// twice at a worse sigma.
  bool accept(RelayedFix fix, {Set<MemberId> directPeers = const {}}) {
    if (fix.origin == self) return false;

    if (fix.age > staleAfter) {
      _stale++;
      return false;
    }

    if (directPeers.contains(fix.origin)) {
      _superseded++;
      return false;
    }

    final seen = _seen[fix.origin];
    if (seen != null && !_isNewer(fix.sequence, seen.sequence)) {
      _duplicates++;
      // The path is still worth remembering even when the observation is not:
      // a shorter route to the same member is the route to prefer next time.
      if (fix.sequence == seen.sequence && fix.hops < seen.hops) {
        _seen[fix.origin] = _Seen(fix.sequence, fix.hops);
      }
      return false;
    }

    _seen[fix.origin] = _Seen(fix.sequence, fix.hops);
    _accepted++;
    return true;
  }

  /// Whether [fix] should be passed on to our own neighbours.
  ///
  /// Only what we accepted, which is what keeps the flood finite: a frame we
  /// refused as a duplicate is a frame that has already been through here, and
  /// forwarding it again is exactly the loop the sequence number exists to
  /// prevent. The caller is still responsible for not sending it straight back
  /// down the link it arrived on — that is a fact about the radio, not about
  /// the message.
  bool shouldForward(RelayedFix fix) =>
      fix.origin != self && _seen[fix.origin]?.sequence == fix.sequence;

  /// How much extra uncertainty to charge a fix for the path it took, metres.
  ///
  /// Each hop composed another frame transform between two people whose shared
  /// origin is however stale their last rendezvous was. There is no way to
  /// measure that from here — the drift lives on somebody else's phone — so this
  /// is a stated assumption rather than a derived number, and it is deliberately
  /// pessimistic: [perHopSigmaM] per hop, added in quadrature.
  ///
  /// Being wrong in the generous direction is the failure that matters. A friend
  /// drawn with too large a ring is a friend the user walks toward and finds; a
  /// friend drawn with too small a ring is the user standing in the wrong place
  /// insisting the app said so.
  static const double perHopSigmaM = 8.0;

  static double inflatedSigma(double sigmaM, int hops) {
    if (hops <= 0) return sigmaM;
    final added = perHopSigmaM * hops;
    return math.sqrt(sigmaM * sigmaM + added * added);
  }

  /// Wrap-aware "is this packet later than that one".
  ///
  /// The sequence is sixteen bits and wraps, so a plain `>` is wrong roughly
  /// once every 65536 packets — about nine hours at 2 Hz, which is exactly the
  /// length of the night this app is for. A gap in the first half of the space
  /// is forward; anything else is a repeat or a reordering.
  static bool _isNewer(int candidate, int against) {
    final gap = (candidate - against) & 0xFFFF;
    return gap != 0 && gap <= 0x8000;
  }
}

class _Seen {
  final int sequence;
  final int hops;
  const _Seen(this.sequence, this.hops);
}
