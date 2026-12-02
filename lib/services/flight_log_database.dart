import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../models/flight_log_entry.dart';

class FlightLogDatabase {
  static const String tableName = 'flight_logs';
  static const String _defaultDbName = 'aircraft_horizon_logs.db';

  static final FlightLogDatabase instance = FlightLogDatabase();

  final DatabaseFactory? _customFactory;
  final String? _customPath;

  Database? _database;

  FlightLogDatabase({
    DatabaseFactory? databaseFactory,
    String? dbPath,
  })  : _customFactory = databaseFactory,
        _customPath = dbPath;

  Future<Database> get database async {
    final existing = _database;
    if (existing != null && existing.isOpen) {
      return existing;
    }
    _database = await _open();
    return _database!;
  }

  Future<Database> _open() async {
    final factory = _customFactory;
    final path = _customPath ?? p.join(await getDatabasesPath(), _defaultDbName);

    if (factory != null) {
      return factory.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 1,
          onCreate: _onCreate,
        ),
      );
    }

    return openDatabase(
      path,
      version: 1,
      onCreate: _onCreate,
    );
  }

  Future<void> _onCreate(Database db, int version) async {
    await db.execute('''
      CREATE TABLE $tableName (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        recorded_at_ms INTEGER NOT NULL,
        latitude REAL,
        longitude REAL,
        altitude REAL,
        speed REAL,
        accuracy REAL,
        roll_deg REAL NOT NULL,
        pitch_deg REAL NOT NULL,
        heading_deg REAL NOT NULL
      )
    ''');
    await db.execute('''
      CREATE INDEX idx_flight_logs_recorded_at
      ON $tableName (recorded_at_ms DESC)
    ''');
  }

  Future<int> insertLog(FlightLogEntry entry) async {
    final db = await database;
    return db.insert(tableName, entry.toMap());
  }

  Future<List<FlightLogEntry>> getLogs({
    int limit = 200,
    int offset = 0,
  }) async {
    final db = await database;
    final rows = await db.query(
      tableName,
      orderBy: 'recorded_at_ms DESC, id DESC',
      limit: limit,
      offset: offset,
    );
    return rows.map(FlightLogEntry.fromMap).toList();
  }

  Future<List<FlightLogEntry>> getLogsInRange(
    DateTime start,
    DateTime end,
  ) async {
    final db = await database;
    final rows = await db.query(
      tableName,
      where: 'recorded_at_ms >= ? AND recorded_at_ms <= ?',
      whereArgs: [
        start.millisecondsSinceEpoch,
        end.millisecondsSinceEpoch,
      ],
      orderBy: 'recorded_at_ms DESC, id DESC',
    );
    return rows.map(FlightLogEntry.fromMap).toList();
  }

  Future<int> getLogCount() async {
    final db = await database;
    final result = await db.rawQuery('SELECT COUNT(*) FROM $tableName');
    return Sqflite.firstIntValue(result) ?? 0;
  }

  Future<int> deleteLog(int id) async {
    final db = await database;
    return db.delete(
      tableName,
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<int> clearAllLogs() async {
    final db = await database;
    return db.delete(tableName);
  }

  Future<void> close() async {
    final db = _database;
    if (db != null && db.isOpen) {
      await db.close();
      _database = null;
    }
  }
}
