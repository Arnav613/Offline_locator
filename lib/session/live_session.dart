import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import '../ble/ble_transport.dart';
import '../ble/control_frame.dart';
import '../ble/ephemeral_id.dart';
import '../ble/gnss_frame.dart';
import '../ble/peer_name_frame.dart';
import '../ble/group_link.dart';
import '../ble/link_manager.dart';
import '../ble/packet_codec.dart';
import '../core/engine.dart';
import '../core/engine_config.dart';
import '../core/engine_state.dart';
import '../core/events.dart';
import '../core/model.dart';
import '../core/replay/file_sink.dart';
import '../core/replay/log_format.dart';
import '../core/replay/recorder.dart';
import '../core/types.dart';
import '../platform/duty_cycle.dart';
import '../platform/foreground_service.dart';
import '../platform/log_store.dart';
import '../platform/sensor_batch.dart';
import '../platform/sensor_reorder.dart';
import '../platform/sensor_stream.dart';
import '../uwb/uwb_coordinator.dart';
import '../uwb/uwb_transport.dart';
import '../ble/group_inviter.dart';
import 'group.dart';
import 'track.dart';

enum LiveStatus { idle, starting, running, stopping, failed }

/// A ground-truth marker, and what the estimator believed at that moment.
///
/// The closed-loop measurement is two of these taken on the same physical spot:
/// whatever displacement separates them *is* the accumulated error, because the
/// true displacement is zero by construction.
class GroundTruthMark {
  final Micros t;
  final String label;

  /// Where the estimator thought it was. Recorded here, never fed to the engine.
  final Vec2 estimatedPosition;

  /// Where the user says they actually were. Already written to the log; kept
  /// here too so bearing error can be read live rather than only on replay.
  final Vec2 knownPosition;

  final int stepCount;

  const GroundTruthMark({
    required this.t,
    required this.label,
    required this.estimatedPosition,
    this.knownPosition = Vec2.zero,
    required this.stepCount,
  });
}

/// Runs the engine against live sensors and records the session to disk.
///
/// The engine stays pure: this class owns every clock, every file handle and
/// every subscription, and hands the engine nothing but timestamped events. That
/// separation is what makes the recording it produces replay identically on a
/// laptop — the same events through the same code, with nothing consulting a
/// clock in between.
///
/// Recording is unconditional rather than a toggle. A recorder you have to
/// remember to switch on captures nothing on the night the interesting thing
/// happens, and disk is not the scarce resource here.
class LiveSession extends ChangeNotifier {
  final EngineConfig config;

  /// The BLE transport, or null to run PDR-only.
  ///
  /// Optional because the single-phone drift measurement — the Phase 1 go/no-go
  /// gate — must stay runnable with no peer, no pairing and no radio at all.
  final BleTransport? transport;

  /// The secret shared with the paired phone. Without one there is nobody to
  /// recognise, so the link stays down even if a transport was supplied.
  final SessionKey? sessionKey;

  /// The group to run, or null for an ordinary pairwise session.
  ///
  /// Takes precedence over [sessionKey] when both are given, because the radio
  /// can only be in one of the two and a group is the more specific request.
  final Group? group;

  final LinkConfig linkConfig;

  /// The UWB transport, or null to run without ranging.
  ///
  /// Optional for the same reason [transport] is, and far more often absent:
  /// the A55 has no UWB radio, and neither does most mid-range Android. A
  /// session with no UWB is the normal case, not the degraded one.
  final UwbTransport? uwbTransport;

  final UwbConfig uwbConfig;

  /// How delivery latency is traded for battery when nobody is watching.
  final DutyCyclePolicy dutyCycle;

  /// Whether to run the Android foreground service for the length of the
  /// session. Off in tests, where there is no platform channel to answer.
  final bool useForegroundService;

  LiveSession({
    EngineConfig? config,
    this.transport,
    this.sessionKey,
    this.group,
    this.uwbTransport,
    this.linkConfig = const LinkConfig(),
    this.uwbConfig = const UwbConfig(),
    this.dutyCycle = const DutyCyclePolicy(),
    this.useForegroundService = true,
    String userName = '',
    this.onPeerName,
    this.onGroupInvite,
  })  : config = config ?? const EngineConfig(),
        _userName = userName;

  /// What this phone's owner is called, announced to the peer once the link is
  /// up. See [ControlFrameType.peerName].
  String get userName => _userName;
  String _userName;

  /// Changes the announced name and arranges for the peer to be told.
  ///
  /// Clearing the sent-marker rather than sending here on purpose: this can be
  /// called while the radio is down, mid-reconnect, or before a session has
  /// started, and every one of those wants the same behaviour — say it at the
  /// next opportunity, not now.
  set userName(String value) {
    final trimmed = value.trim();
    if (trimmed == _userName) return;
    _userName = trimmed;
    _nameAnnounced = null;
  }

