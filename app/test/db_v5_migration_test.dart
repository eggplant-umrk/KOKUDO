// 端末の DB を版4から版5へ移す処理(docs/sync-redesign.md の3章)の確認。
//
// 版4の DB を、実際の版4のスキーマ(下の _v4Schema。版4の app_database.dart の
// CREATE 文そのまま)でファイルに作り、データを入れてから、アプリの
// AppDatabase で開き直す。データが1件も失われないこと、二回流しても
// 壊れないこと、途中で失敗したら版4のまま残ることを確かめる。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:kokudo/data/app_database.dart';
import 'package:kokudo/data/sync/sync_rules.dart';
import 'package:kokudo/models/run_log.dart';

/// 版4の CREATE 文(版4の app_database.dart から、変えずに写したもの)。
const List<String> _v4Schema = [
  '''
    CREATE TABLE national_routes (
      route_id TEXT PRIMARY KEY,
      route_number INTEGER NOT NULL,
      name TEXT NOT NULL,
      start_lat REAL NOT NULL,
      start_lng REAL NOT NULL,
      start_label TEXT,
      end_lat REAL NOT NULL,
      end_lng REAL NOT NULL,
      end_label TEXT,
      total_distance_km REAL NOT NULL,
      geojson_path TEXT NOT NULL,
      region TEXT NOT NULL,
      difficulty TEXT NOT NULL,
      recommend_reason TEXT NOT NULL
    )
    ''',
  '''
    CREATE TABLE route_checkpoints (
      checkpoint_id TEXT PRIMARY KEY,
      route_id TEXT NOT NULL REFERENCES national_routes(route_id),
      name TEXT NOT NULL,
      distance_km_from_start REAL NOT NULL,
      order_index INTEGER NOT NULL,
      lat REAL,
      lng REAL
    )
    ''',
  '''
    CREATE INDEX idx_route_checkpoints_route_id
      ON route_checkpoints(route_id)
    ''',
  '''
    CREATE TABLE user_route_progress (
      user_id TEXT NOT NULL,
      route_id TEXT NOT NULL REFERENCES national_routes(route_id),
      current_distance_km REAL NOT NULL DEFAULT 0,
      target_end_date TEXT NOT NULL,
      runs_per_week_goal INTEGER,
      is_completed INTEGER NOT NULL DEFAULT 0,
      started_at TEXT NOT NULL,
      completed_at TEXT,
      cleared_checkpoints TEXT NOT NULL DEFAULT '[]',
      updated_at TEXT NOT NULL DEFAULT '',
      PRIMARY KEY (user_id, route_id)
    )
    ''',
  '''
    CREATE TABLE run_logs (
      log_id TEXT PRIMARY KEY,
      user_id TEXT NOT NULL,
      route_id TEXT NOT NULL REFERENCES national_routes(route_id),
      distance_km REAL NOT NULL,
      duration_seconds INTEGER NOT NULL,
      calories_burned REAL,
      recorded_at TEXT NOT NULL
    )
    ''',
  '''
    CREATE INDEX idx_run_logs_user_route
      ON run_logs(user_id, route_id)
    ''',
  '''
    CREATE TABLE IF NOT EXISTS app_settings (
      key TEXT PRIMARY KEY,
      value TEXT NOT NULL
    )
    ''',
  '''
    CREATE TABLE IF NOT EXISTS deleted_run_logs (
      log_id TEXT PRIMARY KEY,
      user_id TEXT NOT NULL,
      deleted_at TEXT NOT NULL
    )
    ''',
];

