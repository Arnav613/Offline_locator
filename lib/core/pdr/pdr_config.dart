/// Tunables for the dead-reckoning pipeline.
///
/// These are the numbers the replay harness sweeps.
///
/// **Every constant here carries its provenance.** Either it says what was
/// measured, from which recording and when, or it says `STILL A GUESS`. That is
/// not documentation for its own sake: the single worst bug found so far — the
/// motion classifier discarding 62% of a real fifteen-minute walk — happened
/// because thresholds taken from the author's own simulation looked exactly like
/// thresholds taken from a measurement, and nothing in the file distinguished
/// them. An unmeasured constant that is *labelled* unmeasured is a known risk; an
/// unmeasured constant that looks measured is a trap.
///
/// Measured so far, all from `logs/2026-08-01_183725.olog` (2026-08-01, Samsung
/// A55 hand-carried, 15m42s, six laps of an 85x50 m building):
/// the walking accelerometer envelope, cadence irregularity and heading spread.
/// Everything about step *length*, step detection sensitivity and the magnetic
/// gate is still waiting on the counted-step and watch-off recordings.
class PdrConfig {
  final StepDetectorConfig stepDetector;
  final MotionClassifierConfig motion;
  final StepLengthConfig stepLength;
  final HeadingConfig heading;
  final TravelDirectionConfig travel;
  final MisalignmentConfig misalignment;
  final StepImpulseConfig stepImpulse;

  const PdrConfig({
    this.stepDetector = const StepDetectorConfig(),
    this.motion = const MotionClassifierConfig(),
    this.stepLength = const StepLengthConfig(),
    this.heading = const HeadingConfig(),
    this.travel = const TravelDirectionConfig(),
    this.misalignment = const MisalignmentConfig(),
    this.stepImpulse = const StepImpulseConfig(),
  });
}

/// Tunables for estimating how far the phone is rotated from the direction of
/// travel, and for noticing when that changes.
///
/// The constants controlling *accumulation* — [minCoherence], [halfLife],
/// [minConfidence] — are measured, from the banding and arrival rates recorded
/// on their own doc comments. The constants controlling *carry-change
/// detection* remain guesses, and are marked as such individually.
///
/// [enabled] became true on 2026-08-03, when the axis ambiguity that had blocked
/// it was resolved; see [axisResolved].
class MisalignmentConfig {
  /// Whether the estimate is allowed to steer displacement.
  ///
  /// When false the estimator still runs and still reports, so its numbers
  /// appear in logs and on the debug screen and can be scored against a
  /// recording — it simply does not touch position.
  final bool enabled;

  /// Whether anything has established which of the fitted axes is the direction
  /// of travel. **[enabled] alone must not be able to steer without it** — that
  /// pairing is the point of keeping two flags rather than one.
  ///
  /// **True since 2026-08-03.** The question is no longer answered by a test
  /// applied to an ambiguous fit; it is answered by the fit itself. See
  /// [TravelDirectionEstimator] — the travel axis is now defined as the
  /// horizontal direction carrying the most energy at the *step* frequency, and
  /// only the fore-aft surge oscillates there. The sway runs at the stride
  /// frequency, half of it. There is no longer a quarter turn to guess at.
  ///
  /// Measured against hand-carried logs, where the truth is zero, the reported
  /// carry angle went from −87.3, −77.6, +83.7, −79.6 degrees with the sign
  /// flipping between runs, to +0.6 through +14.8 with the sign stable. The
  /// per-log table is on [TravelDirectionEstimator].
  ///
  /// Three tests preceded this and **two of them failed**. Recorded so that
  /// neither is tried a third time:
  ///
  ///  * *Amplitude ratio across/along the phone's forward axis*. Circular.
  ///    Writing the carry angle as θ and the surge and sway amplitudes as σs and
  ///    σl, that ratio is
  ///    `sqrt((sin²θ·σs² + cos²θ·σl²) / (cos²θ·σs² + sin²θ·σl²))` — it equals
  ///    the gait ratio σl/σs only at θ=0, is exactly 1.0 at θ=45° whatever the
  ///    gait, and *inverts* at θ=90°. It measures the very angle it is being
  ///    asked to resolve, and only reads true where the correction is
  ///    unnecessary. A dead band built on it rejected everything at θ=45° and
  ///    would have turned the wrong way near θ=90°.
  ///
  ///  * *Skewness along the axis* ([TravelEstimate.forwardSkew]), which is
  ///    rotation-invariant and so not circular. On the hand-carried logs, where
  ///    the phone points along travel and the two axes are therefore known, the
  ///    ratio of |skew| on the surge axis to |skew| on the sway axis separated
  ///    them on only 4 of 14 logs, with a median of 1.25 and two logs inverted.
  ///    Not a discriminator.
  ///
  ///  * *Frequency*, which is what worked. Rotation-invariant like skewness, so
  ///    not circular, but unlike skewness it separates: as an explicit energy
  ///    ratio R = power(f) / power(f/2) it picks the phone's forward axis over
  ///    its lateral axis on 84-92% of windows of the clean hand-carried logs.
  ///    Folding it into the fit rather than applying it as a test afterwards is
  ///    strictly better, because the maximiser then cannot land on the sway at
  ///    all.
  final bool axisResolved;

  /// Whether the carry angle is accumulated as a *direction* rather than an
  /// axis, giving an answer over the full circle instead of (-90, +90].
  ///
  /// **True since 2026-08-03**, and it is downstream of
  /// [TravelDirectionConfig.resolveDirectionFromSkew] — with the travel axis
  /// still 180-degree ambiguous this had to be false, because samples half a
  /// turn apart would cancel instead of agreeing.
  ///
  /// What it buys is the case that was previously unreachable. Accumulated
  /// axially the estimate cannot tell +90 from -90 — they are the same axis —
  /// and MEASURED 2026-08-03 on a straight synthetic walk that showed up as a
  /// coin flip: a phone held at +90 came out with the whole path reversed 179.7
  /// degrees while -90 came out correct to 0.3, with which one won decided by
  /// the seed rather than by anything physical. A phone held sideways in a
  /// pocket is exactly that case.
  ///
  /// The cost is that a wrong sample is now half a turn out rather than
  /// invisible, which is why [MisalignmentEstimator.addStep] refuses samples
  /// whose direction the skew has not resolved.
  final bool directional;

