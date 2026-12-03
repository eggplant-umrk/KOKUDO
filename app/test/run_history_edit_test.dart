// ラン履歴の記録の編集(RunLogEdit と編集シート)のテスト。
import 'package:firebase_auth_mocks/firebase_auth_mocks.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kokudo/data/app_database.dart';
import 'package:kokudo/data/auth_repository.dart';
import 'package:kokudo/data/route_repository.dart';
import 'package:kokudo/models/run_draft.dart';
import 'package:kokudo/screens/run_history_screen.dart';
import 'package:kokudo/utils/calories.dart';
import 'package:kokudo/utils/run_log_edit.dart';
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

  group('RunLogEdit.formatDistanceForInput', () {
    test('小数2桁に丸め、末尾の不要な0を削る', () {
      expect(RunLogEdit.formatDistanceForInput(5.2468), '5.25');
      expect(RunLogEdit.formatDistanceForInput(5.2), '5.2');
      expect(RunLogEdit.formatDistanceForInput(5.0), '5');
      expect(RunLogEdit.formatDistanceForInput(0.004), '0');
    });
  });

  group('RunLogEdit.resolveDistanceKm', () {
    test('入力欄に出した値のまま保存したら、丸める前の元の距離を返す', () {
      // 以前は 5.25km で上書きされ、差の 0.0032km が進捗にも足されていた。
      expect(RunLogEdit.resolveDistanceKm(originalKm: 5.2468, input: '5.25'), 5.2468);
    });

    test('書き方だけ違う同じ値(5.250・全角・前後の空白)も、変えていないとみなす', () {
      for (final input in ['5.250', '５．２５', ' 5.25 ', '5,25']) {
        expect(RunLogEdit.resolveDistanceKm(originalKm: 5.2468, input: input), 5.2468, reason: '入力: "$input"');
      }
    });

    test('値を変えたら、入力された距離を返す', () {
      expect(RunLogEdit.resolveDistanceKm(originalKm: 5.2468, input: '5.24'), 5.24);
      expect(RunLogEdit.resolveDistanceKm(originalKm: 5.2468, input: '6'), 6);
    });

    test('元が 5.234km で入力欄に「5.23」と出ていて、そのまま保存したら 5.234km のまま', () {
      expect(RunLogEdit.formatDistanceForInput(5.234), '5.23');
      expect(RunLogEdit.resolveDistanceKm(originalKm: 5.234, input: '5.23'), 5.234);
    });

    test('元の距離が小数2桁ちょうどなら、そのまま', () {
      expect(RunLogEdit.resolveDistanceKm(originalKm: 3.5, input: '3.5'), 3.5);
    });

    test('読めない入力は null', () {
      expect(RunLogEdit.resolveDistanceKm(originalKm: 5.2468, input: '1,000'), isNull);
      expect(RunLogEdit.resolveDistanceKm(originalKm: 5.2468, input: ''), isNull);
    });
  });

  group('RunLogEdit.resolveCalories', () {
    test('距離を変えていなければ、元のカロリーを残す', () {
      expect(RunLogEdit.resolveCalories(originalKm: 5.2468, originalCalories: 330, newKm: 5.2468), 330);
    });

    test('距離を変えていなくても元のカロリーが無い古い記録は、元の距離から計算する', () {
      // 5.2468 × 62 = 325.3 → 325
      expect(RunLogEdit.resolveCalories(originalKm: 5.2468, originalCalories: null, newKm: 5.2468), 325);
    });

    test('距離を変えたら、新しい距離から計算し直す(1kmあたり62kcal、整数に丸める)', () {
      // 6 × 62 = 372
      expect(RunLogEdit.resolveCalories(originalKm: 5.2468, originalCalories: 330, newKm: 6), 372);
      // 3.33 × 62 = 206.46 → 206
      expect(RunLogEdit.resolveCalories(originalKm: 5.2468, originalCalories: 330, newKm: 3.33), 206);
    });
  });

  group('estimateCaloriesKcal (カロリーの式は1か所)', () {
    test('1kmあたり62kcalで、整数に丸める', () {
      expect(kcalPerKm, 62);
      expect(estimateCaloriesKcal(0), 0);
      expect(estimateCaloriesKcal(1), 62);
      expect(estimateCaloriesKcal(5.2468), 325);
    });

    test('計測の途中経過(RunDraft)と履歴の編集は、同じ関数で同じ値を出す', () {
      for (final km in [0.5, 3.33, 5.2468, 42.195]) {
        final draft = RunDraft(
          routeId: '1',
          distanceKm: km,
          durationSeconds: 0,
          startedAt: DateTime(2026),
          savedAt: DateTime(2026),
        );
        expect(draft.caloriesBurned, estimateCaloriesKcal(km));
        expect(
          RunLogEdit.resolveCalories(originalKm: 0, originalCalories: null, newKm: km),
          estimateCaloriesKcal(km).toDouble(),
        );
      }
    });
  });

  group('距離を変えたときの進捗と完走の判定', () {
    test('距離を減らして完走ラインを下回ったら、未完走に戻り、完走日も消える', () async {
      final repo = RouteRepository.instance;
      final route = (await repo.getRoute('174'))!; // 約0.19kmの短い国道
      await repo.recordRun(
        routeId: '174',
        distanceKm: route.totalDistanceKm,
        durationSeconds: 120,
        caloriesBurned: 12,
      );
      expect((await repo.getProgress('174'))?.isCompleted, isTrue);
      final log = (await repo.getRunLogs()).single;

      await repo.updateRunLog(
        oldLog: log,
        distanceKm: route.totalDistanceKm - 0.05,
        durationSeconds: log.durationSeconds,
        caloriesBurned: 9,
      );

      final progress = (await repo.getProgress('174'))!;
      expect(progress.isCompleted, isFalse);
      expect(progress.completedAt, isNull);
      expect(progress.currentDistanceKm, closeTo(route.totalDistanceKm - 0.05, 0.000001));
    });

    test('距離を増やして完走ラインに届いたら、完走になる(進捗は総距離で止まる)', () async {
      final repo = RouteRepository.instance;
      final route = (await repo.getRoute('174'))!;
      await repo.recordRun(routeId: '174', distanceKm: 0.1, durationSeconds: 60, caloriesBurned: 6);
      final log = (await repo.getRunLogs()).single;

      await repo.updateRunLog(
        oldLog: log,
        distanceKm: route.totalDistanceKm + 1,
        durationSeconds: log.durationSeconds,
        caloriesBurned: 70,
      );

      final progress = (await repo.getProgress('174'))!;
      expect(progress.isCompleted, isTrue);
      expect(progress.completedAt, isNotNull);
      expect(progress.currentDistanceKm, closeTo(route.totalDistanceKm, 0.000001));
    });
  });

  group('距離を変えたときの保存', () {
    test('計算し直したカロリーと新しい距離で保存され、進捗も差の分だけ動く', () async {
      final repo = RouteRepository.instance;
      await repo.recordRun(routeId: '1', distanceKm: 5.2468, durationSeconds: 1800, caloriesBurned: 325);
      final log = (await repo.getRunLogs()).single;

      final newKm = RunLogEdit.resolveDistanceKm(originalKm: log.distanceKm, input: '6')!;
      await repo.updateRunLog(
        oldLog: log,
        distanceKm: newKm,
        durationSeconds: log.durationSeconds,
        caloriesBurned: RunLogEdit.resolveCalories(
          originalKm: log.distanceKm,
          originalCalories: log.caloriesBurned,
          newKm: newKm,
        ),
      );

      final updated = (await repo.getRunLogs()).single;
      expect(updated.distanceKm, 6);
      expect(updated.caloriesBurned, 372);
      expect((await repo.getProgress('1'))?.currentDistanceKm, closeTo(6, 0.000001));
    });
  });

  group('編集シート(RunHistoryScreen)', () {
    testWidgets('何も変えずに保存したら、距離も進捗も書き換えない', (tester) async {
      final repo = RouteRepository.instance;
      await tester.runAsync(
        () => repo.recordRun(routeId: '1', distanceKm: 5.2468, durationSeconds: 1800, caloriesBurned: 325),
      );

      await tester.pumpWidget(const MaterialApp(home: RunHistoryScreen()));
      // 記録カードは、距離の欄にこのアイコンを出している(ラベルの文字は
      // 「距離 」と末尾に空白が付くので、文字ではなくアイコンで探す)。
      final distanceIcon = find.byIcon(Icons.straighten);
      await _pumpUntil(tester, () => distanceIcon.evaluate().isNotEmpty);
      await tester.pumpAndSettle();

      // テストの画面(800×600)では、カードがカレンダーの下の画面外にあるので、
      // スクロールして見える位置に出してからタップする。
      await tester.ensureVisible(distanceIcon.first);
      await tester.pumpAndSettle();
      await tester.tap(distanceIcon.first);
      await tester.pumpAndSettle();
      // 入力欄には丸めた値が出ている
      expect(find.text('5.25'), findsOneWidget);

      await tester.ensureVisible(find.text('保存する'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存する'));
      await tester.pumpAndSettle();

      expect(find.text('変更はありませんでした'), findsOneWidget);
      final log = (await tester.runAsync(repo.getRunLogs))!.single;
      expect(log.distanceKm, 5.2468);
      expect(log.caloriesBurned, 325);
      final progress = await tester.runAsync(() => repo.getProgress('1'));
      expect(progress?.currentDistanceKm, closeTo(5.2468, 0.000001));
    });
  });
}

/// DB の処理(実時間で進む)が終わるまで、実時間を進めながら待つ。
Future<void> _pumpUntil(WidgetTester tester, bool Function() done) async {
  await tester.pump();
  for (var i = 0; i < 120 && !done(); i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
    await tester.pump();
  }
  expect(done(), isTrue, reason: '待ち時間内に終わらなかった');
}
