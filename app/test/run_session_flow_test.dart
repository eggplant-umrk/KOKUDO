// 計測中の登録(ActiveRunSession)、計測中のログアウト確認、
// 途中で終わった計測の復元(offerRunDraftRestore)のテスト。
import 'package:firebase_auth_mocks/firebase_auth_mocks.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kokudo/data/active_run_session.dart';
import 'package:kokudo/data/app_database.dart';
import 'package:kokudo/data/auth_repository.dart';
import 'package:kokudo/data/route_repository.dart';
import 'package:kokudo/models/run_draft.dart';
import 'package:kokudo/widgets/run_draft_restore.dart';
import 'package:kokudo/widgets/settings_sheet.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    AppDatabase.databasePathOverrideForTesting = inMemoryDatabasePath;
  });

  setUp(() async {
    AuthRepository.instance = AuthRepository.forTesting(
      auth: MockFirebaseAuth(signedIn: true, mockUser: MockUser(uid: 'runner')),
    );
    await AppDatabase.instance.resetForTesting();
    RouteRepository.instance.resetSeedCacheForTesting();
  });

  tearDown(() => ActiveRunSession.instance.detach());

  group('ActiveRunSession', () {
    test('計測を始めると計測中になり、終えると計測中でなくなる', () {
      final session = ActiveRunSession.instance;
      expect(session.isActive, isFalse);
      session.attach(() async {});
      expect(session.isActive, isTrue);
      expect(session.active.value, isTrue);
      session.detach();
      expect(session.isActive, isFalse);
    });

    test('saveDraftNow は、計測中なら登録された保存処理を呼ぶ', () async {
      var saved = 0;
      ActiveRunSession.instance.attach(() async => saved++);
      await ActiveRunSession.instance.saveDraftNow();
      expect(saved, 1);

      ActiveRunSession.instance.detach();
      await ActiveRunSession.instance.saveDraftNow();
      expect(saved, 1);
    });

    test('保存処理が失敗しても、saveDraftNow は例外を外に出さない', () async {
      ActiveRunSession.instance.attach(() async => throw StateError('DB が使えない'));
      await ActiveRunSession.instance.saveDraftNow();
    });
  });

  group('計測中のログアウト確認 (confirmSignOutDuringRun)', () {
    testWidgets('計測中でなければ、何も聞かずにログアウトへ進む', (tester) async {
      bool? proceed;
      await tester.pumpWidget(_launcher((context) async {
        proceed = await confirmSignOutDuringRun(context);
      }));
      await tester.tap(find.text('開始'));
      await tester.pumpAndSettle();

      expect(find.text('計測中です'), findsNothing);
      expect(proceed, isTrue);
    });

    testWidgets('計測中なら確認を出し、キャンセルしたらログアウトせず、途中経過も保存しない', (tester) async {
      var saved = 0;
      ActiveRunSession.instance.attach(() async => saved++);
      bool? proceed;
      await tester.pumpWidget(_launcher((context) async {
        proceed = await confirmSignOutDuringRun(context);
      }));
      await tester.tap(find.text('開始'));
      await tester.pumpAndSettle();

      expect(find.text('計測中です'), findsOneWidget);
      await tester.tap(find.text('キャンセル'));
      await tester.pumpAndSettle();

      expect(proceed, isFalse);
      expect(saved, 0);
    });

    testWidgets('計測中に「ログアウトする」を選んだら、途中経過を保存してからログアウトへ進む', (tester) async {
      var saved = 0;
      ActiveRunSession.instance.attach(() async => saved++);
      bool? proceed;
      await tester.pumpWidget(_launcher((context) async {
        proceed = await confirmSignOutDuringRun(context);
      }));
      await tester.tap(find.text('開始'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('ログアウトする'));
      await tester.pumpAndSettle();

      expect(proceed, isTrue);
      expect(saved, 1);
    });
  });

  group('途中で終わった計測の復元 (offerRunDraftRestore)', () {
    final savedAt = DateTime(2026, 12, 1, 7, 0, 15);

    Future<void> saveDraft(WidgetTester tester, {double distanceKm = 3.2}) async {
      await tester.runAsync(() => RouteRepository.instance.saveRunDraft(RunDraft(
            routeId: '1',
            distanceKm: distanceKm,
            durationSeconds: 1200,
            startedAt: DateTime(2026, 12, 1, 6, 40),
            savedAt: savedAt,
          )));
    }

    testWidgets('「記録に追加する」を選ぶと、途中経過が記録になり、途中経過は消える', (tester) async {
      await saveDraft(tester);
      bool? recorded;
      await tester.pumpWidget(_launcher((context) async {
        recorded = await offerRunDraftRestore(context, syncAfterRecord: false);
      }));
      await tester.tap(find.text('開始'));
      await _pumpUntil(tester, () => find.text('途中で終わった計測があります').evaluate().isNotEmpty);

      expect(find.textContaining('3.20km / 20:00'), findsOneWidget);
      // どの国道に追加するかを出す(今挑戦中の国道と違うことがあるため)
      expect(find.textContaining('国道1号に追加しますか'), findsOneWidget);
      await tester.tap(find.text('記録に追加する'));
      await _pumpUntil(tester, () => recorded != null);
      await tester.pumpAndSettle();

      expect(recorded, isTrue);
      expect(find.text('3.20km を記録に追加しました'), findsOneWidget);
      final logs = (await tester.runAsync(RouteRepository.instance.getRunLogs))!;
      expect(logs, hasLength(1));
      expect(logs.single.distanceKm, 3.2);
      expect(logs.single.durationSeconds, 1200);
      // 実際に走っていた時刻(最後に保存した時刻)で記録される
      expect(logs.single.recordedAt, savedAt);
      expect(await tester.runAsync(RouteRepository.instance.loadRunDraft), isNull);
    });

    testWidgets('「捨てる」を選ぶと、記録は増えず、途中経過は消える', (tester) async {
      await saveDraft(tester);
      bool? recorded;
      await tester.pumpWidget(_launcher((context) async {
        recorded = await offerRunDraftRestore(context, syncAfterRecord: false);
      }));
      await tester.tap(find.text('開始'));
      await _pumpUntil(tester, () => find.text('途中で終わった計測があります').evaluate().isNotEmpty);

      await tester.tap(find.text('捨てる'));
      await _pumpUntil(tester, () => recorded != null);

      expect(recorded, isFalse);
      expect(await tester.runAsync(RouteRepository.instance.getRunLogs), isEmpty);
      expect(await tester.runAsync(RouteRepository.instance.loadRunDraft), isNull);
    });

    testWidgets('距離が0kmの途中経過は、聞かずに捨てる', (tester) async {
      await saveDraft(tester, distanceKm: 0);
      bool? recorded;
      await tester.pumpWidget(_launcher((context) async {
        recorded = await offerRunDraftRestore(context, syncAfterRecord: false);
      }));
      await tester.tap(find.text('開始'));
      await _pumpUntil(tester, () => recorded != null);

      expect(recorded, isFalse);
      expect(find.text('途中で終わった計測があります'), findsNothing);
      expect(await tester.runAsync(RouteRepository.instance.loadRunDraft), isNull);
    });

    testWidgets('同時に二回呼ばれても、ダイアログは1つだけで、記録も1回だけ', (tester) async {
      await saveDraft(tester);
      List<bool>? results;
      await tester.pumpWidget(_launcher((context) async {
        results = await Future.wait([
          offerRunDraftRestore(context, syncAfterRecord: false),
          offerRunDraftRestore(context, syncAfterRecord: false),
        ]);
      }));
      await tester.tap(find.text('開始'));
      await _pumpUntil(tester, () => find.text('途中で終わった計測があります').evaluate().isNotEmpty);

      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.tap(find.text('記録に追加する'));
      await _pumpUntil(tester, () => results != null);

      expect(results, unorderedEquals([true, false]));
      expect(await tester.runAsync(RouteRepository.instance.getRunLogs), hasLength(1));
    });

    testWidgets('国道のデータが見つからない途中経過は、聞かずに知らせて捨てる', (tester) async {
      await tester.runAsync(() => RouteRepository.instance.saveRunDraft(RunDraft(
            routeId: 'no-such-route',
            distanceKm: 2.0,
            durationSeconds: 600,
            startedAt: DateTime(2026, 12, 1, 6, 40),
            savedAt: savedAt,
          )));
      bool? recorded;
      await tester.pumpWidget(_launcher((context) async {
        recorded = await offerRunDraftRestore(context, syncAfterRecord: false);
      }));
      await tester.tap(find.text('開始'));
      await _pumpUntil(tester, () => recorded != null);
      await tester.pumpAndSettle();

      expect(recorded, isFalse);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.textContaining('国道のデータが見つからないため'), findsOneWidget);
      expect(await tester.runAsync(RouteRepository.instance.getRunLogs), isEmpty);
      expect(await tester.runAsync(RouteRepository.instance.loadRunDraft), isNull);
    });

    testWidgets('途中経過が無ければ何も出さない', (tester) async {
      bool? recorded;
      await tester.pumpWidget(_launcher((context) async {
        recorded = await offerRunDraftRestore(context, syncAfterRecord: false);
      }));
      await tester.tap(find.text('開始'));
      await _pumpUntil(tester, () => recorded != null);

      expect(recorded, isFalse);
      expect(find.byType(AlertDialog), findsNothing);
    });
  });
}

/// 「開始」ボタンを押すと [onPressed] を呼ぶだけの画面。
/// Navigator と ScaffoldMessenger の下にある context を渡すため。
Widget _launcher(Future<void> Function(BuildContext context) onPressed) {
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

/// DB の処理(実時間で進む)が終わるまで、実時間を進めながら待つ。
Future<void> _pumpUntil(WidgetTester tester, bool Function() done) async {
  await tester.pump();
  for (var i = 0; i < 120 && !done(); i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
    await tester.pump();
  }
  expect(done(), isTrue, reason: '待ち時間内に終わらなかった');
}
