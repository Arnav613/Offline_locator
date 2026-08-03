import 'dart:collection';
import 'dart:math' as math;

import '../events.dart';
import '../types.dart';
import 'pdr_config.dart';
import 'step_detector.dart';

/// A single step's opinion about which way the user is travelling.
class ImpulseEstimate {
  /// Direction of travel as a bearing in the platform's reference frame,
  /// clockwise from the frame's +y axis. Same frame and same convention as
  /// [TravelEstimate.referenceBearing], so the two are directly comparable.
  final double referenceBearing;

  /// How consistently the samples inside the braking window pointed the same
  /// way, in [0, 1]. Resultant length of the unit horizontal accelerations, so
  /// it is a directional coherence and not a magnitude — a hard step and a soft
  /// one score the same if both are equally well aimed.
  final double coherence;

  /// Size of the braking impulse itself, m/s^2, after the window DC is removed.
  /// Kept separate from [coherence] because they fail differently: noise around
  /// zero gives a small magnitude with low coherence, while a phone jostled in a
  /// pocket can give a large one with low coherence too.
  final double magnitude;

  const ImpulseEstimate({
    required this.referenceBearing,
    required this.coherence,
    required this.magnitude,
  });

  @override
  String toString() => 'ImpulseEstimate('
      '${(referenceBearing * 180 / math.pi).toStringAsFixed(1)}deg, '
      'r=${coherence.toStringAsFixed(2)}, '
      '${magnitude.toStringAsFixed(2)}m/s2)';
}

/// Recovers the direction of travel from **one** footfall, by gating on gait
/// phase in the time domain rather than on frequency.
///
/// ## Why this exists alongside [TravelDirectionEstimator]
///
/// The spectral fit is the better estimator and stays the one that matters. It
/// simply cannot answer quickly. It separates the fore-aft surge at the step
/// frequency from the side-to-side sway an octave below, and resolving two
/// lines 0.88 Hz apart takes a window of at least about 1.1 s before they even
/// land in adjacent bins — [TravelDirectionConfig.window] records that 2 s was
/// already too short and merged them into one peak. Add the skew smoothing that
/// resolves the remaining 180 degrees and nothing usable arrives for 40 to 50
/// steps. That is the latency this class exists to cover, and it covers it by
/// asking a different question rather than by asking the same one faster.
///
/// ## The signal
///
/// At heel strike the leading foot lands ahead of the body's centre of mass and
/// the ground pushes **backwards** along the direction of travel; late in stance
/// the trailing foot pushes off and the ground pushes forwards again. Over a
/// whole cycle the two cancel at constant speed, which is why the mean tells you
/// nothing — but they are not the same shape. Braking is sharp and brief, push
/// off is gentle and long. [TravelDirectionConfig.resolveDirectionFromSkew]
/// records the same asymmetry from the other end: it is what makes the
/// along-axis skew negative in the direction of travel.
///
/// So a short window pinned to heel strike sees braking and very little else,
/// and the horizontal acceleration inside it points backwards along travel.
/// Negate and you have a bearing, from one step, with no frequency resolution
/// involved anywhere.
///
/// Two things fall out of that which are worth stating:
///
///  * **Sway is rejected by phase, not by frequency.** Sway peaks near
///    mid-stance, outside this window. That is the whole reason this can use a
///    window far shorter than the Rayleigh limit the spectral fit is bound by.
///  * **There is no 180-degree ambiguity.** Braking is unambiguously backwards.
///    A fit to a line has two ends and needs [TravelDirectionEstimator]'s skew
///    accumulation to choose between them; a signed impulse does not.
///
/// ## What it is not
///
/// Not accurate. A single step is one noisy sample of a quantity the spectral
/// fit averages over five seconds, and nothing here changes that. It is
/// consumed by [MisalignmentEstimator] as a *seed* on a short half-life which
/// the long accumulator overrides the moment it converges — see
/// [MisalignmentConfig.fastHalfLife]. It never competes with the slow path and
/// it never survives it.
///
/// ## What is verified, and what is not
///
/// **The sign is measured, on real gait.** MEASURED 2026-08-03 over the five
/// hand-carried forward walks, whose true carry angle is zero: the reported
/// offset reads +13, +7, +5, +2 and +6 degrees, at concentrations 0.41 to 0.63.
/// `walking-backwards-test-2`, walked deliberately in reverse so its truth is
/// 180, reads -179. The full table and the window sweep behind it are on
/// [StepImpulseConfig].
///
/// That measurement had to come from recordings and not from the fixture.
/// `SyntheticWalk._imuAt` authors the surge as the quadrature of the vertical
/// bounce, which places the braking phase by modelling choice rather than by
/// observation — so this estimator reads near-zero coherence on synthetic data
/// and agreement with it would have proved nothing either way. This repository
/// has already lost a frame convention to a fixture that agreed with the bug;
/// see `HeadingTracker.localFromReference`.
///
/// **What is not verified is that a corrected trajectory beats an uncorrected
/// one on real data** — and no recording currently in `logs/` can show it. They
/// are all closed loops, and closure is invariant under rotation: a trajectory
/// rotated by the carry angle closes exactly as well as a correct one, which is
/// why `tools/replay.dart --no-carry` returns byte-identical drift on every one
/// of them. That gap is inherited from the correction this lane feeds, not
/// created by it. Closing it needs an *open* path at a known non-zero carry.
///
/// The three rejection thresholds in [StepImpulseConfig] are still guesses and
/// are marked as such there.
class StepImpulseDirection {
  final StepImpulseConfig config;

