// 同期の作り直し(docs/sync-redesign.md)の確認。2台の端末が1つのクラウドを
// 共有する場面を、端末ごとに別の DB ファイルと、偽物の Firestore
// (fake_cloud_firestore)で作る。
//
// - CHANGELOG の既知の制限の3つが直ったこと
//   1. 複数の端末で、進捗を上書きし合って距離が消える
//   2. 別の端末で消した記録が、クラウドに戻ってくる(編集が戻る)
//   3. 引き継ぎで分けた記録が、分ける前に戻る
// - 古いアプリ(updated_at なしの set、消した記録の書き戻し)との共存
// - 移行(5章): 調整の記録、移行の前の進捗の写し、デモのデータ
// - 同期の途中で記録が増えたら、もう一度同期する
// - アカウント削除で deletedRunLogs も消す
import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_auth_mocks/firebase_auth_mocks.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:kokudo/data/app_database.dart';
import 'package:kokudo/data/auth_repository.dart';
import 'package:kokudo/data/firestore_sync_repository.dart';
import 'package:kokudo/data/route_repository.dart';
import 'package:kokudo/data/sync/route_progress_calc.dart';

const String _uid = 'u1';

late Directory _dir;
late String _deviceA;
late String _deviceB;
late FakeFirebaseFirestore _cloud;

RouteRepository get _repo => RouteRepository.instance;

/// 使う端末を切り替える(DB を閉じて、別のファイルを開くようにする)。
Future<void> _useDevice(String path) async {
  await AppDatabase.instance.closeForTesting();
  AppDatabase.databasePathOverrideForTesting = path;
  _repo.resetSeedCacheForTesting();
}

/// 今の端末で同期し、例外が起きていないことを確かめる。
Future<void> _sync() async {
  await FirestoreSyncRepository.instance.syncNow();
  expect(FirestoreSyncRepository.instance.lastErrorForTesting, isNull);
}

Future<double> _km(String routeId) async => (await _repo.getProgress(routeId))?.currentDistanceKm ?? 0;

CollectionReference<Map<String, dynamic>> _cloudCollection(String name) =>
    _cloud.collection('users').doc(_uid).collection(name);

Future<Map<String, Map<String, dynamic>>> _cloudDocs(String name) async {
  final snapshot = await _cloudCollection(name).get();
  return {for (final doc in snapshot.docs) doc.id: doc.data()};
}

/// 古いアプリ(1.0.x)が書く形の記録(updated_at などが無い7項目)。
Map<String, Object?> _oldAppLog(String logId, String routeId, double km, {String recordedAt = '2026-09-10T07:00:00.000'}) => {
      'log_id': logId,
      'user_id': _uid,
      'route_id': routeId,
      'distance_km': km,
      'duration_seconds': 1800,
      'calories_burned': 300.0,
      'recorded_at': recordedAt,
    };