  /// Travel coherence below which a sample is not worth accumulating.
  ///
  /// RAISED 2026-08-03 from 0.60, and the whole character of this constant
  /// changed with it. Under the covariance fit the top band was the only one
  /// carrying signal *and* held under 10% of samples, so the gate bought quality
  /// at a punitive duty cycle. Under the spectral fit the same gate buys quality
  /// **and** keeps most of the data, because a clean walking window now scores
  /// near 1.
  ///
  /// MEASURED 2026-08-03, misalignment concentration by band, hand-carried logs
  /// whose true carry angle is zero:
  ///
  ///     band        test-1        100-steps     100-steps-2   backwards
  ///     0.15-0.30   r=.119  +27   r=.293  -18   r=.254  -67   r=.769  +53
  ///     0.30-0.45   r=.215  -11   r=.333   -9   r=.064  -16   r=.518  +64
  ///     0.45-0.60   r=.293  -17   r=.554  -13   r=.131  +24   r=.451  +66
  ///     0.60-0.80   r=.294   +5   r=.420   -0   r=.357   +0   r=.446  +34
  ///     0.80-1.01   r=.499   +1   r=.717   +3   r=.696   +9   r=.712   +5
  ///
  /// The top band is both the most concentrated and the only one whose mean
  /// lands on the truth. Below 0.80 the mean wanders by tens of degrees even
  /// where the concentration looks respectable, which is the more dangerous
  /// failure — a confident wrong answer.
  ///
  /// The duty cycle is now the *opposite* of a cost: that band holds 79-90% of
  /// samples (30584 of 38766 on test-1, 10343 of 11496 on 100-steps).
  final double minCoherence;

  /// Time for a sample's influence to halve.
  ///
  /// CUT 2026-08-03 from 300 s, because the arrival rate this was set against
  /// changed by more than an order of magnitude. Under the covariance fit, with
  /// a 0.60 gate that under 10% of samples cleared, accepted samples arrived at
  /// **0.107/s** and 300 s was needed to hold roughly 30 of them. Under the
  /// spectral fit with a 0.80 gate that 80-90% of walking samples clear, they
  /// arrive at roughly **1.0/s** — about one per step — so 30 s holds a
  /// comparable 30 to 45.
  ///
  /// Leaving it at 300 s would have held some 450 samples, which is not a more
  /// careful average but a slower one: it is the memory that decides how long a
  /// stale carry angle keeps steering after the phone has been moved, and that
  /// is a lag the user feels directly.
  final Duration halfLife;

  /// Concentration and sample count below which the estimate is not trusted to
  /// steer anything. Both must be met.
  ///
  /// [minConfidence] is the real quality test; [minSamples] only stops a handful
  /// of agreeing samples reading as certainty.
  ///
  /// The convergence cost this used to carry is gone. At the old 0.107
  /// samples/s, 25 samples took around 240 s of walking before the correction
  /// could engage; at the roughly 1.0/s the spectral fit delivers it takes about
  /// 25 s. Nothing about the count changed — the underlying coherence did,
  /// which the old note correctly said was the only thing that could.
  final double minConfidence;
  final int minSamples;

  /// How far the phone's own orientation may shift, radians, before the carry is
  /// presumed to have changed.
  ///
  /// Measured on gravity in the body frame, which is unaffected by turning: only
  /// the phone moving *within* the hand or pocket registers. Roughly 35 degrees.
  final double orientationChangeRad;

  /// How long an orientation shift must persist to count, so that a single
  /// stride's arm swing does not trigger a reset.
  final Duration orientationChangeWindow;

  /// How far the recent misalignment may sit from the long-run estimate, radians,
  /// before a carry change is declared on statistical grounds alone. Catches
  /// re-pocketing at a new angle in the same orientation, which gravity misses.
  ///
  /// LOWERED 2026-08-03 from 0.6, and it had to be: the change is not a
  /// re-tuning but a re-calibration, because [directional] changed what the
  /// number means. Under axial accumulation a carry that moved by 70 degrees
  /// moved the *doubled* angle by 140, so the short and long windows flew apart
  /// and the detector fired easily. Accumulated directionally the same event
  /// separates them by 70, both windows track it, and at 0.6 the gap never
  /// opened at all — MEASURED: zero fires on a synthetic re-pocketing that the
  /// axial version caught, and the walk was then rotated as a single segment,
  /// costing 33.9 degrees of bearing against 2.8 before.
  ///
  /// MEASURED 2026-08-03 by sweep. Bearing error after a 70-degree re-pocket,
  /// against false fires on a steady carry and on the real 16-minute walk:
  ///
  ///     threshold   re-pocket        steady 0/45   real 16-min walk
  ///     0.60        0 fires  -33.9      none       0 changes
  ///     **0.45**    1 fire   -11.3      none       0 changes
  ///     0.40        1 fire    -8.4      none       1 change
  ///     0.35        1 fire    -6.4      none       2 changes
  ///     0.25        2 fires   -2.5      none       3 changes
  ///
  /// 0.45 is the largest value that still catches the event, and the smallest
  /// that leaves the real walk alone — below it the detector starts inventing
  /// carry changes on a phone that never moved. The residual 11.3 degrees is the
  /// price of that boundary, and it is worse than the 2.8 the axial version
  /// managed on this one case. That is the honest trade for an estimate that
  /// covers the full circle instead of stopping at +-90.
  final double carryChangeThreshold;

  /// Samples the short window must hold before it is allowed to out-vote the
  /// long-run estimate.
  final int carryChangeMinSamples;

  /// Half-life of the short window used for that comparison.
  ///
  /// CUT 2026-08-03 from 90 s, for the same reason as [halfLife] and by the same
  /// ratio. The old note's reasoning still holds exactly as written — the floor
  /// is the data rate, and a window holding one sample has a concentration of 1
  /// by construction and means nothing — but the data rate moved from 0.107/s to
  /// roughly 1.0/s, so the 90 s that held about ten samples becomes 12 s.
  ///
  /// This is the constant that decides how fast a phone turned in the hand is
  /// noticed when the turn was a pure yaw, which gravity cannot see and so
  /// [CarryChangeReason.orientation] never fires on. It must stay comfortably
  /// shorter than [halfLife] or the two windows track together and the detector
  /// never fires, which is the failure the old note records.
  final Duration carryChangeHalfLife;

  /// Heading sigma, radians, assumed while no trusted estimate exists — after a
  /// carry change, or before the first one converges.
  ///
  /// Charged to position variance so the confidence cone opens honestly rather
  /// than the estimate quietly continuing at full confidence on a heading that
  /// is known to be missing a correction.
  final double unconvergedSigmaRad;

  /// Whether the single-step seed from [StepImpulseDirection] may stand in for
  /// the long accumulator while that one is still converging.
  ///
  /// The switch exists so a recorded log can be replayed both ways without
  /// touching code, which is the only way to tell whether an answer that arrives
  /// in three steps is better than no answer for forty. Off, this whole subsystem
  /// is inert and the estimator behaves exactly as it did before it existed.
  final bool fastEnabled;

