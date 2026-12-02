import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:sensors_plus/sensors_plus.dart';

import 'models/flight_log_entry.dart';
import 'screens/flight_log_screen.dart';
import 'services/attitude_heading_calculator.dart';
import 'services/flight_log_database.dart';

void main() {
  runApp(const AttitudeIndicatorApp());
}

class AttitudeIndicatorApp extends StatelessWidget {
  final FlightLogDatabase? database;
  final bool enableSensors;
  final bool enableLocation;

  const AttitudeIndicatorApp({
    super.key,
    this.database,
    this.enableSensors = true,
    this.enableLocation = true,
  });

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Digital Attitude Indicator',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(),
      home: HorizonScreen(
        database: database,
        enableSensors: enableSensors,
        enableLocation: enableLocation,
      ),
    );
  }
}

class HorizonScreen extends StatefulWidget {
  final FlightLogDatabase? database;
  final bool enableSensors;
  final bool enableLocation;

  const HorizonScreen({
    super.key,
    this.database,
    this.enableSensors = true,
    this.enableLocation = true,
  });

  @override
  State<HorizonScreen> createState() => _HorizonScreenState();
}

class _HorizonScreenState extends State<HorizonScreen> {
  StreamSubscription<AccelerometerEvent>? _accelSub;
  StreamSubscription<GyroscopeEvent>? _gyroSub;
  StreamSubscription<MagnetometerEvent>? _magSub;
  StreamSubscription<Position>? _gpsSub;
  Timer? _recordTimer;

  late final FlightLogDatabase _db;

  // 원시 필터링 각도 (단위: degree)
  double _rawRoll = 0.0;
  double _rawPitch = 0.0;
  double _headingDeg = 0.0;

  // 최근 가속도 값 (지자기 방위각 기울기 보정용)
  double _lastAx = 0.0;
  double _lastAy = 0.0;
  double _lastAz = 9.8;

  // 캘리브레이션(영점 조절) 오프셋
  double _rollOffset = 0.0;
  double _pitchOffset = 0.0;

  // 주간(Classic) / 야간(Night) 모드 토글
  bool _isNightMode = false;

  // GPS 상태 및 최근 위치
  Position? _currentPosition;
  String _gpsStatus = 'GPS 대기 중';
  bool _hasGpsPermissionError = false;

  // SQLite 기록 상태
  bool _isRecording = false;
  int _recordIntervalSec = 1;
  int _savedCount = 0;

  // 상보 필터 가중치 (자이로 신뢰도 0.96, 가속도계 보정 0.04)
  static const double _alpha = 0.96;
  static const double _headingAlpha = 0.18;
  DateTime? _lastGyroTime;

  double get _roll => _rawRoll - _rollOffset;
  double get _pitch => _rawPitch - _pitchOffset;

  @override
  void initState() {
    super.initState();
    _db = widget.database ?? FlightLogDatabase.instance;
    _refreshSavedCount();
    if (widget.enableSensors) {
      _startSensors();
    }
    if (widget.enableLocation) {
      _startLocationTracking();
    } else {
      _gpsStatus = 'GPS 비활성';
    }
  }

  Future<void> _refreshSavedCount() async {
    try {
      final count = await _db.getLogCount();
      if (!mounted) return;
      setState(() => _savedCount = count);
    } catch (_) {
      // DB 초기화 전이나 테스트 환경 예외 무시
    }
  }

