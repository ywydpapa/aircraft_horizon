class FlightLogEntry {
  final int? id;
  final DateTime recordedAt;
  final double? latitude;
  final double? longitude;
  final double? altitude;
  final double? speed;
  final double? accuracy;
  final double rollDeg;
  final double pitchDeg;
  final double headingDeg;

  const FlightLogEntry({
    this.id,
    required this.recordedAt,
    this.latitude,
    this.longitude,
    this.altitude,
    this.speed,
    this.accuracy,
    required this.rollDeg,
    required this.pitchDeg,
    required this.headingDeg,
  });

  Map<String, Object?> toMap() {
    return {
      if (id != null) 'id': id,
      'recorded_at_ms': recordedAt.millisecondsSinceEpoch,
      'latitude': latitude,
      'longitude': longitude,
      'altitude': altitude,
      'speed': speed,
      'accuracy': accuracy,
      'roll_deg': rollDeg,
      'pitch_deg': pitchDeg,
      'heading_deg': headingDeg,
    };
  }

  factory FlightLogEntry.fromMap(Map<String, Object?> map) {
    return FlightLogEntry(
      id: map['id'] as int?,
      recordedAt: DateTime.fromMillisecondsSinceEpoch(
        map['recorded_at_ms'] as int,
      ),
      latitude: (map['latitude'] as num?)?.toDouble(),
      longitude: (map['longitude'] as num?)?.toDouble(),
      altitude: (map['altitude'] as num?)?.toDouble(),
      speed: (map['speed'] as num?)?.toDouble(),
      accuracy: (map['accuracy'] as num?)?.toDouble(),
      rollDeg: (map['roll_deg'] as num).toDouble(),
      pitchDeg: (map['pitch_deg'] as num).toDouble(),
      headingDeg: (map['heading_deg'] as num).toDouble(),
    );
  }

  bool get hasGpsFix => latitude != null && longitude != null;
}