  /// Called when the peer says what to call them. Fires only on a change.
  final ValueChanged<String>? onPeerName;

  /// Called when the peer invites us into a group.
  ///
  /// Surfaced rather than acted on, because joining a group is consent: every
  /// member can see roughly where you are, including people you have never
  /// paired with and may never have met. A friend being able to add you to that
  /// without asking would make the pairing a bigger promise than it was when
  /// you made it.
  ///
  /// Fires on the arriving frame and not on a decision — whether the user then
  /// accepts is the app's business, and this class does not persist groups.
  final void Function(GroupInvitation invitation)? onGroupInvite;

  LiveStatus _status = LiveStatus.idle;
  String? _error;
  Engine? _engine;
  EngineState? _state;
  DeviceInfo? _deviceInfo;

  LogRecorder? _recorder;
  String? _logPath;
  int _eventsRecorded = 0;
  int _droppedSamples = 0;

  StreamSubscription<SensorBatch>? _subscription;
  bool _sessionStartInjected = false;
  Micros? _firstEventTime;

  LinkManager? _link;

  /// The group's links, when this session is running as a group.
  ///
  /// Exclusive with [_link] and not layered on top of it: a phone has one radio,
  /// and a pairwise manager and a group's slots would both be scanning,
  /// advertising and dialling the same friends over each other.
  GroupLink? _groupLink;

  StreamSubscription<BleTransportEvent>? _linkSubscription;
  BleAvailability? _bleAvailability;

  UwbCoordinator? _uwb;
  UwbAvailability? _uwbAvailability;

  final List<GroundTruthMark> _marks = [];
  final TrackBuffer _track = TrackBuffer();

  /// Restores global timestamp order when the sensor hub's FIFO is in use.
  ///
  /// Rebuilt on every [start] and on every duty-cycle change, because its
  /// thresholds are derived from the latency in force.
  SensorReorderBuffer _reorder = SensorReorderBuffer.forLatency(Duration.zero);

  AppLifecycleListener? _lifecycle;
  DutyCycleMode _mode = DutyCycleMode.interactive;
  bool _foregroundServiceRunning = false;

  /// The current duty-cycle mode. Surfaced for the debug screen, which is the
  /// only way to tell a backgrounded session from a stalled one.
  DutyCycleMode get dutyCycleMode => _mode;

  /// Whether the wake lock is actually held. False means the recording will not
  /// survive the screen going off — worth saying out loud before a long walk.
  bool get foregroundServiceRunning => _foregroundServiceRunning;

  /// Events currently held back behind the reorder watermark.
  int get pendingReorder => _reorder.pendingCount;

  /// Events released out of order despite the buffer. Should be zero; non-zero
  /// means a sensor went quiet for longer than the buffer would wait.
  int get outOfOrderReleases => _reorder.outOfOrderReleases;

  LiveStatus get status => _status;
  String? get error => _error;
  EngineState? get state => _state;
  Engine? get engine => _engine;
  DeviceInfo? get deviceInfo => _deviceInfo;
  String? get logPath => _logPath;
  int get eventsRecorded => _eventsRecorded;
  int get droppedSamples => _droppedSamples;
  List<GroundTruthMark> get marks => List.unmodifiable(_marks);

  /// The estimated trajectory so far, for drawing. Decimated by distance, so it
  /// is not a substitute for the recording on disk.
  TrackBuffer get track => _track;

  LinkManager? get link => _link;

  /// The group's links, when there is a group. Null in a pairwise session.
  GroupLink? get groupLink => _groupLink;

  /// The group this session is running, live: the roster gossips, so what comes
  /// back here changes as members are heard from.
  Group? get liveGroup => _group;
  Group? _group;

  UwbCoordinator? get uwb => _uwb;

  /// Why ranging is not running, when it is not. Almost always
  /// [UwbUnavailableReason.noHardware], which is worth saying plainly rather
  /// than leaving the readout blank.
  UwbAvailability? get uwbAvailability => _uwbAvailability;

  /// Why the radio is not running, when it is not. Surfaced so the UI can say
  /// "Bluetooth is off" instead of showing a spinner all night.
  /// Prefers the link manager's own latest reading, which the periodic recheck
  /// keeps current, and falls back to the one captured at startup for the window
  /// before the manager exists (or when it failed to start at all).
  BleAvailability? get bleAvailability =>
      _link?.lastAvailability ?? _bleAvailability;

  /// Whether this session is running a group rather than a single pairing.
  bool get isGroupSession => _groupLink != null;

  bool get isRunning => _status == LiveStatus.running;

  /// Session length measured on the sensor clock, not the wall clock.
  Duration get elapsed {
    final first = _firstEventTime;
    final now = _state?.now;
    if (first == null || now == null) return Duration.zero;
    return Duration(microseconds: now - first);
  }

