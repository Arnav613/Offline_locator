import '../model.dart';
import '../types.dart';

/// Watches for the two phones being in the same place, so the app can offer to
/// reset accumulated drift without the user having to think about it.
///
/// ## Why this proposes rather than applies
///
/// A rendezvous reset is the strongest correction in the system, which is
/// exactly why an automatic one is dangerous: it declares the relative vector to
/// be zero, and if the pair were not in fact together, it declares it wrongly
/// with a tight sigma and no way to notice afterwards. The detector therefore
/// raises [proposed] and stops. `Engine` applies a reset only on an explicit
/// [UserAction.rendezvous], whether that came from the "We're together" button
/// or from a user accepting the prompt this raises.
///
/// ## Why RSSI is trusted here and nowhere else
///
/// RSSI is a hopeless distance metric in a crowded room — bodies, walls and
/// antenna orientation move it by more than distance does. It is asked exactly
/// one question here, "are these two phones practically touching", and that is a
/// question it can answer, because at arm's length the signal is tens of dB
/// above what any obstructed path at ten metres produces. The still requirement
/// does the rest of the work: two people who have actually found each other stop
/// walking, and brushing past a stranger's phone in a corridor does not clear a
/// five-second hold.
class RendezvousDetector {
  /// RSSI at or above this is treated as touching distance, dBm.
  final int rssiThreshold;

  /// How long every condition must hold continuously before proposing.
  final Duration stillDuration;

  /// Shortest gap between one accepted reset and the next proposal.
  ///
  /// Without it, a pair standing together after a reset satisfy every condition
  /// continuously and the prompt returns the instant it is dismissed. The
  /// conditions also have to have *broken* since the last acceptance, so this is
  /// a floor on the nagging rate rather than the only guard.
  final Duration reArmInterval;

  RendezvousDetector({
    this.rssiThreshold = -45,
    this.stillDuration = const Duration(seconds: 5),
    this.reArmInterval = const Duration(minutes: 1),
  });

  Micros? _heldSince;
  Micros? _lastAccepted;
  bool _proposed = false;
  int _proposals = 0;

  /// Cleared when a proposal is accepted or dismissed, and set again only when
  /// the conditions actually break.
  ///
  /// Restarting the hold timer instead would not do. The pair are still standing
  /// together for some seconds after they dismiss the prompt — that is why they
  /// were prompted — so a timer alone brings it straight back, and a prompt that
  /// reappears on dismissal is worse than no prompt at all.
  bool _armed = true;

  /// Whether the app should be offering a reset right now.
  bool get proposed => _proposed;

  /// How long every condition has held continuously, or null if some condition
  /// is currently false. Exposed so the UI can show the hold filling rather than
  /// having a button appear from nowhere.
  Duration? heldFor(Micros now) {
    final since = _heldSince;
    if (since == null) return null;
    return Duration(microseconds: now - since);
  }

  int get proposalCount => _proposals;

  /// Feeds the current conditions. Cheap enough to call on every event; the
  /// engine calls it whenever any input to it changes.
  ///
  /// [peer] is the peer's self-reported motion state from its last packet, and
  /// [linked] must be false once that packet is too old to describe the present —
  /// otherwise a peer who walked away while standing still leaves a stale
  /// [MotionState.still] behind and holds half the condition open indefinitely.
  void update({
    required Micros t,
    required bool linked,
    required int? rssi,
    required MotionState self,
    required MotionState peer,
  }) {
    final together = linked &&
        rssi != null &&
        rssi >= rssiThreshold &&
        self == MotionState.still &&
        peer == MotionState.still;

    if (!together) {
      _heldSince = null;
      _proposed = false;
      _armed = true;
      return;
    }

    _heldSince ??= t;
    if (_proposed || !_armed) return;

    if (t - _heldSince! < stillDuration.inMicroseconds) return;

    final last = _lastAccepted;
    if (last != null && t - last < reArmInterval.inMicroseconds) return;

    _proposed = true;
    _proposals++;
  }

  /// Records that a reset was actually applied, which clears the proposal and
  /// starts the re-arm interval.
  void accepted(Micros t) {
    _lastAccepted = t;
    _heldSince = null;
    _proposed = false;
    _armed = false;
  }

  /// Dismisses the current proposal without recording a reset. The conditions
  /// must break and re-form before another one is raised, which is what stops a
  /// dismissed prompt reappearing on the next sensor batch.
  void dismiss() {
    _proposed = false;
    _heldSince = null;
    _armed = false;
  }

  void reset() {
    _heldSince = null;
    _lastAccepted = null;
    _proposed = false;
    _proposals = 0;
    _armed = true;
  }
}