  void _startSensors() {
    _accelSub = accelerometerEventStream(
      samplingPeriod: SensorInterval.gameInterval,
    ).listen(
      (AccelerometerEvent event) {
        _lastAx = event.x;
        _lastAy = event.y;
        _lastAz = event.z;

        // 가속도 벡터(x, y, z)로부터 roll 및 pitch 계산 (라디안 -> 도)
        final accelRoll = math.atan2(
              event.x,
              math.sqrt(event.y * event.y + event.z * event.z),
            ) *
            180.0 /
            math.pi;
        final accelPitch = math.atan2(
              -event.y,
              math.sqrt(event.x * event.x + event.z * event.z),
            ) *
            180.0 /
            math.pi;

        final now = DateTime.now();
        if (_lastGyroTime == null) {
          _lastGyroTime = now;
          _rawRoll = accelRoll;
          _rawPitch = accelPitch;
          return;
        }

        final dt = now.difference(_lastGyroTime!).inMicroseconds / 1e6;
        _lastGyroTime = now;

        if (dt <= 0 || dt > 0.5) {
          _rawRoll = accelRoll;
          _rawPitch = accelPitch;
          return;
        }

        if (!mounted) return;
        // 상보 필터 결합
        setState(() {
          _rawRoll = _alpha * _rawRoll + (1.0 - _alpha) * accelRoll;
          _rawPitch = _alpha * _rawPitch + (1.0 - _alpha) * accelPitch;
        });
      },
      onError: (_) {},
    );

    _gyroSub = gyroscopeEventStream(
      samplingPeriod: SensorInterval.gameInterval,
    ).listen(
      (GyroscopeEvent event) {
        final now = DateTime.now();
        if (_lastGyroTime == null) {
          _lastGyroTime = now;
          return;
        }
        final dt = now.difference(_lastGyroTime!).inMicroseconds / 1e6;
        _lastGyroTime = now;

        if (dt <= 0 || dt > 0.5) return;

        // 자이로 각속도(rad/s) 적분 (deg/s * dt)
        final gyroRollRate = event.y * 180.0 / math.pi;
        final gyroPitchRate = event.x * 180.0 / math.pi;

        if (!mounted) return;
        setState(() {
          _rawRoll = _alpha * (_rawRoll + gyroRollRate * dt) +
              (1.0 - _alpha) * _rawRoll;
          _rawPitch = _alpha * (_rawPitch + gyroPitchRate * dt) +
              (1.0 - _alpha) * _rawPitch;
        });
      },
      onError: (_) {},
    );

    _magSub = magnetometerEventStream(
      samplingPeriod: SensorInterval.gameInterval,
    ).listen(
      (MagnetometerEvent event) {
        final computed = AttitudeHeadingCalculator.computeHeadingDeg(
          ax: _lastAx,
          ay: _lastAy,
          az: _lastAz,
          mx: event.x,
          my: event.y,
          mz: event.z,
        );
        if (computed == null || !mounted) return;
        setState(() {
          _headingDeg = AttitudeHeadingCalculator.smoothAngleDeg(
            _headingDeg,
            computed,
            _headingAlpha,
          );
        });
      },
      onError: (_) {},
    );
  }