  /// Effective IMU rate, derived purely from sample count over sensor-clock
  /// span. Worth watching: Android quietly delivers a slower rate than asked for
  /// when the screen is off, and a halved rate changes step timing.
  double? get imuRateHz {
    final micros = elapsed.inMicroseconds;
    if (micros <= 0) return null;
    return _state!.stats.imuSamples / (micros / kMicrosPerSecond);
  }

  /// The go/no-go number, live: how far the estimator has wandered between the
  /// first and last marks, both of which were taken standing on the same spot.
  double? get closedLoopDriftM {
    if (_marks.length < 2) return null;
    return (_marks.last.estimatedPosition - _marks.first.estimatedPosition).norm;
  }

  /// Time between the first and last mark, which is what drift should be quoted
  /// against — drift is bounded by time since the last meetup, not by time since
  /// the door.
  Duration? get markedInterval {
    if (_marks.length < 2) return null;
    return Duration(microseconds: _marks.last.t - _marks.first.t);
  }

  /// How far the estimated trajectory is *rotated* from the truth, radians.
  ///
  /// Null unless the two marks are far enough apart for a bearing between them
  /// to mean anything. This is the measurement [closedLoopDriftM] structurally
  /// cannot make: a trajectory rotated bodily by a phone carried at an angle to
  /// the direction of travel closes a loop exactly as well as a correct one, so
  /// a closed-loop test scores a ninety-degree carry error as flawless.
  double? get bearingErrorRad {
    if (_marks.length < 2) return null;
    final first = _marks.first;
    final last = _marks.last;
    final trueDelta = last.knownPosition - first.knownPosition;
    if (trueDelta.norm < 5.0) return null;
    final estDelta = last.estimatedPosition - first.estimatedPosition;
    if (estDelta.norm < 1e-6) return null;
    return angleDiff(estDelta.bearing, trueDelta.bearing);
  }

  /// Whether the last session was started with the GNSS truth track running.
  bool get gpsRequested => _gpsRequested;
  bool _gpsRequested = true;

  /// Opens a recording and starts the sensors.
  ///
  /// [gps] runs GNSS alongside the sensors as a parallel truth track. It changes
  /// nothing about the estimate — the engine treats fixes as an observer only —
  /// so a log recorded with it on is directly comparable to one recorded
  /// without. Worth turning off indoors, where it costs battery for fixes that
  /// are wall reflections.
  Future<void> start({String label = '', bool gps = true}) async {
    if (_status == LiveStatus.starting || _status == LiveStatus.running) return;
    _gpsRequested = gps;

    _setStatus(LiveStatus.starting, error: null);
    try {
      final info = await SensorStream.deviceInfo();
      _deviceInfo = info;

      final engine = Engine(config: config, selfCapabilities: info.capabilities);
      _engine = engine;
      _state = engine.snapshot();

      final startedAt = DateTime.now();
      final path = await LogStore.newSessionPath(startedAt: startedAt, label: label);
      final sink = await FileLogSink.open(path);
      final recorder = LogRecorder(sink)
        ..writeHeader(LogHeader(
          sessionId: startedAt.microsecondsSinceEpoch.toRadixString(36),
          startedAtUnixMs: startedAt.millisecondsSinceEpoch,
          capabilities: info.capabilities,
          label: label,
          device: info.device,
        ));
      _recorder = recorder;
      _logPath = path;

      _eventsRecorded = 0;
      _droppedSamples = 0;
      _marks.clear();
      _track.clear();
      _sessionStartInjected = false;
      _firstEventTime = null;
      _mode = DutyCycleMode.interactive;
      _reorder = SensorReorderBuffer.forLatency(dutyCycle.latency(_mode));

      // Before the sensors, not after: this is what stops the recording dying
      // when the screen times out, and the gap between the two calls is a window
      // where exactly that can happen.
      if (useForegroundService) {
        _foregroundServiceRunning = await ForegroundService.start(
          text: 'Recording',
          location: gps,
        );
      }
      _watchLifecycle();

      final streamConfig = SensorStreamConfig.from(config);
      _subscription = SensorStream.batches(
        config: gps
            ? streamConfig
            : SensorStreamConfig(
                imuRateHz: streamConfig.imuRateHz,
                magRateHz: streamConfig.magRateHz,
                baroRateHz: streamConfig.baroRateHz,
                batchInterval: streamConfig.batchInterval,
                gpsInterval: Duration.zero,
              ),
      ).listen(_onBatch, onError: _onStreamError, cancelOnError: false);

      // The link is deliberately *not* started here. It is started from the
      // first sensor batch instead, because until then there is no readable
      // sensor clock to stamp its events with. See [_onBatch].

      _setStatus(LiveStatus.running);
    } catch (e) {
      await _teardown();
      _setStatus(LiveStatus.failed, error: '$e');
    }
  }

