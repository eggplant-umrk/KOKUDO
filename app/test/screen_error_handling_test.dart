// 画面が失敗したときの表示のテスト。
//
// - 読み込みに失敗したら、読み込み中の表示のまま止まらず「もう一度読み込む」が出る
// - 路線の切り替えの保存に失敗しても、一覧が押せなくならない
// - 週の回数の入力が丸められても、カーソルが先頭に飛ばない
import 'dart:io';

import 'package:firebase_auth_mocks/firebase_auth_mocks.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kokudo/data/app_database.dart';
import 'package:kokudo/data/auth_repository.dart';
import 'package:kokudo/data/route_repository.dart';
import 'package:kokudo/models/national_route.dart';
import 'package:kokudo/screens/change_route_screen.dart';
import 'package:kokudo/widgets/goal_speech_bubble.dart';
import 'package:kokudo/widgets/load_error_view.dart';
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

  group('LoadErrorView', () {
    testWidgets('理由と「もう一度読み込む」を出し、押すと onRetry を呼ぶ', (tester) async {
      var retried = 0;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: LoadErrorView(message: '読み込めませんでした。', onRetry: () => retried++)),
      ));

      expect(find.text('読み込めませんでした。'), findsOneWidget);
      await tester.tap(find.text('もう一度読み込む'));
      expect(retried, 1);
    });
  });

  group('ChangeRouteScreen の失敗時', () {
    testWidgets('一覧の読み込みに失敗したら「もう一度読み込む」を出し、押すと読み込み直す', (tester) async {
      // データベースを開けない状態にしてから画面を開く。
      await tester.runAsync(_makeDatabaseUnopenable);
      await tester.pumpWidget(const MaterialApp(home: ChangeRouteScreen()));
      await _pumpUntil(tester, () => find.byType(LoadErrorView).evaluate().isNotEmpty);

      expect(find.text('国道の一覧を読み込めませんでした。'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);

      // 開けるように戻してから「もう一度読み込む」
      AppDatabase.databasePathOverrideForTesting = inMemoryDatabasePath;
      RouteRepository.instance.resetSeedCacheForTesting();
      await tester.tap(find.text('もう一度読み込む'));
      await _pumpUntil(tester, () => find.byType(TextField).evaluate().isNotEmpty);

      expect(find.byType(LoadErrorView), findsNothing);
    });

    testWidgets('切り替えの保存に失敗したら知らせ、一覧はまた押せるようになる', (tester) async {
      await tester.runAsync(() => RouteRepository.instance.setActiveRoute('2'));
      await tester.pumpWidget(const MaterialApp(home: ChangeRouteScreen()));
      await _pumpUntil(tester, () => find.byType(TextField).evaluate().isNotEmpty);
      await tester.pumpAndSettle();

      // 一覧を読み終えたあとで、データベースを開けない状態にする。
      await tester.runAsync(_makeDatabaseUnopenable);

      await tester.enterText(find.byType(TextField), '1号');
      await tester.pumpAndSettle();
      await tester.tap(find.text('国道1号').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('切り替える'));
      await _pumpUntil(
        tester,
        () => find.text('切り替えを保存できませんでした。もう一度お試しください。').evaluate().isNotEmpty,
      );

      // 以前は _switching が true のまま残り、どの行も押せなくなっていた。
      await tester.pumpAndSettle();
      await tester.tap(find.text('国道1号').first);
      await tester.pumpAndSettle();
      expect(find.text('国道1号に切り替えますか?'), findsOneWidget);
    });
  });

  group('GoalSpeechBubble の週の回数', () {
    testWidgets('「9」と入れて7に丸められても、カーソルは末尾にある', (tester) async {
      int? goal;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => SingleChildScrollView(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: GoalSpeechBubble(
                  route: _route,
                  currentDistanceKm: 10,
                  targetEndDate: DateTime.now().add(const Duration(days: 30)),
                  runsPerWeekGoal: goal,
                  onChangeTargetEndDate: (_) {},
                  onChangeRunsPerWeekGoal: (value) => setState(() => goal = value),
                ),
              ),
            ),
          ),
        ),
      ));

      // 編集を開く
      await tester.tap(find.byIcon(Icons.edit));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '9');
      await tester.pump();

      expect(goal, 7);
      final value = tester.widget<TextField>(find.byType(TextField)).controller!.value;
      expect(value.text, '7');
      expect(value.selection, const TextSelection.collapsed(offset: 1));
    });
  });
}

const NationalRoute _route = NationalRoute(
  routeId: 'test',
  routeNumber: 999,
  name: '国道999号',
  startPoint: RoutePoint(lat: 35.0, lng: 139.0, label: '起点'),
  endPoint: RoutePoint(lat: 35.1, lng: 139.1, label: '終点'),
  totalDistanceKm: 100,
  geojsonPath: 'assets/geo/test.geojson',
  region: RegionKey.kanto,
  difficulty: RouteDifficulty.beginner,
  recommendReason: 'テスト用',
);

/// データベースを開けない状態にする(今の接続を閉じ、保存先をディレクトリに向ける)。
/// ディレクトリは SQLite のファイルとして開けないので、次に開こうとすると失敗する。
Future<void> _makeDatabaseUnopenable() async {
  await AppDatabase.instance.resetForTesting();
  AppDatabase.databasePathOverrideForTesting = Directory.systemTemp.path;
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
