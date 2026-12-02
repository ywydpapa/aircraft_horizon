import 'dart:async';
import 'dart:math' as math;
import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:sensors_plus/sensors_plus.dart';

import 'models/flight_log_entry.dart';
import 'screens/flight_log_screen.dart';
import 'services/attitude_heading_calculator.dart';
import 'services/flight_log_database.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setPreferredOrientations([
    DeviceOrientation.portraitUp,
    DeviceOrientation.portraitDown,
  ]).then((_) {
    runApp(const AttitudeIndicatorApp());
  });
}

class AttitudeIndicatorApp extends StatelessWidget {
  final FlightLogDatabase? database;
  final bool enableSensors;
  final bool enableLocation;
  final bool enableCamera;
  final Duration maxRecordingDuration;
  final double initialHeadingDeg;

  const AttitudeIndicatorApp({
    super.key,
    this.database,
    this.enableSensors = true,
    this.enableLocation = true,
    this.enableCamera = true,
    this.maxRecordingDuration = const Duration(minutes: 3),
    this.initialHeadingDeg = 0.0,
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
        enableCamera: enableCamera,
        maxRecordingDuration: maxRecordingDuration,
        initialHeadingDeg: initialHeadingDeg,
      ),
    );
  }
}

class HorizonScreen extends StatefulWidget {
  final FlightLogDatabase? database;
  final bool enableSensors;
  final bool enableLocation;
  final bool enableCamera;
  final Duration maxRecordingDuration;
  final double initialHeadingDeg;

  const HorizonScreen({
    super.key,
    this.database,
    this.enableSensors = true,
    this.enableLocation = true,
    this.enableCamera = true,
    this.maxRecordingDuration = const Duration(minutes: 3),
    this.initialHeadingDeg = 0.0,
  });

  @override
  State<HorizonScreen> createState() => _HorizonScreenState();
}