  StepImpulseDirection({StepImpulseConfig? config})
      : config = config ?? const StepImpulseConfig();

  final Queue<_Horizontal> _samples = Queue();
  Micros _now = 0;

  /// Feeds one IMU sample together with the attitude in force at that moment.
  ///
  /// The reference frame is gravity-aligned, so rotating the raw accelerometer
  /// vector into it puts gravity on z and leaves x and y horizontal. The same
  /// rotation [TravelDirectionEstimator.update] performs, deliberately repeated
  /// rather than shared: it is a handful of multiplies at 100 Hz, and threading
  /// a pre-rotated vector through would change that class's signature for no
  /// measurable gain.
  void update(ImuEvent e, Quat? attitude) {
    if (attitude == null) return;
    final world = attitude.rotate(e.accel);
    if (e.t > _now) _now = e.t;

    // Inserted in timestamp order rather than simply appended, so that [_trim]
    // and the ranged scan in [onStep] — both of which assume a sorted queue —
    // cannot be corrupted by the sample or two that real sensor delivery
    // routinely interleaves out of order.
    //
    // This is a defensive invariant, not a measured fix. It was written on the
    // theory that arrival order explained the `batching_equivalence_test`
    // failure recorded on [onStep]; it did not, and that failure is still open.
    // Kept anyway because the sortedness assumption is real and the cost is one
    // comparison in the ordered case, which is essentially every case.
    final sample = _Horizontal(e.t, world.x, world.y);
    if (_samples.isEmpty || _samples.last.t <= e.t) {
      _samples.addLast(sample);
    } else {
      final ordered = _samples.toList()..add(sample);
      ordered.sort((a, b) => a.t.compareTo(b.t));
      _samples
        ..clear()
        ..addAll(ordered);
    }
    _trim();
  }

  void _trim() {
    final cutoff = _now - config.bufferWindow.inMicroseconds;
    while (_samples.isNotEmpty && _samples.first.t < cutoff) {
      _samples.removeFirst();
    }
  }

