import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart';
import 'package:sqflite/sqflite.dart';

import 'database_factory.dart';
import 'sync/sync_rules.dart';

/// 端末内SQLiteのスキーマ定義とDB初期化を担うヘルパー。
///
/// national_routes / route_checkpoints は国道マスターデータ（459路線分の器）、
/// user_route_progress / run_logs はユーザーの走行記録を保持する。
class AppDatabase {
  AppDatabase._();

  static final AppDatabase instance = AppDatabase._();

  static const _dbName = 'kokudo.db';
  // v2: user_route_progress に updated_at を追加(Firestore同期のマージ判定用)。
  // v3: 「挑戦する国道を変更」機能用に app_settings テーブルを追加。
  // v4: 削除した走行記録をクラウドへ伝えるため deleted_run_logs テーブルを追加。
  // v5: 同期の作り直し(docs/sync-redesign.md の3章)。run_logs に updated_at・
  //     pending_push・is_adjustment・adjustment_completed_at、deleted_run_logs に
  //     pending_push を追加。移行の前の進捗の写しを app_settings に残す。
  static const _dbVersion = 5;

  /// 版5へ移した時点の進捗(国道ごとの距離・完走・完走日)の写しを置く
  /// app_settings のキー。
  ///
  /// 版5からは、記録を追加・編集・削除するたびに、進捗を記録の合計から計算
  /// し直す。そのため、記録の合計より大きかった進捗(同期の上書き合いで
  /// 記録が欠けた分など)は、最初の書き込みで小さくなる。次の PR(同期の
  /// 作り直し)の移行で、「これまでの進捗」と記録の合計を比べて調整の記録を
  /// 作るとき(5章)に、この写しを使う。
  static const String progressBeforeV5SettingKey = 'progress_before_v5';

  Database? _db;

  /// テスト専用。DBの置き場所を差し替える。
  ///
  /// `flutter test` はテストファイルごとに別プロセスで走るため、全部が
  /// 同じDBファイルを開くと "database is locked" で落ちることがある。
  /// テスト側で [inMemoryDatabasePath] を入れて、ファイルを共有しない
  /// インメモリDBにする。
  @visibleForTesting
  static String? databasePathOverrideForTesting;

  Future<Database> get database async {
    return _db ??= await _open();
  }

  Future<String> _databasePath() async {
    final override = databasePathOverrideForTesting;
    if (override != null) return override;
    final dbPath = await getDatabasesPath();
    return join(dbPath, _dbName);
  }

  /// テスト専用。DB を閉じるだけで、ファイルは消さない(次に開き直す)。
  @visibleForTesting
  Future<void> closeForTesting() async {
    final db = _db;
    _db = null;
    await db?.close();
  }

  @visibleForTesting
  Future<void> resetForTesting() async {
    final db = _db;
    _db = null;
    if (db != null) {
      await db.close();
    }
    // DBファイルそのものも削除する。close()だけでは前回のテスト実行で
    // 追加された列など、オンディスク上の実際のスキーマ変更は残ったままに
    // なる。その状態でプロセスが終わらず(または次のテストで)
    // openDatabase(version: _dbVersion)が再度呼ばれると、onUpgradeが
    // 「既に存在する列をもう一度追加しよう」として
    // duplicate column nameで失敗することがあったため
    // （PR #14でupdated_at列を追加した際に発覚）。
    await databaseFactory.deleteDatabase(await _databasePath());
  }

  Future<Database> _open() async {
    // Web版ではsqfliteの標準factoryが使えないため、IndexedDBベースの
    // factoryに差し替える（Android/iOS/デスクトップでは何もしない）。
    configureDatabaseFactory();
    final path = await _databasePath();
    try {
      return await openDatabase(
        path,
        version: _dbVersion,
        onCreate: (db, version) async {
          for (final statement in _createTableStatements) {
            await db.execute(statement);
          }
        },
        // sqflite は onUpgrade を版の書き換えと同じトランザクションの中で
        // 実行する。途中で失敗したら全部取り消され、DB は前の版のまま残る
        // (次に開いたときにやり直す)。DB を消して作り直すことはしない。
        onUpgrade: (db, oldVersion, newVersion) async {
          if (oldVersion < 2) {
            await db.execute(
              "ALTER TABLE user_route_progress ADD COLUMN updated_at TEXT NOT NULL DEFAULT ''",
            );
            await db.execute(
              "UPDATE user_route_progress SET updated_at = started_at WHERE updated_at = ''",
            );
          }
          if (oldVersion < 3) {
            await db.execute(_appSettingsTableStatement);
          }
          if (oldVersion < 4) {
            await db.execute(_deletedRunLogsTableStatement);
          }
          if (oldVersion < 5) {
            await migrateToV5(db);
          }
        },
      );
    } catch (e, stackTrace) {
      // 今はクラッシュ収集の仕組みが無いので、理由はログにだけ残す。
      // 画面は「読み込めませんでした」と「もう一度読み込む」を出す。
      debugPrint('AppDatabase: DB を開けませんでした(版$_dbVersion への移行を含む): $e\n$stackTrace');
      rethrow;
    }
  }

