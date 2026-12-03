// 縦向きの固定と、文字サイズが大きいとき・画面が小さいときの表示のテスト。
//
// 計測画面は、端末の文字サイズを大きくしている・画面が小さいときに、
// 96pt の距離やペースの数値がはみ出していた。はみ出すと Flutter は
// 「RenderFlex overflowed」のエラーを出すので、それが出ないことを確かめる。
import 'package:firebase_auth_mocks/firebase_auth_mocks.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kokudo/data/app_database.dart';
import 'package:kokudo/data/auth_repository.dart';
import 'package:kokudo/data/route_repository.dart';
import 'package:kokudo/screens/running_screen.dart';
import 'package:kokudo/utils/orientation.dart';
import 'package:kokudo/widgets/stat_tile.dart';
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

  group('縦向きの固定', () {
    test('固定するのは、画面の短い辺が600未満(スマートフォン)のときだけ', () {
      expect(shouldLockPortrait(320), isTrue);
      expect(shouldLockPortrait(430), isTrue);
      expect(shouldLockPortrait(599.9), isTrue);
      // iPad(短い辺 744〜1024)や大きな画面の Android は固定しない
      expect(shouldLockPortrait(600), isFalse);
      expect(shouldLockPortrait(768), isFalse);
      // 大きさがまだ分からないときは、推測で固定しない
      expect(shouldLockPortrait(0), isFalse);
    });

    testWidgets('スマートフォンの画面なら、縦向き(上向き)だけを許すよう OS に伝える', (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 844 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final calls = _recordPlatformCalls();

      await lockPortraitOnPhones();

      final call = calls.singleWhere((c) => c.method == 'SystemChrome.setPreferredOrientations');
      expect(call.arguments, ['DeviceOrientation.portraitUp']);
    });

    testWidgets('iPad の大きさの画面なら、向きを固定しない(マルチタスクと両立させるため)', (tester) async {
      tester.view.physicalSize = const Size(820 * 2, 1180 * 2);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      final calls = _recordPlatformCalls();

      await lockPortraitOnPhones();

      expect(calls.where((c) => c.method == 'SystemChrome.setPreferredOrientations'), isEmpty);
    });
  });

  group('StatTile', () {
    testWidgets('狭いタイルで文字サイズが大きくても、数値がはみ出さない(縮めて1行で出す)', (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

      await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 120,
              child: StatTile(label: '消費カロリー', value: '1234 kcal', valueFontSize: 26, dark: true),
            ),
          ),
        ),
      ));

      expect(tester.takeException(), isNull);
      expect(find.text('1234 kcal'), findsOneWidget);
    });
  });

  group('計測画面 (小さい画面 320×568)', () {
    for (final scale in [1.0, 2.0, 3.0]) {
      testWidgets('文字サイズ ${scale}倍でも、はみ出さない', (tester) async {
        tester.view.physicalSize = const Size(320 * 3, 568 * 3);
        tester.view.devicePixelRatio = 3;
        addTearDown(tester.view.reset);
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

        await tester.runAsync(() => RouteRepository.instance.setActiveRoute('1'));
        await tester.pumpWidget(MaterialApp(home: RunningScreen(onFinish: (_) {})));
        await _pumpUntil(tester, () => find.text('スタート').evaluate().isNotEmpty);
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        // 距離・時間・ペース・カロリー・スタートが、どれも出ている
        expect(find.text('0.00'), findsOneWidget);
        expect(find.text('00:00'), findsOneWidget);
        expect(find.text('平均ペース'), findsOneWidget);
        expect(find.text('0 kcal'), findsOneWidget);
        expect(find.text('スタート'), findsOneWidget);
      });
    }
  });
}

/// OS への呼び出し(SystemChannels.platform)を記録する。テストが終わったら元に戻す。
List<MethodCall> _recordPlatformCalls() {
  final calls = <MethodCall>[];
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    calls.add(call);
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
  return calls;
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