  /// Stops the sensors and closes the recording. Returns the log path.
  Future<String?> stop() async {
    if (_status != LiveStatus.running) return _logPath;
    _setStatus(LiveStatus.stopping);

    final engine = _engine;
    if (engine != null && _sessionStartInjected) {
      _dispatch(UserActionEvent(engine.now, action: UserAction.sessionEnd));
      _state = engine.snapshot();
    }

    final path = _logPath;
    await _teardown();
    _setStatus(LiveStatus.idle);
    return path;
  }

  /// Drops a ground-truth marker at the current sensor-clock time.
  ///
  /// Annotations are not events: the engine never sees them, so the answer key
  /// cannot influence the estimate it is used to score.
  void mark({String label = 'ground_truth', Vec2 knownPosition = Vec2.zero}) {
    final engine = _engine;
    final recorder = _recorder;
    if (engine == null || recorder == null || !_sessionStartInjected) return;

    final t = engine.now;
    recorder.annotate(LogAnnotation(t: t, label: label, knownPosition: knownPosition));
    _marks.add(GroundTruthMark(
      t: t,
      label: label,
      estimatedPosition: engine.snapshot().selfPosition,
      knownPosition: knownPosition,
      stepCount: engine.snapshot().stepCount,
    ));
    notifyListeners();
  }

  /// Feeds a user action into the engine, and into the log.
  ///
  /// Unlike [mark], these *are* events. A rendezvous or a walk-together window
  /// changes the estimate, so replaying the recording has to reproduce the same
  /// corrections at the same moments — a log whose user actions were annotations
  /// would replay into a different trajectory than the one that was live, which
  /// defeats the point of recording it.
  ///
  /// Timestamped from the engine's clock rather than `DateTime.now()`, like
  /// everything else that reaches the engine.
  void act(UserAction action) {
    final engine = _engine;
    if (engine == null || !_sessionStartInjected) return;
    _dispatch(UserActionEvent(engine.now, action: action));
    _state = engine.snapshot();
    notifyListeners();

    // An alignment is the one action that is meaningless on one phone alone: it
    // defines a frame *shared* with the peer. Told rather than asked, and not
    // awaited — the local frame is already set, and a peer that misses the
    // frame simply stays on its old one until someone taps again.
    if (action == UserAction.align) {
      unawaited(_broadcastAlign());
    }
  }

  /// Tells the peer to align too, as close to this instant as the link allows.
  ///
  /// Deliberately fire-and-forget. Control frames ride unacknowledged BLE
  /// notifications, so there is no delivery to await, and blocking the tap on a
  /// radio round-trip would put the two phones *further* apart in time rather
  /// than closer.
  Future<void> _broadcastAlign() async {
    final link = _link;
    if (link == null) return;
    try {
      await link.sendControl(ControlFrameType.align, Uint8List(0));
    } catch (_) {
      // A radio that refuses the frame must not take the local alignment with
      // it: this phone is aligned either way, and the peer can be told again.
    }
  }

  /// Routes a control message to whatever owns it.
  ///
  /// An inbound alignment is applied exactly as a local tap would be, which is
  /// the whole point — both phones run the same code path at nearly the same
  /// moment. It is *not* rebroadcast, or two phones would volley the frame back
  /// and forth for as long as the link stayed up.
  void _onControlMessage(ControlMessage message) {
    if (message.type == ControlFrameType.gnssFix) {
      _onPeerGnssFrame(message.payload);
      return;
    }
    if (message.type == ControlFrameType.peerName) {
      _onPeerNameFrame(message.payload);
      return;
    }
    if (message.type == ControlFrameType.groupInvite) {
      _onGroupInviteFrame(message.payload);
      return;
    }
    if (message.type == ControlFrameType.align) {
      final engine = _engine;
      if (engine == null || !_sessionStartInjected) return;
      _dispatch(UserActionEvent(engine.now, action: UserAction.align));
      _state = engine.snapshot();
      notifyListeners();
      return;
    }
    _uwb?.onControlMessage(message);
  }

  /// An invitation into a group, from the friend on the other end of this link.
  ///
  /// Not an engine event, and deliberately: it changes nothing about where
  /// anybody is, produces no estimate, and must not land in the log — a
  /// recording that replayed an invitation would be a recording that re-joined
  /// a group every time it was opened.
  ///
  /// A frame that will not decode is dropped in silence. It is the one frame
  /// that hands over a key, so a lenient read is the wrong instinct here.
  void _onGroupInviteFrame(Uint8List payload) {
    final invite = GroupInviter.decode(payload);
    if (invite == null) return;

    onGroupInvite?.call(GroupInvitation(
      key: invite.key,
      groupName: invite.name,
      sender: invite.sender,
      // Who handed it to us, in *our* terms. The frame cannot say this — it
      // carries the sender's group-scoped member id, which means nothing until
      // we are in the group — and this is the one place that knows, because
      // this session is the pairing.
      fromPeerName: _peerNameHeard,
    ));
  }

