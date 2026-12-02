import 'dart:math' as math;

class AttitudeHeadingCalculator {
  /// Calculates tilt-compensated magnetic heading in degrees [0, 360)
  /// from accelerometer (ax, ay, az) and magnetometer (mx, my, mz) readings.
  ///
  /// Uses forward vector F = (0, 1, -1) so heading remains continuous whether
  /// the device is held flat on a surface (+Y forward) or upright (-Z forward).
  /// Returns null if the cross product magnitude is too small (degenerate input).
  static double? computeHeadingDeg({
    required double ax,
    required double ay,
    required double az,
    required double mx,
    required double my,
    required double mz,
  }) {
    final aNormLen = math.sqrt(ax * ax + ay * ay + az * az);
    if (aNormLen < 1e-3) return null;

    final gX = ax / aNormLen;
    final gY = ay / aNormLen;
    final gZ = az / aNormLen;

    // East vector E = M x G
    final ex = my * gZ - mz * gY;
    final ey = mz * gX - mx * gZ;
    final ez = mx * gY - my * gX;

    final eLen = math.sqrt(ex * ex + ey * ey + ez * ez);
    if (eLen < 1e-3) return null;

    final eNormX = ex / eLen;
    final eNormY = ey / eLen;
    final eNormZ = ez / eLen;

    // North vector N = G x E (unit length since G ⊥ E)
    final nNormY = gZ * eNormX - gX * eNormZ;
    final nNormZ = gX * eNormY - gY * eNormX;

    // Project forward vector F = (0, 1, -1) onto East and North axes
    final eastComponent = eNormY - eNormZ;
    final northComponent = nNormY - nNormZ;

    final headingRad = math.atan2(eastComponent, northComponent);
    return (headingRad * 180.0 / math.pi + 360.0) % 360.0;
  }

  /// Smoothly interpolates circular angles (0..360) across the 0/360 boundary.
  static double smoothAngleDeg(
    double currentDeg,
    double targetDeg,
    double alpha,
  ) {
    final diff = ((targetDeg - currentDeg + 540.0) % 360.0) - 180.0;
    return (currentDeg + alpha * diff + 360.0) % 360.0;
  }

  static String formatCardinalDirection(double headingDeg) {
    const directions = ['N', 'NE', 'E', 'SE', 'S', 'SW', 'W', 'NW'];
    final normalized = ((headingDeg % 360.0) + 360.0) % 360.0;
    final index = ((normalized + 22.5) / 45.0).floor() % 8;
    return directions[index];
  }

  static String formatKoreanDirection(double headingDeg) {
    const directions = ['북', '북동', '동', '남동', '남', '남서', '서', '북서'];
    final normalized = ((headingDeg % 360.0) + 360.0) % 360.0;
    final index = ((normalized + 22.5) / 45.0).floor() % 8;
    return directions[index];
  }
}
