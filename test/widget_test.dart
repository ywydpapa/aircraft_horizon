import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:aircraft_horizon/main.dart';
import 'package:aircraft_horizon/models/flight_log_entry.dart';
import 'package:aircraft_horizon/services/attitude_heading_calculator.dart';
import 'package:aircraft_horizon/services/flight_log_database.dart';

void main() {
  sqfliteFfiInit();

  group('AttitudeHeadingCalculator', () {
    test('computes magnetic north and east when device is flat', () {
      final northHeading = AttitudeHeadingCalculator.computeHeadingDeg(
        ax: 0,
        ay: 0,
        az: 9.8,
        mx: 0,
        my: 30,
        mz: -40,
      );
      expect(northHeading, isNotNull);
      expect(northHeading!, anyOf(closeTo(0.0, 0.5), closeTo(360.0, 0.5)));

      final eastHeading = AttitudeHeadingCalculator.computeHeadingDeg(
        ax: 0,
        ay: 0,
        az: 9.8,
        mx: -30,
        my: 0,
        mz: -40,
      );
      expect(eastHeading, closeTo(90.0, 0.5));
    });

    test('computes magnetic north when device is upright', () {
      final uprightNorth = AttitudeHeadingCalculator.computeHeadingDeg(
        ax: 0,
        ay: 9.8,
        az: 0,
        mx: 0,
        my: -40,
        mz: -30,
      );
      expect(uprightNorth, isNotNull);
      expect(uprightNorth!, anyOf(closeTo(0.0, 0.5), closeTo(360.0, 0.5)));
    });

    test('smooths angles across 0/360 boundary', () {
      final smoothed = AttitudeHeadingCalculator.smoothAngleDeg(358.0, 2.0, 0.5);
      expect(smoothed, anyOf(closeTo(0.0, 0.01), closeTo(360.0, 0.01)));
    });

    test('formats English and Korean cardinal directions', () {
      expect(AttitudeHeadingCalculator.formatCardinalDirection(0), 'N');
      expect(AttitudeHeadingCalculator.formatKoreanDirection(0), '북');
      expect(AttitudeHeadingCalculator.formatCardinalDirection(90), 'E');
      expect(AttitudeHeadingCalculator.formatKoreanDirection(90), '동');
      expect(AttitudeHeadingCalculator.formatCardinalDirection(225), 'SW');
      expect(AttitudeHeadingCalculator.formatKoreanDirection(225), '남서');
    });
  });

  group('FlightLogDatabase', () {
    late FlightLogDatabase db;

    setUp(() {
      db = FlightLogDatabase(
        databaseFactory: databaseFactoryFfi,
        dbPath: inMemoryDatabasePath,
      );
    });

    tearDown(() async {
      await db.close();
    });

    test('inserts, queries chronologically, deletes, and clears logs', () async {
      final t1 = DateTime(2026, 12, 2, 12, 0, 0);
      final t2 = DateTime(2026, 12, 2, 12, 0, 5);

      await db.insertLog(
        FlightLogEntry(
          recordedAt: t1,
          latitude: 37.5665,
          longitude: 126.9780,
          altitude: 52.3,
          rollDeg: 1.5,
          pitchDeg: -2.0,
          headingDeg: 90.0,
        ),
      );
      await db.insertLog(
        FlightLogEntry(
          recordedAt: t2,
          latitude: 37.5668,
          longitude: 126.9785,
          altitude: 55.0,
          rollDeg: -3.0,
          pitchDeg: 4.0,
          headingDeg: 125.0,
        ),
      );

      expect(await db.getLogCount(), 2);

      final logs = await db.getLogs();
      expect(logs.length, 2);
      expect(logs.first.recordedAt, t2);
      expect(logs.first.headingDeg, 125.0);
      expect(logs.last.recordedAt, t1);

      final ranged = await db.getLogsInRange(
        t1.add(const Duration(seconds: 2)),
        t2.add(const Duration(seconds: 2)),
      );
      expect(ranged.length, 1);
      expect(ranged.first.recordedAt, t2);

      await db.deleteLog(logs.first.id!);
      expect(await db.getLogCount(), 1);

      await db.clearAllLogs();
      expect(await db.getLogCount(), 0);
    });
  });

  testWidgets('Attitude indicator saves and views SQLite logs',
      (WidgetTester tester) async {
    final testDb = FlightLogDatabase(
      databaseFactory: databaseFactoryFfiNoIsolate,
      dbPath: inMemoryDatabasePath,
    );
    addTearDown(() async => testDb.close());

    await tester.pumpWidget(
      AttitudeIndicatorApp(
        database: testDb,
        enableSensors: false,
        enableLocation: false,
        enableCamera: false,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('ATTITUDE · CLASSIC MODE'), findsOneWidget);
    expect(find.text('ROLL'), findsOneWidget);
    expect(find.text('PITCH'), findsOneWidget);
    expect(find.text('HDG (N · 북)'), findsOneWidget);
    expect(find.text('00:00 / 03:00'), findsOneWidget);
    expect(find.text('0건'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.videocam_off));
    await tester.pumpAndSettle();
    expect(find.text('ATTITUDE · HUD · CAMERA'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.videocam));
    await tester.pumpAndSettle();
    expect(find.text('ATTITUDE · CLASSIC MODE'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.save_alt));
    await tester.pumpAndSettle();

    expect(find.text('1건'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.history));
    await tester.pumpAndSettle();

    expect(find.text('SQLite 비행 기록 (1건)'), findsOneWidget);
    expect(find.textContaining('HDG 0.0° (N)'), findsOneWidget);
  });

  testWidgets('Recording automatically stops at max duration',
      (WidgetTester tester) async {
    final testDb = FlightLogDatabase(
      databaseFactory: databaseFactoryFfiNoIsolate,
      dbPath: inMemoryDatabasePath,
    );
    addTearDown(() async => testDb.close());

    await tester.pumpWidget(
      AttitudeIndicatorApp(
        database: testDb,
        enableSensors: false,
        enableLocation: false,
        enableCamera: false,
        maxRecordingDuration: const Duration(seconds: 2),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('00:00 / 00:02'), findsOneWidget);

    await tester.tap(find.text('기록 시작'));
    await tester.pump();
    expect(find.text('중지 (REC)'), findsOneWidget);

    await tester.pump(const Duration(seconds: 1));
    expect(find.text('00:01 / 00:02'), findsOneWidget);

    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();

    expect(find.text('기록 시작'), findsOneWidget);
    expect(find.text('00:00 / 00:02'), findsOneWidget);
    expect(find.textContaining('최대 기록 시간(2초)'), findsOneWidget);
  });

  testWidgets('Heading is never reset on calibration, mode switch, or recording stop',
      (WidgetTester tester) async {
    final testDb = FlightLogDatabase(
      databaseFactory: databaseFactoryFfiNoIsolate,
      dbPath: inMemoryDatabasePath,
    );
    addTearDown(() async => testDb.close());

    await tester.pumpWidget(
      AttitudeIndicatorApp(
        database: testDb,
        enableSensors: false,
        enableLocation: false,
        enableCamera: false,
        initialHeadingDeg: 135.0,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('HDG (SE · 남동)'), findsOneWidget);
    expect(find.text('135°'), findsOneWidget);

    // 영점 조절(Calibration) 실행 후에도 방위는 리셋되지 않음
    await tester.tap(find.byIcon(Icons.gps_fixed));
    await tester.pumpAndSettle();
    expect(find.text('HDG (SE · 남동)'), findsOneWidget);
    expect(find.text('135°'), findsOneWidget);

    // 야간 모드 전환 및 카메라 모드 전환 후에도 방위는 리셋되지 않음
    await tester.tap(find.byIcon(Icons.nightlight_round));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.videocam_off));
    await tester.pumpAndSettle();
    expect(find.text('HDG (SE · 남동)'), findsOneWidget);
    expect(find.text('135°'), findsOneWidget);

    // 기록 시작/중지 후에도 방위는 리셋되지 않음
    await tester.tap(find.text('기록 시작'));
    await tester.pump();
    await tester.tap(find.text('중지 (REC)'));
    await tester.pumpAndSettle();
    expect(find.text('HDG (SE · 남동)'), findsOneWidget);
    expect(find.text('135°'), findsOneWidget);
  });
}