  /// Turns a peer's GNSS frame into an event and feeds it to the engine.
  ///
  /// Stamped with engine time rather than with anything from the frame: the two
  /// phones share no clock base, so the peer's own timestamps would be a number
  /// from another timeline. How old the fix is travels in the frame instead,
  /// which is a duration and therefore does transfer.
  ///
  /// A frame that will not decode is dropped and counted like a bad state
  /// packet. Guessing at coordinates is how a user is sent to the wrong street.
  void _onPeerGnssFrame(Uint8List payload) {
    final engine = _engine;
    if (engine == null || !_sessionStartInjected) return;
    try {
      _dispatch(GnssFrame.decode(payload, t: engine.now));
    } on PacketFormatException {
      return;
    }
    _state = engine.snapshot();
    notifyListeners();
  }


  /// The name most recently *sent*, or null when the peer has not been told
  /// what this phone's owner is called since the link last came up.
  ///
  /// Holds the name rather than a bare flag so that a name edited mid-session
  /// re-announces itself without any separate change tracking: the comparison
  /// that decides whether to send is the same one either way.
  String? _nameAnnounced;

  /// The name last received, so the callback fires on changes rather than on
  /// every re-announcement by a peer that reconnected.
  String? _peerNameHeard;

  /// Tells the peer what to call us, once per name per connection.
  ///
  /// Unlike the GNSS broadcast this is not rate-limited, because it cannot
  /// repeat: it sends only when the name differs from what was last sent, and
  /// sending sets that marker. A dropped link resets it, which is deliberate —
  /// the peer may have restarted and forgotten, and one small frame per
  /// reconnection is cheaper than the pair looking at "your friend" all night.
  void _maybeAnnounceName() {
    final link = _link;
    if (link == null) return;
    if (link.phase != BleLinkPhase.ready) {
      // Not merely "do not send": forget having sent. The peer on the other end
      // of the next connection may be a fresh process with no memory of us.
      _nameAnnounced = null;
      return;
    }
    if (_nameAnnounced == _userName) return;

    // Marked before the await rather than after. `tick` runs twice a second and
    // the send is not instant, so setting this on completion would let a dozen
    // ticks queue a dozen identical frames behind the first one.
    _nameAnnounced = _userName;

    unawaited(() async {
      try {
        await link.sendControl(
          ControlFrameType.peerName,
          PeerNameFrame.encode(_userName),
        );
      } catch (_) {
        // Retry on the next tick rather than never: an unnamed peer is a
        // cosmetic failure, but a permanent one is the bug this replaces.
        _nameAnnounced = null;
      }
    }());
  }

  /// Applies a name the peer sent.
  ///
  /// A frame that will not decode is dropped silently rather than counted. The
  /// GNSS counterpart is counted because a rejected fix means a build mismatch
  /// with an invisible symptom; a rejected name announces itself perfectly well
  /// by the peer still being called "your friend".
  void _onPeerNameFrame(Uint8List payload) {
    final String name;
    try {
      name = PeerNameFrame.decode(payload);
    } on PacketFormatException {
      return;
    }
    if (name.isEmpty || name == _peerNameHeard) return;
    _peerNameHeard = name;
    onPeerName?.call(name);
  }


  Micros? _lastGnssBroadcast;
  Micros? _lastGnssBroadcastFixTime;

  /// Sends our latest fix to the peer, at most every
  /// [LinkConfig.gnssBroadcastInterval].
  ///
  /// Fire and forget, like every other control frame — there is nothing to
  /// acknowledge and the next fix is a second away. A fix already sent is not
  /// sent again: the receiver ages what it has, so repeating one buys nothing
  /// and costs radio time.
  void _maybeBroadcastGnss(Micros now) {
    final link = _link;
    final engine = _engine;
    if (link == null || engine == null) return;

    final fix = engine.lastGps;
    if (fix == null) return;
    if (fix.t == _lastGnssBroadcastFixTime) return;

    final last = _lastGnssBroadcast;
    if (last != null &&
        now - last < linkConfig.gnssBroadcastInterval.inMicroseconds) {
      return;
    }

    _lastGnssBroadcast = now;
    _lastGnssBroadcastFixTime = fix.t;

    unawaited(() async {
      try {
        await link.sendControl(
          ControlFrameType.gnssFix,
          GnssFrame.encode(
            latitude: fix.latitude,
            longitude: fix.longitude,
            accuracyM: fix.accuracyM,
            // Aged at the moment of sending rather than at the moment of the
            // fix, so the peer's staleness gate is looking at the right number.
            ageMicros: now - fix.t,
          ),
        );
      } catch (_) {
        // A radio that refuses the frame is not a reason to stop recording, and
        // the next fix is a second away.
      }
    }());
  }

