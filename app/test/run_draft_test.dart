// 計測の途中経過(RunDraft)の保存・読み出しと、計測を終えたときの
// メッセージのテスト。
import 'package:firebase_auth_mocks/firebase_auth_mocks.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kokudo/data/app_database.dart';
import 'package:kokudo/data/auth_repository.dart';
import 'package:kokudo/data/route_repository.dart';
import 'package:kokudo/models/run_draft.dart';
import 'package:kokudo/models/run_log.dart';
import 'package:kokudo/utils/run_messages.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void _signInAs(String uid) {
  AuthRepository.instance = AuthRepository.forTesting(
    auth: MockFirebaseAuth(signedIn: true, mockUser: MockUser(uid: uid)),
  );
}

RunDraft _draft({String routeId = '1', double distanceKm = 3.2, int durationSeconds = 1200}) {
  return RunDraft(
    routeId: routeId,
    distanceKm: distanceKm,
    durationSeconds: durationSeconds,
    startedAt: DateTime(2026, 12, 1, 6, 40),
    savedAt: DateTime(2026, 12, 1, 7, 0, 15),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    AppDatabase.databasePathOverrideForTesting = inMemoryDatabasePath;
  });

  setUp(() async {
    _signInAs('user-a');
    await AppDatabase.instance.resetForTesting();
    RouteRepository.instance.resetSeedCacheForTesting();
  });

  group('RunDraft の読み書き', () {
    test('保存した内容をそのまま読み直せる', () {
      final original = _draft();
      final restored = RunDraft.tryParse(original.toJson())!;
      expect(restored.routeId, '1');
      expect(restored.distanceKm, 3.2);
      expect(restored.durationSeconds, 1200);
      expect(restored.startedAt, DateTime(2026, 12, 1, 6, 40));
      expect(restored.savedAt, DateTime(2026, 12, 1, 7, 0, 15));
    });

    test('消費カロリーは計測画面と同じ式(1kmあたり62kcal)で出す', () {
      expect(_draft(distanceKm: 3.2).caloriesBurned, 198);
      expect(_draft(distanceKm: 0).caloriesBurned, 0);
    });

    test('無い・壊れている・項目が足りない文字列は null にする(起動を止めない)', () {
      expect(RunDraft.tryParse(null), isNull);
      expect(RunDraft.tryParse(''), isNull);
      expect(RunDraft.tryParse('{壊れたJSON'), isNull);
      expect(RunDraft.tryParse('{"route_id":"1"}'), isNull);
    });
  });

  group('RouteRepository の途中経過', () {
    test('保存・読み出し・削除ができる', () async {
      final repo = RouteRepository.instance;
      expect(await repo.loadRunDraft(), isNull);

      await repo.saveRunDraft(_draft());
      expect((await repo.loadRunDraft())?.distanceKm, 3.2);

      // 上書き保存できる(計測中は定期的に保存し直す)
      await repo.saveRunDraft(_draft(distanceKm: 4.5));
      expect((await repo.loadRunDraft())?.distanceKm, 4.5);

      await repo.clearRunDraft();
      expect(await repo.loadRunDraft(), isNull);
    });

    test('途中経過はユーザーごとに分かれ、別のアカウントからは見えない', () async {
      final repo = RouteRepository.instance;
      await repo.saveRunDraft(_draft());

      _signInAs('user-b');
      expect(await repo.loadRunDraft(), isNull);
      // user-b が消しても、user-a の途中経過は残る
      await repo.clearRunDraft();

      _signInAs('user-a');
      expect((await repo.loadRunDraft())?.distanceKm, 3.2);
    });

    test('アカウント削除(deleteUserData)で途中経過も消える', () async {
      final repo = RouteRepository.instance;
      await repo.saveRunDraft(_draft());
      await repo.deleteUserData('user-a');
      expect(await repo.loadRunDraft(), isNull);
    });

    test('recordRun に記録日時を渡すと、その日時で記録される', () async {
      final repo = RouteRepository.instance;
      final savedAt = DateTime(2026, 11, 30, 21, 5);
      await repo.recordRun(
        routeId: '1',
        distanceKm: 2.0,
        durationSeconds: 700,
        caloriesBurned: 124,
        recordedAt: savedAt,
      );
      final logs = await repo.getRunLogs();
      expect(logs.single.recordedAt, savedAt);
    });

    test('recordRun に clearRunDraft を渡すと、記録と同時に途中経過が消える', () async {
      final repo = RouteRepository.instance;
      await repo.saveRunDraft(_draft());
      await repo.recordRun(
        routeId: '1',
        distanceKm: 3.2,
        durationSeconds: 1200,
        caloriesBurned: 198,
        clearRunDraft: true,
      );
      expect(await repo.loadRunDraft(), isNull);
      expect(await repo.getRunLogs(), hasLength(1));
    });

    test('recordRun に clearRunDraft を渡さなければ、途中経過は残る(手入力の記録など)', () async {
      final repo = RouteRepository.instance;
      await repo.saveRunDraft(_draft());
      await repo.recordRun(routeId: '1', distanceKm: 1.0, durationSeconds: 400, caloriesBurned: 62);
      expect(await repo.loadRunDraft(), isNotNull);
    });

    test('recordRun に記録日時を渡さなければ、今の時刻で記録される', () async {
      final repo = RouteRepository.instance;
      final before = DateTime.now();
      await repo.recordRun(routeId: '1', distanceKm: 1.0, durationSeconds: 400, caloriesBurned: 62);
      final recordedAt = (await repo.getRunLogs()).single.recordedAt;
      expect(recordedAt.isBefore(before), isFalse);
    });
  });

  group('RouteRepository.recordRunDraft (途中経過を記録に追加)', () {
    test('記録を追加し、同じトランザクションで途中経過を消す。記録日時は最後に保存した時刻', () async {
      final repo = RouteRepository.instance;
      await repo.saveRunDraft(_draft());
      final draft = (await repo.loadRunDraft())!;

      final outcome = await repo.recordRunDraft(draft);

      expect(outcome.status, RunDraftRecordStatus.recorded);
      expect(outcome.recordResult, isNotNull);
      final logs = await repo.getRunLogs();
      expect(logs, hasLength(1));
      expect(logs.single.distanceKm, 3.2);
      expect(logs.single.recordedAt, DateTime(2026, 12, 1, 7, 0, 15));
      expect(await repo.loadRunDraft(), isNull);
    });

    test('同じ途中経過を二回追加しようとしても、二回目は何もしない(二重に記録しない)', () async {
      final repo = RouteRepository.instance;
      await repo.saveRunDraft(_draft());
      final draft = (await repo.loadRunDraft())!;

      await repo.recordRunDraft(draft);
      final second = await repo.recordRunDraft(draft);

      expect(second.status, RunDraftRecordStatus.alreadyHandled);
      expect(await repo.getRunLogs(), hasLength(1));
    });

    test('同時に二回呼ばれても、記録されるのは一回だけ', () async {
      final repo = RouteRepository.instance;
      await repo.saveRunDraft(_draft());
      final draft = (await repo.loadRunDraft())!;

      final outcomes = await Future.wait([repo.recordRunDraft(draft), repo.recordRunDraft(draft)]);

      expect(
        outcomes.map((o) => o.status),
        unorderedEquals([RunDraftRecordStatus.recorded, RunDraftRecordStatus.alreadyHandled]),
      );
      expect(await repo.getRunLogs(), hasLength(1));
    });

    test('読んだあとに途中経過が別のもの(新しい計測)に変わっていたら、何もしない', () async {
      final repo = RouteRepository.instance;
      await repo.saveRunDraft(_draft());
      final oldDraft = (await repo.loadRunDraft())!;
      await repo.saveRunDraft(RunDraft(
        routeId: '1',
        distanceKm: 0.8,
        durationSeconds: 300,
        startedAt: DateTime(2026, 12, 2, 6, 0),
        savedAt: DateTime(2026, 12, 2, 6, 5),
      ));

      final outcome = await repo.recordRunDraft(oldDraft);

      expect(outcome.status, RunDraftRecordStatus.alreadyHandled);
      expect(await repo.getRunLogs(), isEmpty);
      // 新しい途中経過は消さない
      expect((await repo.loadRunDraft())?.distanceKm, 0.8);
    });

    test('国道のデータが見つからなければ、記録せずに途中経過を消す', () async {
      final repo = RouteRepository.instance;
      await repo.saveRunDraft(_draft(routeId: 'no-such-route'));
      final draft = (await repo.loadRunDraft())!;

      final outcome = await repo.recordRunDraft(draft);

      expect(outcome.status, RunDraftRecordStatus.routeMissing);
      expect(await repo.getRunLogs(), isEmpty);
      expect(await repo.getProgress('no-such-route'), isNull);
      expect(await repo.loadRunDraft(), isNull);
    });

    test('途中経過の国道が、今挑戦中の国道と違っていても、走っていた国道に追加する', () async {
      final repo = RouteRepository.instance;
      await repo.setActiveRoute('2');
      await repo.saveRunDraft(_draft(routeId: '1'));
      final draft = (await repo.loadRunDraft())!;

      await repo.recordRunDraft(draft);

      expect((await repo.getProgress('1'))?.currentDistanceKm, closeTo(3.2, 0.0001));
      // 挑戦中の国道は変えない
      expect(await repo.getActiveRouteId(), '2');
    });
  });

  group('runFinishedMessage', () {
    test('記録したときは距離とカロリーを出す', () {
      const result = RunResult(distanceKm: 5.234, durationSeconds: 1800, caloriesBurned: 324);
      expect(runFinishedMessage(result), '5.23km / 324kcal を記録しました');
    });

    test('0kmで記録しなかったときは、記録しなかったことが分かる文にする', () {
      const result = RunResult(distanceKm: 0, durationSeconds: 30, caloriesBurned: 0, recorded: false);
      expect(runFinishedMessage(result), '走った距離が0kmだったため、記録しませんでした');
    });
  });
}
