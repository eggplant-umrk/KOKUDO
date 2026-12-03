// 保存に失敗したときに、黙って終わらせずに知らせることのテスト。
//
// - ホームの手入力の追加(recordRun)
// - ラン履歴の編集(updateRunLog)
// - ラン履歴の削除(deleteRunLog)
//
// 保存の失敗は、P5 のテストと同じく、途中でデータベースを開けなくして起こす。
// 失敗したときは同期(syncNow)を呼ばない前提なので、Firebase が初期化されて
// いないテストの環境でも、ここまでの流れは動く(呼んでしまうと例外で落ちる)。
import 'dart:io';

import 'package:firebase_auth_mocks/firebase_auth_mocks.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kokudo/data/app_database.dart';
import 'package:kokudo/data/auth_repository.dart';
import 'package:kokudo/data/route_repository.dart';
import 'package:kokudo/screens/home_screen.dart';
import 'package:kokudo/screens/run_history_screen.dart';
import 'package:kokudo/widgets/save_failed_snack_bar.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    AuthRepository.instance = AuthRepository.forTesting(auth: MockFirebaseAuth());
  });

  setUp(() async {
    AppDatabase.databasePathOverrideForTesting = inMemoryDatabasePath;
    await AppDatabase.instance.resetForTesting();
    RouteRepository.instance.resetSeedCacheForTesting();
  });

  tearDown(() async {
    // 失敗させるために向け直した保存先を、片付ける前に必ず元に戻す。
    AppDatabase.databasePathOverrideForTesting = inMemoryDatabasePath;
    await AppDatabase.instance.resetForTesting();
    RouteRepository.instance.resetSeedCacheForTesting();
  });

  testWidgets('ホームの手入力の追加が失敗したら知らせ、もう一度追加の画面を開ける', (tester) async {
    await tester.runAsync(() => RouteRepository.instance.setActiveRoute('1'));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: HomeScreen(onStartRunning: () {})),
    ));
    final addButton = find.text('走行距離を手動で追加');
    await _pumpUntil(tester, () => addButton.evaluate().isNotEmpty);
    await tester.pumpAndSettle();

    await _tapVisible(tester, addButton);
    await tester.enterText(find.byType(TextFormField).first, '3');
    await tester.pumpAndSettle();

    // 入力を終えてから、保存できない状態にする。
    await tester.runAsync(_makeDatabaseUnopenable);
    await _tapVisible(tester, find.text('追加する'));
    await _pumpUntil(
      tester,
      () => find.text('3.00km を追加できませんでした。もう一度お試しください。').evaluate().isNotEmpty,
    );

    expect(find.text('もう一度'), findsOneWidget);
    expect(find.text('3.00km を追加しました'), findsNothing);

    // 画面は押せるまま(もう一度追加の画面を開ける)。画面下の失敗の知らせが
    // ボタンに重なっているので、閉じてから押す。
    await _closeSnackBar(tester);
    await _tapVisible(tester, addButton);
    expect(find.text('走行距離を追加'), findsOneWidget);
  });

  group('同じ記録への二重の操作 (RouteRepository)', () {
    test('同じ記録を二回消しても、進捗は一回分しか減らない', () async {
      final repo = RouteRepository.instance;
      await repo.recordRun(routeId: '1', distanceKm: 5, durationSeconds: 1800, caloriesBurned: 310);
      await repo.recordRun(routeId: '1', distanceKm: 3, durationSeconds: 1000, caloriesBurned: 186);
      final target = (await repo.getRunLogs()).firstWhere((l) => l.distanceKm == 5);

      await repo.deleteRunLog(target);
      await repo.deleteRunLog(target);

      expect((await repo.getProgress('1'))?.currentDistanceKm, closeTo(3, 0.000001));
      expect(await repo.getRunLogs(), hasLength(1));
      // 削除の控えは1件のまま残る(クラウドの同じ記録が pull で戻らないように)
      expect(await repo.pendingRunLogDeletions(), [target.logId]);
    });

    test('もう消えている記録を更新しても、進捗は動かない', () async {
      final repo = RouteRepository.instance;
      await repo.recordRun(routeId: '1', distanceKm: 5, durationSeconds: 1800, caloriesBurned: 310);
      await repo.recordRun(routeId: '1', distanceKm: 3, durationSeconds: 1000, caloriesBurned: 186);
      final target = (await repo.getRunLogs()).firstWhere((l) => l.distanceKm == 5);
      await repo.deleteRunLog(target);

      await repo.updateRunLog(oldLog: target, distanceKm: 8, durationSeconds: 1800, caloriesBurned: 496);

      expect((await repo.getProgress('1'))?.currentDistanceKm, closeTo(3, 0.000001));
      expect(await repo.getRunLogs(), hasLength(1));
    });
  });

  group('SaveFailedSnackBar', () {
    testWidgets('「もう一度」は1回しか反応しない', (tester) async {
      final snackBar = SaveFailedSnackBar();
      var retried = 0;
      await tester.pumpWidget(_launcher((context) {
        snackBar.show(ScaffoldMessenger.of(context), '保存できませんでした。', onRetry: () => retried++);
      }));
      await tester.tap(find.text('開始'));
      await tester.pumpAndSettle();

      expect(find.text('保存できませんでした。'), findsOneWidget);
      await tester.tap(find.text('もう一度'));
      await tester.pump();
      // 押した時点で閉じ始め、2回目の押下は届かない
      await tester.tap(find.text('もう一度'), warnIfMissed: false);
      await tester.pumpAndSettle();

      expect(retried, 1);
      expect(find.text('保存できませんでした。'), findsNothing);
    });

    testWidgets('dismiss で、出したままの知らせを閉じる(画面を閉じるときに呼ぶ)', (tester) async {
      final snackBar = SaveFailedSnackBar();
      await tester.pumpWidget(_launcher((context) {
        snackBar.show(ScaffoldMessenger.of(context), '保存できませんでした。', onRetry: () {});
      }));
      await tester.tap(find.text('開始'));
      await tester.pumpAndSettle();
      expect(find.text('もう一度'), findsOneWidget);

      snackBar.dismiss();
      await tester.pumpAndSettle();

      expect(find.text('もう一度'), findsNothing);
    });

    testWidgets('閉じたあとの dismiss は、ほかの知らせを閉じない', (tester) async {
      final snackBar = SaveFailedSnackBar();
      late ScaffoldMessengerState messenger;
      await tester.pumpWidget(_launcher((context) {
        messenger = ScaffoldMessenger.of(context);
        snackBar.show(messenger, '保存できませんでした。', onRetry: () {});
      }));
      await tester.tap(find.text('開始'));
      await tester.pumpAndSettle();
      // 失敗の知らせが閉じたあとで、別の知らせが出ている
      messenger.removeCurrentSnackBar();
      await tester.pumpAndSettle();
      messenger.showSnackBar(const SnackBar(content: Text('別の知らせ')));
      await tester.pumpAndSettle();

      snackBar.dismiss();
      await tester.pumpAndSettle();

      expect(find.text('別の知らせ'), findsOneWidget);
    });
  });

  group('ラン履歴', () {
    Future<void> openHistoryWithOneLog(WidgetTester tester) async {
      await tester.runAsync(() => RouteRepository.instance.recordRun(
            routeId: '1',
            distanceKm: 5,
            durationSeconds: 1800,
            caloriesBurned: 310,
          ));
      await tester.pumpWidget(const MaterialApp(home: RunHistoryScreen()));
      await _pumpUntil(tester, () => find.byIcon(Icons.straighten).evaluate().isNotEmpty);
      await tester.pumpAndSettle();
    }

    testWidgets('編集の保存が失敗したら知らせ、記録をもう一度開ける', (tester) async {
      await openHistoryWithOneLog(tester);

      await _tapVisible(tester, find.byIcon(Icons.straighten).first);
      await tester.enterText(find.byType(TextFormField).first, '6');
      await tester.pumpAndSettle();

      await tester.runAsync(_makeDatabaseUnopenable);
      await _tapVisible(tester, find.text('保存する'));
      await _pumpUntil(
        tester,
        () => find.text('記録を更新できませんでした。もう一度お試しください。').evaluate().isNotEmpty,
      );

      expect(find.text('記録を更新しました'), findsNothing);
      expect(find.text('もう一度'), findsOneWidget);

      // 保存中の印が戻り、記録をタップすると編集シートがまた開く。
      // 画面下の失敗の知らせが記録に重なっているので、閉じてから押す。
      await _closeSnackBar(tester);
      await _tapVisible(tester, find.byIcon(Icons.straighten).first);
      expect(find.text('保存する'), findsOneWidget);
    });

    testWidgets('削除が失敗したら知らせ、記録は一覧に残る', (tester) async {
      await openHistoryWithOneLog(tester);

      await _tapVisible(tester, find.byIcon(Icons.straighten).first);
      await tester.runAsync(_makeDatabaseUnopenable);
      await _tapVisible(tester, find.text('この記録を削除する'));
      await tester.tap(find.text('削除する'));
      await _pumpUntil(
        tester,
        () => find.text('記録を削除できませんでした。もう一度お試しください。').evaluate().isNotEmpty,
      );

      expect(find.text('記録を削除しました'), findsNothing);
      // 一覧は読み直していないので、記録は表示されたまま
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.straighten), findsOneWidget);
    });
  });
}

/// 「開始」ボタンを押すと [onPressed] を呼ぶだけの画面。
Widget _launcher(void Function(BuildContext context) onPressed) {
  return MaterialApp(
    home: Scaffold(
      body: Builder(
        builder: (context) => Center(
          child: ElevatedButton(onPressed: () => onPressed(context), child: const Text('開始')),
        ),
      ),
    ),
  );
}

/// データベースを開けない状態にする(今の接続を閉じ、保存先をディレクトリに向ける)。
Future<void> _makeDatabaseUnopenable() async {
  await AppDatabase.instance.resetForTesting();
  AppDatabase.databasePathOverrideForTesting = Directory.systemTemp.path;
}

/// 出ている SnackBar を閉じる(下にあるボタンなどを押せるようにする)。
Future<void> _closeSnackBar(WidgetTester tester) async {
  ScaffoldMessenger.of(tester.element(find.byType(Scaffold).first)).removeCurrentSnackBar();
  await tester.pumpAndSettle();
}

/// 画面外にあるかもしれないので、見える位置まで出してからタップする。
Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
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
