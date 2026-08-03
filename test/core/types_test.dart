import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/types.dart';

void main() {
  group('Vec2', () {
    test('bearing is clockwise from +y (local north)', () {
      // The whole app's direction convention rests on this. North is +y, east is
      // +x, and bearing increases clockwise, matching how a compass reads.
      expect(const Vec2(0, 1).bearing, closeTo(0, 1e-9));
      expect(const Vec2(1, 0).bearing, closeTo(math.pi / 2, 1e-9));
      expect(const Vec2(0, -1).bearing.abs(), closeTo(math.pi, 1e-9));
      expect(const Vec2(-1, 0).bearing, closeTo(-math.pi / 2, 1e-9));
    });

    test('rotated preserves length', () {
      const v = Vec2(3, 4);
      for (final angle in [0.0, 0.5, math.pi, -2.1]) {
        expect(v.rotated(angle).norm, closeTo(5.0, 1e-9));
      }
    });

    test('rotating by the frame offset then back is identity', () {
      // The relative EKF rotates the peer's displacement into our frame every
      // prediction step, so a rotation that leaked error would accumulate.
      const v = Vec2(12.5, -3.25);
      final round = v.rotated(0.9).rotated(-0.9);
      expect(round.x, closeTo(v.x, 1e-9));
      expect(round.y, closeTo(v.y, 1e-9));
    });
  });

  group('wrapPi', () {
    test('wraps into (-pi, pi]', () {
      expect(wrapPi(0), closeTo(0, 1e-9));
      expect(wrapPi(3 * math.pi), closeTo(math.pi, 1e-9));
      expect(wrapPi(-3 * math.pi), closeTo(math.pi, 1e-9));
      expect(wrapPi(math.pi / 2), closeTo(math.pi / 2, 1e-9));
    });

    test('angleDiff takes the short way round', () {
      // Heading 350deg to 10deg is +20deg, not -340deg. Getting this wrong shows
      // up as the direction arrow spinning the long way round the dial.
      final a = 10 * math.pi / 180;
      final b = 350 * math.pi / 180;
      expect(angleDiff(a, b) * 180 / math.pi, closeTo(20, 1e-6));
      expect(angleDiff(b, a) * 180 / math.pi, closeTo(-20, 1e-6));
    });
  });

  group('Quat', () {
    test('yaw round-trips through a z-rotation quaternion', () {
      for (final yaw in [0.0, 0.3, 1.57, -2.2, 3.0]) {
        final q = Quat(math.cos(yaw / 2), 0, 0, math.sin(yaw / 2));
        expect(q.yaw, closeTo(yaw, 1e-9));
      }
    });

    test('rotate preserves vector length', () {
      final q = Quat(math.cos(0.4), math.sin(0.4) * 0.6, math.sin(0.4) * 0.8, 0)
          .normalized();
      const v = Vec3(1, 2, 3);
      expect(q.rotate(v).norm, closeTo(v.norm, 1e-9));
    });

    test('conjugate undoes rotation', () {
      final q = Quat(0.7071, 0, 0.7071, 0).normalized();
      const v = Vec3(1, 2, 3);
      final back = q.conjugate.rotate(q.rotate(v));
      expect(back.x, closeTo(v.x, 1e-6));
      expect(back.y, closeTo(v.y, 1e-6));
      expect(back.z, closeTo(v.z, 1e-6));
    });

    test('identity rotation leaves vectors alone', () {
      const v = Vec3(1, -2, 3.5);
      final r = Quat.identity.rotate(v);
      expect(r, equals(v));
    });
  });
}