  /// Half-life of the seed accumulator.
  ///
  /// This is the constant that decides whether the lane is safe, and the reason
  /// is not the one it was first set for. It was 4 s on the argument that a seed
  /// should forget quickly; what 4 s actually did was let a two-or-three-step
  /// transient — a corner, a turnaround, a scuffed step — dominate the window and
  /// steer on it.
  ///
  /// MEASURED 2026-08-03. RMS of the offset the lane actually steered with,
  /// against a truth of zero, over the six known-carry logs. `first` is the
  /// median step number at which the lane first engaged:
  ///
  ///     halfLife  worst  mean  first  |  015738 020115 020312 20-east 16-min testing-1
  ///        4 s      82    35     4    |    23     10     11     22      63     82
  ///        8 s      91    35     4    |    20      9      8     19      62     91
  ///     **12 s**    64    24     4    |    20      8      7     18      64     26
  ///       20 s      66    24     4    |    19      8      6     17      66     27
  ///       30 s      62    23     4    |    20      7      6     17      62     27
  ///
  /// `testing-1` — the back-and-forth walk this repository already keeps as its
  /// hard case, see [TravelDirectionConfig.minSkewAgreement] — goes from 82
  /// degrees to 26 across that change. Its *raw* per-step samples were never the
  /// problem: they read +15 degrees at r=0.34. The 82 was entirely the four-second
  /// window believing a handful of turnaround steps.
  ///
  /// **Lengthening it costs nothing in latency**, which is the non-obvious part
  /// and the reason 12 s is affordable at all. Engagement is gated by
  /// [fastMinSamples], not by the half-life, so the median first engagement stays
  /// at step 4 in every row. Past 12 s the table flattens; the shortest window
  /// that has stopped improving is the one to take, because it is also the one
  /// that reacts fastest to a genuine change of carry.
  final Duration fastHalfLife;

  /// Samples and concentration the seed lane needs before it may steer.
  ///
  /// [fastMinSamples] is the number the whole feature turns on. Two steps that
  /// agree on a direction is genuinely weak evidence, and it is accepted anyway
  /// because the alternative on offer is not a better estimate, it is *no*
  /// correction at all for another forty steps — during which displacement is
  /// accumulating along a heading known to be wrong.
  ///
  /// MEASURED 2026-08-03: raising it buys nothing and costs latency. At the 4 s
  /// half-life it was first swept under, worst-case steering error was 99, 100,
  /// 102, 102, 102 degrees for 2, 3, 4, 5, 6 samples while the median first
  /// engagement went 4, 5, 6, 9, 11. The safety it looks like it should buy comes
  /// from [fastHalfLife] instead, which buys it without the latency.
  ///
  /// **[fastMinConfidence] is a much weaker gate than it looks and must not be
  /// leaned on.** Concentration is biased hard upward at small n — two samples 60
  /// degrees apart still score 0.87, and under pure noise the expected resultant
  /// is about `0.886/sqrt(n)`, so at n=2 a threshold below 0.63 rejects nothing
  /// at all. MEASURED at the 4 s half-life, raising it 0.55 -> 0.70 -> 0.80 made
  /// the worst case *worse* — 99 -> 119 -> 157 degrees — because a tighter gate
  /// selects for runs of samples that agree strongly with each other, and a
  /// confidently reversed window is exactly that. 0.55 is kept as a floor against
  /// outright scatter and nothing more is asked of it.
  final int fastMinSamples;
  final double fastMinConfidence;

  /// Heading sigma charged while the seed lane is the only thing steering,
  /// radians.
  ///
  /// Between [unconvergedSigmaRad] and nothing, because that is honestly where
  /// the knowledge sits: better than no correction, much worse than a converged
  /// one. Charging zero here would be the real error — it would let a two-sample
  /// estimate open the same tight confidence cone as a two-hundred-sample one.
  final double fastSigmaRad;

  const MisalignmentConfig({
    this.enabled = true,
    this.axisResolved = true,
    this.directional = true,
    this.minCoherence = 0.80,
    this.halfLife = const Duration(seconds: 30),
    this.minConfidence = 0.5,
    this.minSamples = 25,
    this.orientationChangeRad = 0.6,
    this.orientationChangeWindow = const Duration(milliseconds: 1500),
    this.carryChangeThreshold = 0.45,
    this.carryChangeMinSamples = 12,
    this.carryChangeHalfLife = const Duration(seconds: 12),
    this.unconvergedSigmaRad = 0.7,
    this.fastEnabled = true,
    this.fastHalfLife = const Duration(seconds: 12),
    this.fastMinSamples = 2,
    this.fastMinConfidence = 0.55,
    this.fastSigmaRad = 0.35,
  });
}

/// Tunables for the single-step travel direction seed.
///
/// The window placement is MEASURED; the three rejection thresholds are not and
/// say so individually. Sized from a 1.75 steps/s cadence, which gives a 571 ms
/// gait cycle and roughly 340 ms of stance.
///
/// MEASURED 2026-08-03 over the six logs whose true carry angle is known — five
/// hand-carried forward walks plus the 16-minute walk, all truth 0. Reported
/// carry from the raw per-step samples, as `mean degrees / concentration`:
///
///     lead  lag | worst |  015738     020115     020312     20-east    16-min     testing-1
///        0   80 |  176  |  -169/0.07  -141/0.07    +8/0.27   -51/0.18  -176/0.09  -115/0.03
///        0  140 |  141  |  -141/0.02   -20/0.03    +6/0.31   -34/0.30   -69/0.02   -20/0.01
///       60  140 |   16  |    +8/0.54    +7/0.55    +5/0.74    -6/0.66    +7/0.35   +16/0.26
///     **120  140** |   15  |  +13/0.55    +7/0.58    +5/0.63    +2/0.53    +6/0.41   +15/0.34
///      120  340 |   19  |  +12/0.55    +7/0.56    +4/0.63    -2/0.55    +5/0.41   +19/0.32
///
/// Two things worth taking from that table.
///
/// **The window must open before the peak.** At `lead = 0` the answer is not
/// merely noisier, it is wrong by 140 to 176 degrees with the concentration
/// collapsed to 0.02-0.09 — the estimator is reading push-off instead of
/// braking and reporting the reverse. That is the failure this whole subsystem
/// is most exposed to, and it is a 60 ms difference away.
///
/// **This is where the sign convention was verified.** Not against the synthetic
/// fixture, which cannot settle it: `SyntheticWalk._imuAt` authors the surge as
/// the quadrature of the vertical bounce, so its braking phase is a modelling
/// choice rather than a measurement, and agreeing with it would prove nothing.
/// The claim rests on the five forward walks reading within 13 degrees of zero
/// and `walking-backwards-test-2` reading -179 against a truth of 180.
class StepImpulseConfig {
  /// How much horizontal history is retained, which must comfortably exceed the
  /// braking window plus the delay between a step's acceleration peak and the
  /// detector confirming it. [StepDetector] arms on the rising edge and confirms
  /// on the way back down through the mean, so that delay is a good fraction of
  /// a step.
  final Duration bufferWindow;