/// 版4の DB に入れるデータ。ユーザー2人分(ログイン後の uid と、未ログインの
/// usr_123)、記録・進捗・削除の控え・設定を入れる。
final List<Map<String, Object?>> _v4RunLogs = [
  {
    'log_id': 'log_1000',
    'user_id': 'uid_a',
    'route_id': '1',
    'distance_km': 5.24,
    'duration_seconds': 1800,
    'calories_burned': 324.9,
    // 端末のタイムゾーンの書き方(版4までの toIso8601String)。
    'recorded_at': '2026-09-20T07:30:00.000',
  },
  {
    'log_id': 'log_1001',
    'user_id': 'uid_a',
    'route_id': '1',
    'distance_km': 8.1,
    'duration_seconds': 2700,
    'calories_burned': null,
    'recorded_at': '2026-09-21T06:00:00.000',
  },
  {
    'log_id': 'log_1002',
    'user_id': 'usr_123',
    'route_id': '174',
    'distance_km': 0.2,
    'duration_seconds': 0,
    'calories_burned': 12.0,
    'recorded_at': '2026-09-22T18:15:30.123456',
  },
];

final List<Map<String, Object?>> _v4Progress = [
  {
    'user_id': 'uid_a',
    'route_id': '1',
    // 記録の合計(13.34km)より大きい(同期の上書き合いで記録が欠けた想定)。
    'current_distance_km': 20.0,
    'target_end_date': '2026-12-31T00:00:00.000',
    'runs_per_week_goal': 3,
    'is_completed': 0,
    'started_at': '2026-09-01T00:00:00.000',
    'completed_at': null,
    'cleared_checkpoints': '["cp_1"]',
    'updated_at': '2026-09-21T06:00:00.000',
  },
  {
    'user_id': 'usr_123',
    'route_id': '174',
    'current_distance_km': 0.187,
    'target_end_date': '2026-12-31T00:00:00.000',
    'runs_per_week_goal': null,
    'is_completed': 1,
    'started_at': '2026-09-02T00:00:00.000',
    'completed_at': '2026-09-22T18:15:30.123456',
    'cleared_checkpoints': '[]',
    'updated_at': '2026-09-22T18:15:30.123456',
  },
];

final List<Map<String, Object?>> _v4Deleted = [
  {'log_id': 'log_0999', 'user_id': 'uid_a', 'deleted_at': '2026-09-19T12:00:00.000'},
];

final List<Map<String, Object?>> _v4Settings = [
  {'key': 'active_route_id', 'value': '1'},
  {'key': 'route_catalog_version', 'value': '3'},
  {'key': 'run_draft:uid_a', 'value': '{"routeId":"1"}'},
];

late String _dbPath;

/// 版4の DB をファイルに作って、データを入れる。
Future<void> _createV4Database({List<String> extraStatements = const []}) async {
  final db = await databaseFactoryFfi.openDatabase(
    _dbPath,
    options: OpenDatabaseOptions(
      version: 4,
      onCreate: (db, version) async {
        for (final statement in _v4Schema) {
          await db.execute(statement);
        }
      },
    ),
  );
  for (final row in _v4RunLogs) {
    await db.insert('run_logs', row);
  }
  for (final row in _v4Progress) {
    await db.insert('user_route_progress', row);
  }
  for (final row in _v4Deleted) {
    await db.insert('deleted_run_logs', row);
  }
  for (final row in _v4Settings) {
    await db.insert('app_settings', row);
  }
  for (final statement in extraStatements) {
    await db.execute(statement);
  }
  await db.close();
}

Future<Set<String>> _columns(DatabaseExecutor db, String table) async {
  final rows = await db.rawQuery('PRAGMA table_info($table)');
  return rows.map((r) => r['name'] as String).toSet();
}

Future<List<Map<String, Object?>>> _rows(DatabaseExecutor db, String table, String orderBy) {
  return db.query(table, orderBy: orderBy);
}

/// [actual] の各行が、[expected] の同じ順の行の値をすべて持っているか。
void _expectRowsKept(List<Map<String, Object?>> actual, List<Map<String, Object?>> expected) {
  expect(actual, hasLength(expected.length));
  for (var i = 0; i < expected.length; i++) {
    for (final entry in expected[i].entries) {
      expect(actual[i][entry.key], entry.value, reason: '${entry.key} が変わった(${expected[i]})');
    }
  }
}

