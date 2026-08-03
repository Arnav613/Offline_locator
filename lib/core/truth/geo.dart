import 'dart:math' as math;

import '../types.dart';

/// WGS-84 ellipsoid.
const double _wgs84SemiMajorM = 6378137.0;
const double _wgs84Flattening = 1 / 298.257223563;
const double _wgs84E2 = _wgs84Flattening * (2 - _wgs84Flattening);

/// Converts latitude/longitude to metres east and north of a fixed origin.
///
/// A local tangent plane, not a map projection: the radii are evaluated once at
/// the origin and then held constant, which makes the conversion a pair of
/// multiplications and — more importantly — makes it *linear*, so a straight
/// line on the ground stays a straight line in the output. Track fitting depends
/// on that; a conformal projection would quietly bend the truth it is being used
/// to measure.
///
/// Error is well under a centimetre within a kilometre of the origin, which is
/// two orders of magnitude below GNSS noise and three below the errors this is
/// built to measure.
class LocalTangentPlane {
  final double originLatDeg;
  final double originLonDeg;

  /// Metres north per degree of latitude, at the origin.
  final double metresPerDegLat;

  /// Metres east per degree of longitude, at the origin. Shrinks with the cosine
  /// of latitude — at Mumbai's 19 N a degree of longitude is 105 km, not 111.
  final double metresPerDegLon;

  LocalTangentPlane._(
    this.originLatDeg,
    this.originLonDeg,
    this.metresPerDegLat,
    this.metresPerDegLon,
  );

  /// Builds a plane tangent at [latDeg], [lonDeg].
  factory LocalTangentPlane.at(double latDeg, double lonDeg) {
    final lat = latDeg * math.pi / 180;
    final sinLat = math.sin(lat);
    final w = 1 - _wgs84E2 * sinLat * sinLat;

    // Meridional radius: how far north a degree of latitude carries you.
    final m = _wgs84SemiMajorM * (1 - _wgs84E2) / (w * math.sqrt(w));
    // Prime-vertical radius: the east-west one, before the cosine.
    final n = _wgs84SemiMajorM / math.sqrt(w);

    const degToRad = math.pi / 180;
    return LocalTangentPlane._(
      latDeg,
      lonDeg,
      m * degToRad,
      n * math.cos(lat) * degToRad,
    );
  }

  /// Metres east and north of the origin, in the same `(x = east, y = north)`
  /// convention [Vec2] uses everywhere else.
  Vec2 project(double latDeg, double lonDeg) => Vec2(
        (lonDeg - originLonDeg) * metresPerDegLon,
        (latDeg - originLatDeg) * metresPerDegLat,
      );

  /// Inverse of [project], for writing a track back out as coordinates.
  (double, double) unproject(Vec2 local) => (
        originLatDeg + local.y / metresPerDegLat,
        originLonDeg + local.x / metresPerDegLon,
      );

  @override
  String toString() => 'LocalTangentPlane(${originLatDeg.toStringAsFixed(6)}, '
      '${originLonDeg.toStringAsFixed(6)})';
}