  /// The braking window, measured from [Step.t] — the acceleration peak, which is
  /// the moment the foot lands.
  ///
  /// Asymmetric because the event is. Braking begins at contact and runs through
  /// roughly the first half of stance, so the window reaches further forwards
  /// than back. It must end well before push-off: that pushes the *other* way,
  /// and a window long enough to include both averages them towards the zero they
  /// sum to over a full cycle.
  final Duration brakingLead;
  final Duration brakingLag;

  /// Samples required in the buffer overall, and inside the braking window, before
  /// a bearing is computed. At 100 Hz the window holds about 20.
  final int minSamples;
  final int minWindowSamples;

  /// Smallest DC-removed impulse worth a bearing, m/s^2.
  ///
  /// A stationary phone still produces a direction from sensor noise, and that
  /// direction is confidently meaningless. This is the floor that refuses it.
  final double minImpulseMs2;

  /// Resultant length the braking-window samples must reach, in [0, 1].
  ///
  /// Same shape of quantity as [TravelDirectionConfig.minCoherence] and the same
  /// purpose — refuse a window whose samples point every which way — but computed
  /// over a handful of samples rather than a transform, so it is much the noisier
  /// of the two and set correspondingly higher.
  final double minCoherence;

  const StepImpulseConfig({
    this.bufferWindow = const Duration(milliseconds: 1000),
    this.brakingLead = const Duration(milliseconds: 120),
    this.brakingLag = const Duration(milliseconds: 140),
    this.minSamples = 32,
    this.minWindowSamples = 8,
    this.minImpulseMs2 = 0.30,
    this.minCoherence = 0.50,
  });
}

/// Tunables for recovering the axis of travel from horizontal acceleration.
class TravelDirectionConfig {
  /// How much history the travel axis is fitted over.
  ///
  /// RAISED 2026-08-03 from 2000 ms, and this one is set by the transform rather
  /// than by taste. The fit separates the fore-aft surge at the step frequency
  /// from the side-to-side sway one octave below it, and at the measured
  /// 1.75 steps/s that sway sits at 0.88 Hz. A 2 s window resolves 0.5 Hz, so
  /// the two lines land barely one bin apart and merge into a single peak —
  /// which is the ambiguity the spectral fit exists to remove, reintroduced by
  /// the window length. 6 s resolves 0.17 Hz and holds five sway cycles.
  ///
  /// The cost is lag: the estimate trails a turn by roughly half of this. That
  /// is affordable *only* because the consumer is [MisalignmentEstimator], which
  /// tracks a quantity that changes when the phone is re-seated rather than when
  /// the user turns a corner. Do not shorten this to chase responsiveness the
  /// consumer does not want.
  final Duration window;

  /// Below this coherence the step-frequency energy has no dominant direction,
  /// so no axis is reported and the step contributes nothing.
  ///
  /// Dimensionless — a ratio of eigenvalues — so unlike `accelStd` it does not
  /// move when the phone goes from a hand to a pocket.
  final double minCoherence;

  /// Fewer samples than this and the transform is not worth computing.
  ///
  /// RAISED with [window]: 64 samples is half a second at 125 Hz, which would
  /// admit a buffer far too short to resolve the two lines. See also
  /// `_minSpanFraction`, which enforces the same thing in time rather than in
  /// count and is what actually protects against a sparse buffer.
  final int minSamples;

  /// Whether the 180-degree ambiguity is resolved from the along-axis skew
  /// rather than from continuity with the previous estimate.
  ///
  /// **True since 2026-08-03.** The fit is a line, so it says which axis the
  /// walker is on and not which way along it they are going. Continuity — the
  /// previous answer wins — is stable but has no opinion of its own: it
  /// propagates whatever the very first seed guessed, and that seed is the
  /// phone's own forward axis, which is right for a phone held facing forward
  /// and a coin flip for a pocket. It is also exactly degenerate at a U-turn,
  /// where it keeps the axis pointing the old way while the walker reverses.
  ///
  /// Skew is the only physical signal that distinguishes the two ends. Heel
  /// strike brakes the body sharply and push-off restores it gently, so the
  /// acceleration along the travel axis is lopsided — equal in area, different
  /// in shape — and the sharp end points backwards. So **negative skew along an
  /// axis means that axis points forward**, and a positive one means the fit
  /// came out reversed.
  ///
  /// MEASURED 2026-08-03 over the recorded logs, fraction of high-coherence
  /// windows whose skew is positive, on walks where the phone faced forward:
  ///
  ///     normal-walk-back-to-start    15%      one direction
  ///     100-steps-without-mistakes   25%      one direction
  ///     exactly-100-steps            23%      one direction
  ///     20-steps-east                10%      one direction
  ///     turning-phone-90-deg          6%      one direction
  ///     100-steps-ends-at-start      60%      one direction — INVERTED
  ///     walking-backwards            69%      reversed travel
  ///     walking-backwards-test-2     82%      reversed travel
  ///     10-steps-east-and-back       51%      both directions
  ///     testing-1                    56%      both directions
  ///
  /// Seven of eight one-directional walks agree, the two reversed walks flip,
  /// and the two back-and-forth walks sit at chance — which is the right answer
  /// for a walk that genuinely went both ways, and is a prediction rather than a
  /// fit. `100-steps-ends-at-start` inverts and is not explained.
  ///
  /// **The per-window sign is not reliable enough to use raw** — 75-94% on the
  /// clean logs, which is a wrong quarter-turn every few steps. It is smoothed
  /// over [skewHalfLife] and committed through [skewCommitThreshold] instead.
  final bool resolveDirectionFromSkew;

  /// Time for a skew sample's influence to halve.
  ///
  /// Sets the lag before the axis follows a U-turn, so it wants to be short; it
  /// also sets how much averaging hides the per-window noise, so it wants to be
  /// long. Samples arrive once per step, so this is about sixteen of them —
  /// comparable to the roughly 3 s [window] already costs, which means it adds
  /// no lag the fit did not already have.
  final Duration skewHalfLife;

  /// How much accumulated weight is needed before a direction is claimed at all.
  /// Below it the estimator falls back to the seed, exactly as before.
  final double minSkewWeight;