  void _onBatch(SensorBatch batch) {
    final engine = _engine;
    if (engine == null || batch.isEmpty) return;

    _droppedSamples += batch.droppedSamples;

    // Order is guaranteed within a batch but not across them once the sensor
    // hub's FIFO is in use, so everything passes the watermark before it reaches
    // the engine. Empty is normal and not a stall: it means the slowest gating
    // sensor has not yet reported this far, and the held events are released as
    // soon as it does.
    final ordered = _reorder.add(batch);
    if (ordered.isEmpty) return;

    if (!_sessionStartInjected) {
      // The session has to start on the sensor clock like everything else, and
      // that clock's first readable value is the first sample's timestamp — so
      // the action waits for it rather than inventing a time of its own.
      _firstEventTime = ordered.first.t;
      _dispatch(UserActionEvent(ordered.first.t, action: UserAction.sessionStart));
      _sessionStartInjected = true;

      // The radio starts here, for the same reason, and not in [start].
      // Starting it earlier meant its first LinkEvent was stamped 0 — the
      // fallback for "no sensor sample has arrived yet" — which on a real
      // recording put an event eight days before the walk and stretched the
      // reported log span from 15m42s to 12308m, dividing every printed sample
      // rate by 778. The estimate was unaffected; every diagnostic built on the
      // span was not.
      unawaited(_startLink(ordered.first.t));
    }

    // Link events are stamped natively on the same sensor clock, but they arrive
    // asynchronously, so they are merged by timestamp rather than appended.
    // Appending would trip the engine's out-of-order counter — the tripwire for
    // an adapter timestamping wrongly — and blunt it for the real bug it exists
    // to catch.
    final link = _link;
    final groupLink = _groupLink;
    final uwb = _uwb;
    // Ranging fixes are stamped on the same sensor clock and merged the same
    // way, for the same reason: appending them would trip the out-of-order
    // counter that exists to catch a mis-stamping adapter.
    final events = link == null && groupLink == null && uwb == null
        ? ordered
        : (<Event>[
            if (link != null) ...link.drainEvents(),
            if (groupLink != null) ...groupLink.drainEvents(),
            if (uwb != null) ...uwb.drainEvents(),
            ...ordered,
          ]..sort((a, b) => a.t.compareTo(b.t)));

    for (final event in events) {
      _dispatch(event);
    }

    // The link's heartbeat: sends, RSSI sampling and reconnection all happen
    // here, off the sensor clock. Nothing downstream of the engine owns a timer.
    if (link != null) unawaited(link.tick(engine.now));
    // The group's heartbeat: every slot's sends and reconnects, plus the
    // forwarding, on the same clock and for the same reason.
    if (groupLink != null) unawaited(groupLink.tick(engine.now));

    // Our half of the global solution, on the same clock and for the same
    // reason. Rate-limited inside, and a no-op whenever GNSS is off or the link
    // is not up.
    _maybeBroadcastGnss(engine.now);

    // Says who we are, at most once per name per connection.
    _maybeAnnounceName();

    // The handshake's heartbeat, on the same clock and for the same reason.
    if (uwb != null) unawaited(uwb.tick(engine.now));

    final state = engine.snapshot();
    _state = state;
    _track.add(TrackPoint(
      t: state.now,
      position: state.selfPosition,
      heading: state.selfHeading,
      motionState: state.motionState,
    ));
    // One rebuild per batch, so the UI refreshes at the batch rate (~10 Hz) with
    // no timer anywhere. Nothing downstream of the engine gets a clock.
    notifyListeners();
  }

  /// Switches the duty cycle with the app's visibility.
  ///
  /// `AppLifecycleState.hidden` and `.paused` both mean nobody can see the
  /// radar; `.inactive` deliberately does not, because it fires for a
  /// notification shade pull or a passing phone call, and dropping into a
  /// five-second delivery latency for those would make the arrow visibly stutter
  /// every time the user swiped down.
  void _watchLifecycle() {
    _lifecycle?.dispose();
    _lifecycle = AppLifecycleListener(
      onStateChange: (state) => _setDutyCycle(switch (state) {
        AppLifecycleState.resumed => DutyCycleMode.interactive,
        AppLifecycleState.inactive => _mode,
        AppLifecycleState.hidden ||
        AppLifecycleState.paused ||
        AppLifecycleState.detached =>
          DutyCycleMode.background,
      }),
    );
  }

  void _setDutyCycle(DutyCycleMode mode) {
    if (mode == _mode || _status != LiveStatus.running) return;
    _mode = mode;

    final latency = dutyCycle.latency(mode);
    // Rebuilt rather than reconfigured: its thresholds are derived from the
    // latency, and a buffer still holding events under the old ones would either
    // expire healthy streams or hold the estimate back for four times too long.
    // Anything it is holding is carried across rather than dropped.
    final carried = _reorder.flush();
    _reorder = SensorReorderBuffer.forLatency(latency);
    for (final event in carried) {
      _dispatch(event);
    }

    unawaited(SensorStream.setLatency(latency));
    if (_foregroundServiceRunning) {
      unawaited(ForegroundService.update(
        text: mode == DutyCycleMode.background ? 'Tracking in background' : 'Recording',
        location: _gpsRequested,
      ));
    }
    notifyListeners();
  }

