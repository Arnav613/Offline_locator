import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/ble_transport.dart';
import 'package:offline_location/ble/channel_transport.dart';

/// The shared contract with `BleHandler.kt` and `BleHandler.swift`.
///
/// The key names in this file and the key names in those two are the same
/// strings, and nothing but this checks that they agree. A field the native side
/// sends and this side never reads compiles and runs and silently discards the
/// work — which is exactly what happened to `device`, emitted by both platforms
/// and read by neither, leaving every link in a group indistinguishable.
BleTransportEvent? _decode(Map<String, Object?> map) =>
    ChannelBleTransport.decodeEvent(map);

void main() {
  group('every connection-scoped event names its link', () {
    test('a phase change carries the device', () {
      final e = _decode({
        't': 1000,
        'e': 'phase',
        'phase': 'ready',
        'mtu': 185,
        'role': 'central',
        'device': 'AA:BB:CC',
      });
      expect(e, isA<BleConnectionChanged>());
      final phase = e! as BleConnectionChanged;
      expect(phase.deviceId, 'AA:BB:CC');
      expect(phase.phase, BleLinkPhase.ready);
      expect(phase.mtu, 185);
      expect(phase.role, BleRole.central);
    });

    test('a packet carries the link it arrived on', () {
      final e = _decode({
        't': 1000,
        'e': 'packet',
        'data': Uint8List.fromList([1, 2, 3]),
        'device': 'AA:BB:CC',
      });
      final packet = e! as BlePacketReceived;
      expect(packet.deviceId, 'AA:BB:CC');
      expect(packet.data, [1, 2, 3]);
    });

    test('a signal reading carries the link it was taken on', () {
      final e = _decode({
        't': 1000,
        'e': 'rssi',
        'rssi': -60,
        'device': 'AA:BB:CC',
      });
      final rssi = e! as BleRssiSample;
      expect(rssi.deviceId, 'AA:BB:CC');
      expect(rssi.rssi, -60);
    });

    test('discovery carries the device to dial', () {
      final e = _decode({
        't': 1000,
        'e': 'discovered',
        'device': 'AA:BB:CC',
        'id': Uint8List.fromList([9, 9]),
        'rssi': -70,
      });
      final found = e! as BlePeerDiscovered;
      expect(found.deviceId, 'AA:BB:CC');
      expect(found.ephemeralId, [9, 9]);
    });
  });

  group('a native side that predates several links at once', () {
    /// Null means "the only link there is", which is what the pairwise path has
    /// always assumed — so an older handler keeps working rather than producing
    /// events that belong to nobody.
    test('a phase with no device decodes as the only link', () {
      final e = _decode({'t': 1000, 'e': 'phase', 'phase': 'ready'});
      expect((e! as BleConnectionChanged).deviceId, isNull);
    });

    test('a packet with no device decodes as the only link', () {
      final e = _decode({
        't': 1000,
        'e': 'packet',
        'data': Uint8List.fromList([1]),
      });
      expect((e! as BlePacketReceived).deviceId, isNull);
    });

    test('a reading with no device decodes as the only link', () {
      final e = _decode({'t': 1000, 'e': 'rssi', 'rssi': -60});
      expect((e! as BleRssiSample).deviceId, isNull);
    });
  });

  group('what must never throw', () {
    /// A newer native layer emitting something this build has never heard of
    /// must be ignored, not allowed to tear down the stream mid-session.
    test('an unknown event kind is ignored', () {
      expect(_decode({'t': 1000, 'e': 'something-new'}), isNull);
    });

    test('an event with no timestamp is ignored', () {
      // Never stamped on this side: platform-channel latency would land in the
      // log and break replay determinism.
      expect(_decode({'e': 'phase', 'phase': 'ready'}), isNull);
    });

    test('a phase name this build does not know is not a crash', () {
      final e = _decode({'t': 1000, 'e': 'phase', 'phase': 'quantum'});
      expect(e, isA<BleConnectionChanged>());
    });

    test('an error carries its reason and whether to give up', () {
      final e = _decode({
        't': 1000,
        'e': 'error',
        'code': 'scan-failed',
        'message': 'scan error 2',
        'fatal': true,
      });
      final error = e! as BleTransportError;
      expect(error.code, 'scan-failed');
      expect(error.fatal, isTrue);
    });
  });
}