  /// Size the smoothed skew must reach before the verdict is allowed to change.
  ///
  /// A dead band, not a threshold: inside it the previous verdict stands.
  ///
  /// Works with [minSkewAgreement] rather than overlapping it — the two catch
  /// different failures, and both are needed. Agreement catches a walk whose
  /// windows land either side of zero, where a mean can wander far from zero
  /// while meaning nothing. The dead band catches a gait with no asymmetry at
  /// all: MEASURED on the synthetic with `gaitAsymmetry: 0`, a handful of
  /// effective samples inside one half-life reach an agreement of 0.66 on pure
  /// noise, comfortably past the gate, and it is the dead band that refuses
  /// them.
  final double skewCommitThreshold;

  /// How consistently the recent windows must agree on a sign before a direction
  /// is claimed. See `TravelDirectionEstimator.skewAgreement`.
  ///
  /// The gate that decides whether this feature helps or hurts, because it is
  /// what separates "the gait has an asymmetry and it points that way" from "the
  /// windows are landing either side of zero and the mean happens to be
  /// non-zero". Below it nothing is resolved and the carry angle receives no
  /// samples at all, which returns the behaviour to what it was before any of
  /// this existed.
  ///
  /// MEASURED 2026-08-03 by sweep. Reported carry against a truth of zero, on
  /// hand-carried logs:
  ///
  ///     agreement   testing-1     100-steps   20-east      16-min walk
  ///     0.00        38.1 r.50     3.0 r.61    25.3 r.82    12.4 r.74  4 changes
  ///     0.35        17.9 r.46     2.0 r.83    25.3 r.82    11.1 r.87  3 changes
  ///     0.50        10.1 r.68     1.0 r.83    25.3 r.82    11.2 r.87  2 changes
  ///     0.60         2.2 r.92     1.4 r.84    25.3 r.82    11.2 r.87  0 changes
  ///     0.70        10.4 unres    4.2 r.87    25.3 r.82    11.3 r.87  0 changes
  ///     0.90        no estimate   6.9 unres    3.3 unres    9.9 r.86  0 changes
  ///
  /// `testing-1` is the walk this constant exists for — up and down the same
  /// stretch, skew 56% positive, near enough a coin flip. Ungated it reports 38
  /// degrees of carry that is not there and steers on it. At 0.60 it reports
  /// 2.2, better than the 9.5 the old axial accumulation managed on the same
  /// log, and the 16-minute walk stops inventing carry changes.
  ///
  /// **Fitted on four logs, all hand-carried facing forward.** That is thin, and
  /// the non-monotonicity above — 0.60 beating 0.70 on `testing-1` — is a fair
  /// warning about how much of it is noise. It wants re-measuring against a walk
  /// with a *known non-zero* carry, which does not exist yet.
  final double minSkewAgreement;

  const TravelDirectionConfig({
    this.window = const Duration(milliseconds: 6000),
    this.minCoherence = 0.15,
    this.minSamples = 256,
    this.resolveDirectionFromSkew = true,
    this.skewHalfLife = const Duration(seconds: 8),
    this.minSkewWeight = 3.0,
    this.skewCommitThreshold = 0.15,
    this.minSkewAgreement = 0.60,
  });
}

class StepDetectorConfig {
  /// Low-pass time constant applied to accelerometer magnitude, seconds.
  ///
  /// Walking sits around 1.5-2.5 Hz. This has to kill sensor noise and the
  /// sharp transient of a heel strike without smearing the peak we are trying
  /// to time.
  final double lowPassTau;

  /// Window over which the adaptive threshold's mean and standard deviation are
  /// computed.
  ///
  /// Adaptive rather than fixed because the signal amplitude depends entirely on
  /// where the phone is: a jacket pocket sees a fraction of what a hand does.
  final Duration statsWindow;

  /// Threshold is `mean + thresholdK * stddev`. Higher means fewer false steps
  /// and more misses.
  final double thresholdK;

  /// A peak must exceed the mean by at least this, m/s^2, regardless of what the
  /// standard deviation says. Stops the detector inventing steps out of sensor
  /// noise while the phone lies still on a table, where stddev collapses and the
  /// adaptive threshold would otherwise sit within the noise floor.
  final double minProminence;

  /// Minimum time between steps. Above about 4 steps/second a human is not
  /// walking, so anything faster is double-counting one footfall.
  final Duration refractory;

  /// Gap after which the gait is considered broken and the detector resets its
  /// peak/trough tracking.
  final Duration maxStepInterval;

  // The count these produce is MEASURED CORRECT as of 2026-08-02, and the
  // sensitivity values themselves remain unvalidated guesses.
  //
  // The detector reported 1565 steps on the 2026-08-01 walk against ~2000 on the
  // walker's wrist tracker, which looked like a 20% shortfall. It is not.
  // Spectral analysis of the raw accelerometer magnitude puts the dominant
  // frequency at **1.75 Hz** (p25 1.75, p75 1.80, tight), against the detector's
  // reported 1.76 footfalls/s — an almost exact match, and 1.75 Hz over the 883 s
  // actually spent walking is 1545 steps. The signal genuinely oscillates once
  // per footfall at that rate, so the detector is timing them correctly and the
  // wrist tracker is over-counting, which they do when the hand is moving.
  //
  // Two earlier findings that agree: sweeping thresholdK from 0.55 down to 0.25
  // and minProminence 0.35 to 0.15 moved the count only 1565 -> 1652, and the
  // step-interval histogram is a single clean peak at 0.57 s with no second
  // cluster near 1.1 s, which merged footfalls would produce.
  //
  // So do not "fix" the count. If a future recording with steps counted aloud
  // disagrees with the spectrum, believe the spectrum first and look for a
  // counting error second.
  const StepDetectorConfig({
    this.lowPassTau = 0.06,
    this.statsWindow = const Duration(seconds: 2),
    this.thresholdK = 0.55,
    this.minProminence = 0.35,
    this.refractory = const Duration(milliseconds: 250),
    this.maxStepInterval = const Duration(seconds: 2),
  });
}

class MotionClassifierConfig {
  /// Window of recent steps and samples the classification is computed over.
  final Duration window;

  /// Below this accelerometer standard deviation, m/s^2, the user is standing
  /// still and any detected "steps" are noise.
  final double stillAccelStd;

  /// Accelerometer standard deviation above which travel starts to be doubted.
  ///
  /// MEASURED 2026-08-01 (`logs/2026-08-01_183725.olog`, A55 hand-carried,
  /// 15m42s of pure walking): walking sits at p50 **2.19**, p95 2.66, max 3.00.
  ///
  /// RAISED 2026-08-02 from 3.4 to 5.0. That walk was one carriage of one gait;
  /// across the sixteen logs of 2026-08-02 real walking runs far hotter than it,
  /// with per-log p50 up to **3.51** (`test-2`, pocket) and p95 up to **7.46**
  /// (`test-6`). At 3.4 the median pocket-carried step was already accruing
  /// doubt, which is the wrong place for a backstop to sit.
  ///
  /// The previous value of 2.0 was below the *median* of real walking, taken
  /// from a synthetic fixture where walking sits near 1.2. It suppressed 62% of
  /// a real walk. Absolute acceleration is a poor feature precisely because it
  /// carries so much scale — over a log containing one single activity it still
  /// varied 4.3x — so treat this as a backstop, not a discriminator.
  final double accelStdSoftLimit;