/// 古いアプリが書く形の進捗の文書。
Map<String, Object?> _oldAppProgress(String routeId, double km, {bool completed = false, String? completedAt}) => {
      'user_id': _uid,
      'route_id': routeId,
      'current_distance_km': km,
      'target_end_date': '2026-12-31T00:00:00.000',
      'runs_per_week_goal': 3,
      'is_completed': completed ? 1 : 0,
      'started_at': '2026-09-01T00:00:00.000',
      'completed_at': completedAt,
      'cleared_checkpoints': '[]',
      'updated_at': '2026-09-10T07:00:00.000',
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    _dir = await Directory.systemTemp.createTemp('kokudo_sync_');
    _deviceA = p.join(_dir.path, 'device_a.db');
    _deviceB = p.join(_dir.path, 'device_b.db');
    _cloud = FakeFirebaseFirestore();
    FirestoreSyncRepository.instance = FirestoreSyncRepository.forTesting(firestore: _cloud);
    AuthRepository.instance = AuthRepository.forTesting(
      auth: MockFirebaseAuth(signedIn: true, mockUser: MockUser(uid: _uid, email: 'u1@example.com')),
    );
    await _useDevice(_deviceA);
  });

  tearDown(() async {
    await AppDatabase.instance.closeForTesting();
    AppDatabase.databasePathOverrideForTesting = null;
    try {
      await _dir.delete(recursive: true);
    } catch (_) {}
  });

  group('既知の制限が直ったこと', () {
    test('1-1 2台で走っても、進捗を上書きし合わず、両方の距離が残る', () async {
      await _repo.recordRun(routeId: '1', distanceKm: 5, durationSeconds: 1800, caloriesBurned: 310);
      await _sync();

      // 端末B: まだ A の記録を持たないまま走る(以前は 0 + 3 = 3km で上書きしていた)。
      await _useDevice(_deviceB);
      await _repo.recordRun(routeId: '1', distanceKm: 3, durationSeconds: 1000, caloriesBurned: 186);
      await _sync();
      expect(await _km('1'), closeTo(8, 1e-9));

      await _useDevice(_deviceA);
      await _sync();
      expect(await _km('1'), closeTo(8, 1e-9));
      expect((await _cloudDocs('progress'))['1']!['current_distance_km'], closeTo(8, 1e-9));
      expect(await _cloudDocs('runLogs'), hasLength(2));
    });

    test('1-2 別の端末で消した記録は、もう片方が同期しても戻らない', () async {
      final run = await _repo.recordRun(routeId: '1', distanceKm: 5, durationSeconds: 1800, caloriesBurned: 310);
      await _sync();
      await _useDevice(_deviceB);
      await _sync();
      expect(await _km('1'), closeTo(5, 1e-9));

      // A で消す。
      await _useDevice(_deviceA);
      final log = (await _repo.getRunLogs()).single;
      await _repo.deleteRunLog(log);
      await _sync();

      // B はまだ記録を持っている。以前は B の push で記録がクラウドに戻っていた。
      await _useDevice(_deviceB);
      await _sync();
      expect(await _repo.getRunLogs(), isEmpty);
      expect(await _km('1'), 0);

      await _useDevice(_deviceA);
      await _sync();
      expect(await _repo.getRunLogs(), isEmpty);
      expect(await _km('1'), 0);
      expect(await _cloudDocs('runLogs'), isEmpty);
      final tombstone = (await _cloudDocs('deletedRunLogs'))[run.logId]!;
      expect(tombstone.keys, unorderedEquals(['log_id', 'user_id', 'deleted_at']));
      expect((tombstone['deleted_at'] as String).endsWith('Z'), isTrue);
      // 端末の控えは片付けない。
      expect((await _repo.syncTombstonesOf(_uid)).map((t) => t.logId), [run.logId]);
    });

    test('1-2 別の端末での編集は、古い記録を持つ端末の同期で戻らない', () async {
      await _repo.recordRun(routeId: '1', distanceKm: 5, durationSeconds: 1800, caloriesBurned: 310);
      await _sync();
      await _useDevice(_deviceB);
      await _sync();

      await _useDevice(_deviceA);
      final log = (await _repo.getRunLogs()).single;
      await _repo.updateRunLog(oldLog: log, distanceKm: 7, durationSeconds: 2400, caloriesBurned: 434);
      await _sync();

      await _useDevice(_deviceB);
      await _sync();
      expect((await _repo.getRunLogs()).single.distanceKm, 7);
      expect(await _km('1'), closeTo(7, 1e-9));

      await _useDevice(_deviceA);
      await _sync();
      expect((await _repo.getRunLogs()).single.distanceKm, 7);
      expect((await _cloudDocs('runLogs')).values.single['distance_km'], 7);
    });

    test('1-3 引き継ぎで分けた記録は、分ける前の記録に戻らず、距離も二重にならない', () async {
      final route174 = (await _repo.getRoute('174'))!;
      final total = route174.totalDistanceKm;
      final first = await _repo.recordRun(
        routeId: '174', distanceKm: total + 3, durationSeconds: 1000, caloriesBurned: 200,
      );
      await _sync(); // クラウドには分ける前の記録
      await _useDevice(_deviceB);
      await _sync(); // B も分ける前の記録を持つ

      await _useDevice(_deviceA);
      await _repo.carryOverRemainingDistance(
        sourceLogId: first.logId, targetRouteId: '1', remainingKm: first.overflowKm,
      );
      await _sync();

      // B: 分ける前の記録(古い)を持っていても、分けた記録(新しい)に揃う。
      await _useDevice(_deviceB);
      await _sync();
      final logsB = await _repo.getRunLogs();
      expect(logsB, hasLength(2));
      expect(logsB.singleWhere((l) => l.logId == first.logId).distanceKm, closeTo(total, 1e-9));
      expect((await _repo.getProgress('174'))!.isCompleted, isTrue);
      expect(await _km('1'), closeTo(3, 1e-9));

      await _useDevice(_deviceA);
      await _sync();
      expect((await _repo.getRunLogs()).singleWhere((l) => l.logId == first.logId).distanceKm, closeTo(total, 1e-9));
      expect(await _km('1'), closeTo(3, 1e-9));
      final cloudKm = (await _cloudDocs('runLogs')).values.fold<double>(0, (s, d) => s + (d['distance_km'] as num));
      expect(cloudKm, closeTo(total + 3, 1e-9));
    });
  });

  group('古いアプリ(1.0.x)との共存', () {
    test('古いアプリが消した記録を書き戻しても、消えたまま(クラウドからも消し直す)', () async {
      final run = await _repo.recordRun(routeId: '1', distanceKm: 5, durationSeconds: 1800, caloriesBurned: 310);
      await _sync();
      await _repo.deleteRunLog((await _repo.getRunLogs()).single);
      await _sync();

      // 古いアプリが、まだ持っていた記録を全件 set で書き戻した。
      await _cloudCollection('runLogs').doc(run.logId).set(_oldAppLog(run.logId, '1', 5));
      await _sync();

      expect(await _repo.getRunLogs(), isEmpty);
      expect(await _km('1'), 0);
      expect(await _cloudDocs('runLogs'), isEmpty);

      // 別の端末でも取り込まれない。
      await _cloudCollection('runLogs').doc(run.logId).set(_oldAppLog(run.logId, '1', 5));
      await _useDevice(_deviceB);
      await _sync();
      expect(await _repo.getRunLogs(), isEmpty);
    });

    test('古いアプリが updated_at なしで上書きしても、新しいアプリの記録が勝ち、書き戻す', () async {
      final run = await _repo.recordRun(routeId: '1', distanceKm: 5, durationSeconds: 1800, caloriesBurned: 310);
      await _sync();

      await _cloudCollection('runLogs').doc(run.logId).set(_oldAppLog(run.logId, '1', 1));
      await _sync();

      expect((await _repo.getRunLogs()).single.distanceKm, 5);
      final cloudLog = (await _cloudDocs('runLogs'))[run.logId]!;
      expect(cloudLog['distance_km'], 5);
      expect((cloudLog['updated_at'] as String).endsWith('Z'), isTrue);
    });

    test('古いアプリが書いた新しい記録(updated_at なし)は取り込む', () async {
      await _cloudCollection('runLogs').doc('log_old').set(_oldAppLog('log_old', '1', 4));
      await _sync();

      final log = (await _repo.getRunLogs()).single;
      expect(log.logId, 'log_old');
      expect(log.updatedAt, isNull);
      expect(await _km('1'), closeTo(4, 1e-9));
    });

    test('進捗の文書には、記録から計算した距離を書く(古いアプリが読む)', () async {
      await _cloudCollection('progress').doc('1').set(_oldAppProgress('1', 3));
      await _cloudCollection('runLogs').doc('log_old').set(_oldAppLog('log_old', '1', 3));
      await _sync();
      await _repo.recordRun(routeId: '1', distanceKm: 2, durationSeconds: 600, caloriesBurned: 124);
      await _sync();

      final doc = (await _cloudDocs('progress'))['1']!;
      expect(doc['current_distance_km'], closeTo(5, 1e-9));
      // 設定はクラウドのものを取り込んでいる。
      expect(doc['runs_per_week_goal'], 3);
      expect((await _repo.getProgress('1'))!.runsPerWeekGoal, 3);
    });
  });

  group('移行(5章)', () {
    test('これまでの進捗(クラウド)が記録の合計より大きければ、差の分の調整の記録を1件だけ作る', () async {
      await _cloudCollection('progress').doc('1').set(_oldAppProgress('1', 20));
      await _cloudCollection('runLogs').doc('log_old').set(_oldAppLog('log_old', '1', 5));

      await _sync();
      final adjustmentId = migrationAdjustmentLogId(uid: _uid, routeId: '1');
      final adjustment = (await _repo.getRunLogs()).singleWhere((l) => l.isAdjustment);
      expect(adjustment.logId, adjustmentId);
      expect(adjustment.distanceKm, closeTo(15, 1e-9));
      expect(adjustment.durationSeconds, 0);
      expect(adjustment.recordedAt.isBefore(DateTime.parse('2026-09-10T07:00:00.000')), isTrue);
      expect(await _km('1'), closeTo(20, 1e-9));
      // 今日・今月の距離には数えない。
      expect(await _repo.todayTotalDistanceKm(), 0);

      final cloudAdjustment = (await _cloudDocs('runLogs'))[adjustmentId]!;
      expect(cloudAdjustment['is_adjustment'], isTrue);
      expect(cloudAdjustment['distance_km'], closeTo(15, 1e-9));

      // 二回目の同期・別の端末の移行でも、増えない。
      await _sync();
      await _useDevice(_deviceB);
      await _sync();
      expect((await _repo.getRunLogs()).where((l) => l.isAdjustment), hasLength(1));
      expect(await _km('1'), closeTo(20, 1e-9));
      expect((await _cloudDocs('runLogs')).keys.where((id) => id.startsWith('migration_adjust_')), [adjustmentId]);
    });

    test('端末の移行の前の進捗の写しが、クラウドより大きければ、そちらを使う', () async {
      await _repo.ensureSeeded();
      final db = await AppDatabase.instance.database;
      await db.insert('app_settings', {
        'key': AppDatabase.progressBeforeV5SettingKey,
        'value': jsonEncode([
          {'user_id': _uid, 'route_id': '1', 'current_distance_km': 30.0, 'is_completed': 0, 'completed_at': null},
        ]),
      });
      await _cloudCollection('progress').doc('1').set(_oldAppProgress('1', 20));
      await _cloudCollection('runLogs').doc('log_old').set(_oldAppLog('log_old', '1', 5));

      await _sync();

      expect((await _repo.getRunLogs()).singleWhere((l) => l.isAdjustment).distanceKm, closeTo(25, 1e-9));
      expect(await _km('1'), closeTo(30, 1e-9));
    });

    test('移行の前から完走していた国道は、完走日がそのまま残る', () async {
      // 古いアプリは、完走した国道の進捗を総距離で止めて保存していた。
      final total = (await _repo.getRoute('174'))!.totalDistanceKm;
      await _cloudCollection('progress').doc('174').set(
        _oldAppProgress('174', total, completed: true, completedAt: '2026-09-05T08:00:00.000'),
      );

      await _sync();

      final progress = (await _repo.getProgress('174'))!;
      expect(progress.isCompleted, isTrue);
      expect(progress.completedAt!.isAtSameMomentAs(DateTime.parse('2026-09-05T08:00:00.000')), isTrue);
    });

    test('デモのデータの、記録の裏付けのない距離は、調整の記録にしない', () async {
      await _cloudCollection('progress').doc('1').set(_oldAppProgress('1', 42.5));
      await _cloudCollection('progress').doc('174').set(_oldAppProgress('174', 0.187));
      await _cloudCollection('progress').doc('130').set(_oldAppProgress('130', 0.5));
      for (final (id, route, km) in [
        ('log_001', '1', 5.24),
        ('log_002', '1', 8.1),
        ('log_003', '134', 6.3),
        ('log_004', '1', 7.4),
      ]) {
        await _cloudCollection('runLogs').doc(id).set(_oldAppLog(id, route, km));
      }

      await _sync();

      expect((await _repo.getRunLogs()).where((l) => l.isAdjustment), isEmpty);
      expect(await _km('1'), closeTo(20.74, 1e-9));
    });

    test('消した調整の記録は、次の同期で作り直さない', () async {
      await _cloudCollection('progress').doc('1').set(_oldAppProgress('1', 20));
      await _sync();
      final adjustment = (await _repo.getRunLogs()).singleWhere((l) => l.isAdjustment);

      await _repo.deleteRunLog(adjustment);
      await _sync();
      await _useDevice(_deviceB);
      await _sync();

      expect(await _repo.getRunLogs(), isEmpty);
      expect(await _km('1'), 0);
    });
  });

  test('同期の途中で記録が増えたら、終わったあとにもう一度同期して送る', () async {
    await _repo.ensureSeeded();
    final first = FirestoreSyncRepository.instance.syncNow();
    final run = await _repo.recordRun(routeId: '1', distanceKm: 2, durationSeconds: 600, caloriesBurned: 124);
    final second = FirestoreSyncRepository.instance.syncNow();
    await Future.wait([first, second]);

    expect(FirestoreSyncRepository.instance.lastErrorForTesting, isNull);
    expect((await _cloudDocs('runLogs')).keys, contains(run.logId));
    expect(await _repo.pendingRunLogDeletions(), isEmpty);
  });

  test('アカウント削除で、deletedRunLogs もクラウドから消す', () async {
    await _repo.recordRun(routeId: '1', distanceKm: 2, durationSeconds: 600, caloriesBurned: 124);
    await _repo.recordRun(routeId: '1', distanceKm: 3, durationSeconds: 600, caloriesBurned: 186);
    await _repo.deleteRunLog((await _repo.getRunLogs()).first);
    await _sync();
    expect(await _cloudDocs('deletedRunLogs'), hasLength(1));

    await FirestoreSyncRepository.instance.deleteCloudData(_uid);

    expect(await _cloudDocs('runLogs'), isEmpty);
    expect(await _cloudDocs('progress'), isEmpty);
    expect(await _cloudDocs('deletedRunLogs'), isEmpty);
  });
}
