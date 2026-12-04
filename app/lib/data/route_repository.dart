import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

import '../models/national_route.dart';
import '../models/route_checkpoint.dart';
import '../models/run_draft.dart';
import '../models/run_log.dart';
import '../models/user_route_progress.dart';
import '../utils/calories.dart';
import 'app_database.dart';
import 'auth_repository.dart';
import 'route_catalog.dart';
import 'sync/route_progress_calc.dart';
import 'sync/sync_rules.dart';

/// [AppDatabase]（端末内SQLite）を実データソースとして扱うリポジトリ。
///
/// 国道のマスターデータ(全459路線)は同梱の `assets/routes/national_routes.json`
/// ([RouteCatalog])を正とし、起動時にDBへ流し込む(JSONの version が上がったら
/// 入れ直す)。バックエンド未接続の現段階では、進捗・走行ログが1件も無い初回起動時
/// 進捗・走行ログはすべてユーザー自身の操作から作られる(デモデータの初期投入は
/// リリース前修正項目 1-1 で取り除いた)。画面からの読み書きはすべてこのクラス
/// 経由でSQLiteに対して行われる。
class RouteRepository {
  RouteRepository._();

  static final RouteRepository instance = RouteRepository._();

  /// 未ログイン時（テストやオフライン初期化など）のフォールバック用ユーザーID。
  static const String fallbackUserId = 'usr_123';

  /// ログイン中のFirebase Authのuidを返す。
  /// 未ログイン時はフォールバックとして[fallbackUserId]を使用する。
  static String get currentUserId => AuthRepository.instance.currentUser?.uid ?? fallbackUserId;

  /// 既存コード互換用のゲッター。
  static String get userId => currentUserId;

  /// 初回ログイン時など、ローカルの[fallbackUserId]の進捗・ログを[newUid]に移行する。
  Future<void> migrateFallbackUserIfNeeded(String newUid) async {
    if (newUid == fallbackUserId) return;
    await ensureSeeded();
    final db = await _db;
    final existingNew = await db.query(
      'user_route_progress',
      where: 'user_id = ?',
      whereArgs: [newUid],
    );
    if (existingNew.isEmpty) {
      await db.update(
        'user_route_progress',
        {'user_id': newUid},
        where: 'user_id = ?',
        whereArgs: [fallbackUserId],
      );
      await db.update(
        'run_logs',
        {'user_id': newUid},
        where: 'user_id = ?',
        whereArgs: [fallbackUserId],
      );
      await db.update(
        'deleted_run_logs',
        {'user_id': newUid},
        where: 'user_id = ?',
        whereArgs: [fallbackUserId],
      );
    }
  }

  Future<Database> get _db async => AppDatabase.instance.database;

  /// 端末内に残っている、この端末の利用者の記録の量。
  /// アカウント削除の確認画面で「何が消えるか」を見せるために使う。
  ///
  /// [deleteUserData] が消す範囲と揃えるため、user_id では絞らない。
  /// ログイン直後の同期([migrateFallbackUserIfNeeded])が失敗していると
  /// 記録が [fallbackUserId] のまま残っていることがあり、uidで絞ると
  /// 「消えるものはありません」と出したうえで実際には消してしまうため。
  Future<({int runLogCount, double totalDistanceKm, int completedRouteCount})>
      countLocalRecords() async {
    await ensureSeeded();
    final db = await _db;
    final runLogCount =
        Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM run_logs')) ?? 0;
    final progressRows = await db.query('user_route_progress');
    final progress = progressRows.map(UserRouteProgress.fromMap).toList();
    return (
      runLogCount: runLogCount,
      totalDistanceKm: progress.fold<double>(0, (sum, p) => sum + p.currentDistanceKm),
      completedRouteCount: progress.where((p) => p.isCompleted).length,
    );
  }

  /// アカウント削除時に、[uid] の進捗・走行ログと、路線の選択などの設定を
  /// 端末から消す。路線マスター(national_routes / route_checkpoints)は
  /// ユーザーのデータではないので残す。
  Future<void> deleteUserData(String uid) async {
    final db = await _db;
    await db.transaction((txn) async {
      await txn.delete('user_route_progress', where: 'user_id = ?', whereArgs: [uid]);
      await txn.delete('run_logs', where: 'user_id = ?', whereArgs: [uid]);
      // フォールバックIDのまま残っている未ログイン時の記録も、この端末の
      // 利用者のものなので一緒に消す。
      await txn.delete('user_route_progress', where: 'user_id = ?', whereArgs: [fallbackUserId]);
      await txn.delete('run_logs', where: 'user_id = ?', whereArgs: [fallbackUserId]);
      // 削除の控えも消す。アカウントごと消すので、クラウドへ伝える相手が
      // もう居ない(クラウド側は deleteCloudData がまとめて消している)。
      await txn.delete('deleted_run_logs', where: 'user_id = ?', whereArgs: [uid]);
      await txn.delete('deleted_run_logs', where: 'user_id = ?', whereArgs: [fallbackUserId]);
      await txn.delete('app_settings', where: 'key = ?', whereArgs: [_activeRouteIdSettingKey]);
      // 計測の途中経過も、このアカウントのものなので消す。
      await txn.delete('app_settings', where: 'key = ?', whereArgs: [_runDraftKey(uid)]);
      await txn.delete('app_settings', where: 'key = ?', whereArgs: [_runDraftKey(fallbackUserId)]);
      // 同期の移行の印と、移行の前の進捗の写しの、このアカウントの分も消す。
      await txn.delete('app_settings', where: 'key = ?', whereArgs: [_syncMigratedKey(uid)]);
      final snapshotRows = await txn.query(
        'app_settings',
        where: 'key = ?',
        whereArgs: [AppDatabase.progressBeforeV5SettingKey],
      );
      if (snapshotRows.isNotEmpty) {
        List<Object?> rows;
        try {
          rows = jsonDecode(snapshotRows.first['value'] as String) as List<Object?>;
        } catch (_) {
          rows = const [];
        }
        final kept = rows
            .whereType<Map<String, Object?>>()
            .where((row) => row['user_id'] != uid && row['user_id'] != fallbackUserId)
            .toList();
        await txn.update(
          'app_settings',
          {'value': jsonEncode(kept)},
          where: 'key = ?',
          whereArgs: [AppDatabase.progressBeforeV5SettingKey],
        );
      }
    });
  }

  /// 計測の途中経過を保存する app_settings のキー。
  ///
  /// ユーザーごとに分ける。同じ端末で別のアカウントにログインし直したとき、
  /// 他人の途中経過を自分の記録として追加できてしまわないようにするため。
  static String _runDraftKey(String uid) => 'run_draft:$uid';

  /// 計測の途中経過を端末に保存する(前の途中経過は上書きする)。
  Future<void> saveRunDraft(RunDraft draft) async {
    await _setSettingIn(await _db, _runDraftKey(userId), draft.toJson());
  }

  /// ログイン中のユーザーの、計測の途中経過を読む。無い・壊れているときは null。
  Future<RunDraft?> loadRunDraft() async {
    return RunDraft.tryParse(await _getSetting(_runDraftKey(userId)));
  }

  /// ログイン中のユーザーの、計測の途中経過を消す。
  Future<void> clearRunDraft() async {
    final db = await _db;
    await db.delete('app_settings', where: 'key = ?', whereArgs: [_runDraftKey(userId)]);
  }