  /// Above this the motion is decisive on its own and no second opinion is
  /// needed.
  ///
  /// MEASURED 2026-08-02, and the old value was the single worst constant in
  /// this file. accelStd at each detected step, per log:
  ///
  ///     walking, hand         p50 1.78  p95 2.83  max  6.40   (test-1)
  ///     walking, pocket       p50 3.51  p95 4.83  max  5.74   (test-2)
  ///     walking, mixed carry  p50 2.64  p95 5.46  max  6.65   (test-3)
  ///     walking + bouncing    p50 2.28  p95 7.46  max 10.17   (test-6)
  ///     JUMPING ON THE SPOT   p50 14.68 p95 18.12 max 18.38   (test-4)
  ///
  /// The old limit of 5.0 sat *inside* every one of those walking
  /// distributions. It suppressed 56 steps of genuine walking across the twelve
  /// walking logs, including one unbroken run of 14 steps over 8.7 seconds in
  /// `test-6` during which cadence held 1.60-2.08 Hz, irregularity 0.03 and
  /// heading spread 0.04 — every other feature unanimously reporting a person
  /// walking in a straight line at a normal pace. Being decisive, it overrode
  /// all of them and laid down zero metres.
  ///
  /// Restricting both to the only regime where they overlap — steps whose
  /// accelStd already exceeds [accelStdSoftLimit] — the two do not overlap at
  /// all:
  ///
  ///     all walking, accelStd > 5    n=58   p50  5.46-8.06   max  10.17
  ///     jumping on the spot          n=44   p05 11.01        max  18.38
  ///
  /// So 10.6 sits in a genuine gap. **The gap is only 8% wide**, which is the
  /// honest caveat: it rests on one 32-second recording of one person jumping,
  /// and a heavier or a lighter person on the spot will not land in the same
  /// place. Treat a future recording that crosses it as new information about
  /// this constant rather than as a detector fault. What is no longer in doubt
  /// is the direction of the old error — 5.0 sat inside walking, not near it.
  ///
  /// A first attempt put this at 12.0, chosen to clear walking's maximum and
  /// undercut jumping's *median*. That let 9 of 48 jumping steps through, worth
  /// about 6 m over 32 seconds and roughly 450 m over a night's dancing, which
  /// is the failure this class exists to prevent. Undercutting the median is not
  /// enough; the constant has to clear the whole distribution.
  ///
  /// **Known residual, MEASURED and not fixed.** At 10.6 the jumping log still
  /// leaks 5 of 48 steps, worth 3.4 m over 32 s. All five sit at the *edges* of
  /// the burst — steps 3-4 as it starts and 47-48 as it ends — and none of the
  /// 42 steps of sustained jumping in between gets through. The cause is
  /// [StepDetectorConfig.statsWindow]: a rolling 2 s standard deviation cannot
  /// know violent motion has begun until it is 2 s in, so the first jumps are
  /// scored against the quiet that preceded them (accelStd 5.27 and 8.79 on
  /// steps that later read 14+). The old 5.0 caught those two by accident, being
  /// low enough to catch almost anything, at the cost of 56 real walking steps.
  ///
  /// This is latency, not a threshold error, and no value of this constant
  /// removes it. Fixing it properly means scoring a step against a window that
  /// *contains* it rather than ends at it — deferring displacement by about a
  /// second — which changes the `Displacement?` contract on `PdrEngine.handleImu`
  /// and adds live latency. Not attempted. Budget roughly two mis-scored steps
  /// at each end of every burst of on-the-spot motion.
  ///
  /// This gate has to stay decisive, which is worth stating because the obvious
  /// reading of the `test-6` failure is that no threshold should ever be. Motion
  /// on the spot is the one activity the other two features cannot see: jumping
  /// holds a heading (spread p50 **0.09**, lower than walking's 0.25) and keeps
  /// a metronomic beat (irregularity p50 0.09). Acceleration is the *only*
  /// feature that separates it, so demoting this to a graded doubt would let
  /// forty minutes of dancing back in — the failure this whole class exists to
  /// prevent. The fix was never to remove the cliff, only to put it where the
  /// data says it belongs.
  final double accelStdHardLimit;

  /// Maximum spread in step interval, as a fraction of the mean, still
  /// considered a regular gait. Walking is metronomic; stepping on the spot is
  /// not.
  ///
  /// MEASURED on the same walk: p50 0.10, p95 0.34. The default of 0.28 cuts
  /// into the top of genuine walking, which is why it contributes doubt rather
  /// than convicting outright.
  final double maxCadenceIrregularity;

  /// Maximum circular spread in per-step heading, radians, still considered
  /// walking.
  ///
  /// The cleanest of the three features: someone crossing a room holds a
  /// heading, someone moving on the spot does not. MEASURED p50 0.08, p95 0.21
  /// against this limit of 0.9 — enormous headroom, and it never once fired
  /// during real walking.
  final double maxHeadingSpread;

  /// Steps per second below and above which walking is implausible.
  ///
  /// The two sides are **not** symmetric in how they are enforced, and that
  /// asymmetry is measured rather than stylistic. See [minWalkCadenceFloor].
  final double minWalkCadence;
  final double maxWalkCadence;

  /// Cadence below which a step is rejected outright, as opposed to merely
  /// doubted.
  ///
  /// MEASURED 2026-08-02. [minWalkCadence] used to reject decisively, and on the
  /// twelve walking logs that discarded 26 steps, all of them at the *start of a
  /// burst of walking*. Traced step by step out of a standing stop in `test-1`:
  ///
  ///     cad 0.60 Hz  (2 steps in window)   cad 0.98 Hz  irreg 0.63
  ///     cad 0.81 Hz  irreg 0.50            cad 1.12 Hz  irreg 0.71  -> accepted
  ///
  /// Accelerating from standing genuinely passes through sub-1 Hz on the way up.
  /// Those are real footfalls covering real ground, and their length comes from
  /// the Weinberg amplitude rather than from the cadence, so nothing about a slow
  /// first step makes its length untrustworthy.
  ///
  /// The *upper* bound is different in kind and stays decisive: above
  /// [maxWalkCadence] no human is producing footfalls at all, so the detector is
  /// mistiming them, and a mistimed footfall has no length worth having. That
  /// asymmetry — graded below, decisive above — is the point.
  ///
  /// Below this floor the same reasoning applies as above the ceiling: at under
  /// one footfall every 1.7 s the detector is missing steps rather than seeing
  /// slow ones, and the interval is not a gait measurement.
  final double minWalkCadenceFloor;