/// 版4から版5へ移したあとの、データの確かめ(ここが「1件も失われない」の本体)。
Future<void> _expectV4DataKept(DatabaseExecutor db) async {
  _expectRowsKept(await _rows(db, 'run_logs', 'log_id'), _v4RunLogs);
  _expectRowsKept(await _rows(db, 'user_route_progress', 'user_id'), _v4Progress);
  _expectRowsKept(await _rows(db, 'deleted_run_logs', 'log_id'), _v4Deleted);
  final settings = await _rows(db, 'app_settings', 'key');
  for (final expected in _v4Settings) {
    expect(settings.where((r) => r['key'] == expected['key']).single['value'], expected['value']);
  }
}

void main() {
  setUpAll(sqfliteFfiInit);

  setUp(() async {
    databaseFactory = databaseFactoryFfi;
    final dir = await Directory.systemTemp.createTemp('kokudo_v5_');
    _dbPath = p.join(dir.path, 'kokudo.db');
    AppDatabase.databasePathOverrideForTesting = _dbPath;
  });

  tearDown(() async {
    await AppDatabase.instance.resetForTesting();
    AppDatabase.databasePathOverrideForTesting = null;
  });

  test('版4の DB を版5で開くと、列が足され、データは1件も失われない', () async {
    await _createV4Database();

    final db = await AppDatabase.instance.database;

    expect(await db.getVersion(), 5);
    expect(
      await _columns(db, 'run_logs'),
      containsAll(['updated_at', 'pending_push', 'is_adjustment', 'adjustment_completed_at']),
    );
    expect(await _columns(db, 'deleted_run_logs'), contains('pending_push'));

    await _expectV4DataKept(db);

    // 今ある記録: updated_at は記録日時(UTC の ISO 8601)、送信の印あり、調整ではない。
    final logs = await _rows(db, 'run_logs', 'log_id');
    for (final row in logs) {
      final recordedAt = DateTime.parse(row['recorded_at'] as String);
      expect(row['updated_at'], toSyncTimestamp(recordedAt));
      expect((row['updated_at'] as String).endsWith('Z'), isTrue);
      expect(row['pending_push'], 1);
      expect(row['is_adjustment'], 0);
      expect(row['adjustment_completed_at'], isNull);
    }
    // 削除の控えも送り直す。
    expect((await _rows(db, 'deleted_run_logs', 'log_id')).single['pending_push'], 1);

    // アプリの形(RunLog)でも読める。
    final first = RunLog.fromMap(logs.first);
    expect(first.updatedAt!.isAtSameMomentAs(DateTime.parse('2026-09-20T07:30:00.000')), isTrue);
    expect(first.isAdjustment, isFalse);
  });

  test('移行の前の進捗の写しが残る(進捗そのものは移行で変えない)', () async {
    await _createV4Database();

    final db = await AppDatabase.instance.database;

    final snapshotRow = (await db.query(
      'app_settings',
      where: 'key = ?',
      whereArgs: [AppDatabase.progressBeforeV5SettingKey],
    )).single;
    final snapshot = (jsonDecode(snapshotRow['value'] as String) as List).cast<Map<String, Object?>>();
    expect(snapshot, hasLength(2));
    final routeOne = snapshot.singleWhere((r) => r['user_id'] == 'uid_a' && r['route_id'] == '1');
    expect(routeOne['current_distance_km'], 20.0);
    expect(routeOne['is_completed'], 0);
    final route174 = snapshot.singleWhere((r) => r['user_id'] == 'usr_123');
    expect(route174['is_completed'], 1);
    expect(route174['completed_at'], '2026-09-22T18:15:30.123456');

    // 進捗の距離(20km)は、記録の合計(13.34km)に計算し直さずに残っている。
    final progress = await db.query('user_route_progress', where: 'user_id = ?', whereArgs: ['uid_a']);
    expect(progress.single['current_distance_km'], 20.0);
  });

  test('移行を二回流しても壊れず、二回目は何も変えない', () async {
    await _createV4Database();
    final db = await AppDatabase.instance.database;

    // 一回目の後で、アプリが値を変えた状態を作る(送り終えた・写しの後に進捗が変わった)。
    await db.update('run_logs', {'pending_push': 0});
    await db.update('deleted_run_logs', {'pending_push': 0});
    await db.update('user_route_progress', {'current_distance_km': 13.34}, where: 'user_id = ?', whereArgs: ['uid_a']);
    final logsBefore = await _rows(db, 'run_logs', 'log_id');
    final settingsBefore = await _rows(db, 'app_settings', 'key');

    await db.transaction((txn) => AppDatabase.migrateToV5(txn));

    expect(await _rows(db, 'run_logs', 'log_id'), logsBefore);
    expect(await _rows(db, 'app_settings', 'key'), settingsBefore);
    expect((await _rows(db, 'deleted_run_logs', 'log_id')).single['pending_push'], 0);
    expect(await db.getVersion(), 5);
  });

  test('閉じて開き直しても(版5のまま)、データはそのまま', () async {
    await _createV4Database();
    await AppDatabase.instance.database;

    // 閉じる(ファイルは消さない)。
    await AppDatabase.instance.closeForTesting();

    final db = await AppDatabase.instance.database;
    expect(await db.getVersion(), 5);
    await _expectV4DataKept(db);
  });

  test('移行の途中で失敗したら、DB は版4のまま、データも元のまま残る。直れば次に開いたときに移る', () async {
    // 記録の書き換えを止める仕掛け(移行の途中、列を足した後の UPDATE で失敗する)。
    await _createV4Database(extraStatements: [
      '''
      CREATE TRIGGER fail_v5 BEFORE UPDATE ON run_logs
      BEGIN SELECT RAISE(ABORT, 'test: 移行を失敗させる'); END
      ''',
    ]);

    await expectLater(AppDatabase.instance.database, throwsA(anything));

    // アプリの外から版4の DB として開いて、何も変わっていないことを確かめる。
    var raw = await databaseFactoryFfi.openDatabase(_dbPath, options: OpenDatabaseOptions(singleInstance: false));
    expect(await raw.getVersion(), 4);
    expect(await _columns(raw, 'run_logs'), isNot(contains('updated_at')));
    expect(await _columns(raw, 'deleted_run_logs'), isNot(contains('pending_push')));
    await _expectV4DataKept(raw);
    expect(
      await raw.query('app_settings', where: 'key = ?', whereArgs: [AppDatabase.progressBeforeV5SettingKey]),
      isEmpty,
    );

    // 失敗の原因を取り除くと、次に開いたときに版5へ移る(DB を作り直さない)。
    await raw.execute('DROP TRIGGER fail_v5');
    await raw.close();

    final db = await AppDatabase.instance.database;
    expect(await db.getVersion(), 5);
    await _expectV4DataKept(db);
    expect((await _rows(db, 'run_logs', 'log_id')).every((r) => r['pending_push'] == 1), isTrue);
  });

  test('新しく作る DB(版5)は、移行した DB と同じ列を持つ', () async {
    // 移行した DB の列。
    await _createV4Database();
    final migrated = await AppDatabase.instance.database;
    final migratedRunLogs = await _columns(migrated, 'run_logs');
    final migratedDeleted = await _columns(migrated, 'deleted_run_logs');
    await AppDatabase.instance.resetForTesting();

    // 何も無いところから作った DB の列。
    final fresh = await AppDatabase.instance.database;
    expect(await fresh.getVersion(), 5);
    expect(await _columns(fresh, 'run_logs'), migratedRunLogs);
    expect(await _columns(fresh, 'deleted_run_logs'), migratedDeleted);
  });
}
