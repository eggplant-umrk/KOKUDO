// 版5からの、端末の中での記録と進捗の扱い(docs/sync-redesign.md の 2-2〜2-4、5-1)。
//
// - 記録の追加・編集・削除・引き継ぎで、updated_at(UTC の ISO 8601)と
//   送信の印(pending_push)を付ける
// - 進捗は、記録から計算し直す(computeRouteProgress)
// - 移行時の調整の記録は、進捗には数えるが、今日・今月の距離と連続日数には
//   数えない(realRunsOnly)
import 'package:firebase_auth_mocks/firebase_auth_mocks.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:kokudo/data/app_database.dart';
import 'package:kokudo/data/auth_repository.dart';
import 'package:kokudo/data/route_repository.dart';
import 'package:kokudo/data/sync/sync_rules.dart';
import 'package:kokudo/models/run_log.dart';

Future<Map<String, Object?>> _logRow(String logId) async {
  final db = await AppDatabase.instance.database;
  return (await db.query('run_logs', where: 'log_id = ?', whereArgs: [logId])).single;
}

Future<Map<String, Object?>> _deletedRow(String logId) async {
  final db = await AppDatabase.instance.database;
  return (await db.query('deleted_run_logs', where: 'log_id = ?', whereArgs: [logId])).single;
}

/// 送信の印を外す(同期で送り終えた状態を作る)。
Future<void> _markAllPushed() async {
  final db = await AppDatabase.instance.database;
  await db.update('run_logs', {'pending_push': 0});
}

