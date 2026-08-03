import '../../core/engine_state.dart';
import '../../core/fusion/relative_ekf.dart';
import '../../core/model.dart';
import '../../core/types.dart';
import '../../uwb/uwb_coordinator.dart';
import '../design/design.dart';

/// Everything the developer screens need that a single [EngineState] does not
/// carry: what the last few minutes looked like.
///
/// The engine is deliberately memoryless from the UI's point of view — it hands
/// out one immutable snapshot and keeps no history, which is exactly right for
/// an estimator and exactly wrong for diagnosing one. Almost every real question
/// about this system is about a trajectory: is the filter converging, did that
/// rendezvous actually help, when did the tier drop and what else changed at
/// that moment. None of those can be answered by a number on screen.
///
/// So this samples snapshots as they arrive and keeps bounded histories. It is
/// strictly a *view* concern — nothing here feeds back into the engine, and a
/// recording replayed through it produces the same picture it produced live,
/// because every timestamp comes from the engine's clock rather than a wall
/// clock.
class SessionHistory {
  // --- Series ---------------------------------------------------------------
  // Named for what a person would call them, because these strings end up as
  // chart legends.

  final TimeSeries rssiRaw = TimeSeries(name: 'RSSI', unit: 'dBm');
  final TimeSeries rssiSmoothed = TimeSeries(name: 'RSSI smoothed', unit: 'dBm');
  final TimeSeries bleRange = TimeSeries(name: 'Radio range', unit: 'm');

  /// The answer, and how sure of it. The band on this one is the whole story.
  final TimeSeries distance = TimeSeries(name: 'Separation', unit: 'm');

  final TimeSeries sigma = TimeSeries(name: 'Position sigma', unit: 'm');
  final TimeSeries selfSigma = TimeSeries(name: 'Own sigma', unit: 'm');

  /// Dead reckoning against satellites — the only honest error measurement the
  /// app has, and it was computed on every snapshot and plotted nowhere.
  final TimeSeries fusionDrift = TimeSeries(name: 'Drift vs GPS', unit: 'm');

  final TimeSeries headingSigma = TimeSeries(name: 'Heading sigma', unit: '°');
  final TimeSeries frameOffset = TimeSeries(name: 'Frame offset', unit: '°');
  final TimeSeries misalignment = TimeSeries(name: 'Carry angle', unit: '°');
  final TimeSeries coherence = TimeSeries(name: 'Travel coherence', unit: '');

  final TimeSeries imuRate = TimeSeries(name: 'IMU', unit: 'Hz');
  final TimeSeries magRate = TimeSeries(name: 'Magnetometer', unit: 'Hz');
  final TimeSeries peerRate = TimeSeries(name: 'Peer packets', unit: 'Hz');

  final TimeSeries steps = TimeSeries(name: 'Steps', unit: '');
  final TimeSeries altitude = TimeSeries(name: 'Relative altitude', unit: 'm');

  // --- State lanes ----------------------------------------------------------

  final SpanRecorder<RangingTier> tiers = SpanRecorder();
  final SpanRecorder<LinkState> links = SpanRecorder();
  final SpanRecorder<MotionState> motion = SpanRecorder();
  final SpanRecorder<UwbCoordinatorState> uwb = SpanRecorder();

  /// Corrections and other instants worth marking on a chart.
  final List<SeriesEvent> events = [];

  /// Longest a session's event list is allowed to get.
  ///
  /// Generous — events are rare by construction — but not unbounded, because a
  /// bug that fires rendezvous in a loop should degrade the timeline rather
  /// than the device.
  static const int _maxEvents = 500;

  double _t = 0;

  /// Seconds since the session started, as of the last sample.
  double get now => _t;

  /// Whether anything has been recorded at all.
  bool get isEmpty => _t == 0 && tiers.spans.isEmpty;

  /// Previous sample, for the rate differencing below.
  double? _prevT;
  int _prevImu = 0;
  int _prevMag = 0;
  int _prevPeer = 0;

  /// What was true last time, so an event is emitted on the transition rather
  /// than on every frame it is still true.
  Micros? _lastRendezvous;
  Micros? _lastAutoTogether;
  bool _wasAligned = false;
  bool _wasWalkingTogether = false;
  double? _walkTogetherStart;
  int _prevOutOfOrder = 0;
  FusionUpdate? _lastFusion;

  /// Folds one snapshot in.
  ///
  /// Cheap enough to call on every engine notification — the series appends are
  /// O(1) and the span recorders only allocate when a value actually changes.
  void add(EngineState s, {UwbCoordinatorState? uwbState}) {
    final start = s.sessionStart;
    if (start == null) return;
    final t = (s.now - start) / 1e6;
    // A snapshot from before the last one is dropped rather than appended: the
    // spans would end up with negative durations and the timeline would draw
    // bands running backwards. Out-of-order *sensor events* are a real thing
    // this app has to survive and are counted separately below; an out-of-order
    // *snapshot* is not something the engine produces.
    if (t < _t) return;
    _t = t;

    _sampleSeries(s, t);
    _sampleRates(s, t);
    _sampleLanes(s, t, uwbState);
    _sampleEvents(s, t);

    _prevT = t;
  }