  /// Barometric rate of change, Pa/s, above which the user is on stairs or in a
  /// lift. Only available where the device has a barometer.
  final double stairsPressureRate;

  // Both edges of the acceleration pair are now MEASURED, which they were not
  // before 2026-08-02: the walking edge from twelve walking logs and the
  // motion-on-the-spot edge from `test-4`, 48 steps of jumping without leaving a
  // one-metre square. The gap between the two is 10.17 to 14.68, and these sit
  // inside it.
  const MotionClassifierConfig({
    this.window = const Duration(seconds: 3),
    this.stillAccelStd = 0.35,
    this.accelStdSoftLimit = 5.0,
    this.accelStdHardLimit = 10.6,
    this.maxCadenceIrregularity = 0.28,
    this.maxHeadingSpread = 0.9,
    this.minWalkCadence = 1.0,
    this.minWalkCadenceFloor = 0.6,
    this.maxWalkCadence = 2.8,
    this.stairsPressureRate = 3.0,
  });
}

class StepLengthConfig {
  /// Weinberg gain in `L = k * (a_max - a_min)^(1/4)`.
  ///
  /// Person-specific — it absorbs leg length and gait — and calibrated against
  /// GPS during the outdoor walk. This default is a mid-range adult starting
  /// point for before that has happened.
  final double weinbergK;

  /// Bounds on any single step, metres. A shuffle and a lunge are both real, but
  /// anything outside this is a detector artefact and clamping it stops one bad
  /// step from injecting metres of error.
  final double minStepM;
  final double maxStepM;

  /// Fallback used before calibration and whenever the amplitude estimate falls
  /// outside the bounds above.
  final double defaultStepM;

  /// Assumed one-sigma error on a single step length, as a fraction. Feeds the
  /// growth of positional uncertainty, so it sets how fast the confidence cone
  /// opens up between rendezvous.
  final double relativeSigma;

  /// One-sigma error on the *gain itself*, as a fraction, before calibration.
  ///
  /// A completely different quantity from [relativeSigma] and the reason both
  /// exist. That one is scatter: this step was a bit long, the next a bit short,
  /// and over a few hundred steps it averages down as the square root of their
  /// number. This one is a single unknown multiplying every step in the session,
  /// so it never averages down at all — it scales the whole trajectory, and the
  /// position error it causes grows **linearly with net displacement**.
  ///
  /// 0.16 is the half-width of the honest 0.48-0.57 band that
  /// `logs/2026-08-01_183725.olog` left on [weinbergK], expressed as a fraction
  /// of its middle. Confirmed independently on the two-phone synthetic: the
  /// phone walking an open path ended 38.7 m from its true position across
  /// 241 m of net displacement, which is 16%.
  ///
  /// Note what this does *not* affect: a closed loop. Scaling a trajectory
  /// scales its closure error identically, so a loop that returns to its start
  /// returns there whatever the gain was — which is exactly why the 2026-08-01
  /// walk could not narrow the band, and why this term is multiplied by net
  /// displacement rather than by distance walked.
  final double gainSigma;

  /// The same, once [StepLengthEstimator.calibrate] has solved the gain against
  /// a measured distance.
  ///
  /// STILL A GUESS, and the first number to replace once a calibration walk has
  /// actually been done: it should come from the spread of the solved gain
  /// across repeated walks, not from an opinion. 0.04 assumes a GPS-measured
  /// distance good to a few percent over a few hundred metres.
  final double calibratedGainSigma;

  // PROVISIONAL, 2026-08-02, and a large improvement on what it replaces.
  //
  // The old 0.45 was a population average. It produced a mean step of 0.628 m,
  // which at the measured cadence of 1.75 steps/s is 1.10 m/s — an amble, not
  // the brisk fifteen-minute walk that was actually recorded. It under-reported
  // every distance by roughly a third.
  //
  // 0.57 gives a mean step near 0.80 m, so 1.40 m/s at the measured cadence.
  // That is anchored on two things that are measured — the 1.75 Hz cadence and
  // the walk's duration — plus the anatomical fact that stride length at that
  // cadence lands in 0.70-0.85 m for an adult.
  //
  // It is deliberately NOT anchored on the reported route, and there is an
  // unresolved conflict there worth knowing about: six laps of an 85x50 m
  // building is 1620 m, which over 1565 measured steps demands a 1.035 m stride.
  // That is longer than [maxStepM] allows and would clamp, so either the
  // building is smaller than 85x50, the laps did not trace the full perimeter,
  // or it was not quite six laps. Resolve with a walk over a distance measured
  // rather than estimated; that is what `calibrate` exists for, and in
  // production GPS supplies the same number without anyone counting anything.
  const StepLengthConfig({
    this.weinbergK = 0.57,
    this.minStepM = 0.25,
    this.maxStepM = 1.1,
    this.defaultStepM = 0.68,
    this.relativeSigma = 0.10,
    this.gainSigma = 0.16,
    this.calibratedGainSigma = 0.04,
  });
}

class HeadingConfig {
  /// Gyro-only heading drift assumed when no absolute correction is available,
  /// radians per second of one-sigma growth.
  ///
  /// This is the number that decides how fast the arrow becomes untrustworthy,
  /// and the main thing the Phase 1 walk exists to measure. The default is a
  /// deliberately pessimistic placeholder.
  final double driftSigmaPerSecond;

  /// Weight given to an accepted magnetometer heading, per sample. Deliberately
  /// small: indoors, a sample can pass the gate and still be somewhat wrong, so
  /// corrections are nudges rather than jumps.
  final double magCorrectionGain;

  /// Dip angle expected for the local field, radians, and the tolerance on it.
  ///
  /// Magnitude alone is a weak test — a steel door frame can attenuate the field
  /// to a plausible strength while rotating it. Checking inclination as well
  /// catches that case.
  final double expectedDipRad;
  final double dipToleranceRad;

  /// One-sigma heading uncertainty assigned immediately after a good absolute
  /// correction, radians.
  final double correctedSigma;

  /// One-sigma error in the alignment gesture itself, radians.
  ///
  /// This is a statement about people, not sensors: two users asked to hold
  /// their phones the same way, by eye, at arm's length. 0.3 rad is about 17
  /// degrees, which is deliberately humble — it keeps the arrow usable
  /// immediately (it sits inside [HeadingTracker.isConfident]) while leaving the
  /// walk-together fix something to improve on.
  ///
  /// It is also a floor. No amount of magnetometer agreement afterwards can
  /// make the shared frame better than the gesture that defined it, because
  /// every later correction is measured against that datum.
  final double alignSigma;