  /// 版4 → 5 の移行(docs/sync-redesign.md の3章)。
  ///
  /// データは消さず、作り直さない。列を足して値を入れるだけ。
  /// 列がもうあるか(`PRAGMA table_info`)を確かめてから足すので、二回流しても
  /// 壊れない(二回目は何も変えない)。
  @visibleForTesting
  static Future<void> migrateToV5(DatabaseExecutor db) async {
    final runLogColumns = await _columnNames(db, 'run_logs');

    if (!runLogColumns.contains('updated_at')) {
      await db.execute("ALTER TABLE run_logs ADD COLUMN updated_at TEXT NOT NULL DEFAULT ''");
    }
    // updated_at が空の記録は、記録日時(UTC の ISO 8601)で埋める。
    // recorded_at は端末のタイムゾーンの書き方なので、SQL ではなく Dart で直す。
    final missingUpdatedAt = await db.query(
      'run_logs',
      columns: ['log_id', 'recorded_at'],
      where: "updated_at = ''",
    );
    for (final row in missingUpdatedAt) {
      final recordedAt = DateTime.tryParse(row['recorded_at'] as String? ?? '');
      if (recordedAt == null) continue; // 読めない時刻は空のまま(最も古いとして扱う)
      await db.update(
        'run_logs',
        {'updated_at': toSyncTimestamp(recordedAt)},
        where: 'log_id = ?',
        whereArgs: [row['log_id']],
      );
    }

    if (!runLogColumns.contains('pending_push')) {
      await db.execute('ALTER TABLE run_logs ADD COLUMN pending_push INTEGER NOT NULL DEFAULT 0');
      // 今ある記録は、新しい形(updated_at 付き)で一度送り直す。
      await db.execute('UPDATE run_logs SET pending_push = 1');
    }
    if (!runLogColumns.contains('is_adjustment')) {
      await db.execute('ALTER TABLE run_logs ADD COLUMN is_adjustment INTEGER NOT NULL DEFAULT 0');
    }
    if (!runLogColumns.contains('adjustment_completed_at')) {
      await db.execute('ALTER TABLE run_logs ADD COLUMN adjustment_completed_at TEXT');
    }

    final deletedColumns = await _columnNames(db, 'deleted_run_logs');
    if (!deletedColumns.contains('pending_push')) {
      await db.execute('ALTER TABLE deleted_run_logs ADD COLUMN pending_push INTEGER NOT NULL DEFAULT 0');
      await db.execute('UPDATE deleted_run_logs SET pending_push = 1');
    }

    // 移行の前の進捗の写し([progressBeforeV5SettingKey])。二回目は上書きしない
    // (二回目の時点では、もう記録から計算し直した値になっているかもしれないため)。
    final progressRows = await db.query(
      'user_route_progress',
      columns: ['user_id', 'route_id', 'current_distance_km', 'is_completed', 'completed_at'],
    );
    await db.insert(
      'app_settings',
      {
        'key': progressBeforeV5SettingKey,
        'value': jsonEncode(progressRows),
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
  }

  static Future<Set<String>> _columnNames(DatabaseExecutor db, String table) async {
    final rows = await db.rawQuery('PRAGMA table_info($table)');
    return rows.map((row) => row['name'] as String).toSet();
  }

  static const List<String> _createTableStatements = [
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
      recorded_at TEXT NOT NULL,
      updated_at TEXT NOT NULL DEFAULT '',
      pending_push INTEGER NOT NULL DEFAULT 0,
      is_adjustment INTEGER NOT NULL DEFAULT 0,
      adjustment_completed_at TEXT
    )
    ''',
    '''
    CREATE INDEX idx_run_logs_user_route
      ON run_logs(user_id, route_id)
    ''',
    _appSettingsTableStatement,
    _deletedRunLogsTableV5Statement,
  ];

  /// 「挑戦する国道を変更」で選んだ路線IDなど、単一ユーザー分の
  /// キー・バリュー設定を保持する汎用テーブル。
  static const String _appSettingsTableStatement = '''
    CREATE TABLE IF NOT EXISTS app_settings (
      key TEXT PRIMARY KEY,
      value TEXT NOT NULL
    )
    ''';

  /// 削除した走行記録の控え。同期のときにクラウド側からも消すために使う。
  ///
  /// 同期は push のあとに pull をするので、ローカルで消しただけでは
  /// クラウドに残った同じ記録が次の同期で戻ってくる。かといって
  /// 「ローカルに無いものはクラウドから消す」方式にすると、新しい端末で
  /// ログインした直後(ローカルがまだ空)の push でクラウド側を全部
  /// 消してしまいかねない。そこで「消した」という事実だけをここに残し、
  /// 同期のときにその分だけクラウドからも消して、消し終えた行は片付ける。
  ///
  /// 版4の形のまま作る(版3以前から上げるときも、この形で作ってから
  /// [migrateToV5] で pending_push を足す)。新しく作るときの版5の形は
  /// [_deletedRunLogsTableV5Statement]。
  static const String _deletedRunLogsTableStatement = '''
    CREATE TABLE IF NOT EXISTS deleted_run_logs (
      log_id TEXT PRIMARY KEY,
      user_id TEXT NOT NULL,
      deleted_at TEXT NOT NULL
    )
    ''';

  static const String _deletedRunLogsTableV5Statement = '''
    CREATE TABLE IF NOT EXISTS deleted_run_logs (
      log_id TEXT PRIMARY KEY,
      user_id TEXT NOT NULL,
      deleted_at TEXT NOT NULL,
      pending_push INTEGER NOT NULL DEFAULT 0
    )
    ''';
}