  void _sampleSeries(EngineState s, double t) {
    final rssi = s.rssi;
    if (rssi != null) rssiRaw.add(t, rssi.toDouble());
    if (s.bleRssiSmoothed != null) {
      rssiSmoothed.add(t, s.bleRssiSmoothed!);
    }
    if (s.bleRangeM != null) {
      bleRange.add(t, s.bleRangeM!, sigma: s.bleRangeSigmaM);
    }

    final d = s.distanceM;
    if (d != null) {
      // The band is the point of this series: a separation plotted without its
      // sigma is a confident-looking line, and the sigma is the difference
      // between "12 m away" and "somewhere between 4 and 20".
      distance.add(t, d, sigma: s.relativeSigmaM.isFinite ? s.relativeSigmaM : null);
    }
    if (s.relativeSigmaM.isFinite) sigma.add(t, s.relativeSigmaM);
    if (s.selfPositionSigma.isFinite) selfSigma.add(t, s.selfPositionSigma);

    final drift = s.fusionDriftM;
    if (drift != null) fusionDrift.add(t, drift);

    if (s.selfHeadingSigma.isFinite) {
      headingSigma.add(t, _deg(s.selfHeadingSigma));
    }
    frameOffset.add(t, _deg(s.frameOffsetRad));
    if (s.misalignmentOffset != null) {
      misalignment.add(t, _deg(s.misalignmentOffset!));
    }
    if (s.travelCoherence != null) coherence.add(t, s.travelCoherence!);

    steps.add(t, s.stepCount.toDouble());
    if (s.relativeAltitudeM != null) altitude.add(t, s.relativeAltitudeM!);
  }

  /// Sample rates, by differencing the cumulative counters in [EngineStats].
  ///
  /// The counters are what the engine exposes; a rate is what anyone actually
  /// wants to know. Differencing here rather than in the engine keeps the
  /// engine free of a windowing decision that is purely presentational.
  void _sampleRates(EngineState s, double t) {
    final prev = _prevT;
    final stats = s.stats;
    if (prev != null) {
      final dt = t - prev;
      // Below this the division amplifies the quantisation of the counters into
      // a rate that swings wildly. Skipping keeps the series honest rather than
      // dense.
      if (dt > 0.25) {
        imuRate.add(t, (stats.imuSamples - _prevImu) / dt);
        magRate.add(t, (stats.magSamples - _prevMag) / dt);
        peerRate.add(t, (stats.peerPackets - _prevPeer) / dt);
        _prevImu = stats.imuSamples;
        _prevMag = stats.magSamples;
        _prevPeer = stats.peerPackets;
      }
    } else {
      _prevImu = stats.imuSamples;
      _prevMag = stats.magSamples;
      _prevPeer = stats.peerPackets;
    }
  }

  void _sampleLanes(EngineState s, double t, UwbCoordinatorState? uwbState) {
    tiers.observe(t, s.tier);
    links.observe(t, s.linkState);
    motion.observe(t, s.motionState);
    if (uwbState != null) uwb.observe(t, uwbState);
  }

  void _sampleEvents(EngineState s, double t) {
    void mark(String label) {
      if (events.length >= _maxEvents) events.removeAt(0);
      events.add(SeriesEvent(t, label));
    }

    if (s.lastRendezvous != null && s.lastRendezvous != _lastRendezvous) {
      _lastRendezvous = s.lastRendezvous;
      mark('rendezvous');
    }
    if (s.lastAutoTogether != null && s.lastAutoTogether != _lastAutoTogether) {
      _lastAutoTogether = s.lastAutoTogether;
      mark('auto-together');
    }
    if (s.aligned && !_wasAligned) mark('align');
    _wasAligned = s.aligned;

    // A span rather than two marks: the useful question about a walk-together
    // is how long it lasted, and two independent markers make that a subtraction
    // the reader has to do.
    if (s.walkingTogether && !_wasWalkingTogether) {
      _walkTogetherStart = t;
    } else if (!s.walkingTogether && _wasWalkingTogether) {
      final start = _walkTogetherStart;
      if (start != null) {
        if (events.length >= _maxEvents) events.removeAt(0);
        events.add(SeriesEvent(start, 'walk together', endT: t));
      }
      _walkTogetherStart = null;
    }
    _wasWalkingTogether = s.walkingTogether;

    if (s.lastFusionUpdate != null && s.lastFusionUpdate != _lastFusion) {
      _lastFusion = s.lastFusionUpdate;
      // The radio-range and touch updates fire often enough to bury everything
      // else; the corrections above already cover the ones worth marking.
      if (_lastFusion == FusionUpdate.uwbRange ||
          _lastFusion == FusionUpdate.uwbAzimuth) {
        mark('uwb');
      }
    }

    final outOfOrder = s.stats.outOfOrderEvents;
    if (outOfOrder > _prevOutOfOrder) {
      _prevOutOfOrder = outOfOrder;
      mark('out of order');
    }
  }

  /// Drops everything. Called when a new recording starts, so two runs are not
  /// drawn on top of each other.
  void clear() {
    for (final s in [
      rssiRaw, rssiSmoothed, bleRange, distance, sigma, selfSigma,
      fusionDrift, headingSigma, frameOffset, misalignment, coherence,
      imuRate, magRate, peerRate, steps, altitude,
    ]) {
      s.clear();
    }
    tiers.clear();
    links.clear();
    motion.clear();
    uwb.clear();
    events.clear();
    _t = 0;
    _prevT = null;
    _prevImu = 0;
    _prevMag = 0;
    _prevPeer = 0;
    _lastRendezvous = null;
    _lastAutoTogether = null;
    _wasAligned = false;
    _wasWalkingTogether = false;
    _walkTogetherStart = null;
    _prevOutOfOrder = 0;
    _lastFusion = null;
  }

  static double _deg(double rad) => rad * 180 / 3.141592653589793;
}
