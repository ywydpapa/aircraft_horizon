import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/flight_log_entry.dart';
import '../services/attitude_heading_calculator.dart';
import '../services/flight_log_database.dart';

class FlightLogScreen extends StatefulWidget {
  final FlightLogDatabase database;
  final bool isNightMode;

  const FlightLogScreen({
    super.key,
    required this.database,
    required this.isNightMode,
  });

  @override
  State<FlightLogScreen> createState() => _FlightLogScreenState();
}

class _FlightLogScreenState extends State<FlightLogScreen> {
  List<FlightLogEntry> _logs = [];
  int _totalCount = 0;
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _loadLogs();
  }

  Future<void> _loadLogs() async {
    setState(() => _isLoading = true);
    final logs = await widget.database.getLogs(limit: 500);
    final count = await widget.database.getLogCount();
    if (!mounted) return;
    setState(() {
      _logs = logs;
      _totalCount = count;
      _isLoading = false;
    });
  }

  Future<void> _deleteEntry(FlightLogEntry entry) async {
    final id = entry.id;
    if (id == null) return;
    await widget.database.deleteLog(id);
    await _loadLogs();
  }

  Future<void> _confirmClearAll() async {
    if (_logs.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('기록 전체 삭제'),
        content: Text('저장된 $_totalCount건의 비행 기록을 모두 삭제할까요?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('취소'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('삭제', style: TextStyle(color: Colors.redAccent)),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await widget.database.clearAllLogs();
      await _loadLogs();
    }
  }

  Future<void> _copyCsvToClipboard() async {
    if (_logs.isEmpty) return;
    final buffer = StringBuffer()
      ..writeln(
        'recorded_at,latitude,longitude,altitude_m,speed_mps,accuracy_m,roll_deg,pitch_deg,heading_deg',
      );
    for (final entry in _logs) {
      buffer.writeln(
        '${entry.recordedAt.toIso8601String()},'
        '${entry.latitude?.toStringAsFixed(6) ?? ""},'
        '${entry.longitude?.toStringAsFixed(6) ?? ""},'
        '${entry.altitude?.toStringAsFixed(1) ?? ""},'
        '${entry.speed?.toStringAsFixed(2) ?? ""},'
        '${entry.accuracy?.toStringAsFixed(1) ?? ""},'
        '${entry.rollDeg.toStringAsFixed(2)},'
        '${entry.pitchDeg.toStringAsFixed(2)},'
        '${entry.headingDeg.toStringAsFixed(2)}',
      );
    }
    await Clipboard.setData(ClipboardData(text: buffer.toString()));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('최근 ${_logs.length}건의 기록을 CSV 형식으로 복사했습니다.'),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  String _formatDateTime(DateTime dt) {
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    final ss = dt.second.toString().padLeft(2, '0');
    return '$y-$m-$d $hh:$mm:$ss';
  }

  @override
  Widget build(BuildContext context) {
    final bgColor =
        widget.isNightMode ? const Color(0xFF090D14) : const Color(0xFF141820);
    final cardColor =
        widget.isNightMode ? const Color(0xFF0F1912) : const Color(0xFF1E2430);
    final accentColor =
        widget.isNightMode ? const Color(0xFF39FF14) : const Color(0xFFFFC107);

    return Scaffold(
      backgroundColor: bgColor,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: Text(
          'SQLite 비행 기록 ($_totalCount건)',
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.bold,
            color: accentColor,
          ),
        ),
        actions: [
          IconButton(
            tooltip: 'CSV 복사',
            onPressed: _logs.isEmpty ? null : _copyCsvToClipboard,
            icon: Icon(Icons.copy_all, color: accentColor),
          ),
          IconButton(
            tooltip: '전체 삭제',
            onPressed: _logs.isEmpty ? null : _confirmClearAll,
            icon: const Icon(Icons.delete_sweep, color: Colors.redAccent),
          ),
        ],
      ),
      body: _isLoading
          ? Center(child: CircularProgressIndicator(color: accentColor))
          : _logs.isEmpty
              ? Center(
                  child: Text(
                    '저장된 기록이 없습니다.\n메인 화면에서 기록 시작(REC) 또는 수동 저장을 눌러주세요.',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.65),
                      height: 1.5,
                    ),
                  ),
                )
              : RefreshIndicator(
                  color: accentColor,
                  onRefresh: _loadLogs,
                  child: ListView.separated(
                    padding: const EdgeInsets.all(12),
                    itemCount: _logs.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 8),
                    itemBuilder: (context, index) {
                      final item = _logs[index];
                      final cardinal =
                          AttitudeHeadingCalculator.formatCardinalDirection(
                        item.headingDeg,
                      );
                      final gpsText = item.hasGpsFix
                          ? '${item.latitude!.toStringAsFixed(6)}, ${item.longitude!.toStringAsFixed(6)}'
                          : 'GPS 미수신';
                      final altText = item.altitude != null
                          ? ' · 고도 ${item.altitude!.toStringAsFixed(1)}m'
                          : '';

                      return Dismissible(
                        key: ValueKey('log_${item.id ?? index}'),
                        direction: DismissDirection.endToStart,
                        background: Container(
                          alignment: Alignment.centerRight,
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          decoration: BoxDecoration(
                            color: Colors.redAccent.withValues(alpha: 0.8),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: const Icon(Icons.delete, color: Colors.white),
                        ),
                        onDismissed: (_) => _deleteEntry(item),
                        child: Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: cardColor,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: accentColor.withValues(alpha: 0.25),
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  Text(
                                    _formatDateTime(item.recordedAt),
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                      color: accentColor,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                  Text(
                                    'HDG ${item.headingDeg.toStringAsFixed(1)}° ($cardinal)',
                                    style: const TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.bold,
                                      color: Colors.white,
                                      fontFeatures: [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              Text(
                                'GPS: $gpsText$altText',
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: Colors.white70,
                                  fontFeatures: [FontFeature.tabularFigures()],
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                '수평: ROLL ${item.rollDeg >= 0 ? '+' : ''}${item.rollDeg.toStringAsFixed(1)}°  |  '
                                'PITCH ${item.pitchDeg >= 0 ? '+' : ''}${item.pitchDeg.toStringAsFixed(1)}°',
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: Colors.white70,
                                  fontFeatures: [FontFeature.tabularFigures()],
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
    );
  }
}