  /// Brings the radio up, if there is both a transport and someone to find.
  ///
  /// Failure here is deliberately not fatal to the session. A recording that
  /// captures PDR without a peer is still the Phase 1 measurement; refusing to
  /// start because Bluetooth is off would lose the night's data over a setting.
  Future<void> _startLink(Micros now) async {
    final transport = this.transport;
    if (transport == null) return;

    final group = this.group;
    if (group != null) {
      await _startGroupLink(transport, group, now);
      return;
    }

    final key = sessionKey;
    if (key == null || _link != null) return;

    try {
      final manager = LinkManager(
        transport: transport,
        isOurPeer: (candidate) => EphemeralId.matches(key, candidate),
        selfState: _selfState,
        ephemeralId: EphemeralId.generate(key),
        config: linkConfig,
        // Resolved at call time rather than captured, because the coordinator
        // is built below from this very manager — binding it eagerly would be
        // circular.
        onControlMessage: _onControlMessage,
      )..nextEphemeralId = (_) => EphemeralId.generate(key);
      _link = manager;

      await _startUwb(manager);

      _linkSubscription = transport.events.listen(
        manager.onTransportEvent,
        // A radio error must not tear down the sensor recording with it.
        onError: (Object _) {},
        cancelOnError: false,
      );

      _bleAvailability = await manager.start(now);
    } catch (e) {
      _bleAvailability = const BleAvailability(
        ready: false,
        reason: BleUnavailableReason.unsupported,
      );
    }
  }

  /// Brings the group's links up.
  ///
  /// No UWB coordinator alongside, and that is a real limitation rather than an
  /// oversight: `UwbCoordinator` negotiates a session between exactly two
  /// phones, and which of a group's several links it would belong to is a
  /// question nobody has answered. A group runs on dead reckoning, radio range
  /// and satellites, which is what every mixed-platform pair already runs on.
  Future<void> _startGroupLink(
    BleTransport transport,
    Group group,
    Micros now,
  ) async {
    if (_groupLink != null) return;
    _group = group;

    try {
      final link = GroupLink(
        transport: transport,
        // Read live rather than captured: the roster gossips, and a link that
        // held the group it started with would never learn about a member who
        // joined after it came up.
        group: () => _group ?? group,
        selfState: _selfState,
        estimateOf: _relayEstimate,
        config: linkConfig,
      );
      _groupLink = link;

      // No subscription here, unlike the pairwise path: [GroupLink] listens to
      // the transport itself, because it has to fan each event out to the slot
      // it belongs to before any manager sees it.
      _bleAvailability = await link.start(now);
    } catch (e) {
      _bleAvailability = const BleAvailability(
        ready: false,
        reason: BleUnavailableReason.unsupported,
      );
    }
  }

  /// What we currently believe about one member, for [GroupLink] to forward.
  ///
  /// Null for anybody the filter cannot place, which is the right thing to
  /// forward nothing about: relaying a position we do not have would be
  /// inventing one. Read off the engine's own snapshot rather than kept
  /// alongside it, so what we tell other people is exactly what our screen says.
  RelayEstimate? _relayEstimate(MemberId member) {
    final engine = _engine;
    if (engine == null) return null;

    final solution = engine.snapshot().peers[PeerId(member.value)];
    final position = solution?.position;
    final sigma = solution?.sigmaM;
    if (solution == null || position == null || sigma == null) return null;

    final seen = solution.lastSeen;
    return (
      position: position,
      sigmaM: sigma,
      // The origin's own sequence is the de-duplication key — see
      // [RelayRouter]. Taken from their packet rather than minted here, so two
      // relays forwarding the same observation are recognisably doing that.
      sequence: engine.sequenceFor(PeerId(member.value)) ?? 0,
      hops: solution.hops,
      age: seen == null
          ? Duration.zero
          : Duration(microseconds: engine.now - seen),
    );
  }

