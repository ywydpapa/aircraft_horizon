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
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('ATTITUDE · CLASSIC MODE'), findsOneWidget);
    expect(find.text('ROLL'), findsOneWidget);
    expect(find.text('PITCH'), findsOneWidget);
    expect(find.text('HDG (N)'), findsOneWidget);
    expect(find.text('0건'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.save_alt));
    await tester.pumpAndSettle();

    expect(find.text('1건'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.history));
    await tester.pumpAndSettle();

    expect(find.text('SQLite 비행 기록 (1건)'), findsOneWidget);
    expect(find.textContaining('HDG 0.0° (N)'), findsOneWidget);
  });
}
