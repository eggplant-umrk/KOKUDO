// カタログ(同梱JSON)を端末内SQLiteへ流し込む処理の確認。
//
// ここが壊れると「路線が1件も無くて起動できない」か、あるいは
// 「完走したのに93%と表示される」といった形で出る。後者は例外も出ず、
// 総距離を実延長に差し替えたときにだけ起きるので、テストで押さえておく。
import 'package:firebase_auth_mocks/firebase_auth_mocks.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:kokudo/data/app_database.dart';
import 'package:kokudo/data/auth_repository.dart';
import 'package:kokudo/data/route_catalog.dart';
import 'package:kokudo/data/route_repository.dart';
import 'package:kokudo/models/national_route.dart';
import 'package:kokudo/models/run_log.dart';
import 'package:kokudo/models/user_route_progress.dart';

/// DBに記録されたカタログの版。RouteRepository側の定数と同じ値。
const String _versionSettingKey = 'route_catalog_version';

/// [routeId] の進捗を、指定した距離・完走状態で置き換える。
Future<void> _putProgress(
  RouteRepository repo,
  String routeId, {
  required double distanceKm,
  required bool completed,
}) async {
  final now = DateTime(2026, 9, 24);
  await repo.saveProgress(UserRouteProgress(
    userId: RouteRepository.currentUserId,
    routeId: routeId,
    currentDistanceKm: distanceKm,
    targetEndDate: now,
    isCompleted: completed,
    startedAt: now,
    completedAt: completed ? now : null,
    updatedAt: now,
  ));
}

/// 走行記録を1件、進捗を動かさずに足す。
Future<void> _addLog(RouteRepository repo, String logId, String routeId, double km, DateTime at) {
  return repo.addRunLog(RunLog(
    logId: logId,
    userId: RouteRepository.currentUserId,
    routeId: routeId,
    distanceKm: km,
    durationSeconds: 0,
    recordedAt: at,
  ));
}

/// 版の記録を消して、次の [RouteRepository.ensureSeeded] でマスターの
/// 入れ直しが走るようにする(JSONのversionを上げたのと同じ状況を作る)。
Future<void> _forceCatalogResync(RouteRepository repo) async {
  final db = await AppDatabase.instance.database;
  await db.delete('app_settings', where: 'key = ?', whereArgs: [_versionSettingKey]);
  repo.resetSeedCacheForTesting();
  await repo.ensureSeeded();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    // テストファイルごとに別プロセスで走るので、同じDBファイルを共有すると
    // "database is locked" になることがある。ファイルを使わないDBにする。
    AppDatabase.databasePathOverrideForTesting = inMemoryDatabasePath;
  });

  setUp(() async {
    await AppDatabase.instance.resetForTesting();
    RouteRepository.instance.resetSeedCacheForTesting();
    RouteCatalog.resetForTesting();

    // AuthRepository.instance は読む前に書く(本物のFirebaseAuthを触らない)。
    AuthRepository.instance = AuthRepository.forTesting(
      auth: MockFirebaseAuth(
        signedIn: true,
        mockUser: MockUser(uid: 'test-uid', email: 'test@example.com'),
      ),
    );
  });

  test('シードで459路線がDBに入り、カタログの版が記録される', () async {
    final repo = RouteRepository.instance;
    await repo.ensureSeeded();

    expect(await repo.getRoutes(), hasLength(459));

    final db = await AppDatabase.instance.database;
    final rows = await db.query(
      'app_settings',
      where: 'key = ?',
      whereArgs: [_versionSettingKey],
    );
    expect(rows.single['value'], '${await RouteCatalog.version()}');
  });

  // 版5からは、入れ直しのときに進捗を記録の合計から計算し直す
  // (docs/sync-redesign.md の 2-4)。保存してあった距離・完走は使わない。

  test('入れ直しのとき、記録の合計が総距離以上なら、総距離で止めて完走にする', () async {
    final repo = RouteRepository.instance;
    await repo.ensureSeeded();
    final NationalRoute route = (await repo.getRoutes()).firstWhere((r) => r.routeId == '1');

    // 保存してある進捗は、総距離とかけ離れた値で「未完走」にしておく。
    await _putProgress(repo, route.routeId, distanceKm: 1, completed: false);
    await _addLog(repo, 'log_catalog_1', route.routeId, route.totalDistanceKm + 5, DateTime(2026, 9, 20));
    await _forceCatalogResync(repo);

    final progress = await repo.getProgress(route.routeId);
    expect(progress, isNotNull);
    expect(progress!.currentDistanceKm, closeTo(route.totalDistanceKm, 0.001));
    expect(progress.isCompleted, isTrue);
    expect(progress.completedAt, DateTime(2026, 9, 20));
  });

  test('入れ直しのとき、記録の合計が総距離に届かなければ、未完走で記録の合計にする', () async {
    final repo = RouteRepository.instance;
    await repo.ensureSeeded();
    final route = (await repo.getRoutes()).firstWhere((r) => r.routeId == '1');

    // 保存してある進捗は「完走」でも、記録が足りなければ未完走になる
    // (路線データの総距離が延びたときと同じ)。
    await _putProgress(repo, route.routeId, distanceKm: route.totalDistanceKm, completed: true);
    await _addLog(repo, 'log_catalog_2', route.routeId, 12.3, DateTime(2026, 9, 20));
    await _forceCatalogResync(repo);

    final progress = await repo.getProgress(route.routeId);
    expect(progress!.currentDistanceKm, closeTo(12.3, 0.001));
    expect(progress.isCompleted, isFalse);
    expect(progress.completedAt, isNull);
  });

  test('入れ直しのとき、目標などの設定と updated_at は変えない', () async {
    final repo = RouteRepository.instance;
    await repo.ensureSeeded();
    final route = (await repo.getRoutes()).firstWhere((r) => r.routeId == '1');

    await _putProgress(repo, route.routeId, distanceKm: 99, completed: false);
    await _addLog(repo, 'log_catalog_3', route.routeId, 12.3, DateTime(2026, 9, 20));
    await _forceCatalogResync(repo);

    final progress = await repo.getProgress(route.routeId);
    expect(progress!.currentDistanceKm, closeTo(12.3, 0.001));
    expect(progress.targetEndDate, DateTime(2026, 9, 24));
    expect(progress.updatedAt, DateTime(2026, 9, 24));
  });
}