  /// Brings ranging up alongside the link.
  ///
  /// Failure is deliberately not fatal, exactly as for the radio: UWB is a
  /// refinement on top of a pair that already works without it, and on the
  /// overwhelming majority of hardware [UwbCoordinator.start] simply reports no
  /// radio and stops there.
  Future<void> _startUwb(LinkManager manager) async {
    final transport = uwbTransport;
    final info = _deviceInfo;
    if (transport == null || info == null || _uwb != null) return;

    try {
      final coordinator = UwbCoordinator(
        transport: transport,
        selfCapabilities: info.capabilities,
        // The peer's capabilities arrive with its first state packet, so this
        // is read live rather than captured — at construction it is always null.
        peerCapabilities: () => _engine?.snapshot().peer?.capabilities,
        bleRole: () => manager.role,
        linkReady: () => manager.phase == BleLinkPhase.ready,
        sendControl: manager.sendControl,
        config: uwbConfig,
      );
      _uwb = coordinator;
      _uwbAvailability = await coordinator.start();
    } catch (e) {
      _uwbAvailability = const UwbAvailability(
        ready: false,
        reason: UwbUnavailableReason.noHardware,
      );
    }
  }

  /// What we broadcast about ourselves, built fresh at every send.
  ///
  /// Returns null until the session has actually started, so the peer is never
  /// told we are at the origin with perfect confidence before a single sensor
  /// sample has arrived.
  PeerState? _selfState() {
    final state = _state;
    if (state == null || !_sessionStartInjected) return null;
    return PeerState(
      // Overwritten by the link manager with its own counter; the value here is
      // only a placeholder.
      sequence: 0,
      peerTime: state.now,
      position: state.selfPosition,
      positionSigma: state.selfPositionSigma,
      heading: state.selfHeading,
      headingSigma: state.selfHeadingSigma,
      pressurePa: _engine?.lastBaro?.pressurePa,
      stepCount: state.stepCount,
      motionState: state.motionState,
      capabilities: _deviceInfo?.capabilities ??
          const DeviceCapabilities(platform: 'unknown'),
      // Battery reporting needs a platform call that does not exist yet. Sent as
      // full rather than invented, and the field is display-only.
      batteryFraction: 1.0,
    );
  }

  void _dispatch(Event event) {
    _engine?.handle(event);
    final recorder = _recorder;
    if (recorder != null) {
      recorder.record(event);
      _eventsRecorded++;
    }
  }

  void _onStreamError(Object e) {
    _error = '$e';
    _setStatus(LiveStatus.failed, error: '$e');
  }

  Future<void> _teardown() async {
    _lifecycle?.dispose();
    _lifecycle = null;

    await _subscription?.cancel();
    _subscription = null;

    // The last few hundred milliseconds of samples are still held behind the
    // watermark, and they are the ones under the closing ground-truth mark.
    // Dropping them would put a ragged edge on every recording at exactly the
    // point the closed-loop error is read off.
    for (final event in _reorder.flush()) {
      _dispatch(event);
    }
    await _linkSubscription?.cancel();
    _linkSubscription = null;
    // Stopped before the recorder closes so the final link transition still
    // lands in the log.
    final link = _link;
    if (link != null) {
      await link.stop(_engine?.now ?? 0);
      for (final event in link.drainEvents()) {
        _dispatch(event);
      }
    }
    _link = null;

    final groupLink = _groupLink;
    if (groupLink != null) {
      await groupLink.stop(_engine?.now ?? 0);
      for (final event in groupLink.drainEvents()) {
        _dispatch(event);
      }
    }
    _groupLink = null;

    // After the link, because tearing the session down produces ranging events
    // of its own, and before the recorder closes so they still land in the log.
    final uwb = _uwb;
    if (uwb != null) {
      await uwb.dispose();
      for (final event in uwb.drainEvents()) {
        _dispatch(event);
      }
    }
    _uwb = null;

    await _recorder?.close();
    _recorder = null;

    // Last, and unconditionally: the wake lock outliving the recording is the
    // one failure here that costs the user a night of battery for nothing.
    if (_foregroundServiceRunning) {
      _foregroundServiceRunning = false;
      await ForegroundService.stop();
    }
  }

  void _setStatus(LiveStatus status, {String? error}) {
    _status = status;
    if (error != null || status != LiveStatus.failed) _error = error;
    notifyListeners();
  }

  @override
  void dispose() {
    // Fire-and-forget: dispose cannot await, and both the subscription and the
    // sink are safe to close in the background.
    unawaited(_teardown());
    super.dispose();
  }
}

/// An invitation into a group, as it reached this phone.
///
/// A plain value rather than an event: it changes nothing about where anybody
/// is and must never reach the log, because a recording that replayed an
/// invitation would re-join a group every time it was opened.
class GroupInvitation {
  /// The group's shared key. Everything the recipient needs to join.
  final SessionKey key;

  final String groupName;

  /// Who sent it, in *group* terms. Meaningless until we are in the group, and
  /// carried anyway so the roster knows who to credit.
  final MemberId sender;

  /// Who sent it, in terms the user recognises — the name of the friend whose
  /// link it arrived on. Null when they have not announced one, in which case
  /// the prompt has to make do without it.
  final String? fromPeerName;

  const GroupInvitation({
    required this.key,
    required this.groupName,
    required this.sender,
    this.fromPeerName,
  });
}
