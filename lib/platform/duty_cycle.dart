/// How aggressively the sensor pipeline is allowed to trade latency for battery.
///
/// The names describe what the *user* is doing, not what the code does, because
/// the mapping from one to the other is a tuning decision that has changed once
/// already and will change again.
enum DutyCycleMode {
  /// Someone is looking at the radar. Samples must arrive promptly enough that
  /// the arrow tracks the person holding the phone.
  interactive,

  /// The app is backgrounded or the screen is off. Nobody can see a stale arrow,
  /// so samples may sit in the sensor hub's FIFO and arrive in bursts.
  background,
}

/// Chooses sensor delivery parameters for a duty-cycle mode.
///
/// ## The rule this class exists to enforce
///
/// **Duty cycling changes when samples are delivered. It never changes what is
/// sampled.** Rates, and therefore the estimate, are identical in both modes.
///
/// The temptation is to halve the IMU rate in the background, and it is the
/// wrong trade twice over. It is a poor battery saving — the dominant cost is
/// waking the application processor ~10 times a second, not the sensor hub's own
/// draw, and FIFO batching addresses that directly. And it is an expensive
/// measurement loss: step detection is the whole estimator, its filters are tuned
/// against 125 Hz as actually delivered, and a log whose sample rate steps up and
/// down as the screen wakes is no longer one experiment. Every closed-loop number
/// this project has would have to be qualified by how often someone glanced at
/// the phone.
///
/// GNSS is the sole exception, and only because it is a truth track rather than
/// an input: it is an observer the engine never reads, it is the single largest
/// battery consumer here, and a real night runs with it off entirely.
class DutyCyclePolicy {
  /// How long the sensor hub may accumulate samples before waking the
  /// application processor, when backgrounded.
  ///
  /// The battery win scales with this and the ordering cost does not — the
  /// reorder buffer restores sequence at any latency — so the ceiling is set by
  /// how stale the estimate may be at the moment the user pulls the phone out.
  /// Returning to [DutyCycleMode.interactive] flushes the FIFO, so that stall is
  /// bounded by the mode switch and not by this value.
  final Duration backgroundLatency;

  /// Whether GNSS keeps running when backgrounded. Off by default: it is the
  /// truth track, not the product, and it costs more battery than everything
  /// else here combined.
  final bool gpsInBackground;

  const DutyCyclePolicy({
    this.backgroundLatency = const Duration(seconds: 5),
    this.gpsInBackground = false,
  });

  /// Hardware FIFO latency for [mode]. Zero means deliver as sampled.
  Duration latency(DutyCycleMode mode) => switch (mode) {
        DutyCycleMode.interactive => Duration.zero,
        DutyCycleMode.background => backgroundLatency,
      };

  /// Whether GNSS should be running in [mode], given whether the session asked
  /// for it at all. A session started without GPS never gets it back.
  bool gpsEnabled(DutyCycleMode mode, {required bool requested}) =>
      requested && (mode == DutyCycleMode.interactive || gpsInBackground);
}