void _expectSyncTimestampAfter(Object? raw, DateTime before) {
  expect(raw, isA<String>());
  expect((raw! as String).endsWith('Z'), isTrue, reason: 'UTC の ISO 8601 で書く: $raw');
  expect(parseSyncTimestamp(raw as String).isBefore(before.toUtc()), isFalse);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    AppDatabase.databasePathOverrideForTesting = inMemoryDatabasePath;
  });

  setUp(() async {
    await AppDatabase.instance.resetForTesting();
    RouteRepository.instance.resetSeedCacheForTesting();
    AuthRepository.instance = AuthRepository.forTesting(
      auth: MockFirebaseAuth(
        signedIn: true,
        mockUser: MockUser(uid: 'test-uid', email: 'test@example.com'),
      ),
    );
  });

  group('updated_at と送信の印', () {
    test('記録を追加すると、updated_at(UTC)と送信の印が付く', () async {
      final repo = RouteRepository.instance;
      final before = DateTime.now();
      final result = await repo.recordRun(routeId: '1', distanceKm: 3, durationSeconds: 900, caloriesBurned: 186);

      final row = await _logRow(result.logId);
      _expectSyncTimestampAfter(row['updated_at'], before);
      expect(row['pending_push'], 1);
      expect(row['is_adjustment'], 0);
    });

    test('記録を編集すると、updated_at が新しくなり、送信の印が付く', () async {
      final repo = RouteRepository.instance;
      final result = await repo.recordRun(routeId: '1', distanceKm: 3, durationSeconds: 900, caloriesBurned: 186);
      await _markAllPushed();
      final oldUpdatedAt = (await _logRow(result.logId))['updated_at'] as String;
      final log = (await repo.getRunLogs()).single;

      await Future<void>.delayed(const Duration(milliseconds: 5));
      final before = DateTime.now();
      await repo.updateRunLog(oldLog: log, distanceKm: 4, durationSeconds: 1000, caloriesBurned: 248);

      final row = await _logRow(result.logId);
      _expectSyncTimestampAfter(row['updated_at'], before);
      expect(parseSyncTimestamp(row['updated_at'] as String).isAfter(parseSyncTimestamp(oldUpdatedAt)), isTrue);
      expect(row['pending_push'], 1);
      expect(row['distance_km'], 4);
    });

    test('記録を削除すると、削除の控えに消した時刻(UTC)と送信の印が付く', () async {
      final repo = RouteRepository.instance;
      await repo.recordRun(routeId: '1', distanceKm: 3, durationSeconds: 900, caloriesBurned: 186);
      final log = (await repo.getRunLogs()).single;

      final before = DateTime.now();
      await repo.deleteRunLog(log);

      final row = await _deletedRow(log.logId);
      _expectSyncTimestampAfter(row['deleted_at'], before);
      expect(row['pending_push'], 1);
    });

    test('引き継ぎで分けた元の記録にも、updated_at と送信の印が付く', () async {
      final repo = RouteRepository.instance;
      final route174 = (await repo.getRoute('174'))!;
      final first = await repo.recordRun(
        routeId: '174',
        distanceKm: route174.totalDistanceKm + 3,
        durationSeconds: 1000,
        caloriesBurned: 200,
      );
      await _markAllPushed();

      final before = DateTime.now();
      final carried = await repo.carryOverRemainingDistance(
        sourceLogId: first.logId,
        targetRouteId: '1',
        remainingKm: first.overflowKm,
      );

      final source = await _logRow(first.logId);
      _expectSyncTimestampAfter(source['updated_at'], before);
      expect(source['pending_push'], 1);
      final target = await _logRow(carried.logId);
      _expectSyncTimestampAfter(target['updated_at'], before);
      expect(target['pending_push'], 1);

      // 元の国道は、分けた後も完走のまま(記録の合計がちょうど総距離)。
      final progress174 = (await repo.getProgress('174'))!;
      expect(progress174.isCompleted, isTrue);
      expect(progress174.currentDistanceKm, closeTo(route174.totalDistanceKm, 1e-9));
      expect((await repo.getProgress('1'))!.currentDistanceKm, closeTo(3, 1e-9));
    });

    test('Firestore に送る形(toCloudMap)は、7項目に updated_at などを足したもの', () async {
      final repo = RouteRepository.instance;
      await repo.recordRun(routeId: '1', distanceKm: 3, durationSeconds: 900, caloriesBurned: 186);
      final log = (await repo.getRunLogs()).single;

      expect(log.updatedAt, isNotNull);
      final data = log.toCloudMap();
      expect(data.keys, unorderedEquals([
        'log_id', 'user_id', 'route_id', 'distance_km', 'duration_seconds', 'calories_burned', 'recorded_at',
        'updated_at', 'is_adjustment', 'adjustment_completed_at',
      ]));
      expect((data['updated_at']! as String).endsWith('Z'), isTrue);
      expect(data['is_adjustment'], isFalse);
    });
  });

  group('同期の取り込み(applyCloudRunLog)', () {
    test('端末に無い記録は、送信の印を付けずに取り込み、進捗も計算し直す', () async {
      final repo = RouteRepository.instance;
      await repo.ensureSeeded();
      final taken = await repo.applyCloudRunLog('test-uid', RunLog(
        logId: 'log_cloud',
        userId: 'test-uid',
        routeId: '1',
        distanceKm: 2,
        durationSeconds: 600,
        recordedAt: DateTime(2026, 9, 20),
      ).toCloudMap());

      expect(taken, isTrue);
      final row = await _logRow('log_cloud');
      expect(row['pending_push'], 0);
      expect(row['updated_at'], ''); // クラウドに updated_at が無い(古いアプリが書いた)
      // 進捗の行は、同期の最後(クラウドの設定を取り込んだ後)に作る。
      expect(await repo.getProgress('1'), isNull);
      await repo.recomputeAllProgressOf('test-uid');
      expect((await repo.getProgress('1'))!.currentDistanceKm, closeTo(2, 1e-9));
    });

    test('端末の方が新しければ取り込まない。クラウドの方が新しければ取り込む', () async {
      final repo = RouteRepository.instance;
      final result = await repo.recordRun(routeId: '1', distanceKm: 3, durationSeconds: 900, caloriesBurned: 186);
      final log = (await repo.getRunLogs()).single;

      // 古い(updated_at の無い)クラウドの記録では、端末の記録を上書きしない。
      final old = log.toMap();
      expect(await repo.applyCloudRunLog('test-uid', {...old, 'distance_km': 1.0}), isFalse);
      expect((await _logRow(result.logId))['distance_km'], 3);

      // 新しいクラウドの記録は取り込む。
      final newer = log.copyWith(distanceKm: 2.5, updatedAt: DateTime.now().add(const Duration(minutes: 1)));
      expect(await repo.applyCloudRunLog('test-uid', newer.toCloudMap()), isTrue);
      final row = await _logRow(result.logId);
      expect(row['distance_km'], 2.5);
      expect(row['pending_push'], 0);
      expect((await repo.getProgress('1'))!.currentDistanceKm, closeTo(2.5, 1e-9));
    });
  });

  group('進捗を記録から計算し直す', () {
    test('完走した国道の記録を減らしても、記録の合計が総距離以上なら完走のまま', () async {
      // CHANGELOG の既知の制限(#53): 完走した時点で総距離で止めた値から
      // 引いていたので、記録の合計が総距離以上でも未完走に戻っていた。
      final repo = RouteRepository.instance;
      final route = (await repo.getRoute('174'))!;
      final total = route.totalDistanceKm;
      await repo.recordRun(
        routeId: '174', distanceKm: total * 0.6, durationSeconds: 60, caloriesBurned: 10,
        recordedAt: DateTime(2026, 9, 20),
      );
      final second = await repo.recordRun(
        routeId: '174', distanceKm: total * 0.6, durationSeconds: 60, caloriesBurned: 10,
        recordedAt: DateTime(2026, 9, 21),
      );
      expect(second.justCompleted, isTrue);

      final log = (await repo.getRunLogs()).singleWhere((l) => l.logId == second.logId);
      await repo.updateRunLog(oldLog: log, distanceKm: total * 0.5, durationSeconds: 60, caloriesBurned: 10);

      final progress = (await repo.getProgress('174'))!;
      expect(progress.isCompleted, isTrue);
      expect(progress.currentDistanceKm, closeTo(total, 1e-9));
      expect(progress.completedAt, DateTime(2026, 9, 21));

      // さらに減らして総距離に届かなくなったら、未完走に戻る。
      final log2 = (await repo.getRunLogs()).singleWhere((l) => l.logId == second.logId);
      await repo.updateRunLog(oldLog: log2, distanceKm: total * 0.1, durationSeconds: 60, caloriesBurned: 10);
      final after = (await repo.getProgress('174'))!;
      expect(after.isCompleted, isFalse);
      expect(after.completedAt, isNull);
      expect(after.currentDistanceKm, closeTo(total * 0.7, 1e-9));
    });

    test('記録を消すと、進捗は残りの記録の合計になる', () async {
      final repo = RouteRepository.instance;
      await repo.recordRun(routeId: '1', distanceKm: 3, durationSeconds: 900, caloriesBurned: 186);
      await repo.recordRun(routeId: '1', distanceKm: 4, durationSeconds: 900, caloriesBurned: 248);
      final three = (await repo.getRunLogs()).singleWhere((l) => l.distanceKm == 3);

      await repo.deleteRunLog(three);

      expect((await repo.getProgress('1'))!.currentDistanceKm, closeTo(4, 1e-9));
    });

    test('記録を足すと、保存してあった進捗ではなく記録の合計になる', () async {
      // 進捗だけが記録の合計より大きい(版4までの同期の上書き合いの)状態。
      // 版5では記録から計算し直すので、記録の合計になる。移行の前の値は
      // 版5への移行で残した写し(progress_before_v5)から、次の PR の移行で
      // 調整の記録にする。
      final repo = RouteRepository.instance;
      await repo.recordRun(routeId: '1', distanceKm: 3, durationSeconds: 900, caloriesBurned: 186);
      final db = await AppDatabase.instance.database;
      await db.update('user_route_progress', {'current_distance_km': 50.0});

      await repo.recordRun(routeId: '1', distanceKm: 2, durationSeconds: 600, caloriesBurned: 124);

      expect((await repo.getProgress('1'))!.currentDistanceKm, closeTo(5, 1e-9));
    });

    test('目標の設定は、計算し直しても変わらない', () async {
      final repo = RouteRepository.instance;
      await repo.setActiveRoute('1');
      final target = DateTime(2027, 3, 31);
      await repo.updateGoal(routeId: '1', targetEndDate: target, runsPerWeekGoal: 4);

      await repo.recordRun(routeId: '1', distanceKm: 3, durationSeconds: 900, caloriesBurned: 186);

      final progress = (await repo.getProgress('1'))!;
      expect(progress.targetEndDate, target);
      expect(progress.runsPerWeekGoal, 4);
      expect(progress.currentDistanceKm, closeTo(3, 1e-9));
    });
  });

  group('移行時の調整の記録', () {
    Future<void> addAdjustment(RouteRepository repo, {required double km, required DateTime at}) {
      return repo.addRunLog(RunLog(
        logId: 'migration_adjust_test-uid_1',
        userId: 'test-uid',
        routeId: '1',
        distanceKm: km,
        durationSeconds: 0,
        caloriesBurned: 0,
        recordedAt: at,
        isAdjustment: true,
      ));
    }

    test('進捗の距離には数える', () async {
      final repo = RouteRepository.instance;
      await repo.ensureSeeded();
      await addAdjustment(repo, km: 10, at: DateTime(2026, 9, 1));

      await repo.recordRun(routeId: '1', distanceKm: 3, durationSeconds: 900, caloriesBurned: 186);

      expect((await repo.getProgress('1'))!.currentDistanceKm, closeTo(13, 1e-9));
    });

    test('今日・今月の距離と連続日数には数えない', () async {
      final repo = RouteRepository.instance;
      await repo.ensureSeeded();
      final now = DateTime.now();
      // 今日の調整の記録だけ → 今日も今月も 0km、連続日数 0。
      await addAdjustment(repo, km: 10, at: now);

      expect(await repo.todayTotalDistanceKm(), 0);
      expect(await repo.monthTotalDistanceKm(), 0);
      expect(await repo.currentStreakDays(), 0);

      // 走った記録を足すと、その分だけ数える。
      await repo.recordRun(routeId: '1', distanceKm: 3, durationSeconds: 900, caloriesBurned: 186);
      expect(await repo.todayTotalDistanceKm(), closeTo(3, 1e-9));
      expect(await repo.monthTotalDistanceKm(), closeTo(3, 1e-9));
      expect(await repo.currentStreakDays(), 1);
    });

    test('DB からも Firestore の形からも、調整の印を読める', () {
      final base = {
        'log_id': 'migration_adjust_u_1',
        'user_id': 'u',
        'route_id': '1',
        'distance_km': 1.5,
        'duration_seconds': 0,
        'calories_burned': 0,
        'recorded_at': '2026-09-01T00:00:00.000',
        'adjustment_completed_at': '2026-09-02T00:00:00.000Z',
      };
      expect(RunLog.fromMap({...base, 'is_adjustment': 1}).isAdjustment, isTrue);
      expect(RunLog.fromMap({...base, 'is_adjustment': true}).isAdjustment, isTrue);
      expect(RunLog.fromMap({...base, 'is_adjustment': 0}).isAdjustment, isFalse);
      expect(RunLog.fromMap(base).isAdjustment, isFalse);
      expect(
        RunLog.fromMap(base).adjustmentCompletedAt!.isAtSameMomentAs(DateTime.utc(2026, 9, 2)),
        isTrue,
      );
    });
  });
}
