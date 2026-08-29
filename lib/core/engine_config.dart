import 'fusion/fusion_config.dart';
import 'gnss/global_locator.dart';
import 'pdr/pdr_config.dart';

/// Tunable constants for the estimation core.
///
/// Everything tunable lives here rather than scattered as literals, because the
/// replay harness sweeps these against recorded logs. A tuning change that makes
/// one venue better and another worse should be visible as a number, not
/// discovered on a Friday night.
class EngineConfig {
  /// Dead-reckoning tunables: step detection, motion classification, step length
  /// and heading.
  final PdrConfig pdr;

  /// Relative-filter tunables: initial uncertainty, measurement noise and the
  /// rate the two phones' frames drift apart.
  final FusionConfig fusion;

  // --- Link and tier timing -------------------------------------------------

  /// A UWB fix older than this no longer justifies the "ranged" tier.
  final Duration uwbFixValidity;

  /// A peer packet older than this drops us out of "linked" into "stale".
  /// Packets arrive at 1-2 Hz, so this tolerates a few consecutive misses.
  final Duration peerPacketValidity;

  /// Beyond this, the last known vector is a weak hint rather than a position,
  /// and the UI says so.
  final Duration staleValidity;

  // --- Rendezvous detection -------------------------------------------------

  /// RSSI above this suggests the phones are within touching distance. This is
  /// the *only* thing RSSI is trusted for: as a distance metric in a crowded room
  /// it is worthless, but "are we practically touching" it can answer.
  final int rendezvousRssiThreshold;

  /// Both phones must read as still for this long before an automatic rendezvous
  /// reset is proposed, so that brushing past each other does not trigger one.
  ///
  /// Not the only thing standing between the pair and a reset, and on its own
  /// not even the binding one. `Engine._applyAutoTogether` also demands
  /// `BleRangeEstimator.stable`, which needs [BleRangeConfig.minSamples]
  /// readings inside its window — so the true detection time is the larger of
  /// this and `minSamples * BleLinkConfig.rssiInterval`. Shortening this alone
  /// changes the number and not the behaviour; the two have to move together,
  /// which is why they were both cut when this was reduced from five seconds.
  final Duration rendezvousStillDuration;

  /// Shortest gap between an accepted rendezvous and the next automatic
  /// proposal. See [RendezvousDetector.reArmInterval].
  final Duration rendezvousReArmInterval;

  /// Once relative uncertainty exceeds this, the UI nudges the pair to sync up.
  final double syncNudgeSigmaM;

  // --- Magnetic anomaly gate ------------------------------------------------

  /// Expected local field magnitude in microtesla. Earth's field runs roughly
  /// 25-65 uT by latitude. It used to be refined during the outdoor
  /// calibration walk, where the magnetometer is still trustworthy; that walk
  /// is gone, so this is the configured value and nothing narrows it.
  final double expectedFieldMagnitudeUt;

  /// A sample is rejected if its magnitude deviates from expected by more than
  /// this. Near a speaker cabinet readings run several times Earth's field, so
  /// this rejects most dancefloor samples — which is correct behaviour, not a bug.
  final double fieldMagnitudeToleranceUt;

  /// The field must also be *stable* for this long before it is believed. A
  /// momentarily plausible magnitude while walking past a steel column is still
  /// the wrong direction.
  final Duration fieldStabilityWindow;

  // --- Sensor rates ---------------------------------------------------------

  /// Target IMU rate. High enough to catch step peaks cleanly, low enough to
  /// avoid Android's HIGH_SAMPLING_RATE_SENSORS permission (which starts at 200 Hz)
  /// and to keep a six-hour night within battery budget.
  final int imuRateHz;

  final int magRateHz;
  final int baroRateHz;

  /// Native batches samples at this interval rather than firing every sample
  /// across the platform channel individually.
  final Duration sensorBatchInterval;

  // --- GPS truth track ------------------------------------------------------

  /// How often to ask the receiver for a fix. 1 Hz is what consumer GNSS
  /// actually produces; asking for more returns the same fix repeatedly and
  /// costs battery for nothing.
  ///
  /// [Duration.zero] disables GPS entirely. Defaulted *on* because this phase is
  /// a measurement phase and a truth track that has to be remembered is a truth
  /// track that is missing on the night something interesting happens — the same
  /// reasoning that makes recording unconditional. It is not free, though: it
  /// costs battery and a permission prompt, and it buys nothing indoors, so the
  /// live screen offers a switch and a shipped build would default it to zero.
  final Duration gpsInterval;