  Future<void> _startLocationTracking() async {
    await _gpsSub?.cancel();
    _gpsSub = null;

    try {
      final serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) {
        if (!mounted) return;
        setState(() {
          _gpsStatus = '위치 서비스 꺼짐';
          _hasGpsPermissionError = true;
        });
        return;
      }

      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }

      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        if (!mounted) return;
        setState(() {
          _gpsStatus = '위치 권한 필요';
          _hasGpsPermissionError = true;
        });
        return;
      }

      if (!mounted) return;
      setState(() {
        _gpsStatus = 'GPS 탐색 중...';
        _hasGpsPermissionError = false;
      });

      final lastKnown = await Geolocator.getLastKnownPosition();
      if (lastKnown != null && mounted) {
        setState(() {
          _currentPosition = lastKnown;
          _gpsStatus = 'GPS 수신 중';
        });
      }

      _gpsSub = Geolocator.getPositionStream(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          distanceFilter: 0,
        ),
      ).listen(
        (Position pos) {
          if (!mounted) return;
          setState(() {
            _currentPosition = pos;
            _gpsStatus = 'GPS 수신 중';
            _hasGpsPermissionError = false;
          });
        },
        onError: (_) {
          if (!mounted) return;
          setState(() {
            _gpsStatus = 'GPS 수신 오류';
          });
        },
      );
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _gpsStatus = 'GPS 사용 불가';
      });
    }
  }

  Future<void> _recordCurrentSample({bool showFeedback = false}) async {
    final pos = _currentPosition;
    final entry = FlightLogEntry(
      recordedAt: DateTime.now(),
      latitude: pos?.latitude,
      longitude: pos?.longitude,
      altitude: pos?.altitude,
      speed: pos?.speed,
      accuracy: pos?.accuracy,
      rollDeg: _roll,
      pitchDeg: _pitch,
      headingDeg: _headingDeg,
    );

    await _db.insertLog(entry);
    final count = await _db.getLogCount();
    if (!mounted) return;
    setState(() => _savedCount = count);

    if (showFeedback) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('현재 자세·방위·위치 기록을 저장했습니다. (총 $count건)'),
          duration: const Duration(milliseconds: 900),
        ),
      );
    }
  }

  void _toggleRecording() {
    if (_isRecording) {
      _recordTimer?.cancel();
      _recordTimer = null;
      setState(() => _isRecording = false);
      return;
    }

    setState(() => _isRecording = true);
    _recordCurrentSample();
    _recordTimer = Timer.periodic(
      Duration(seconds: _recordIntervalSec),
      (_) => _recordCurrentSample(),
    );
  }

  void _changeInterval(int seconds) {
    if (_recordIntervalSec == seconds) return;
    setState(() => _recordIntervalSec = seconds);
    if (_isRecording) {
      _recordTimer?.cancel();
      _recordTimer = Timer.periodic(
        Duration(seconds: _recordIntervalSec),
        (_) => _recordCurrentSample(),
      );
    }
  }

  Future<void> _openLogsScreen() async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => FlightLogScreen(
          database: _db,
          isNightMode: _isNightMode,
        ),
      ),
    );
    await _refreshSavedCount();
  }

  void _calibrateZero() {
    setState(() {
      _rollOffset = _rawRoll;
      _pitchOffset = _rawPitch;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('현재 자세를 기준점(0.0°)으로 설정했습니다.'),
        duration: Duration(milliseconds: 900),
      ),
    );
  }

  @override
  void dispose() {
    _recordTimer?.cancel();
    _accelSub?.cancel();
    _gyroSub?.cancel();
    _magSub?.cancel();
    _gpsSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bgOuter =
        _isNightMode ? const Color(0xFF090D14) : const Color(0xFF141820);
    final accentColor =
        _isNightMode ? const Color(0xFF39FF14) : const Color(0xFFFFC107);

    return Scaffold(
      backgroundColor: bgOuter,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: Text(
          _isNightMode ? 'ATTITUDE · NIGHT MODE' : 'ATTITUDE · CLASSIC MODE',
          style: TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.bold,
            letterSpacing: 1.1,
            color: accentColor,
          ),
        ),
        actions: [
          IconButton(
            tooltip: 'SQLite 기록 보기',
            onPressed: _openLogsScreen,
            icon: Icon(Icons.history, color: accentColor),
          ),
          IconButton(
            tooltip: '영점 조절 (Calibrate)',
            onPressed: _calibrateZero,
            icon: Icon(Icons.gps_fixed, color: accentColor),
          ),
          IconButton(
            tooltip: _isNightMode ? '주간 모드로 전환' : '야간 모드로 전환',
            onPressed: () => setState(() => _isNightMode = !_isNightMode),
            icon: Icon(
              _isNightMode ? Icons.wb_sunny : Icons.nightlight_round,
              color: accentColor,
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: Center(
              child: AspectRatio(
                aspectRatio: 1.0,
                child: Padding(
                  padding: const EdgeInsets.all(16.0),
                  child: ClipOval(
                    child: CustomPaint(
                      painter: AttitudeHorizonPainter(
                        rollDeg: _roll,
                        pitchDeg: _pitch,
                        isNightMode: _isNightMode,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          _buildTelemetryBar(accentColor),
          const SizedBox(height: 10),
          _buildRecordingBar(accentColor),
          const SizedBox(height: 14),
        ],
      ),
    );
  }

  Widget _buildTelemetryBar(Color accentColor) {
    final cardinal =
        AttitudeHeadingCalculator.formatCardinalDirection(_headingDeg);
    final pos = _currentPosition;
    final gpsLine = pos != null
        ? '${pos.latitude.toStringAsFixed(5)}, ${pos.longitude.toStringAsFixed(5)}'
            ' · ALT ${pos.altitude.toStringAsFixed(1)}m'
        : _gpsStatus;

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16),
      padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 14),
      decoration: BoxDecoration(
        color: _isNightMode
            ? const Color(0xFF0F1912)
            : const Color(0xFF1E2430),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: accentColor.withValues(alpha: 0.35)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceAround,
            children: [
              _MetricTile(
                label: 'ROLL',
                value: '${_roll >= 0 ? '+' : ''}${_roll.toStringAsFixed(1)}°',
                color: accentColor,
              ),
              Container(width: 1, height: 32, color: Colors.white12),
              _MetricTile(
                label: 'PITCH',
                value:
                    '${_pitch >= 0 ? '+' : ''}${_pitch.toStringAsFixed(1)}°',
                color: accentColor,
              ),
              Container(width: 1, height: 32, color: Colors.white12),
              _MetricTile(
                label: 'HDG ($cardinal)',
                value: '${_headingDeg.toStringAsFixed(0).padLeft(3, '0')}°',
                color: accentColor,
              ),
            ],
          ),
          const SizedBox(height: 10),
          Container(height: 1, color: Colors.white12),
          const SizedBox(height: 8),
          Row(
            children: [
              Icon(
                pos != null ? Icons.location_on : Icons.location_searching,
                size: 16,
                color: pos != null ? accentColor : Colors.white54,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  gpsLine,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    color: Colors.white70,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              if (_hasGpsPermissionError)
                TextButton(
                  onPressed: _startLocationTracking,
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: Text(
                    '권한 재요청',
                    style: TextStyle(fontSize: 12, color: accentColor),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildRecordingBar(Color accentColor) {
    final cardColor =
        _isNightMode ? const Color(0xFF0F1912) : const Color(0xFF1E2430);

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16),
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 12),
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: _isRecording
              ? Colors.redAccent.withValues(alpha: 0.7)
              : accentColor.withValues(alpha: 0.35),
        ),
      ),
      child: Row(
        children: [
          ElevatedButton.icon(
            onPressed: _toggleRecording,
            style: ElevatedButton.styleFrom(
              backgroundColor: _isRecording ? Colors.redAccent : accentColor,
              foregroundColor: _isRecording ? Colors.white : Colors.black,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            ),
            icon: Icon(
              _isRecording ? Icons.stop : Icons.fiber_manual_record,
              size: 16,
            ),
            label: Text(
              _isRecording ? '중지 (REC)' : '기록 시작',
              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
            ),
          ),
          const SizedBox(width: 8),
          DropdownButtonHideUnderline(
            child: DropdownButton<int>(
              value: _recordIntervalSec,
              dropdownColor: cardColor,
              style: TextStyle(color: accentColor, fontSize: 12),
              items: const [
                DropdownMenuItem(value: 1, child: Text('1초')),
                DropdownMenuItem(value: 2, child: Text('2초')),
                DropdownMenuItem(value: 5, child: Text('5초')),
                DropdownMenuItem(value: 10, child: Text('10초')),
              ],
              onChanged: (value) {
                if (value != null) _changeInterval(value);
              },
            ),
          ),
          const Spacer(),
          IconButton(
            tooltip: '현재 1건 수동 저장',
            onPressed: () => _recordCurrentSample(showFeedback: true),
            icon: Icon(Icons.save_alt, color: accentColor, size: 20),
          ),
          InkWell(
            onTap: _openLogsScreen,
            borderRadius: BorderRadius.circular(8),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              child: Text(
                '$_savedCount건',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                  color: accentColor,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MetricTile extends StatelessWidget {
  final String label;
  final String value;
  final Color color;

  const _MetricTile({
    required this.label,
    required this.value,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: const TextStyle(
            fontSize: 11,
            color: Colors.white60,
            letterSpacing: 1.2,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          value,
          style: TextStyle(
            fontSize: 19,
            fontWeight: FontWeight.bold,
            fontFeatures: const [FontFeature.tabularFigures()],
            color: color,
          ),
        ),
      ],
    );
  }
}

class AttitudeHorizonPainter extends CustomPainter {
  final double rollDeg;
  final double pitchDeg;
  final bool isNightMode;

  AttitudeHorizonPainter({
    required this.rollDeg,
    required this.pitchDeg,
    required this.isNightMode,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = math.min(size.width, size.height) / 2;

    // 주간 모드(파란 하늘 / 갈색 땅) vs 야간 모드(딥 네이비 / 다크 올리브-블랙)
    final skyColor =
    isNightMode ? const Color(0xFF0A1628) : const Color(0xFF1E88E5);
    final groundColor =
    isNightMode ? const Color(0xFF1A1612) : const Color(0xFF6D4C41);
    final horizonLineColor =
    isNightMode ? const Color(0xFF39FF14) : Colors.white;
    final aircraftColor =
    isNightMode ? const Color(0xFF39FF14) : const Color(0xFFFFD54F);

    // 1. Roll 회전 적용 (수평선이 실제 기기 기울기 반대 방향으로 회전)
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(-rollDeg * math.pi / 180.0);

    // Pitch 1도당 화면 이동 픽셀 수
    const double pixelsPerDegree = 3.2;
    final double pitchOffsetPx = pitchDeg * pixelsPerDegree;

    // 하늘과 땅 영역을 넉넉하게 그려 회전 시 빈 공간 방지
    final double span = size.width * 2.5;
    canvas.drawRect(
      Rect.fromLTWH(-span, -span + pitchOffsetPx, span * 2, span),
      Paint()..color = skyColor,
    );
    canvas.drawRect(
      Rect.fromLTWH(-span, pitchOffsetPx, span * 2, span),
      Paint()..color = groundColor,
    );

    // 수평선 기준선
    canvas.drawLine(
      Offset(-span, pitchOffsetPx),
      Offset(span, pitchOffsetPx),
      Paint()
        ..color = horizonLineColor
        ..strokeWidth = 2.2,
    );

    // 2. Pitch 사다리 눈금 (10도 간격)
    final tickPaint = Paint()
      ..color = horizonLineColor.withValues(alpha: 0.85)
      ..strokeWidth = 1.5;

    for (int deg = -40; deg <= 40; deg += 10) {
      if (deg == 0) continue;
      final y = pitchOffsetPx - (deg * pixelsPerDegree);
      final halfWidth = (deg % 20 == 0) ? 36.0 : 20.0;

      canvas.drawLine(
        Offset(-halfWidth, y),
        Offset(halfWidth, y),
        tickPaint,
      );

      final textPainter = TextPainter(
        text: TextSpan(
          text: '${deg.abs()}',
          style: TextStyle(
            color: horizonLineColor,
            fontSize: 11,
            fontWeight: FontWeight.w600,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();

      textPainter.paint(
        canvas,
        Offset(-halfWidth - textPainter.width - 6, y - textPainter.height / 2),
      );
      textPainter.paint(
        canvas,
        Offset(halfWidth + 6, y - textPainter.height / 2),
      );
    }

    canvas.restore();

    // 3. 상단 뱅크(Bank) 각도 arc 눈금
    _drawBankScale(canvas, center, radius, horizonLineColor);

    // 4. 화면 중앙 고정 비행기 마크 (W자형 노란색/야광 그린 지시계)
    _drawAircraftSymbol(canvas, center, aircraftColor);

    // 원형 계기판 외곽 테두리
    canvas.drawCircle(
      center,
      radius - 1.5,
      Paint()
        ..color = aircraftColor.withValues(alpha: 0.55)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3.0,
    );
  }

  void _drawBankScale(
      Canvas canvas,
      Offset center,
      double radius,
      Color color,
      ) {
    const bankAngles = [-60, -45, -30, -20, -10, 0, 10, 20, 30, 45, 60];
    final paint = Paint()
      ..color = color.withValues(alpha: 0.8)
      ..strokeWidth = 1.6;

    for (final angle in bankAngles) {
      final rad = (angle - 90) * math.pi / 180.0;
      final outerR = radius - 8;
      final innerR = outerR - (angle % 30 == 0 ? 12 : 7);

      canvas.drawLine(
        Offset(center.dx + math.cos(rad) * innerR,
            center.dy + math.sin(rad) * innerR),
        Offset(center.dx + math.cos(rad) * outerR,
            center.dy + math.sin(rad) * outerR),
        paint,
      );
    }

    // 현재 Roll 위치를 가리키는 상단 포인터
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(-rollDeg * math.pi / 180.0);
    final pointerPath = Path()
      ..moveTo(0, -(radius - 22))
      ..lineTo(-6, -(radius - 12))
      ..lineTo(6, -(radius - 12))
      ..close();
    canvas.drawPath(pointerPath, Paint()..color = color);
    canvas.restore();
  }

  void _drawAircraftSymbol(Canvas canvas, Offset center, Color color) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 3.5
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..style = PaintingStyle.stroke;

    // 중앙 점
    canvas.drawCircle(
      center,
      3.5,
      Paint()
        ..color = color
        ..style = PaintingStyle.fill,
    );

    // 좌우 날개 지시선
    final wingPath = Path()
      ..moveTo(center.dx - 65, center.dy)
      ..lineTo(center.dx - 24, center.dy)
      ..lineTo(center.dx - 12, center.dy + 10)
      ..moveTo(center.dx + 12, center.dy + 10)
      ..lineTo(center.dx + 24, center.dy)
      ..lineTo(center.dx + 65, center.dy);

    canvas.drawPath(wingPath, paint);
  }

  @override
  bool shouldRepaint(covariant AttitudeHorizonPainter oldDelegate) {
    return oldDelegate.rollDeg != rollDeg ||
        oldDelegate.pitchDeg != pitchDeg ||
        oldDelegate.isNightMode != isNightMode;
  }
}