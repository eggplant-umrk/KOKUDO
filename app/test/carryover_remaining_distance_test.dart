import 'package:firebase_auth_mocks/firebase_auth_mocks.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kokudo/data/app_database.dart';
import 'package:kokudo/data/auth_repository.dart';
import 'package:kokudo/data/route_repository.dart';
import 'package:kokudo/models/national_route.dart';
import 'package:kokudo/screens/change_route_screen.dart';
import 'package:kokudo/widgets/completion_celebration.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    AppDatabase.databasePathOverrideForTesting = inMemoryDatabasePath;
    AuthRepository.instance = AuthRepository.forTesting(auth: MockFirebaseAuth());
  });

  setUp(() async {
    await AppDatabase.instance.resetForTesting();
    RouteRepository.instance.resetSeedCacheForTesting();
  });

  group('完走時の余剰距離引き継ぎ (RouteRepository)', () {
    test('総距離を超えて完走すると overflowKm と hasCarryOver が返る', () async {
      final repo = RouteRepository.instance;
      // 国道174号（routeId: '174'）は約0.187kmの最短国道
      final route174 = await repo.getRoute('174');
      expect(route174, isNotNull);

      final result = await repo.recordRun(
        routeId: '174',
        distanceKm: route174!.totalDistanceKm + 2.5,
        durationSeconds: 1200,
        caloriesBurned: 160,
      );

      expect(result.justCompleted, isTrue);
      expect(result.hasCarryOver, isTrue);
      expect(result.overflowKm, closeTo(2.5, 0.0001));

      final progress174 = await repo.getProgress('174');
      expect(progress174?.isCompleted, isTrue);
      expect(progress174?.currentDistanceKm, closeTo(route174.totalDistanceKm, 0.0001));
    });

    test('余剰距離を別の国道に引き継ぐと元ログが分割され、二重計上なく進捗が加算される', () async {
      final repo = RouteRepository.instance;
      final route174 = (await repo.getRoute('174'))!;
      final route1 = (await repo.getRoute('1'))!; // 国道1号（長距離）

      final firstResult = await repo.recordRun(
        routeId: '174',
        distanceKm: route174.totalDistanceKm + 3.0,
        durationSeconds: 1000,
        caloriesBurned: 200,
      );

      final carryResult = await repo.carryOverRemainingDistance(
        sourceLogId: firstResult.logId,
        targetRouteId: route1.routeId,
        remainingKm: firstResult.overflowKm,
      );

      expect(carryResult.justCompleted, isFalse);
      expect(carryResult.hasCarryOver, isFalse);

      // 引き継ぎ先がアクティブになり、進捗に3.0kmが加算されている
      expect(await repo.getActiveRouteId(), route1.routeId);
      final progress1 = await repo.getProgress(route1.routeId);
      expect(progress1?.currentDistanceKm, closeTo(3.0, 0.0001));

      // ログは2本に分割され、合計距離・合計時間は元の走行と一致する（二重計上なし）
      final logs = await repo.getRunLogs();
      expect(logs.length, 2);
      final totalKm = logs.fold<double>(0, (sum, l) => sum + l.distanceKm);
      final totalSec = logs.fold<int>(0, (sum, l) => sum + l.durationSeconds);
      expect(totalKm, closeTo(route174.totalDistanceKm + 3.0, 0.0001));
      expect(totalSec, 1000);
    });

    test('引き継ぎ先の国道も余剰距離で完走した場合は連続完走として次の overflowKm が返る', () async {
      final repo = RouteRepository.instance;
      final route174 = (await repo.getRoute('174'))!;
      final route130 = (await repo.getRoute('130'))!; // 約0.5kmの短い国道

      final firstResult = await repo.recordRun(
        routeId: '174',
        distanceKm: route174.totalDistanceKm + route130.totalDistanceKm + 1.2,
        durationSeconds: 900,
        caloriesBurned: 120,
      );

      final secondResult = await repo.carryOverRemainingDistance(
        sourceLogId: firstResult.logId,
        targetRouteId: '130',
        remainingKm: firstResult.overflowKm,
      );

      expect(secondResult.justCompleted, isTrue);
      expect(secondResult.hasCarryOver, isTrue);
      expect(secondResult.overflowKm, closeTo(1.2, 0.0001));
    });

    test('余りが0.01km未満なら、完走しても引き継ぎ先は選ばせない(hasCarryOver が false)', () async {
      final repo = RouteRepository.instance;
      final route174 = (await repo.getRoute('174'))!;

      final result = await repo.recordRun(
        routeId: '174',
        distanceKm: route174.totalDistanceKm + 0.005,
        durationSeconds: 300,
        caloriesBurned: 20,
      );

      expect(result.justCompleted, isTrue);
      expect(result.overflowKm, closeTo(0.005, 0.0001));
      expect(result.hasCarryOver, isFalse);
    });

    test('元の記録が見つからない場合は例外を投げ、引き継ぎ先には何も書き込まない', () async {
      final repo = RouteRepository.instance;

      await expectLater(
        repo.carryOverRemainingDistance(
          sourceLogId: 'log_missing',
          targetRouteId: '1',
          remainingKm: 2.0,
        ),
        throwsStateError,
      );

      // 元の記録を減らさずに引き継ぎ先へ足す(二重計上する)ことはない。
      // トランザクションごと取り消されるので、挑戦路線の切り替えも残らない。
      expect(await repo.getRunLogs(), isEmpty);
      expect(await repo.getProgress('1'), isNull);
      expect(await repo.getActiveRouteId(), isNull);
    });
  });

  group('完走後のフロー (handleRouteCompletion)', () {
    testWidgets('引き継ぎ先の選択で「スキップ」を押すと、元の記録は分割されない', (tester) async {
      final repo = RouteRepository.instance;
      late NationalRoute route174;
      late RunRecordResult firstResult;
      await tester.runAsync(() async {
        route174 = (await repo.getRoute('174'))!;
        firstResult = await repo.recordRun(
          routeId: '174',
          distanceKm: route174.totalDistanceKm + 2.0,
          durationSeconds: 600,
          caloriesBurned: 120,
        );
      });

      var finished = false;
      await tester.pumpWidget(_completionLauncher(
        onPressed: (context) async {
          await handleRouteCompletion(
            context: context,
            completedRoute: route174,
            initialResult: firstResult,
            repository: repo,
          );
          finished = true;
        },
      ));

      await tester.tap(find.text('開始'));
      await tester.pumpAndSettle();
      // お祝いダイアログ → 「残りの距離を追加する国道を選ぶ」で選択画面へ
      await tester.tap(find.widgetWithText(TextButton, '残りの距離を追加する国道を選ぶ'));
      await _pumpUntilLoaded(tester);

      await tester.tap(find.text('スキップ'));
      await tester.pumpAndSettle();
      expect(finished, isTrue);

      final logs = (await tester.runAsync(repo.getRunLogs))!;
      expect(logs, hasLength(1));
      expect(logs.single.distanceKm, closeTo(route174.totalDistanceKm + 2.0, 0.0001));
      expect(logs.single.durationSeconds, 600);
    });

    testWidgets('引き継ぎに失敗したら SnackBar で知らせ、フローを抜けて呼び出し元へ戻る', (tester) async {
      final repo = RouteRepository.instance;
      late NationalRoute route174;
      await tester.runAsync(() async {
        route174 = (await repo.getRoute('174'))!;
      });
      // 元の記録が存在しない結果を渡し、carryOverRemainingDistance を失敗させる。
      const missingSource = RunRecordResult(justCompleted: true, overflowKm: 1.0, logId: 'log_missing');

      var finished = false;
      await tester.pumpWidget(_completionLauncher(
        onPressed: (context) async {
          await handleRouteCompletion(
            context: context,
            completedRoute: route174,
            initialResult: missingSource,
            repository: repo,
          );
          finished = true;
        },
      ));

      await tester.tap(find.text('開始'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, '残りの距離を追加する国道を選ぶ'));
      await _pumpUntilLoaded(tester);

      await tester.enterText(find.byType(TextField), '1号');
      await tester.pumpAndSettle();
      await tester.tap(find.text('国道1号').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('追加する'));

      // 引き継ぎ(DB 処理)が終わるまで、実時間を進めながら待つ。
      for (var i = 0; i < 80 && !finished; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump();
      }
      // 国道の選択画面が閉じるアニメーションの途中では、閉じかけの画面と元の画面の
      // 両方に同じ SnackBar が描かれる。切り替えが終わるまで待ってから数える。
      await tester.pumpAndSettle();

      expect(finished, isTrue);
      expect(find.text('残りの距離を追加できませんでした。走った記録は保存されています。'), findsOneWidget);
      expect(await tester.runAsync(repo.getRunLogs), isEmpty);
    });
  });

  group('ChangeRouteScreen carryOverKm モード', () {
    testWidgets('余剰距離引き継ぎモードで案内が表示され、国道選択でNationalRouteが返る', (tester) async {
      await tester.runAsync(() => RouteRepository.instance.ensureSeeded());
      NationalRoute? pickedRoute;

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () async {
                    pickedRoute = await Navigator.of(context).push<NationalRoute>(
                      MaterialPageRoute(
                        builder: (_) => const ChangeRouteScreen(carryOverKm: 2.35),
                      ),
                    );
                  },
                  child: const Text('開く'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('開く'));
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump();
        if (find.byType(CircularProgressIndicator).evaluate().isEmpty) break;
      }
      await tester.pumpAndSettle();

      expect(find.text('残りの距離を追加する国道を選ぶ'), findsOneWidget);
      expect(find.textContaining('2.35 km'), findsOneWidget);
      expect(find.text('スキップ'), findsOneWidget);

      // 検索欄で国道1号に絞り込んでタップ
      await tester.enterText(find.byType(TextField), '1号');
      await tester.pumpAndSettle();

      await tester.tap(find.text('国道1号').first);
      await tester.pumpAndSettle();

      // 確認ダイアログで「追加する」をタップ
      expect(find.text('国道1号に追加しますか?'), findsOneWidget);
      await tester.tap(find.text('追加する'));
      await tester.pumpAndSettle();

      expect(pickedRoute?.routeId, '1');
    });
  });
}

/// 「開始」ボタンを押すと [onPressed] を呼ぶだけの画面。
/// handleRouteCompletion に、Navigator と ScaffoldMessenger の下にある context を渡すため。
Widget _completionLauncher({required Future<void> Function(BuildContext context) onPressed}) {
  return MaterialApp(
    home: Scaffold(
      body: Builder(
        builder: (context) => Center(
          child: ElevatedButton(
            onPressed: () => onPressed(context),
            child: const Text('開始'),
          ),
        ),
      ),
    ),
  );
}

/// 国道の選択画面が DB から一覧を読み終えるまで、実時間を進めながら待つ。
Future<void> _pumpUntilLoaded(WidgetTester tester) async {
  await tester.pump();
  for (var i = 0; i < 40; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
    await tester.pump();
    if (find.byType(CircularProgressIndicator).evaluate().isEmpty) break;
  }
  await tester.pumpAndSettle();
}
