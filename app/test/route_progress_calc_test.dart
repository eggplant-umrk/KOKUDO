// 走行記録からの進捗の計算と、移行時の調整の記録の計画のテスト。
// 設計: docs/sync-redesign.md の 2-4 と 5 章。
import 'package:flutter_test/flutter_test.dart';
import 'package:kokudo/data/sync/route_progress_calc.dart';

RunFact _run(String id, double km, DateTime at, {bool adjustment = false, DateTime? adjustmentCompletedAt}) {
  return RunFact(
    logId: id,
    distanceKm: km,
    recordedAt: at,
    isAdjustment: adjustment,
    adjustmentCompletedAt: adjustmentCompletedAt,
  );
}

DateTime _day(int d) => DateTime.utc(2026, 11, d, 7);

void main() {
  group('computeRouteProgress', () {
    test('記録が無ければ0km・未完走', () {
      final s = computeRouteProgress(totalKm: 10, facts: const []);
      expect(s.runKm, 0);
      expect(s.shownKm, 0);
      expect(s.isCompleted, isFalse);
      expect(s.completedAt, isNull);
    });

    test('記録の合計が距離になる。総距離に届かなければ未完走', () {
      final s = computeRouteProgress(totalKm: 10, facts: [_run('a', 3, _day(1)), _run('b', 4.5, _day(2))]);
      expect(s.runKm, 7.5);
      expect(s.shownKm, 7.5);
      expect(s.isCompleted, isFalse);
    });

    test('総距離ちょうどで完走。完走日は届いた記録の日時', () {
      final s = computeRouteProgress(totalKm: 10, facts: [_run('a', 4, _day(1)), _run('b', 6, _day(3))]);
      expect(s.isCompleted, isTrue);
      expect(s.completedAt, _day(3));
    });

    test('小数の足し算の誤差があっても、総距離ちょうどなら完走', () {
      // 0.1 + 0.2 + 0.3 のように小数を足すと誤差が出るが、総距離ちょうどなら完走にする
      final s = computeRouteProgress(
        totalKm: 0.6,
        facts: [_run('a', 0.1, _day(1)), _run('b', 0.2, _day(2)), _run('c', 0.3, _day(3))],
      );
      expect(s.isCompleted, isTrue);
    });

    test('総距離を超えたら、表示は総距離で止め、走った距離はそのまま', () {
      final s = computeRouteProgress(totalKm: 10, facts: [_run('a', 6, _day(1)), _run('b', 6, _day(2))]);
      expect(s.runKm, 12);
      expect(s.shownKm, 10);
      expect(s.completedAt, _day(2));
    });

    test('記録を減らしても、合計が総距離以上なら完走のまま(以前は未完走に戻っていた)', () {
      // 6km と 6km で完走した国道の、片方を 5km に直した状態
      final s = computeRouteProgress(totalKm: 10, facts: [_run('a', 6, _day(1)), _run('b', 5, _day(2))]);
      expect(s.isCompleted, isTrue);
      expect(s.runKm, 11);
    });

    test('記録の並びに関係なく、日時の順で完走日を決める(端末によらず同じ値)', () {
      final facts = [_run('late', 6, _day(5)), _run('early', 6, _day(1)), _run('mid', 6, _day(3))];
      final s1 = computeRouteProgress(totalKm: 10, facts: facts);
      final s2 = computeRouteProgress(totalKm: 10, facts: facts.reversed.toList());
      expect(s1.completedAt, _day(3));
      expect(s2.completedAt, _day(3));
    });

    test('同じ日時の記録は log_id の順に数える', () {
      final at = _day(2);
      final s = computeRouteProgress(totalKm: 10, facts: [_run('b', 5, at), _run('a', 5, at), _run('c', 1, _day(1))]);
      expect(s.completedAt, at);
    });

    test('総距離が変わったら(路線データの更新)、それに合わせて完走を決め直す', () {
      final facts = [_run('a', 9.5, _day(1))];
      expect(computeRouteProgress(totalKm: 10, facts: facts).isCompleted, isFalse);
      expect(computeRouteProgress(totalKm: 9.4, facts: facts).isCompleted, isTrue);
    });

    test('路線データが見つからない(総距離0以下)なら、完走にしない', () {
      final s = computeRouteProgress(totalKm: 0, facts: [_run('a', 5, _day(1))]);
      expect(s.isCompleted, isFalse);
      expect(s.shownKm, 5);
    });

    test('調整の記録に移行の前の完走日があれば、その日を完走日にする', () {
      final before = DateTime.utc(2026, 10, 10);
      final s = computeRouteProgress(totalKm: 10, facts: [
        _run('adj', 7, _day(1), adjustment: true, adjustmentCompletedAt: before),
        _run('a', 3, _day(2)),
      ]);
      expect(s.isCompleted, isTrue);
      expect(s.completedAt, before);
    });

    test('調整の記録に完走日が無ければ、ふつうに届いた記録の日時', () {
      final s = computeRouteProgress(totalKm: 10, facts: [
        _run('adj', 7, _day(1), adjustment: true),
        _run('a', 3, _day(4)),
      ]);
      expect(s.completedAt, _day(4));
    });
  });

  group('hasDemoRunLogs', () {
    test('デモの記録(log_001〜log_004)が1件でもあれば true', () {
      expect(hasDemoRunLogs(['log_1733000000000000', 'log_004']), isTrue);
      expect(hasDemoRunLogs(['log_001']), isTrue);
      expect(hasDemoRunLogs(['log_1733000000000000', 'log_0010']), isFalse);
      expect(hasDemoRunLogs(const []), isFalse);
    });

    test('デモの裏付けのない距離: 国道1号は 42.5 − (5.24 + 8.1 + 7.4) = 21.76km', () {
      expect(demoUnbackedProgressKm['1'], closeTo(21.76, 1e-9));
      expect(demoUnbackedProgressKm['134'], -6.3);
      expect(demoUnbackedProgressKm['2'], isNull);
    });
  });

  group('planMigrationAdjustment', () {
    final startedAt = DateTime.utc(2026, 10, 1);

    test('これまでの進捗が記録の合計以下なら、作らない', () {
      final plan = planMigrationAdjustment(
        uid: 'u1',
        routeId: '2',
        storedKm: 8,
        facts: [_run('a', 5, _day(1)), _run('b', 3, _day(2))],
        startedAt: startedAt,
      );
      expect(plan.adjustment, isNull);
      expect(plan.demoExcludedKm, 0);
    });

    test('差が 0.01km 未満なら、作らない', () {
      final plan = planMigrationAdjustment(
        uid: 'u1',
        routeId: '2',
        storedKm: 8.009,
        facts: [_run('a', 8, _day(1))],
        startedAt: startedAt,
      );
      expect(plan.adjustment, isNull);
    });

    test('これまでの進捗の方が大きければ、差の分を、いちばん古い記録の1秒前に作る', () {
      final plan = planMigrationAdjustment(
        uid: 'u1',
        routeId: '2',
        storedKm: 12,
        facts: [_run('a', 5, _day(3)), _run('b', 3, _day(2))],
        startedAt: startedAt,
      );
      final adj = plan.adjustment!;
      expect(adj.logId, 'migration_adjust_u1_2');
      expect(adj.routeId, '2');
      expect(adj.distanceKm, closeTo(4, 1e-9));
      expect(adj.recordedAt, _day(2).subtract(const Duration(seconds: 1)));
      expect(adj.completedAt, isNull);
    });

    test('記録が1件も無ければ、挑戦を始めた日に作る', () {
      final plan = planMigrationAdjustment(
        uid: 'u1',
        routeId: '2',
        storedKm: 5,
        facts: const [],
        startedAt: startedAt,
      );
      expect(plan.adjustment!.recordedAt, startedAt);
      expect(plan.adjustment!.distanceKm, 5);
    });

    test('移行の前から完走していた国道は、今の完走日を持たせる', () {
      final completedAt = DateTime.utc(2026, 10, 20);
      final plan = planMigrationAdjustment(
        uid: 'u1',
        routeId: '2',
        storedKm: 10,
        facts: [_run('a', 4, _day(1))],
        startedAt: startedAt,
        storedCompletedAt: completedAt,
      );
      expect(plan.adjustment!.completedAt, completedAt);

      // 作った調整の記録で計算し直しても、完走日は今のまま
      final adj = plan.adjustment!;
      final s = computeRouteProgress(totalKm: 10, facts: [
        _run(adj.logId, adj.distanceKm, adj.recordedAt, adjustment: true, adjustmentCompletedAt: adj.completedAt),
        _run('a', 4, _day(1)),
      ]);
      expect(s.isCompleted, isTrue);
      expect(s.completedAt, completedAt);
    });

    // デモのデータの国道1号: 進捗 42.5km、記録 log_001 5.24 + log_002 8.1 + log_004 7.4 = 20.74km
    List<RunFact> demoRoute1Logs() =>
        [_run('log_001', 5.24, _day(1)), _run('log_002', 8.1, _day(2)), _run('log_004', 7.4, _day(3))];

    test('デモのデータのままの人(国道1号 42.5km)は、調整の記録を作らない', () {
      final plan = planMigrationAdjustment(
        uid: 'u1',
        routeId: '1',
        storedKm: 42.5,
        facts: demoRoute1Logs(),
        startedAt: startedAt,
        hasDemoData: true,
      );
      expect(plan.adjustment, isNull);
      expect(plan.demoExcludedKm, closeTo(21.76, 1e-9));
    });

    test('デモが入ったあとに 3km 走った人(進捗 45.5km、記録 23.74km)は、調整の記録を作らない', () {
      // 以前の見分け方(進捗がデモの値とちょうど同じか)では、デモとみなされず、
      // デモの裏付けのない 21.76km が調整の記録として本物の距離になっていた。
      final plan = planMigrationAdjustment(
        uid: 'u1',
        routeId: '1',
        storedKm: 45.5,
        facts: [...demoRoute1Logs(), _run('log_1733000000000000', 3, _day(10))],
        startedAt: startedAt,
        hasDemoData: true,
      );
      expect(plan.adjustment, isNull);
    });

    test('デモがあり、さらに同期のずれで 2km 分の進捗だけがある人は、2km の調整の記録を作る', () {
      final plan = planMigrationAdjustment(
        uid: 'u1',
        routeId: '1',
        storedKm: 44.5,
        facts: demoRoute1Logs(),
        startedAt: startedAt,
        hasDemoData: true,
      );
      expect(plan.adjustment!.distanceKm, closeTo(2, 1e-9));
    });

    test('デモの記録を消した人も、消したときに進捗も減っているので、調整の記録を作らない', () {
      // log_004(7.4km)を消した: 進捗 42.5 − 7.4 = 35.1km、記録 13.34km
      final plan = planMigrationAdjustment(
        uid: 'u1',
        routeId: '1',
        storedKm: 35.1,
        facts: [_run('log_001', 5.24, _day(1)), _run('log_002', 8.1, _day(2))],
        startedAt: startedAt,
        hasDemoData: true,
      );
      expect(plan.adjustment, isNull);
    });

    test('デモの記録がある人の、デモの記録が無い国道(174号 0.187km)も、デモの分を除く', () {
      final plan = planMigrationAdjustment(
        uid: 'u1',
        routeId: '174',
        storedKm: 0.187,
        facts: const [],
        startedAt: startedAt,
        hasDemoData: true,
      );
      expect(plan.adjustment, isNull);
    });

    test('デモの記録が無い人は、国道1号でもふつうに計算する', () {
      final plan = planMigrationAdjustment(
        uid: 'u1',
        routeId: '1',
        storedKm: 42.5,
        facts: [_run('log_1733000000000000', 13.34, _day(1))],
        startedAt: startedAt,
      );
      expect(plan.adjustment!.distanceKm, closeTo(29.16, 1e-9));
      expect(plan.demoExcludedKm, 0);
    });

    test('調整の記録の ID は、ユーザーと国道ごとに決まった値(何度移行しても1件)', () {
      expect(migrationAdjustmentLogId(uid: 'u1', routeId: '2'), 'migration_adjust_u1_2');
      expect(migrationAdjustmentLogId(uid: 'u2', routeId: '2'), isNot('migration_adjust_u1_2'));
    });
  });

  group('realRunsOnly', () {
    test('移行時の調整の記録を除く', () {
      final logs = [_run('a', 3, _day(1)), _run('adj', 5, _day(1), adjustment: true)];
      expect(realRunsOnly<RunFact>(logs, (l) => l.isAdjustment).map((l) => l.logId), ['a']);
    });
  });
}
