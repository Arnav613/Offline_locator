import 'dart:math' as math;

import '../types.dart';

/// Which signal a reported quantity came from.
///
/// Declaration order is best-to-worst and is load-bearing: `Engine._computeTier`
/// maps it onto [RangingTier], whose own order drives the degradation haptic.
enum EstimateSource {
  /// UWB time-of-flight. Centimetres in line of sight, and nothing like that
  /// through a leg — see [RelativeSolution] for why that distinction has to be
  /// carried in the sigma rather than assumed away.
  uwb,

  /// Both phones' GNSS fixes, differenced. The only source whose error does not
  /// grow with the length of the night.
  satellites,

  /// BLE signal strength. Offers a distance and never a direction.
  radio,

  /// Dead reckoning. Always available, always degrading.
  steps,
}

/// One source's offer of a distance, with what it is willing to claim for it.
///
/// A source that cannot currently justify a number simply does not produce a
/// candidate. That is the whole eligibility mechanism: there is no "disabled"
/// flag anywhere below, because a source that should not be trusted right now
/// is one that did not offer.
class RangeCandidate {
  final EstimateSource source;

  /// Separation, metres.
  final double rangeM;

  /// One-sigma on [rangeM], metres. This is the number the selection is made
  /// on, so a source that inflates it honestly loses, and that is the point.
  final double sigmaM;

  const RangeCandidate(this.source, this.rangeM, this.sigmaM);

  /// Whether this is a number at all. Guards the arithmetic in [_best] against
  /// a source that produced a NaN rather than declining to offer.
  bool get usable =>
      rangeM.isFinite && rangeM >= 0 && sigmaM.isFinite && sigmaM > 0;

  @override
  String toString() => '${source.name} ${rangeM.toStringAsFixed(1)}m '
      '+-${sigmaM.toStringAsFixed(1)}';
}

/// One source's offer of a direction, as a bearing in **our own local frame**,
/// radians clockwise from our frame's arbitrary north.
///
/// Every source that produces one has already converted into that frame — the
/// caller does the conversion, because only the caller knows what the number
/// started as (a device-frame azimuth, a true-north bearing, a filter state).
class BearingCandidate {
  final EstimateSource source;
  final double bearingRad;
  final double sigmaRad;

  const BearingCandidate(this.source, this.bearingRad, this.sigmaRad);

  bool get usable =>
      bearingRad.isFinite && sigmaRad.isFinite && sigmaRad > 0;

  @override
  String toString() => '${source.name} '
      '${(bearingRad * 180 / math.pi).toStringAsFixed(0)}deg '
      '+-${(sigmaRad * 180 / math.pi).toStringAsFixed(0)}';
}

/// How far away the peer is and which way, each taken from whichever source
/// currently measures it best.
///
/// ## Why the two are chosen separately
///
/// The sources do not fail together, and two of them cannot answer both
/// questions at all. Signal strength at touching distance is the best *distance*
/// in the system and has no direction in it whatsoever. A GNSS pair standing
/// still knows its separation perfectly well and cannot say which way that is,
/// because the rotation onto our local frame is fitted from walking. UWB in a
/// pocket is the mirror image: the platform declines to give a direction, which
/// is precisely the condition under which its distance also stopped being
/// trustworthy.
///
/// Taking both numbers from a single winner throws away the good half of every
/// one of those cases. Choosing per quantity keeps it, at the cost of the
/// reported vector no longer having a single provenance — which is why both
/// [range] and [bearing] carry their own.
///
/// ## Why minimum sigma, and not a table
///
/// A fixed ordering has to be wrong somewhere, because the sources cross over.
/// Dead reckoning a few seconds after a rendezvous is good to half a metre and
/// beats any GNSS fix ever taken; twenty minutes later the same estimator is
/// worth tens of metres and loses to one. No static rank expresses that, and a
/// rank that ignores it discards the better answer in whichever regime it got
/// wrong. Comparing stated uncertainties expresses it exactly, and it costs
/// nothing extra, since every source in this app already reports a sigma
/// because the filter needed one.
///
/// The one thing sigma comparison cannot express is *where a source is entitled
/// to speak*, which is a statement about physics rather than about precision.
/// That lives in the eligibility rules at the call site: a source outside its
/// envelope either offers an honestly inflated sigma or does not offer.
class RelativeSolution {
  /// The winning distance, or null when no source offered one.
  final RangeCandidate? range;

  /// The winning direction, or null — which is the normal indoor case, and is
  /// why the UI must be able to say "about 40 m away" with no arrow at all.
  final BearingCandidate? bearing;

  const RelativeSolution({this.range, this.bearing});

  static const RelativeSolution none = RelativeSolution();

  double? get rangeM => range?.rangeM;
  double? get bearingRad => bearing?.bearingRad;
  EstimateSource? get rangeSource => range?.source;
  EstimateSource? get bearingSource => bearing?.source;

  /// One-sigma on the distance, metres. Infinite when nothing offered one, so
  /// arithmetic downstream stays defined without a null check at every use.
  double get rangeSigmaM => range?.sigmaM ?? double.infinity;

  /// One-sigma on the direction, radians. Pi when unknown — half a turn either
  /// way is the honest description of "no idea", and it makes the uncertainty
  /// cone drawn from it cover everything, which is what should happen.
  double get bearingSigmaRad => bearing?.sigmaRad ?? math.pi;

  /// Whether anything at all is known about where the peer is.
  bool get isEmpty => range == null && bearing == null;

  /// The peer's position in our local frame, recomposed from the two winners.
  ///
  /// Null unless *both* were chosen: a distance with no direction is not a
  /// point, and placing it at an arbitrary bearing would invent the one number
  /// the user acts on. Everything that needs the distance alone should read
  /// [rangeM], which survives on its own.
  ///
  /// Note this is the only place the two halves are allowed to recombine, and
  /// that the result is generally not any single source's own vector — a
  /// Bluetooth distance at a satellite bearing is a real composite that neither
  /// source could have produced.
  Vec2? get vector {
    final r = range;
    final b = bearing;
    if (r == null || b == null) return null;
    // Bearings run clockwise from +y here; see [Vec2.bearing], which this is
    // the exact inverse of.
    return Vec2(r.rangeM * math.sin(b.bearingRad),
        r.rangeM * math.cos(b.bearingRad));
  }

  /// Picks the best-determined candidate for each quantity, independently.
  ///
  /// Ties break toward the earlier candidate, so callers should offer in
  /// best-to-worst order — it only matters when two sources claim identical
  /// sigmas, which in practice means two defaults collided and the better-ranked
  /// source is the right answer.
  static RelativeSolution select(
    Iterable<RangeCandidate> ranges,
    Iterable<BearingCandidate> bearings,
  ) {
    RangeCandidate? bestRange;
    for (final c in ranges) {
      if (!c.usable) continue;
      if (bestRange == null || c.sigmaM < bestRange.sigmaM) bestRange = c;
    }

    BearingCandidate? bestBearing;
    for (final c in bearings) {
      if (!c.usable) continue;
      if (bestBearing == null || c.sigmaRad < bestBearing.sigmaRad) {
        bestBearing = c;
      }
    }

    return RelativeSolution(range: bestRange, bearing: bestBearing);
  }

  @override
  String toString() => 'RelativeSolution(range: $range, bearing: $bearing)';
}