  /// Fixes claiming worse horizontal accuracy than this are recorded but kept
  /// out of the scoring. See [GpsTruth.maxAccuracyM].
  final double gpsMaxAccuracyM;

  /// Slice length the per-window frame offsets — and therefore the heading drift
  /// rate — are solved over.
  final Duration gpsFitWindow;

  // --- Global (GNSS) solution -----------------------------------------------

  /// When both phones can see satellites, the vector between them is measured
  /// instead of dead-reckoned. See [GnssConfig] and [GlobalLocator].
  ///
  /// Separate from [gpsMaxAccuracyM] and friends above, which govern the truth
  /// track. Those decide what is good enough to *score* dead reckoning against;
  /// these decide what is good enough to *replace* it, and the second bar is far
  /// lower than the first.
  final GnssConfig gnss;

  /// Whether signal strength may act as a range measurement at all.
  ///
  /// A kill switch rather than a preference. RSSI is the only input to the
  /// filter with neither an internal consistency check nor a user behind it, so
  /// if it ever turns out to be doing more harm than good in the field, this
  /// takes it out without unpicking the fusion — with it false, the engine
  /// produces exactly the state it produced before any of this existed.
  final bool bleRangingEnabled;

  /// Whether the pair being together resets the estimate without a tap.
  ///
  /// The detector's conditions are unchanged either way; this decides only
  /// whether satisfying them applies the reset or merely offers it. Off, the
  /// app behaves as it always has — it proposes, and waits.
  final bool autoRendezvousEnabled;

  /// How far apart signal strength and the satellites must be before the
  /// satellites are withheld, measured in the *radio's* sigmas. See
  /// `Engine._satellitesContradicted` for why the satellite figure is
  /// deliberately not in that denominator.
  ///
  /// Three, which is loose on purpose. This is a veto rather than a weighting,
  /// and a veto that fires on an ordinary disagreement would throw away the
  /// source that does not drift — the one thing satellites are in the app for.
  /// At three sigma the two sources are not disagreeing about a distance any
  /// more, they are disagreeing about which of them is measuring one.
  final double satelliteVetoSigmas;

  /// How good a signal-strength reading has to be before it is allowed to veto
  /// anything, metres of its own sigma.
  ///
  /// Beyond a few metres BLE's own multipath term swamps it (see
  /// [BleRangeConfig.multipathSigmaPerM2]) and it is in no position to correct
  /// anyone. Its authority here is confined to the regime where it is genuinely
  /// the best distance in the app: close.
  final double satelliteVetoMaxBleSigmaM;

  const EngineConfig({
    this.pdr = const PdrConfig(),
    this.fusion = const FusionConfig(),
    this.uwbFixValidity = const Duration(seconds: 3),
    this.peerPacketValidity = const Duration(seconds: 5),
    this.staleValidity = const Duration(minutes: 3),
    this.rendezvousRssiThreshold = -45,
    this.rendezvousStillDuration = const Duration(seconds: 2),
    this.rendezvousReArmInterval = const Duration(minutes: 1),
    this.bleRangingEnabled = true,
    this.autoRendezvousEnabled = true,
    this.syncNudgeSigmaM = 15.0,
    // Set 2026-08-02 from the geomagnetic model for Mumbai (~19.1N, 72.9E):
    // total field about 45 uT. The previous 48 uT is a northern-European value,
    // on a phone that has never left India, and the gate accepted 0 of 23737
    // samples on the 2026-08-01 walk.
    //
    // See [HeadingConfig] for why the 34.7 uT actually measured on that walk was
    // NOT adopted: it describes the smartwatch on the walker's wrist, not a
    // hemisphere. With 45 uT those readings still fail, which is correct — they
    // were corrupted, and accepting a few of them would produce a confidently
    // wrong north, which is worse than an admittedly unknown one.
    this.expectedFieldMagnitudeUt = 45.0,
    this.fieldMagnitudeToleranceUt = 8.0,
    this.fieldStabilityWindow = const Duration(seconds: 1),
    this.imuRateHz = 100,
    this.magRateHz = 20,
    this.baroRateHz = 5,
    this.sensorBatchInterval = const Duration(milliseconds: 100),
    this.gpsInterval = const Duration(seconds: 1),
    this.gpsMaxAccuracyM = 15.0,
    this.gpsFitWindow = const Duration(seconds: 60),
    this.gnss = const GnssConfig(),
    this.satelliteVetoSigmas = 3.0,
    this.satelliteVetoMaxBleSigmaM = 3.0,
  });
}