class _HorizonScreenState extends State<HorizonScreen>
    with WidgetsBindingObserver {
  StreamSubscription<AccelerometerEvent>? _accelSub;
  StreamSubscription<GyroscopeEvent>? _gyroSub;
  StreamSubscription<MagnetometerEvent>? _magSub;
  StreamSubscription<Position>? _gpsSub;
  Timer? _recordTimer;
  Timer? _elapsedTimer;
  Timer? _maxDurationTimer;

  late final FlightLogDatabase _db;

  // 원시 필터링 각도 (단위: degree)
  double _rawRoll = 0.0;
  double _rawPitch = 0.0;
  double _headingDeg = 0.0;
  bool _hasMagnetometerReading = false;

  // 최근 가속도 값 (지자기 방위각 기울기 보정용)
  double _lastAx = 0.0;
  double _lastAy = 0.0;
  double _lastAz = 9.8;

  // 캘리브레이션(영점 조절) 오프셋
  double _rollOffset = 0.0;
  double _pitchOffset = 0.0;

  // 주간(Classic) / 야간(Night) 모드 토글
  bool _isNightMode = false;

  // 방향 반전, 거치 모드 및 감도 설정
  bool _invertRoll = false;
  bool _invertPitch = false;
  bool _isFlatMode = false; // false: 세로 거치(Upright), true: 바닥 수평(Flat)
  double _sensitivity = 2.0; // 기본 감도 배율 (작게 움직이는 문제 보완)

  // 카메라 배경(HUD) 모드 상태
  bool _isCameraMode = false;
  bool _isCameraInitializing = false;
  String? _cameraError;
  CameraController? _cameraController;
  int _cameraInitToken = 0;

  // GPS 상태 및 최근 위치
  Position? _currentPosition;
  String _gpsStatus = 'GPS 대기 중';
  bool _hasGpsPermissionError = false;

  // SQLite 기록 상태 (최대 3분 자동 제한)
  bool _isRecording = false;
  int _recordIntervalSec = 1;
  int _elapsedRecordingSec = 0;
  int _savedCount = 0;

  // 상보 필터 가중치 (자이로 신뢰도 0.96, 가속도계 보정 0.04)
  static const double _alpha = 0.96;
  static const double _headingAlpha = 0.18;
  DateTime? _lastGyroTime;

  double get _roll => (_invertRoll ? -1.0 : 1.0) * (_rawRoll - _rollOffset) * _sensitivity;
  double get _pitch => (_invertPitch ? -1.0 : 1.0) * (_rawPitch - _pitchOffset) * _sensitivity;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _db = widget.database ?? FlightLogDatabase.instance;
    _headingDeg = ((widget.initialHeadingDeg % 360.0) + 360.0) % 360.0;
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

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_isCameraMode || !widget.enableCamera) return;
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      _disposeCamera();
    } else if (state == AppLifecycleState.resumed) {
      _initCamera();
    }
  }

  Future<void> _toggleCameraMode() async {
    if (_isCameraMode) {
      setState(() {
        _isCameraMode = false;
        _cameraError = null;
      });
      await _disposeCamera();
      return;
    }

    setState(() {
      _isCameraMode = true;
      _cameraError = null;
    });

    if (!widget.enableCamera) {
      setState(() {
        _cameraError = '카메라 비활성 모드';
      });
      return;
    }

    await _initCamera();
  }

  Future<void> _initCamera() async {
    final token = ++_cameraInitToken;
    await _disposeCamera();
    if (!mounted || !_isCameraMode) return;

    setState(() {
      _isCameraInitializing = true;
      _cameraError = null;
    });

    try {
      final cameras = await availableCameras();
      if (cameras.isEmpty) {
        if (!mounted || token != _cameraInitToken) return;
        setState(() {
          _isCameraInitializing = false;
          _cameraError = '사용 가능한 카메라를 찾을 수 없습니다.';
        });
        return;
      }

      final selectedCamera = cameras.firstWhere(
        (c) => c.lensDirection == CameraLensDirection.back,
        orElse: () => cameras.first,
      );

      final controller = CameraController(
        selectedCamera,
        ResolutionPreset.medium,
        enableAudio: false,
      );

      await controller.initialize();
      if (!mounted || !_isCameraMode || token != _cameraInitToken) {
        await controller.dispose();
        return;
      }

      setState(() {
        _cameraController = controller;
        _isCameraInitializing = false;
        _cameraError = null;
      });
    } on CameraException catch (e) {
      if (!mounted || token != _cameraInitToken) return;
      setState(() {
        _isCameraInitializing = false;
        _cameraError = e.description ?? '카메라 권한 또는 초기화 오류가 발생했습니다.';
      });
    } catch (_) {
      if (!mounted || token != _cameraInitToken) return;
      setState(() {
        _isCameraInitializing = false;
        _cameraError = '카메라를 초기화할 수 없습니다.';
      });
    }
  }

  Future<void> _disposeCamera() async {
    final controller = _cameraController;
    _cameraController = null;
    if (controller != null) {
      await controller.dispose();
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
        final accelPitch = _isFlatMode
            ? math.atan2(
                event.y,
                math.sqrt(event.x * event.x + event.z * event.z),
              ) *
              180.0 /
              math.pi
            : math.atan2(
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
          if (!_hasMagnetometerReading) {
            _hasMagnetometerReading = true;
            _headingDeg = computed;
          } else {
            _headingDeg = AttitudeHeadingCalculator.smoothAngleDeg(
              _headingDeg,
              computed,
              _headingAlpha,
            );
          }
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
            if (!_hasMagnetometerReading &&
                pos.speed > 0.5 &&
                pos.heading > 0 &&
                pos.heading <= 360) {
              _headingDeg = pos.heading;
            }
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
      _stopRecording();
      return;
    }

    final maxSec = widget.maxRecordingDuration.inSeconds;
    setState(() {
      _isRecording = true;
      _elapsedRecordingSec = 0;
    });

    _recordCurrentSample();
    _recordTimer = Timer.periodic(
      Duration(seconds: _recordIntervalSec),
      (_) {
        if (_isRecording) {
          _recordCurrentSample();
        }
      },
    );

    _elapsedTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || !_isRecording) return;
      final nextSec = _elapsedRecordingSec + 1;
      if (nextSec >= maxSec) {
        _stopRecording(autoStopped: true);
      } else {
        setState(() => _elapsedRecordingSec = nextSec);
      }
    });

    _maxDurationTimer = Timer(widget.maxRecordingDuration, () {
      if (mounted && _isRecording) {
        _stopRecording(autoStopped: true);
      }
    });
  }

  void _stopRecording({bool autoStopped = false}) {
    _recordTimer?.cancel();
    _recordTimer = null;
    _elapsedTimer?.cancel();
    _elapsedTimer = null;
    _maxDurationTimer?.cancel();
    _maxDurationTimer = null;

    if (!mounted) return;
    setState(() {
      _isRecording = false;
      _elapsedRecordingSec = 0;
    });

    if (autoStopped) {
      final maxMin = widget.maxRecordingDuration.inMinutes;
      final limitLabel = maxMin > 0
          ? '$maxMin분'
          : '${widget.maxRecordingDuration.inSeconds}초';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('최대 기록 시간($limitLabel)에 도달하여 기록을 자동 종료했습니다.'),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  String _formatDurationSeconds(int totalSeconds) {
    final minutes = (totalSeconds ~/ 60).toString().padLeft(2, '0');
    final seconds = (totalSeconds % 60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  void _changeInterval(int seconds) {
    if (_recordIntervalSec == seconds) return;
    setState(() => _recordIntervalSec = seconds);
    if (_isRecording) {
      _recordTimer?.cancel();
      _recordTimer = Timer.periodic(
        Duration(seconds: _recordIntervalSec),
        (_) {
          if (_isRecording) {
            _recordCurrentSample();
          }
        },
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
      // 방위(_headingDeg)는 절대 나침반 값이므로 영점 조절 시 리셋하지 않음
    });
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('현재 수평(Roll/Pitch)을 기준점(0.0°)으로 설정했습니다. (방위 유지)'),
        duration: Duration(milliseconds: 900),
      ),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _recordTimer?.cancel();
    _elapsedTimer?.cancel();
    _maxDurationTimer?.cancel();
    _accelSub?.cancel();
    _gyroSub?.cancel();
    _magSub?.cancel();
    _gpsSub?.cancel();
    _cameraController?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bgOuter =
        _isNightMode ? const Color(0xFF090D14) : const Color(0xFF141820);
    final accentColor =
        _isNightMode ? const Color(0xFF39FF14) : const Color(0xFFFFC107);
    final modeSuffix = _isCameraMode
        ? (_isNightMode ? 'HUD · NIGHT' : 'HUD · CAMERA')
        : (_isNightMode ? 'NIGHT MODE' : 'CLASSIC MODE');

    return Scaffold(
      backgroundColor: bgOuter,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: Text(
          'ATTITUDE · $modeSuffix',
          style: TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.bold,
            letterSpacing: 1.1,
            color: accentColor,
          ),
        ),
        actions: [
          IconButton(
            tooltip: _isCameraMode ? '단색 배경으로 전환' : '카메라 실제 영상으로 전환',
            onPressed: _toggleCameraMode,
            icon: Icon(
              _isCameraMode ? Icons.videocam : Icons.videocam_off,
              color: accentColor,
            ),
          ),
          IconButton(
            tooltip: 'SQLite 기록 보기',
            onPressed: _openLogsScreen,
            icon: Icon(Icons.history, color: accentColor),
          ),
          IconButton(
            tooltip: '수평 영점 조절 (방위 유지)',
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
          PopupMenuButton<String>(
            icon: Icon(Icons.settings, color: accentColor),
            tooltip: '설정 및 센서 방향 보정',
            onSelected: (value) {
              setState(() {
                if (value == 'invert_roll') {
                  _invertRoll = !_invertRoll;
                } else if (value == 'invert_pitch') {
                  _invertPitch = !_invertPitch;
                } else if (value == 'flat_mode') {
                  _isFlatMode = !_isFlatMode;
                } else if (value == 'sens_1.0') {
                  _sensitivity = 1.0;
                } else if (value == 'sens_1.5') {
                  _sensitivity = 1.5;
                } else if (value == 'sens_2.0') {
                  _sensitivity = 2.0;
                } else if (value == 'sens_3.0') {
                  _sensitivity = 3.0;
                }
              });
            },
            itemBuilder: (context) => [
              PopupMenuItem(
                value: 'invert_roll',
                child: Row(
                  children: [
                    Icon(
                      _invertRoll ? Icons.check_box : Icons.check_box_outline_blank,
                      size: 20,
                      color: accentColor,
                    ),
                    const SizedBox(width: 8),
                    Text('Roll 반전 (${_invertRoll ? "켜짐" : "꺼짐"})'),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'invert_pitch',
                child: Row(
                  children: [
                    Icon(
                      _invertPitch ? Icons.check_box : Icons.check_box_outline_blank,
                      size: 20,
                      color: accentColor,
                    ),
                    const SizedBox(width: 8),
                    Text('Pitch 반전 (${_invertPitch ? "켜짐" : "꺼짐"})'),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'flat_mode',
                child: Row(
                  children: [
                    Icon(
                      _isFlatMode ? Icons.check_box : Icons.check_box_outline_blank,
                      size: 20,
                      color: accentColor,
                    ),
                    const SizedBox(width: 8),
                    Text('바닥 수평 모드 (${_isFlatMode ? "켜짐" : "꺼짐"})'),
                  ],
                ),
              ),
              const PopupMenuDivider(),
              PopupMenuItem(
                enabled: false,
                child: Text('감도 설정: ${_sensitivity.toStringAsFixed(1)}x', style: const TextStyle(fontWeight: FontWeight.bold)),
              ),
              PopupMenuItem(
                value: 'sens_1.0',
                child: Text('  • 1.0x (기본) ${_sensitivity == 1.0 ? "✓" : ""}'),
              ),
              PopupMenuItem(
                value: 'sens_1.5',
                child: Text('  • 1.5x ${_sensitivity == 1.5 ? "✓" : ""}'),
              ),
              PopupMenuItem(
                value: 'sens_2.0',
                child: Text('  • 2.0x (추천) ${_sensitivity == 2.0 ? "✓" : ""}'),
              ),
              PopupMenuItem(
                value: 'sens_3.0',
                child: Text('  • 3.0x (민감) ${_sensitivity == 3.0 ? "✓" : ""}'),
              ),
            ],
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
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        if (_isCameraMode)
                          _buildCameraBackground(accentColor),
                        CustomPaint(
                          painter: AttitudeHorizonPainter(
                            rollDeg: _roll,
                            pitchDeg: _pitch,
                            headingDeg: _headingDeg,
                            isNightMode: _isNightMode,
                            showSolidBackground: !_isCameraMode,
                          ),
                        ),
                      ],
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

  Widget _buildCameraBackground(Color accentColor) {
    final controller = _cameraController;
    if (controller != null && controller.value.isInitialized) {
      final isPortrait =
          MediaQuery.of(context).orientation == Orientation.portrait;
      final sensorRatio = controller.value.aspectRatio;
      final previewAspect = isPortrait ? 1.0 / sensorRatio : sensorRatio;

      return Stack(
        fit: StackFit.expand,
        children: [
          FittedBox(
            fit: BoxFit.cover,
            clipBehavior: Clip.hardEdge,
            child: SizedBox(
              width: 100.0,
              height: 100.0 / previewAspect,
              child: CameraPreview(controller),
            ),
          ),
          DecoratedBox(
            decoration: BoxDecoration(
              color: (_isNightMode ? const Color(0xFF06140A) : Colors.black)
                  .withValues(alpha: _isNightMode ? 0.35 : 0.22),
            ),
          ),
        ],
      );
    }

    return Container(
      color: Colors.black87,
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(horizontal: 24),
      child: _isCameraInitializing
          ? Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                CircularProgressIndicator(color: accentColor),
                const SizedBox(height: 12),
                const Text(
                  '카메라 초기화 중...',
                  style: TextStyle(color: Colors.white70, fontSize: 12),
                ),
              ],
            )
          : Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.videocam_off, color: accentColor, size: 28),
                const SizedBox(height: 8),
                Text(
                  _cameraError ?? '카메라를 사용할 수 없습니다.',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
                if (widget.enableCamera) ...[
                  const SizedBox(height: 8),
                  TextButton(
                    onPressed: _initCamera,
                    child: Text(
                      '다시 시도',
                      style: TextStyle(color: accentColor, fontSize: 12),
                    ),
                  ),
                ],
              ],
            ),
    );
  }

  Widget _buildTelemetryBar(Color accentColor) {
    final normalizedHeading = ((_headingDeg % 360.0) + 360.0) % 360.0;
    final displayHeading = normalizedHeading.round() % 360;
    final cardinal =
        AttitudeHeadingCalculator.formatCardinalDirection(normalizedHeading);
    final koreanDir =
        AttitudeHeadingCalculator.formatKoreanDirection(normalizedHeading);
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
                label: 'HDG ($cardinal · $koreanDir)',
                value: '${displayHeading.toString().padLeft(3, '0')}°',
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
    final maxSec = math.max(1, widget.maxRecordingDuration.inSeconds);
    final progress = (_elapsedRecordingSec / maxSec).clamp(0.0, 1.0);
    final timeLabel =
        '${_formatDurationSeconds(_elapsedRecordingSec)} / ${_formatDurationSeconds(maxSec)}';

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
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              ElevatedButton.icon(
                onPressed: _toggleRecording,
                style: ElevatedButton.styleFrom(
                  backgroundColor: _isRecording ? Colors.redAccent : accentColor,
                  foregroundColor: _isRecording ? Colors.white : Colors.black,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                ),
                icon: Icon(
                  _isRecording ? Icons.stop : Icons.fiber_manual_record,
                  size: 16,
                ),
                label: Text(
                  _isRecording ? '중지 (REC)' : '기록 시작',
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 13,
                  ),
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
                    DropdownMenuItem(value: 30, child: Text('30초')),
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
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 4,
                  ),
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
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(
                    value: _isRecording ? progress : 0.0,
                    minHeight: 4,
                    backgroundColor: Colors.white12,
                    valueColor: AlwaysStoppedAnimation<Color>(
                      _isRecording ? Colors.redAccent : accentColor,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Text(
                timeLabel,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: _isRecording ? Colors.redAccent : Colors.white60,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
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
  final double headingDeg;
  final bool isNightMode;
  final bool showSolidBackground;

  AttitudeHorizonPainter({
    required this.rollDeg,
    required this.pitchDeg,
    required this.headingDeg,
    required this.isNightMode,
    this.showSolidBackground = true,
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
    final horizonLineColor = showSolidBackground
        ? (isNightMode ? const Color(0xFF39FF14) : Colors.white)
        : (isNightMode ? const Color(0xFF39FF14) : const Color(0xFF00E5FF));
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
    if (showSolidBackground) {
      canvas.drawRect(
        Rect.fromLTWH(-span, -span + pitchOffsetPx, span * 2, span),
        Paint()..color = skyColor,
      );
      canvas.drawRect(
        Rect.fromLTWH(-span, pitchOffsetPx, span * 2, span),
        Paint()..color = groundColor,
      );
    }

    // 수평선 기준선
    canvas.drawLine(
      Offset(-span, pitchOffsetPx),
      Offset(span, pitchOffsetPx),
      Paint()
        ..color = horizonLineColor
        ..strokeWidth = showSolidBackground ? 2.2 : 2.6,
    );

    // 2. Pitch 사다리 눈금 (10도 간격)
    final tickPaint = Paint()
      ..color = horizonLineColor.withValues(alpha: showSolidBackground ? 0.85 : 0.95)
      ..strokeWidth = showSolidBackground ? 1.5 : 1.8;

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
            shadows: showSolidBackground
                ? null
                : const [
                    Shadow(color: Colors.black, blurRadius: 4),
                  ],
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

    // 4. 하단 방위(Heading) 나침반 테이프 및 방위각 박스
    _drawHeadingTape(canvas, center, radius, horizonLineColor, aircraftColor);

    // 5. 화면 중앙 고정 비행기 마크 (W자형 노란색/야광 그린 지시계)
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

  void _drawHeadingTape(
    Canvas canvas,
    Offset center,
    double radius,
    Color lineColor,
    Color accentColor,
  ) {
    final tapeWidth = radius * 1.08;
    final tapeHeight = 28.0;
    final tapeTop = center.dy + radius * 0.62;
    final tapeRect = Rect.fromCenter(
      center: Offset(center.dx, tapeTop + tapeHeight / 2),
      width: tapeWidth,
      height: tapeHeight,
    );

    // 반투명 HUD 테이프 배경
    canvas.drawRRect(
      RRect.fromRectAndRadius(tapeRect, const Radius.circular(6)),
      Paint()..color = Colors.black.withValues(alpha: 0.48),
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(tapeRect, const Radius.circular(6)),
      Paint()
        ..color = lineColor.withValues(alpha: 0.45)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0,
    );

    const double pxPerDeg = 2.4;
    final normalizedHeading = ((headingDeg % 360.0) + 360.0) % 360.0;
    final int centerStep = (normalizedHeading / 10).floor() * 10;

    canvas.save();
    canvas.clipRRect(
      RRect.fromRectAndRadius(tapeRect, const Radius.circular(6)),
    );

    final tickPaint = Paint()
      ..color = lineColor.withValues(alpha: 0.85)
      ..strokeWidth = 1.3;

    for (int offsetDeg = -60; offsetDeg <= 60; offsetDeg += 10) {
      final rawDeg = centerStep + offsetDeg;
      final wrappedDeg = ((rawDeg % 360) + 360) % 360;
      double diff = rawDeg - normalizedHeading;
      if (diff > 180) diff -= 360;
      if (diff < -180) diff += 360;

      final x = center.dx + diff * pxPerDeg;
      if (x < tapeRect.left - 16 || x > tapeRect.right + 16) continue;

      final isMajor = wrappedDeg % 30 == 0;
      final tickLen = isMajor ? 8.0 : 4.5;
      canvas.drawLine(
        Offset(x, tapeRect.top),
        Offset(x, tapeRect.top + tickLen),
        tickPaint,
      );

      if (isMajor) {
        final label = switch (wrappedDeg) {
          0 => 'N',
          90 => 'E',
          180 => 'S',
          270 => 'W',
          _ => wrappedDeg.toString().padLeft(3, '0'),
        };

        final textPainter = TextPainter(
          text: TextSpan(
            text: label,
            style: TextStyle(
              color: (wrappedDeg % 90 == 0) ? accentColor : lineColor,
              fontSize: (wrappedDeg % 90 == 0) ? 11 : 10,
              fontWeight: FontWeight.bold,
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();

        textPainter.paint(
          canvas,
          Offset(x - textPainter.width / 2, tapeRect.bottom - textPainter.height - 2),
        );
      }
    }
    canvas.restore();

    // 중앙 기준 삼각형 포인터
    final lubberPath = Path()
      ..moveTo(center.dx, tapeRect.top + 1)
      ..lineTo(center.dx - 4.5, tapeRect.top - 5.5)
      ..lineTo(center.dx + 4.5, tapeRect.top - 5.5)
      ..close();
    canvas.drawPath(lubberPath, Paint()..color = accentColor);

    // 현재 방위 디지털 박스 (테이프 위쪽 중앙)
    final displayDeg = normalizedHeading.round() % 360;
    final cardinal = AttitudeHeadingCalculator.formatCardinalDirection(
      normalizedHeading,
    );
    final koreanDir = AttitudeHeadingCalculator.formatKoreanDirection(
      normalizedHeading,
    );
    final hdgText =
        '${displayDeg.toString().padLeft(3, '0')}° $cardinal ($koreanDir)';
    final boxPainter = TextPainter(
      text: TextSpan(
        text: hdgText,
        style: TextStyle(
          color: accentColor,
          fontSize: 11,
          fontWeight: FontWeight.bold,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();

    final boxRect = Rect.fromCenter(
      center: Offset(center.dx, tapeRect.top - 16),
      width: boxPainter.width + 14,
      height: boxPainter.height + 6,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(boxRect, const Radius.circular(4)),
      Paint()..color = Colors.black.withValues(alpha: 0.72),
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(boxRect, const Radius.circular(4)),
      Paint()
        ..color = accentColor.withValues(alpha: 0.85)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2,
    );
    boxPainter.paint(
      canvas,
      Offset(
        center.dx - boxPainter.width / 2,
        boxRect.center.dy - boxPainter.height / 2,
      ),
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
        oldDelegate.headingDeg != headingDeg ||
        oldDelegate.isNightMode != isNightMode ||
        oldDelegate.showSolidBackground != showSolidBackground;
  }
}