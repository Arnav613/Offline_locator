import 'dart:async';
import 'dart:typed_data';

import 'package:offline_location/ble/ble_transport.dart';
import 'package:offline_location/core/types.dart';

/// An in-memory [BleTransport] that records what it was asked to do and lets a
/// test inject what the radio "saw".
///
/// This is the whole reason the link policy lives in Dart: reconnection,
/// backoff and role election are exercised here as a sequence of timestamps,
/// deterministically, instead of by walking out of a room with two phones.
class FakeBleTransport implements BleTransport {
  final _controller = StreamController<BleTransportEvent>.broadcast();

  BleAvailability availabilityResult = const BleAvailability(ready: true);

  final List<String> calls = [];
  final List<Uint8List> sent = [];

  /// Raw payloads handed to [startAdvertising], in order.
  ///
  /// [calls] records these as hex for readable assertions, which is fine for
  /// "did it advertise" and useless for "what exactly did it advertise" — and
  /// the discovery payload carries a random token a test cannot predict, so it
  /// has to be read back rather than reconstructed.
  final List<Uint8List> advertised = [];
  String? connectedTo;

  /// Makes [send] fail, standing in for a link that has dropped but whose
  /// disconnect callback has not arrived yet.
  bool failSends = false;

  @override
  Future<BleAvailability> availability() async {
    calls.add('availability');
    return availabilityResult;
  }

  @override
  Stream<BleTransportEvent> get events => _controller.stream;

  @override
  Future<void> startAdvertising(Uint8List ephemeralId) async {
    calls.add('startAdvertising(${_hex(ephemeralId)})');
    advertised.add(ephemeralId);
  }

  @override
  Future<void> stopAdvertising() async => calls.add('stopAdvertising');

  @override
  Future<void> startScanning() async => calls.add('startScanning');

  @override
  Future<void> stopScanning() async => calls.add('stopScanning');

  @override
  Future<void> connect(String deviceId) async {
    calls.add('connect($deviceId)');
    connectedTo = deviceId;
    connected.add(deviceId);
  }

  @override
  Future<void> disconnect({String? deviceId}) async {
    calls.add(deviceId == null ? 'disconnect' : 'disconnect($deviceId)');
    if (deviceId == null || deviceId == connectedTo) connectedTo = null;
    connected.remove(deviceId);
  }

  @override
  Future<void> send(Uint8List packet, {String? deviceId}) async {
    calls.add(deviceId == null ? 'send' : 'send($deviceId)');
    if (failSends) throw StateError('link down');
    sent.add(packet);
    (sentTo[deviceId ?? connectedTo ?? ''] ??= []).add(packet);
  }

  @override
  Future<void> requestRssi({String? deviceId}) async =>
      calls.add(deviceId == null ? 'requestRssi' : 'requestRssi($deviceId)');

  /// Every device [connect] was called for and [disconnect] has not undone.
  ///
  /// Kept alongside [connectedTo] rather than replacing it: a pairwise test
  /// asks "am I connected", a group test asks "to how many, and which".
  final Set<String> connected = {};

  /// Packets sent, split by which link they went down.
  final Map<String, List<Uint8List>> sentTo = {};

  @override
  Future<void> dispose() async {
    calls.add('dispose');
    await _controller.close();
  }

  // --- Test-side injection ---------------------------------------------------

  void emit(BleTransportEvent event) => _controller.add(event);

  void discover(Micros t, {required Uint8List id, String device = 'peer-1', int rssi = -60}) =>
      emit(BlePeerDiscovered(t, deviceId: device, ephemeralId: id, rssi: rssi));

  void phase(
    Micros t,
    BleLinkPhase phase, {
    int? mtu,
    BleRole? role,
    String? device,
  }) =>
      emit(BleConnectionChanged(
        t,
        phase: phase,
        mtu: mtu,
        role: role,
        deviceId: device,
      ));

  void receive(Micros t, Uint8List data, {String? device}) =>
      emit(BlePacketReceived(t, data, deviceId: device));

  int countCalls(String prefix) =>
      calls.where((c) => c.startsWith(prefix)).length;

  static String _hex(Uint8List b) => b.map((x) => x.toRadixString(16)).join();
}

const Micros second = 1000000;