  /// Weight given to one differential magnetometer sample, per sample.
  ///
  /// Smaller than [magCorrectionGain] was, because this correction is only ever
  /// undoing gyro drift — a slow, monotonic quantity — rather than chasing an
  /// absolute reference. A large gain here would let spatial variation in the
  /// venue's field masquerade as drift and drag the frame around as the user
  /// walks past a steel column.
  final double magDifferentialGain;

  /// Largest hard-iron offset, microtesla, at which the magnetometer is still
  /// believed at all. A sanity ceiling only — see [maxHardIronDriftUtPerSec],
  /// which is what actually decides this now.
  ///
  /// RAISED 2026-08-03 from 200.0, and the reasoning behind the old value was
  /// wrong in a specific way worth recording. It read a large reported bias as
  /// proof of a magnet riding with the phone, and refused outright. But on this
  /// handset the stock compass app works correctly while the reported bias sits
  /// at 630 uT, and those two facts are only compatible one way: Android's
  /// `TYPE_MAGNETIC_FIELD_UNCALIBRATED` reports the platform's *estimated*
  /// hard-iron offset, the compass consumes the calibrated sensor, and a large
  /// factory-stored offset therefore shows up here while affecting nothing the
  /// user can see. A large bias is not evidence of a magnet. **A bias that
  /// moves** is.
  ///
  /// The cost of the old reading was total: 100% of samples refused as
  /// `deviceMagnet` on every recording ever taken, over four days, so heading ran
  /// open-loop with `_offsetSigma` pinned at infinity and no absolute reference
  /// was ever applied.
  ///
  /// 2000 uT still refuses a reading that is simply broken, which is all a
  /// magnitude test can honestly claim to do.
  final double maxHardIronUt;

  /// How fast the reported hard-iron bias may change, microtesla per second,
  /// before the field is treated as contaminated by something moving.
  ///
  /// This is the test that replaced the magnitude cap, and it is the one that
  /// matches the physics. A bias frozen in the body frame is either the handset's
  /// own offset or a platform calibration artefact; either way the platform has
  /// already learned it and subtracting it leaves something usable. A bias that
  /// *moves* is a source changing its geometry relative to the phone — a
  /// wrist-worn magnet on a swinging arm being the case that motivated the
  /// original gate — and a hard-iron estimator cannot track that at all, so the
  /// remainder is garbage no matter how large or small it is.
  ///
  /// MEASURED 2026-08-02/03 across seven logs: within-recording `bias.z` spread
  /// is 0.00 to 0.09 uT, i.e. frozen to the resolution of the sensor, while
  /// between sessions it creeps 611.8 to 619.9 uT over 90 minutes — about
  /// 0.0015 uT/s, consistent with thermal drift. 5.0 uT/s sits three orders of
  /// magnitude above that and far below anything a moving magnet would produce.
  final double maxHardIronDriftUtPerSec;

  /// Accepted samples that must agree before the *first* absolute fix is adopted,
  /// and the circular concentration they must reach.
  ///
  /// Without this, the first sample to clear the gate sets the frame outright —
  /// `_offsetSigma` starts at infinity, so there is nothing for it to be averaged
  /// against and it is taken whole. That is the right behaviour when the gate is
  /// trustworthy and a dangerous one in a venue full of speaker magnets, where a
  /// single plausible-looking sample can arrive between two hostile ones and take
  /// the entire heading with it.
  ///
  /// Requiring a handful that agree costs a few seconds of a walk and removes the
  /// failure entirely. The buffer is discarded and refilled if they disagree, so a
  /// hostile room simply never bootstraps rather than bootstrapping wrongly.
  final int magBootstrapSamples;
  final double magBootstrapConcentration;

  /// Floor on the heading sigma a magnetometer correction may drive the estimate
  /// down to, radians.
  ///
  /// The magnetometer is deliberately a weak vote. It is the only absolute
  /// reference available while the venue is indoors, and it is also the sensor
  /// most likely to be confidently wrong there, so it is allowed to bound gyro
  /// drift and not allowed to claim precision. 0.25 rad is about 14 degrees;
  /// `EngineState.headingConfident` admits anything under 0.6, so the arrow still
  /// shows — it simply never narrows on magnetometer evidence alone.
  ///
  /// Note this floors [correctedSigma] in practice. The two are kept separate so
  /// that a future absolute source that *is* trustworthy — a GPS course fix, a UWB
  /// bearing — can still use the tighter value.
  final double magFloorSigma;

  // [expectedDipRad] set 2026-08-02 from the geomagnetic model for Mumbai
  // (~19.1N, 72.9E): inclination about 28.5 degrees, so 0.50 rad. The previous
  // 1.15 rad is 66 degrees — a northern-European dip, on a phone that has never
  // left India. Every sample failed on it.
  //
  // Taken from the model rather than from the 2026-08-01 walk *on purpose*, even
  // though that walk was outdoors. Measured there: corrected |B| p50 34.7 uT and
  // dip p50 17.8 degrees. Both are contaminated — the reported hard-iron bias was
  // 613 uT pinned to the body z axis and constant to +-3 uT across fifteen
  // minutes, which is a magnet, almost certainly the smartwatch on the hand
  // holding the phone. Fitting to 34.7/17.8 would have described that watch
  // rather than this hemisphere and baked the interference in permanently.
  //
  // A location-correct constant is still not a locally *verified* one. Confirm
  // against a stationary outdoor recording with the watch removed, which should
  // read close to 45 uT and 0.50 rad. Note also that a watch on a swinging wrist
  // is a *moving* source, which the platform's hard-iron estimator cannot track
  // at all — so that walk was the magnetometer's best case, not its worst.
  //
  // Longer term this should come from the device's coarse location rather than
  // being a constant at all; the field varies from 25 to 65 uT worldwide, and a
  // shipped app cannot assume its user is in Mumbai any more than it could
  // assume Helsinki.
  const HeadingConfig({
    this.driftSigmaPerSecond = 0.0015,
    this.magCorrectionGain = 0.02,
    this.expectedDipRad = 0.50,
    this.dipToleranceRad = 0.35,
    this.correctedSigma = 0.15,
    this.alignSigma = 0.30,
    this.magDifferentialGain = 0.01,
    this.maxHardIronUt = 2000.0,
    this.maxHardIronDriftUtPerSec = 5.0,
    this.magBootstrapSamples = 5,
    this.magBootstrapConcentration = 0.8,
    this.magFloorSigma = 0.25,
  });
}