  Future<void>? _seedFuture;

  /// 路線マスターをDBに同期し、進捗・ログが空ならデモデータをシードする。
  /// 複数箇所から同時に呼ばれても二重に走らないよう、Futureをキャッシュする。
  /// 失敗したときはキャッシュを捨てて、次の呼び出しでやり直せるようにする
  /// (失敗したFutureを持ち続けると、以降のすべての読み込みが同じエラーになる)。
  Future<void> ensureSeeded() {
    final future = _seedFuture ??= _seed();
    return future.catchError((Object error, StackTrace stackTrace) {
      if (identical(_seedFuture, future)) _seedFuture = null;
      Error.throwWithStackTrace(error, stackTrace);
    });
  }

  @visibleForTesting
  void resetSeedCacheForTesting() {
    _seedFuture = null;
  }

  Future<void> _seed() async {
    final db = await _db;
    await _syncRouteCatalog(db);
  }

  /// DBに入れた路線マスターの版。JSON側の `version` と比べて入れ直しを判断する。
  static const String _routeCatalogVersionSettingKey = 'route_catalog_version';

  /// [RouteCatalog](同梱JSON)の内容を national_routes / route_checkpoints に流し込む。
  ///
  /// 同梱JSONの version がDBに記録した版と同じで、路線も入っていれば何もしない。
  /// 版が上がっていれば(距離を実延長に差し替えたときなど)全路線を入れ直す。
  /// 路線IDは変えないので、user_route_progress / run_logs はそのまま生きる。
  /// 旧版(先行6路線だけをDBに入れていた端末)からの移行もこの処理で済む。
  /// 完走済みの進捗は新しい総距離に合わせて距離を揃える(距離が変わって
  /// 「完走なのに93%」にならないように)。
  ///
  /// JSONが読めない場合、路線が既にDBにあればそのまま続行し、無ければ例外にする
  /// (路線ゼロで起動しても何もできないため)。
  Future<void> _syncRouteCatalog(Database db) async {
    final count = Sqflite.firstIntValue(
          await db.rawQuery('SELECT COUNT(*) FROM national_routes'),
        ) ??
        0;
    final int version;
    final List<NationalRoute> routes;
    try {
      version = await RouteCatalog.version();
      final storedVersion = int.tryParse(await _getSetting(_routeCatalogVersionSettingKey) ?? '');
      if (storedVersion == version && count > 0) return;
      routes = await RouteCatalog.load();
    } catch (_) {
      if (count > 0) return;
      rethrow;
    }
    if (routes.isEmpty) {
      if (count > 0) return;
      throw StateError('路線マスター(${RouteCatalog.assetPath})が空です');
    }

    await db.transaction((txn) async {
      final batch = txn.batch();
      // 版が変わったら全部入れ直す(JSONから消えた路線を残さないため)。
      batch.delete('route_checkpoints');
      batch.delete('national_routes');
      for (final route in routes) {
        batch.insert('national_routes', route.toMap(), conflictAlgorithm: ConflictAlgorithm.replace);
        for (final checkpoint in route.checkpoints) {
          batch.insert('route_checkpoints', checkpoint.toMap(), conflictAlgorithm: ConflictAlgorithm.replace);
        }
      }
      batch.insert(
        'app_settings',
        {'key': _routeCatalogVersionSettingKey, 'value': '$version'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await batch.commit(noResult: true);
      // 総距離が変わったので、すべての進捗を記録から計算し直す
      // (docs/sync-redesign.md の 2-4)。
      await _recomputeAllProgressIn(txn);
    });
  }

  /// 端末にあるすべての進捗(全ユーザー分)を、記録から計算し直す。
  /// 路線データの版上げのときに使う。目標などの設定と updated_at は変えない。
  Future<void> _recomputeAllProgressIn(DatabaseExecutor executor) async {
    final rows = await executor.query('user_route_progress', columns: ['user_id', 'route_id']);
    for (final row in rows) {
      final uid = row['user_id'] as String;
      final routeId = row['route_id'] as String;
      final summary = await _computeProgressIn(executor, uid: uid, routeId: routeId);
      await executor.update(
        'user_route_progress',
        {
          'current_distance_km': summary.shownKm,
          'is_completed': summary.isCompleted ? 1 : 0,
          'completed_at': summary.completedAt?.toIso8601String(),
        },
        where: 'user_id = ? AND route_id = ?',
        whereArgs: [uid, routeId],
      );
    }
  }

  /// [uid] の [routeId] の進捗を、端末にある記録から計算する
  /// ([computeRouteProgress]。削除した記録は run_logs に無いので数えない)。
  Future<RouteProgressSummary> _computeProgressIn(
    DatabaseExecutor executor, {
    required String uid,
    required String routeId,
  }) async {
    final routeRows = await executor.query(
      'national_routes',
      columns: ['total_distance_km'],
      where: 'route_id = ?',
      whereArgs: [routeId],
      limit: 1,
    );
    final totalKm = routeRows.isEmpty ? 0.0 : (routeRows.first['total_distance_km'] as num).toDouble();
    final logRows = await executor.query(
      'run_logs',
      where: 'user_id = ? AND route_id = ?',
      whereArgs: [uid, routeId],
    );
    return computeRouteProgress(
      totalKm: totalKm,
      facts: [
        for (final row in logRows) _runFactOf(RunLog.fromMap(row)),
      ],
    );
  }

  static RunFact _runFactOf(RunLog log) => RunFact(
        logId: log.logId,
        distanceKm: log.distanceKm,
        recordedAt: log.recordedAt,
        isAdjustment: log.isAdjustment,
        adjustmentCompletedAt: log.adjustmentCompletedAt,
      );

  Future<List<NationalRoute>> getRoutes() async {
    await ensureSeeded();
    final db = await _db;
    final routeRows = await db.query('national_routes', orderBy: 'route_number');
    final checkpointRows = await db.query('route_checkpoints', orderBy: 'order_index');

    final checkpointsByRoute = <String, List<RouteCheckpoint>>{};
    for (final row in checkpointRows) {
      final checkpoint = RouteCheckpoint.fromMap(row);
      checkpointsByRoute.putIfAbsent(checkpoint.routeId, () => []).add(checkpoint);
    }

    return routeRows
        .map((row) => NationalRoute.fromMap(
              row,
              checkpoints: checkpointsByRoute[row['route_id']] ?? const [],
            ))
        .toList();
  }

  Future<NationalRoute?> getRoute(String routeId) async {
    await ensureSeeded();
    final db = await _db;
    final rows = await db.query('national_routes', where: 'route_id = ?', whereArgs: [routeId]);
    if (rows.isEmpty) return null;

    final checkpointRows = await db.query(
      'route_checkpoints',
      where: 'route_id = ?',
      whereArgs: [routeId],
      orderBy: 'order_index',
    );

    return NationalRoute.fromMap(
      rows.first,
      checkpoints: checkpointRows.map(RouteCheckpoint.fromMap).toList(),
    );
  }

  Future<UserRouteProgress?> getProgress(String routeId) async {
    await ensureSeeded();
    return _queryProgress(await _db, routeId);
  }

  /// [getProgress] の読み出し部分。トランザクションの中からも使えるよう
  /// [DatabaseExecutor] を受け取る(シードの確認は呼び出し側で済ませておく)。
  Future<UserRouteProgress?> _queryProgress(DatabaseExecutor executor, String routeId, {String? uid}) async {
    final rows = await executor.query(
      'user_route_progress',
      where: 'user_id = ? AND route_id = ?',
      whereArgs: [uid ?? userId, routeId],
    );
    if (rows.isEmpty) return null;
    return UserRouteProgress.fromMap(rows.first);
  }

  Future<List<UserRouteProgress>> _allProgress() async {
    await ensureSeeded();
    final db = await _db;
    final rows = await db.query('user_route_progress', where: 'user_id = ?', whereArgs: [userId]);
    return rows.map(UserRouteProgress.fromMap).toList();
  }

  /// Firestore同期用に、ユーザーの全進捗レコードを取得する（[_allProgress]の公開版）。
  Future<List<UserRouteProgress>> getAllProgress() => _allProgress();

  /// ユーザーの全進捗を routeId をキーにしたMapで返す。
  /// 一覧画面で路線ごとに [getProgress] を呼ぶと459回のクエリになるため、
  /// まとめて1回で取るためのもの。
  Future<Map<String, UserRouteProgress>> getProgressByRoute() async {
    final all = await _allProgress();
    return {for (final progress in all) progress.routeId: progress};
  }

  /// 進捗レコードから路線のステータスを判定する([routeStatusOf] と同じ規則)。
  /// 一度にチャレンジできるのは1路線のみのため、進捗が付いていても
  /// currentDistanceKm が0より大きい路線だけを「挑戦中」とみなす。
  static RouteStatus statusOfProgress(UserRouteProgress? progress) {
    if (progress == null) return RouteStatus.notStarted;
    if (progress.isCompleted) return RouteStatus.completed;
    if (progress.currentDistanceKm > 0) return RouteStatus.inProgress;
    return RouteStatus.notStarted;
  }

  Future<void> saveProgress(UserRouteProgress progress) async {
    await _saveProgressIn(await _db, progress);
  }

  Future<void> _saveProgressIn(DatabaseExecutor executor, UserRouteProgress progress) async {
    await executor.insert(
      'user_route_progress',
      progress.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// 走行記録をそのまま1件足す(進捗は動かさない)。テストで記録を用意する
  /// ときなどに使う。updated_at が無ければ今にし、送信の印を付ける。
  Future<void> addRunLog(RunLog log) async {
    final db = await _db;
    await db.insert(
      'run_logs',
      (log.updatedAt == null ? log.copyWith(updatedAt: DateTime.now()) : log).toDbMap(pendingPush: true),
    );
  }

  Future<List<RunLog>> getRunLogs() async {
    await ensureSeeded();
    final db = await _db;
    final rows = await db.query('run_logs', where: 'user_id = ?', whereArgs: [userId]);
    return rows.map(RunLog.fromMap).toList();
  }

  /// 既存の走行記録の距離・時間を更新し、その国道の進捗を記録から計算し直す。
  /// 記録には updated_at(今)と送信の印を付ける。
  Future<void> updateRunLog({
    required RunLog oldLog,
    required double distanceKm,
    required int durationSeconds,
    required double caloriesBurned,
  }) async {
    // ensureSeeded は DB へ書き込みうるので、トランザクションに入る前に済ませる。
    await ensureSeeded();
    final db = await _db;
    final now = DateTime.now();
    // 記録の更新と、進捗(距離と完走の判定)の計算し直しを、1つの
    // トランザクションで行う。途中で失敗したときに、記録だけ変わって進捗が
    // ずれたままにならないようにするため。
    await db.transaction((txn) async {
      final updated = await txn.update(
        'run_logs',
        {
          'distance_km': distanceKm,
          'duration_seconds': durationSeconds,
          'calories_burned': caloriesBurned,
          'updated_at': toSyncTimestamp(now),
          'pending_push': 1,
        },
        where: 'log_id = ?',
        whereArgs: [oldLog.logId],
      );
      // 記録がもう無い(別の操作で消えていた、など)なら、進捗も動かさない。
      if (updated == 0) return;
      await _recomputeProgressIn(txn, routeId: oldLog.routeId, now: now);
    });
  }

  /// 走行記録を削除し、その国道の進捗を記録から計算し直す。
  ///
  /// 「消した」という控えを deleted_run_logs に残す(消した時刻と送信の印を
  /// 付ける)。これが無いと、次の同期の pull でクラウドに残っている同じ記録が
  /// ローカルへ戻ってくる。
  Future<void> deleteRunLog(RunLog log) async {
    await ensureSeeded();
    final db = await _db;
    final now = DateTime.now();
    // 記録の削除・削除の控え・進捗の計算し直しを、1つのトランザクションで行う。
    await db.transaction((txn) async {
      // 消した行数で「もう消えている記録か」を判定する(0 ならもう無い)。
      final deleted = await txn.delete('run_logs', where: 'log_id = ?', whereArgs: [log.logId]);
      // 削除の控えは、もう消えていても書く。クラウドに同じ記録が残っていた
      // 場合に、次の同期の pull で端末に戻ってこないようにするため。控えは
      // 同じ log_id なら上書きなので、二回書いても1件のまま。
      await txn.insert(
        'deleted_run_logs',
        {
          'log_id': log.logId,
          'user_id': currentUserId,
          'deleted_at': toSyncTimestamp(now),
          'pending_push': 1,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      // 進捗は、実際に消したときだけ計算し直す(もう消えていたなら何も変わらない)。
      if (deleted == 0) return;
      await _recomputeProgressIn(txn, routeId: log.routeId, now: now);
    });
  }

  /// まだクラウドへ伝えていない(送信の印が付いた)「削除した走行記録」のID。
  ///
  /// ログイン前に消した記録は [fallbackUserId] のまま残っていることが
  /// あるので、そちらも拾う(ログイン時の移行が失敗していても取りこぼさない)。
  Future<List<String>> pendingRunLogDeletions() async {
    final db = await _db;
    final rows = await db.query(
      'deleted_run_logs',
      columns: ['log_id'],
      where: 'user_id IN (?, ?) AND pending_push = 1',
      whereArgs: [currentUserId, fallbackUserId],
    );
    return rows.map((row) => row['log_id'] as String).toList();
  }

  // ---------------------------------------------------------------------------
  // 同期(FirestoreSyncRepository)から使う読み書き。docs/sync-redesign.md の
  // 2-2〜2-5・5章。取り込みは、行ごとに、書き込む時点の端末の値と比べて、
  // トランザクションの中で行う(読んでから書くまでの間に記録が変わっても、
  // 新しい方を古い方で上書きしない)。
  // ---------------------------------------------------------------------------

  /// [uid] の、端末にある記録(同期で比べるため、updated_at は書いてある
  /// とおりの文字列で返す)。
  Future<List<LocalSyncLog>> syncLogsOf(String uid) async {
    await ensureSeeded();
    final db = await _db;
    final rows = await db.query('run_logs', where: 'user_id = ?', whereArgs: [uid]);
    return [
      for (final row in rows)
        LocalSyncLog(
          log: RunLog.fromMap(row),
          updatedAtRaw: row['updated_at'] as String? ?? '',
          pendingPush: row['pending_push'] == 1,
        ),
    ];
  }

  /// [uid](と、ログイン前の [fallbackUserId])の、端末にある削除の控え。
  Future<List<LocalTombstone>> syncTombstonesOf(String uid) async {
    final db = await _db;
    final rows = await db.query(
      'deleted_run_logs',
      where: 'user_id IN (?, ?)',
      whereArgs: [uid, fallbackUserId],
    );
    return [
      for (final row in rows)
        LocalTombstone(
          logId: row['log_id'] as String,
          deletedAtRaw: row['deleted_at'] as String? ?? '',
          pendingPush: row['pending_push'] == 1,
        ),
    ];
  }

  /// クラウドの記録([cloudData]。runLogs の文書)を、端末に取り込む。
  ///
  /// トランザクションの中で、端末の削除の控えと記録を読み直し、
  /// [decideLogSync] で「クラウドの方が新しい」ときだけ書き込む。取り込んだら、
  /// その国道の進捗を計算し直す。取り込んだら true。
  Future<bool> applyCloudRunLog(String uid, Map<String, Object?> cloudData) async {
    await ensureSeeded();
    final cloudLog = RunLog.fromMap(cloudData);
    final cloudUpdatedAtRaw = cloudData['updated_at'] as String? ?? '';
    final db = await _db;
    final now = DateTime.now();
    return db.transaction((txn) async {
      final tombstone = await txn.query(
        'deleted_run_logs',
        columns: ['log_id'],
        where: 'log_id = ? AND user_id IN (?, ?)',
        whereArgs: [cloudLog.logId, uid, fallbackUserId],
        limit: 1,
      );
      final localRows = await txn.query('run_logs', where: 'log_id = ?', whereArgs: [cloudLog.logId], limit: 1);
      final local = localRows.isEmpty ? null : localRows.first;
      final action = decideLogSync(LogSyncState(
        localUpdatedAt: local == null ? null : (local['updated_at'] as String? ?? ''),
        cloudUpdatedAt: cloudUpdatedAtRaw,
        localTombstone: tombstone.isNotEmpty,
      ));
      if (action != LogSyncAction.takeCloud) return false;

      final taken = RunLog(
        logId: cloudLog.logId,
        userId: uid,
        routeId: cloudLog.routeId,
        distanceKm: cloudLog.distanceKm,
        durationSeconds: cloudLog.durationSeconds,
        caloriesBurned: cloudLog.caloriesBurned,
        recordedAt: cloudLog.recordedAt,
        updatedAt: cloudLog.updatedAt,
        isAdjustment: cloudLog.isAdjustment,
        adjustmentCompletedAt: cloudLog.adjustmentCompletedAt,
      );
      await txn.insert(
        'run_logs',
        taken.toDbMap(pendingPush: false),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      final oldRouteId = local?['route_id'] as String?;
      // 進捗の行がまだ無い国道は、ここでは作らない。同期の最後に、クラウドの
      // 設定を取り込んでから作る(ここで今の時刻の行を作ると、クラウドの設定より
      // 新しいことになって、設定が取り込まれなくなる)。
      await _recomputeProgressIn(txn, routeId: taken.routeId, now: now, uid: uid);
      if (oldRouteId != null && oldRouteId != taken.routeId) {
        await _recomputeProgressIn(txn, routeId: oldRouteId, now: now, uid: uid);
      }
      return true;
    });
  }

  /// 記録 [logId] を、消えたものとして端末に反映する(削除の控えは常に勝つ)。
  ///
  /// 端末の記録を消し、控えが無ければ [deletedAtRaw] で作る(クラウドから来た
  /// 控えなので、送信の印は付けない)。記録を消したら、その国道の進捗を
  /// 計算し直す。
  Future<void> applyTombstone(String uid, String logId, {required String deletedAtRaw}) async {
    await ensureSeeded();
    final db = await _db;
    final now = DateTime.now();
    await db.transaction((txn) async {
      final localRows = await txn.query('run_logs', columns: ['route_id'], where: 'log_id = ?', whereArgs: [logId]);
      await txn.delete('run_logs', where: 'log_id = ?', whereArgs: [logId]);
      await txn.insert(
        'deleted_run_logs',
        {'log_id': logId, 'user_id': uid, 'deleted_at': deletedAtRaw, 'pending_push': 0},
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      for (final row in localRows) {
        await _recomputeProgressIn(txn, routeId: row['route_id'] as String, now: now, uid: uid);
      }
    });
  }

  /// 記録をクラウドへ送り終えた。送った時点から変わっていなければ(updated_at が
  /// [updatedAtRaw] のまま)、送信の印を外す。同期の途中で編集されていたら、
  /// 印を残して次の同期で送る。
  Future<void> markRunLogPushed(String logId, String updatedAtRaw) async {
    final db = await _db;
    await db.update(
      'run_logs',
      {'pending_push': 0},
      where: 'log_id = ? AND updated_at = ?',
      whereArgs: [logId, updatedAtRaw],
    );
  }

  /// 削除の控えをクラウドへ送り終えた。控えは消さずに残し、送信の印だけ外す。
  Future<void> markRunLogDeletionsPushed(Iterable<String> logIds) async {
    final ids = logIds.toList();
    if (ids.isEmpty) return;
    final db = await _db;
    final placeholders = List.filled(ids.length, '?').join(', ');
    await db.update(
      'deleted_run_logs',
      {'pending_push': 0},
      where: 'log_id IN ($placeholders)',
      whereArgs: ids,
    );
  }

  /// [uid] の進捗の行(同期で比べるため、updated_at は書いてあるとおりの文字列も返す)。
  Future<List<({UserRouteProgress progress, String updatedAtRaw})>> syncProgressOf(String uid) async {
    await ensureSeeded();
    final db = await _db;
    final rows = await db.query('user_route_progress', where: 'user_id = ?', whereArgs: [uid]);
    return [
      for (final row in rows)
        (progress: UserRouteProgress.fromMap(row), updatedAtRaw: row['updated_at'] as String? ?? ''),
    ];
  }

  /// クラウドの進捗の文書([cloudData])から、設定(目標の期日・週の回数・
  /// 始めた日・通過した地点)を取り込む。距離・完走は取り込まない(記録から
  /// 計算する)。
  ///
  /// 端末に行が無ければ作る。あれば、トランザクションの中で読み直し、
  /// クラウドの updated_at の方が新しいときだけ書き換える。取り込んだら true。
  Future<bool> applyCloudProgressSettings(String uid, Map<String, Object?> cloudData) async {
    await ensureSeeded();
    final UserRouteProgress cloud;
    try {
      cloud = UserRouteProgress.fromMap({...cloudData, 'user_id': uid});
    } catch (e) {
      debugPrint('RouteRepository: クラウドの進捗を読めませんでした(${cloudData['route_id']}): $e');
      return false;
    }
    final cloudUpdatedAtRaw = cloudData['updated_at'] as String? ?? '';
    final db = await _db;
    final now = DateTime.now();
    return db.transaction((txn) async {
      final rows = await txn.query(
        'user_route_progress',
        columns: ['updated_at'],
        where: 'user_id = ? AND route_id = ?',
        whereArgs: [uid, cloud.routeId],
        limit: 1,
      );
      if (rows.isNotEmpty &&
          !isCloudSettingsNewer(localUpdatedAt: rows.first['updated_at'] as String?, cloudUpdatedAt: cloudUpdatedAtRaw)) {
        return false;
      }
      final settings = <String, Object?>{
        'target_end_date': cloud.targetEndDate.toIso8601String(),
        'runs_per_week_goal': cloud.runsPerWeekGoal,
        'started_at': cloud.startedAt.toIso8601String(),
        'cleared_checkpoints': jsonEncode(cloud.clearedCheckpoints),
        'updated_at': cloudUpdatedAtRaw.isEmpty ? cloud.updatedAt.toIso8601String() : cloudUpdatedAtRaw,
      };
      if (rows.isEmpty) {
        await txn.insert('user_route_progress', {
          ...settings,
          'user_id': uid,
          'route_id': cloud.routeId,
          'current_distance_km': 0,
          'is_completed': 0,
          'completed_at': null,
        });
      } else {
        await txn.update(
          'user_route_progress',
          settings,
          where: 'user_id = ? AND route_id = ?',
          whereArgs: [uid, cloud.routeId],
        );
      }
      // 距離・完走は記録から決める。
      await _recomputeProgressIn(txn, routeId: cloud.routeId, now: now, uid: uid);
      return true;
    });
  }

  /// [uid] のすべての国道の進捗を、記録から計算し直す。記録があるのに進捗の
  /// 行が無い国道(クラウドから記録だけ届いた、など)は、行を作る。
  Future<void> recomputeAllProgressOf(String uid) async {
    await ensureSeeded();
    final db = await _db;
    final now = DateTime.now();
    await db.transaction((txn) async {
      final progressRoutes = await txn.query(
        'user_route_progress',
        columns: ['route_id'],
        where: 'user_id = ?',
        whereArgs: [uid],
      );
      final logRoutes = await txn.query(
        'run_logs',
        columns: ['route_id'],
        distinct: true,
        where: 'user_id = ?',
        whereArgs: [uid],
      );
      final routeIds = {
        for (final row in [...progressRoutes, ...logRoutes]) row['route_id'] as String,
      };
      for (final routeId in routeIds) {
        await _recomputeProgressIn(txn, routeId: routeId, now: now, createIfMissing: true, uid: uid);
      }
    });
  }

  /// 移行(docs/sync-redesign.md の5章)が済んだことを残す app_settings のキー。
  static String _syncMigratedKey(String uid) => 'sync_migrated_v5:$uid';

  /// [uid] の移行が済んでいるか。
  Future<bool> isSyncMigrated(String uid) async {
    return await _getSetting(_syncMigratedKey(uid)) != null;
  }

  /// [uid] の移行(5章)をする。まだ済んでいなければ、国道ごとに「これまでの
  /// 進捗」と記録の合計を比べ、差の分の調整の記録を作り、済んだ印を付ける
  /// (1つのトランザクション。途中で失敗したら何も変わらず、次の同期で
  /// やり直す)。作った調整の記録を返す(送信の印付き。同期がクラウドへ送る)。
  ///
  /// - これまでの進捗 = 版5へ移した時点の端末の進捗の写し
  ///   ([AppDatabase.progressBeforeV5SettingKey])と、クラウドの進捗の文書
  ///   ([cloudProgress]。この同期で、まだ何も書き込む前に読んだもの)の大きい方
  /// - 記録の合計は、クラウドと取り込み合った後の、端末の記録(調整の記録を除く)
  /// - 調整の記録の ID は決まった値なので、もうある(別の端末が作った・
  ///   取り込み済み)か、消した控えがあれば作らない
  /// - デモのデータの見分けは [planMigrationAdjustment]([hasDemoRunLogs])
  Future<List<RunLog>> applySyncMigrationIfNeeded(
    String uid, {
    required Map<String, Map<String, Object?>> cloudProgress,
  }) async {
    await ensureSeeded();
    final db = await _db;
    final now = DateTime.now();
    return db.transaction((txn) async {
      final migratedRows = await txn.query(
        'app_settings',
        where: 'key = ?',
        whereArgs: [_syncMigratedKey(uid)],
      );
      if (migratedRows.isNotEmpty) return const <RunLog>[];

      final stored = <String, _StoredProgress>{};
      void addStored(String routeId, Object? km, bool completed, Object? completedAt, Object? startedAt) {
        final distance = km is num ? km.toDouble() : 0.0;
        final completedTime = completed && completedAt is String ? DateTime.tryParse(completedAt) : null;
        final startedTime = startedAt is String ? DateTime.tryParse(startedAt) : null;
        stored[routeId] = (stored[routeId] ?? const _StoredProgress()).merge(
          _StoredProgress(km: distance, completedAt: completedTime, startedAt: startedTime),
        );
      }

      final snapshotRows = await txn.query(
        'app_settings',
        where: 'key = ?',
        whereArgs: [AppDatabase.progressBeforeV5SettingKey],
      );
      if (snapshotRows.isNotEmpty) {
        try {
          final snapshot = (jsonDecode(snapshotRows.first['value'] as String) as List).cast<Map<String, Object?>>();
          for (final row in snapshot) {
            final owner = row['user_id'];
            if (owner != uid && owner != fallbackUserId) continue;
            addStored(row['route_id'] as String, row['current_distance_km'], row['is_completed'] == 1,
                row['completed_at'], null);
          }
        } catch (e) {
          debugPrint('RouteRepository: 移行の前の進捗の写しを読めませんでした: $e');
        }
      }
      for (final entry in cloudProgress.entries) {
        final data = entry.value;
        final completed = data['is_completed'] == 1 || data['is_completed'] == true;
        addStored(entry.key, data['current_distance_km'], completed, data['completed_at'], data['started_at']);
      }

      final logRows = await txn.query('run_logs', where: 'user_id = ?', whereArgs: [uid]);
      final logs = logRows.map(RunLog.fromMap).toList();
      final existingIds = logs.map((l) => l.logId).toSet();
      final tombstoneRows = await txn.query('deleted_run_logs', columns: ['log_id']);
      final tombstoneIds = tombstoneRows.map((r) => r['log_id'] as String).toSet();
      final hasDemoData = hasDemoRunLogs(existingIds);

      final created = <RunLog>[];
      for (final MapEntry(key: routeId, value: before) in stored.entries) {
        final logId = migrationAdjustmentLogId(uid: uid, routeId: routeId);
        if (existingIds.contains(logId) || tombstoneIds.contains(logId)) continue;
        final local = await _queryProgress(txn, routeId, uid: uid);
        final plan = planMigrationAdjustment(
          uid: uid,
          routeId: routeId,
          storedKm: before.km,
          facts: [
            for (final log in logs)
              if (log.routeId == routeId && !log.isAdjustment) _runFactOf(log),
          ],
          startedAt: local?.startedAt ?? before.startedAt ?? now,
          storedCompletedAt: before.completedAt,
          hasDemoData: hasDemoData,
        );
        final adjustment = plan.adjustment;
        if (adjustment == null) continue;
        final log = RunLog(
          logId: adjustment.logId,
          userId: uid,
          routeId: routeId,
          distanceKm: adjustment.distanceKm,
          durationSeconds: 0,
          caloriesBurned: 0,
          recordedAt: adjustment.recordedAt,
          updatedAt: now,
          isAdjustment: true,
          adjustmentCompletedAt: adjustment.completedAt,
        );
        await txn.insert('run_logs', log.toDbMap(pendingPush: true));
        // 進捗の行が無ければ、同期の最後に作る(applyCloudRunLog と同じ理由)。
        await _recomputeProgressIn(txn, routeId: routeId, now: now, uid: uid);
        created.add(log);
      }

      await _setSettingIn(txn, _syncMigratedKey(uid), toSyncTimestamp(now));
      return created;
    });
  }

  /// ログイン中のユーザーの [routeId] の進捗を、記録から計算し直して保存する
  /// (docs/sync-redesign.md の 2-4)。記録の追加・編集・削除・引き継ぎと同じ
  /// トランザクションで呼ぶため、[DatabaseExecutor] を受け取る。
  ///
  /// 距離・完走・完走日は記録から決まる([computeRouteProgress])。目標などの
  /// 設定は今の値のまま残す。進捗がまだ無いときは、[createIfMissing] が true
  /// (記録の追加)なら作り、false(編集・削除)なら何もしない。
  ///
  /// updated_at は、進捗の設定(目標の期日・週の回数・始めた日)を変えた
  /// ときだけ進める(docs/sync-redesign.md の 2-4)。距離は記録から決まる
  /// ので、同期では updated_at で比べない。新しく作るときだけ [now] にする。
  ///
  /// [uid] を省くと、ログイン中のユーザー。
  Future<({bool wasCompleted, RouteProgressSummary summary})> _recomputeProgressIn(
    DatabaseExecutor executor, {
    required String routeId,
    required DateTime now,
    bool createIfMissing = false,
    String? uid,
  }) async {
    final owner = uid ?? userId;
    final existing = await _queryProgress(executor, routeId, uid: owner);
    final summary = await _computeProgressIn(executor, uid: owner, routeId: routeId);
    final wasCompleted = existing?.isCompleted ?? false;
    if (existing == null && !createIfMissing) {
      return (wasCompleted: wasCompleted, summary: summary);
    }
    await _saveProgressIn(executor, UserRouteProgress(
      userId: owner,
      routeId: routeId,
      currentDistanceKm: summary.shownKm,
      targetEndDate: existing?.targetEndDate ?? now.add(const Duration(days: 90)),
      runsPerWeekGoal: existing?.runsPerWeekGoal,
      isCompleted: summary.isCompleted,
      startedAt: existing?.startedAt ?? now,
      completedAt: summary.completedAt,
      clearedCheckpoints: existing?.clearedCheckpoints ?? const [],
      updatedAt: existing?.updatedAt ?? now,
    ));
    return (wasCompleted: wasCompleted, summary: summary);
  }

  /// 今日・今月の距離、連続日数に数える記録(移行時の調整の記録を除く)。
  Future<List<RunLog>> _realRunLogs() async {
    return realRunsOnly(await getRunLogs(), (log) => log.isAdjustment);
  }

  /// 今日を含む連続記録日数(ストリーク)を返す。
  /// 今日まだ走っていなくても、前日まで連続していれば継続中として扱う
  /// (「今日中に走ればストリークを維持できる」という一般的な挙動)。
  /// 移行時の調整の記録は数えない。
  Future<int> currentStreakDays() async {
    final logs = await _realRunLogs();
    if (logs.isEmpty) return 0;

    final ranDays = logs
        .map((l) => DateTime(l.recordedAt.year, l.recordedAt.month, l.recordedAt.day))
        .toSet();

    final today = DateTime.now();
    var cursor = DateTime(today.year, today.month, today.day);
    if (!ranDays.contains(cursor)) {
      cursor = cursor.subtract(const Duration(days: 1));
      if (!ranDays.contains(cursor)) return 0;
    }

    var streak = 0;
    while (ranDays.contains(cursor)) {
      streak++;
      cursor = cursor.subtract(const Duration(days: 1));
    }
    return streak;
  }

  /// 1路線のステータスを返す。判定規則は [statusOfProgress] を参照。
  Future<RouteStatus> routeStatusOf(String routeId) async {
    return statusOfProgress(await getProgress(routeId));
  }

  static const String _activeRouteIdSettingKey = 'active_route_id';

  Future<String?> _getSetting(String key) async {
    final db = await _db;
    final rows = await db.query('app_settings', where: 'key = ?', whereArgs: [key]);
    if (rows.isEmpty) return null;
    return rows.first['value'] as String?;
  }

  /// app_settings に保存する。挑戦路線の書き込みを、引き継ぎと同じ
  /// トランザクションの中で行うように移したため、[DatabaseExecutor] を
  /// 受け取るこの形だけを残している(以前の _setSetting は使われなくなった)。
  Future<void> _setSettingIn(DatabaseExecutor executor, String key, String value) async {
    await executor.insert(
      'app_settings',
      {'key': key, 'value': value},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// 現在「挑戦中」の路線IDを返す。まだ決まっていなければ null。
  /// 1. [setActiveRoute]でユーザーが明示的に選んだ路線があれば、それを優先する
  ///    (ただし既に完走済みになっていた場合は無視して2.以降にフォールバックする)
  /// 2. 進捗があり未完走の路線があればそれを使う(手動選択がまだ一度も
  ///    行われていない既存ユーザー向けの後方互換)
  /// 3. どちらも無ければ null を返す。初回起動のほか、挑戦していた路線を
  ///    完走した直後もここに来る。呼び出し側で「次に挑戦する国道を選ぶ」
  ///    画面へ促すこと。
  Future<String?> getActiveRouteId() async {
    final overrideId = await _getSetting(_activeRouteIdSettingKey);
    if (overrideId != null) {
      final overrideProgress = await getProgress(overrideId);
      if (overrideProgress == null || !overrideProgress.isCompleted) {
        return overrideId;
      }
    }

    final all = await _allProgress();
    for (final progress in all) {
      if (!progress.isCompleted && progress.currentDistanceKm > 0) {
        return progress.routeId;
      }
    }
    return null;
  }

  /// 「挑戦する国道を変更」から呼ぶ: 指定した路線を明示的にアクティブにする。
  /// - 進捗レコードがまだ無い場合は、今日を起点にした目標日(90日後)で新規作成する
  /// - 進捗はあるがまだ0km(実質未着手)の場合も、目標日を今日起点に立て直す。
  ///   シードデータ等の古い目標日をそのまま使うと、切り替え直後なのに
  ///   「1日◯kmペース」の必要ペース表示が実態と合わない数字になってしまうため。
  /// - 既に走った実績がある(0kmより進んでいる)場合は、その計画をそのまま維持する
  ///   (既存の進捗があれば維持し、後で切り替えて戻せば続きから再開できる)。
  /// 最後に選択内容をapp_settingsに保存する。
  ///
  /// 進捗の作成と挑戦路線の保存は、1つのトランザクションで行う。途中で
  /// 失敗したときに、進捗だけ作られて挑戦路線は変わっていない、という
  /// 半端な状態を残さないため(失敗したら何も変わらない)。
  Future<void> setActiveRoute(String routeId) async {
    await ensureSeeded();
    final db = await _db;
    await db.transaction((txn) => _setActiveRouteIn(txn, routeId));
  }

  /// [setActiveRoute] の本体。トランザクションの中からも使えるよう
  /// [DatabaseExecutor] を受け取る(シードの確認は呼び出し側で済ませておく)。
  Future<void> _setActiveRouteIn(DatabaseExecutor executor, String routeId) async {
    final existing = await _queryProgress(executor, routeId);
    if (existing == null) {
      await _saveProgressIn(executor, UserRouteProgress(
        userId: userId,
        routeId: routeId,
        currentDistanceKm: 0,
        targetEndDate: DateTime.now().add(const Duration(days: 90)),
        startedAt: DateTime.now(),
        updatedAt: DateTime.now(),
      ));
    } else if (existing.currentDistanceKm <= 0 && !existing.isCompleted) {
      await _saveProgressIn(executor, UserRouteProgress(
        userId: existing.userId,
        routeId: existing.routeId,
        currentDistanceKm: 0,
        targetEndDate: DateTime.now().add(const Duration(days: 90)),
        runsPerWeekGoal: existing.runsPerWeekGoal,
        isCompleted: false,
        startedAt: DateTime.now(),
        completedAt: null,
        clearedCheckpoints: existing.clearedCheckpoints,
        updatedAt: DateTime.now(),
      ));
    }
    await _setSettingIn(executor, _activeRouteIdSettingKey, routeId);
  }

  Future<int> completedRouteCount() async {
    final all = await _allProgress();
    return all.where((p) => p.isCompleted).length;
  }

  Future<double> cumulativeDistanceKm() async {
    final all = await _allProgress();
    return all.fold<double>(0.0, (sum, p) => sum + p.currentDistanceKm);
  }

  /// 全国道の総延長の合計(km)。カバー率の分母。
  Future<double> nationalNetworkTotalKm() async {
    await ensureSeeded();
    final db = await _db;
    final rows = await db.rawQuery('SELECT SUM(total_distance_km) AS total FROM national_routes');
    return (rows.first['total'] as num?)?.toDouble() ?? 0;
  }

  Future<double> coverageRatio() async {
    final cumulative = await cumulativeDistanceKm();
    final total = await nationalNetworkTotalKm();
    if (total <= 0) return 0;
    final ratio = cumulative / total;
    return ratio < 1 ? ratio : 1;
  }

  /// 今日走った距離(移行時の調整の記録は数えない)。
  Future<double> todayTotalDistanceKm() async {
    final logs = await _realRunLogs();
    final now = DateTime.now();
    final startOfToday = DateTime(now.year, now.month, now.day);
    return logs
        .where((l) => !l.recordedAt.isBefore(startOfToday))
        .fold<double>(0.0, (sum, l) => sum + l.distanceKm);
  }

  /// 今月走った距離(移行時の調整の記録は数えない)。
  Future<double> monthTotalDistanceKm() async {
    final logs = await _realRunLogs();
    final now = DateTime.now();
    return logs
        .where((l) => l.recordedAt.year == now.year && l.recordedAt.month == now.month)
        .fold<double>(0.0, (sum, l) => sum + l.distanceKm);
  }

  /// ランニング計測画面の終了時に呼ぶ: RunLogを保存し、対象路線の進捗を
  /// 記録から計算し直す(記録の合計が総距離に届いたら完走)。
  ///
  /// 戻り値: 新たに完走したかどうかと、完走時に総距離を超えて余った距離を含む [RunRecordResult]。
  ///
  /// [recordedAt] は記録日時。省略すると今の時刻になる。
  ///
  /// [clearRunDraft] が true なら、ログイン中のユーザーの計測の途中経過を、
  /// 記録と同じトランザクションで消す。計測画面が走行記録を保存するときに
  /// 使う。記録と削除を別々に行うと、削除だけ失敗したときに途中経過が
  /// 残り、次に開いたときに同じ走りをもう一度記録できてしまうため。
  Future<RunRecordResult> recordRun({
    required String routeId,
    required double distanceKm,
    required int durationSeconds,
    required int caloriesBurned,
    DateTime? recordedAt,
    bool clearRunDraft = false,
  }) async {
    // ensureSeeded は DB へ書き込みうるので、トランザクションに入る前に済ませる。
    await ensureSeeded();
    final db = await _db;
    return db.transaction((txn) async {
      final result = await _recordRunIn(
        txn,
        routeId: routeId,
        distanceKm: distanceKm,
        durationSeconds: durationSeconds,
        caloriesBurned: caloriesBurned,
        recordedAt: recordedAt,
      );
      if (clearRunDraft) {
        await txn.delete('app_settings', where: 'key = ?', whereArgs: [_runDraftKey(userId)]);
      }
      return result;
    });
  }

  /// 計測の途中経過([draft])を、走行記録として追加する。
  ///
  /// 記録の追加と途中経過の削除は、1つのトランザクションで行う。その中で、
  /// [draft] と同じ途中経過がまだ残っているかを確かめ、残っていなければ
  /// 何もしない([RunDraftRecordStatus.alreadyHandled])。これで、
  /// 「記録に追加」を二重に実行しても(連打・同時の呼び出し・追加の直後の
  /// 再起動など)、同じ走りが二回記録されることはない。
  ///
  /// 記録日時は、途中経過を最後に保存した時刻(実際に走っていた時刻)にする。
  /// 国道のデータが見つからないときは、記録せずに途中経過を消す
  /// ([RunDraftRecordStatus.routeMissing])。進捗の積み上げ先が無いため。
  Future<RunDraftRecordResult> recordRunDraft(RunDraft draft) async {
    final route = await getRoute(draft.routeId);
    final db = await _db;
    final key = _runDraftKey(userId);
    return db.transaction((txn) async {
      final rows = await txn.query('app_settings', where: 'key = ?', whereArgs: [key]);
      final current = rows.isEmpty ? null : RunDraft.tryParse(rows.first['value'] as String?);
      if (current == null || current.savedAt != draft.savedAt || current.routeId != draft.routeId) {
        return const RunDraftRecordResult(RunDraftRecordStatus.alreadyHandled);
      }
      if (route == null) {
        await txn.delete('app_settings', where: 'key = ?', whereArgs: [key]);
        return const RunDraftRecordResult(RunDraftRecordStatus.routeMissing);
      }
      final result = await _recordRunIn(
        txn,
        routeId: draft.routeId,
        distanceKm: draft.distanceKm,
        durationSeconds: draft.durationSeconds,
        caloriesBurned: draft.caloriesBurned,
        recordedAt: draft.savedAt,
      );
      await txn.delete('app_settings', where: 'key = ?', whereArgs: [key]);
      return RunDraftRecordResult(RunDraftRecordStatus.recorded, recordResult: result);
    });
  }

  /// [recordRun] の本体。走行記録の追加と進捗の計算し直しを、渡された
  /// [executor](トランザクション)の中で行う。[carryOverRemainingDistance] から
  /// 元の記録の分割と同じトランザクションで呼ぶために切り出している。
  ///
  /// 記録には updated_at(今)と送信の印を付ける。
  Future<RunRecordResult> _recordRunIn(
    DatabaseExecutor executor, {
    required String routeId,
    required double distanceKm,
    required int durationSeconds,
    required int caloriesBurned,
    DateTime? recordedAt,
  }) async {
    final now = DateTime.now();
    final logId = 'log_${now.microsecondsSinceEpoch}';
    await executor.insert(
      'run_logs',
      RunLog(
        logId: logId,
        userId: userId,
        routeId: routeId,
        distanceKm: distanceKm,
        durationSeconds: durationSeconds,
        caloriesBurned: caloriesBurned.toDouble(),
        recordedAt: recordedAt ?? now,
        updatedAt: now,
      ).toDbMap(pendingPush: true),
    );

    final (:wasCompleted, :summary) =
        await _recomputeProgressIn(executor, routeId: routeId, now: now, createIfMissing: true);
    final justCompleted = summary.isCompleted && !wasCompleted;
    // 表示する距離は総距離で止めてあるので、その差が余った距離。
    final overflowKm = justCompleted ? summary.runKm - summary.shownKm : 0.0;

    return RunRecordResult(
      justCompleted: justCompleted,
      overflowKm: overflowKm,
      logId: logId,
    );
  }

  /// 完走時に余った距離([remainingKm])を別の国道([targetRouteId])へ引き継ぐ。
  ///
  /// 元の走行記録([sourceLogId])から[remainingKm]分を差し引いて按分し、
  /// 引き継ぎ先の国道に新しい[RunLog]を作成して進捗に加算したうえで、
  /// [targetRouteId]を次の挑戦路線としてアクティブにする。
  ///
  /// 元の記録の分割・挑戦路線の切り替え・引き継ぎ先の記録と進捗の書き込みは、
  /// 1つのトランザクションで行う。途中で失敗したときに「元の記録だけ短く
  /// なって、余った距離が消える」状態を残さないため。
  ///
  /// 元の記録が見つからない場合は [StateError] を投げ、何も書き込まない。
  /// 元の記録を減らさずに引き継ぎ先へ足すと、同じ距離を二重に数えてしまうため。
  Future<RunRecordResult> carryOverRemainingDistance({
    required String sourceLogId,
    required String targetRouteId,
    required double remainingKm,
  }) async {
    // ensureSeeded は DB へ書き込みうるので、トランザクションの外で済ませる
    // (トランザクションの中から外側の DB を使うと、sqflite では待ち合わせで止まる)。
    await ensureSeeded();
    final db = await _db;
    final now = DateTime.now();

    return db.transaction((txn) async {
      final rows = await txn.query('run_logs', where: 'log_id = ?', whereArgs: [sourceLogId], limit: 1);
      if (rows.isEmpty) {
        throw StateError('引き継ぎ元の走行記録が見つかりません: $sourceLogId');
      }

      final sourceLog = RunLog.fromMap(rows.first);
      final originalKm = sourceLog.distanceKm;
      final usedKm = (originalKm - remainingKm) > 0 ? (originalKm - remainingKm) : 0.0;
      final ratio = originalKm > 0 ? (usedKm / originalKm).clamp(0.0, 1.0) : 1.0;
      final usedDuration = (sourceLog.durationSeconds * ratio).round();
      final originalCalories = sourceLog.caloriesBurned ?? estimateCaloriesKcal(originalKm).toDouble();
      final usedCalories = originalCalories * ratio;

      final carryDuration = sourceLog.durationSeconds - usedDuration;
      final carryCalories = (originalCalories - usedCalories).round();

      await txn.update(
        'run_logs',
        {
          'distance_km': usedKm,
          'duration_seconds': usedDuration,
          'calories_burned': usedCalories,
          'updated_at': toSyncTimestamp(now),
          'pending_push': 1,
        },
        where: 'log_id = ?',
        whereArgs: [sourceLogId],
      );
      // 元の国道の進捗も計算し直す(分けた後も、記録の合計はちょうど総距離)。
      await _recomputeProgressIn(txn, routeId: sourceLog.routeId, now: now);

      await _setActiveRouteIn(txn, targetRouteId);
      return _recordRunIn(
        txn,
        routeId: targetRouteId,
        distanceKm: remainingKm,
        durationSeconds: carryDuration,
        caloriesBurned: carryCalories,
      );
    });
  }

  /// 完走ナビ（目標期日・週間ペース）の変更を保存する。
  Future<void> updateGoal({
    required String routeId,
    required DateTime targetEndDate,
    int? runsPerWeekGoal,
  }) async {
    final existing = await getProgress(routeId);
    await saveProgress(UserRouteProgress(
      userId: userId,
      routeId: routeId,
      currentDistanceKm: existing?.currentDistanceKm ?? 0,
      targetEndDate: targetEndDate,
      runsPerWeekGoal: runsPerWeekGoal,
      isCompleted: existing?.isCompleted ?? false,
      startedAt: existing?.startedAt ?? DateTime.now(),
      completedAt: existing?.completedAt,
      clearedCheckpoints: existing?.clearedCheckpoints ?? const [],
      updatedAt: DateTime.now(),
    ));
  }
}

/// 同期で使う、端末の記録1件。
class LocalSyncLog {
  const LocalSyncLog({required this.log, required this.updatedAtRaw, required this.pendingPush});

  final RunLog log;

  /// DB に書いてあるとおりの updated_at(空なら時刻なし)。
  final String updatedAtRaw;

  /// まだクラウドへ送っていない。
  final bool pendingPush;
}

/// 同期で使う、端末の削除の控え1件。
class LocalTombstone {
  const LocalTombstone({required this.logId, required this.deletedAtRaw, required this.pendingPush});

  final String logId;
  final String deletedAtRaw;
  final bool pendingPush;
}

/// 移行(5章)で使う、国道1本の「これまでの進捗」。
class _StoredProgress {
  const _StoredProgress({this.km = 0, this.completedAt, this.startedAt});

  final double km;
  final DateTime? completedAt;
  final DateTime? startedAt;

  /// 端末の写しとクラウドの、大きい方の距離を採る。完走日は早い方、
  /// 始めた日も早い方(どちらかにしか無ければ、ある方)。
  _StoredProgress merge(_StoredProgress other) {
    DateTime? earlier(DateTime? a, DateTime? b) {
      if (a == null) return b;
      if (b == null) return a;
      return a.isBefore(b) ? a : b;
    }

    return _StoredProgress(
      km: km > other.km ? km : other.km,
      completedAt: earlier(completedAt, other.completedAt),
      startedAt: earlier(startedAt, other.startedAt),
    );
  }
}

/// [RouteRepository.recordRunDraft] がどうなったか。
enum RunDraftRecordStatus {
  /// 走行記録として追加し、途中経過を消した。
  recorded,

  /// 途中経過がもう無い・別のものに変わっていたので、何もしなかった
  /// (すでに追加済み、または捨てられた)。
  alreadyHandled,

  /// 国道のデータが見つからないので、記録せずに途中経過を消した。
  routeMissing,
}

/// [RouteRepository.recordRunDraft] の結果。
class RunDraftRecordResult {
  const RunDraftRecordResult(this.status, {this.recordResult});

  final RunDraftRecordStatus status;

  /// [RunDraftRecordStatus.recorded] のときの、記録の結果(完走したかなど)。
  final RunRecordResult? recordResult;
}

/// [RouteRepository.recordRun] および [RouteRepository.carryOverRemainingDistance] の結果。
class RunRecordResult {
  /// この記録で対象路線を新たに完走したか（未完走→完走）。
  final bool justCompleted;

  /// 完走時に路線の総距離を超えて余った距離（km）。余りがなければ 0.0。
  final double overflowKm;

  /// 今回作成された走行記録の ID。余剰距離の引き継ぎ時に元ログを調整するため使う。
  final String logId;

  const RunRecordResult({
    required this.justCompleted,
    required this.overflowKm,
    required this.logId,
  });

  /// 引き継ぎ先をユーザーに選択してもらう最小の余剰距離（10m = 0.01km）。
  static const double minCarryOverKm = 0.01;

  bool get hasCarryOver => justCompleted && overflowKm >= minCarryOverKm;
}