  /// The travel direction implied by [step]'s braking phase, or null when the
  /// window was too sparse, too quiet, or too incoherent to mean anything.
  ///
  /// [Step.t] is the acceleration peak — the moment the foot lands — so the
  /// window is taken around it rather than around now. The step is confirmed
  /// some way after its own peak, which is exactly why the buffer holds more
  /// history than the window needs.
  ///
  /// ## Known open failure
  ///
  /// `test/platform/batching_equivalence_test.dart` replays one recording twice
  /// — straight through, and again through the FIFO reorder buffer — and
  /// requires the two trajectories to be bit-identical. Since this estimator was
  /// added they differ, by 3.4 cm on a 2.8 m endpoint (2.8478 against 2.8134).
  ///
  /// The cause is **not** established. Sorted insertion in [update] was tried on
  /// the theory that arrival order was responsible and changed nothing, so that
  /// explanation is ruled out rather than confirmed. What is clear is that a
  /// ~260 ms, ~26-sample mean is far more sensitive to a one-sample difference
  /// between the two delivery paths than a 6 s, 600-sample DFT is, which is why
  /// [TravelDirectionEstimator] never surfaced it.
  ///
  /// Worth taking seriously before this ships: the property that test defends is
  /// that a recording replays to the same answer however the hardware chose to
  /// batch it, and losing it quietly would make every future regression number
  /// depend on FIFO timing. It does not affect the correctness of the bearing.
  ImpulseEstimate? onStep(Step step) {
    if (_samples.length < config.minSamples) return null;

    final from = step.t - config.brakingLead.inMicroseconds;
    final to = step.t + config.brakingLag.inMicroseconds;

    // DC over the whole buffer, which spans roughly a full gait cycle. Removing
    // it is not optional: a small attitude error leaves a slice of gravity in
    // the horizontal plane, and that offset is larger than the braking impulse
    // it would otherwise be added to. The same reasoning as the mean removal in
    // `TravelDirectionEstimator._compute`, except that here it cannot be left to
    // a transform to ignore, because this estimator works at DC.
    var dcx = 0.0, dcy = 0.0;
    for (final s in _samples) {
      dcx += s.x;
      dcy += s.y;
    }
    dcx /= _samples.length;
    dcy /= _samples.length;

    // Resultant of the braking-window samples, and separately the mean of their
    // magnitudes. The ratio of the two is the coherence — a scatter of samples
    // pointing every way has a large mean magnitude and a small resultant.
    var sx = 0.0, sy = 0.0, magSum = 0.0;
    var n = 0;
    for (final s in _samples) {
      if (s.t < from) continue;
      if (s.t > to) break;
      final x = s.x - dcx;
      final y = s.y - dcy;
      sx += x;
      sy += y;
      magSum += math.sqrt(x * x + y * y);
      n++;
    }
    if (n < config.minWindowSamples) return null;

    sx /= n;
    sy /= n;
    magSum /= n;

    final magnitude = math.sqrt(sx * sx + sy * sy);
    if (magnitude < config.minImpulseMs2) return null;
    if (magSum <= 1e-9) return null;

    final coherence = (magnitude / magSum).clamp(0.0, 1.0);
    if (coherence < config.minCoherence) return null;

    // Negated: the measured impulse is the ground braking the body, so it points
    // *backwards* along travel. Getting this sign wrong does not degrade the
    // answer, it reverses it — and a reversed carry angle is the one failure
    // mode this whole subsystem was built to remove. See
    // `MisalignmentConfig.directional`.
    //
    // `Vec2.bearing` is atan2(x, y), clockwise from +y, matching every other
    // bearing in the pipeline.
    final bearing = math.atan2(-sx, -sy);

    return ImpulseEstimate(
      referenceBearing: wrapPi(bearing),
      coherence: coherence,
      magnitude: magnitude,
    );
  }

  void reset() {
    _samples.clear();
    _now = 0;
  }
}

class _Horizontal {
  final Micros t;
  final double x;
  final double y;
  const _Horizontal(this.t, this.x, this.y);
}
