/// 走行記録から、国道ごとの進捗(距離・完走・完走日)を計算する部品と、
/// 移行時の調整の記録の計画。
///
/// 設計: docs/sync-redesign.md の 2-4 と 5 章。
/// Flutter にも DB にも依存しない純粋な関数だけを置き、単体テストで固める。
library;

/// 計算に使う、走行記録1件の事実。
class RunFact {
  const RunFact({
    required this.logId,
    required this.distanceKm,
    required this.recordedAt,
    this.isAdjustment = false,
    this.adjustmentCompletedAt,
  });

  final String logId;
  final double distanceKm;
  final DateTime recordedAt;

  /// 移行時の調整の記録か。今日・今月の距離、連続日数、ペース、
  /// ラン履歴のカレンダーには含めない(進捗の距離には含める)。
  final bool isAdjustment;

  /// 調整の記録が持つ、移行の前の完走日。移行の前から完走していた国道の
  /// 完走日を、移行の日に変えないために使う。
  final DateTime? adjustmentCompletedAt;
}

/// 国道1本の進捗の計算結果。
class RouteProgressSummary {
  const RouteProgressSummary({
    required this.runKm,
    required this.shownKm,
    required this.isCompleted,
    required this.completedAt,
  });

  /// 記録の距離の合計(総距離を超えることもある)。
  final double runKm;

  /// 表示する距離(総距離で止める)。
  final double shownKm;

  final bool isCompleted;

  /// 完走日。完走していなければ null。
  final DateTime? completedAt;
}

/// 小数の足し算の誤差(0.1 + 0.2 など)で、総距離ちょうどなのに完走に
/// ならない、ということを防ぐための許容幅(km)。
const double _completionEpsilonKm = 1e-9;

/// 国道1本の記録([facts]。削除したものは含めない)から進捗を計算する。
///
/// - 走った距離 = 記録の距離の合計
/// - 表示する距離 = min(走った距離, 総距離)
/// - 完走 = 走った距離 ≥ 総距離
/// - 完走日 = 記録を日時の順(同じ日時なら log_id の順)に足していって、
///   総距離に届いた記録の日時。端末によらず同じ値になる。
///   ただし、調整の記録に移行の前の完走日があれば、それを使う
///
/// [totalKm] が 0 以下(路線データが見つからない)なら、完走にはしない。
RouteProgressSummary computeRouteProgress({
  required double totalKm,
  required List<RunFact> facts,
}) {
  final sorted = [...facts]..sort((a, b) {
      final byTime = a.recordedAt.compareTo(b.recordedAt);
      return byTime != 0 ? byTime : a.logId.compareTo(b.logId);
    });
  var runKm = 0.0;
  DateTime? crossedAt;
  for (final fact in sorted) {
    runKm += fact.distanceKm;
    if (crossedAt == null && totalKm > 0 && runKm + _completionEpsilonKm >= totalKm) {
      crossedAt = fact.recordedAt;
    }
  }
  final isCompleted = crossedAt != null;
  DateTime? completedAt;
  if (isCompleted) {
    final preserved = sorted
        .where((f) => f.isAdjustment && f.adjustmentCompletedAt != null)
        .map((f) => f.adjustmentCompletedAt!)
        .toList();
    completedAt = preserved.isNotEmpty ? preserved.first : crossedAt;
  }
  final shownKm = totalKm > 0 && runKm > totalKm ? totalKm : runKm;
  return RouteProgressSummary(
    runKm: runKm,
    shownKm: shownKm < 0 ? 0 : shownKm,
    isCompleted: isCompleted,
    completedAt: completedAt,
  );
}

/// 移行時の調整の記録の ID。ユーザーと国道ごとに決まった値にして、何度
/// 移行しても(別の端末で移行しても)1件だけになるようにする。
/// 端末の run_logs は log_id が全ユーザーで一意なので、uid も含める。
String migrationAdjustmentLogId({required String uid, required String routeId}) =>
    'migration_adjust_${uid}_$routeId';

/// 作る調整の記録。
class MigrationAdjustment {
  const MigrationAdjustment({
    required this.logId,
    required this.routeId,
    required this.distanceKm,
    required this.recordedAt,
    required this.completedAt,
  });

  final String logId;
  final String routeId;
  final double distanceKm;

  /// その国道のいちばん古い記録より前(記録が無ければ、挑戦を始めた日)。
  final DateTime recordedAt;

  /// 移行の前から完走していたら、その完走日。そうでなければ null。
  final DateTime? completedAt;
}

/// 調整の記録を作るのは、これまでの進捗が記録の合計よりこれ以上大きいとき(km)。
const double minMigrationAdjustmentKm = 0.01;

/// デモのデータ(2026年9月24日の 4795eef より前の版で、初回起動時に入れて
/// いたもの。mock_data.dart)の走行記録の ID。
///
/// その人の記録にこれがあれば、デモのデータが入った端末(またはそこから
/// 同期した端末)とみなす。
const Set<String> demoRunLogIds = {'log_001', 'log_002', 'log_003', 'log_004'};

/// デモのデータで、記録の裏付けのない進捗の距離(km)。国道ごとに
/// 「デモの進捗 − デモの記録の合計」。
///
/// | 国道 | デモの進捗 | デモの記録 | 差 |
/// |---|---|---|---|
/// | 1 | 42.5 | 5.24 + 8.1 + 7.4 = 20.74 | 21.76 |
/// | 174 | 0.187 | なし | 0.187 |
/// | 130 | 0.5 | なし | 0.5 |
/// | 134 | 0 | 6.3 | -6.3 |
/// | 292・4 | 0 | なし | 0 |
///
/// デモの記録を消した人でも、消したときに進捗も同じだけ減っているので、
/// この差は変わらない。
const Map<String, double> demoUnbackedProgressKm = {
  '1': 42.5 - (5.24 + 8.1 + 7.4),
  '174': 0.187,
  '130': 0.5,
  '134': -6.3,
};

/// その人の記録の ID([logIds])に、デモのデータの記録があるか。
bool hasDemoRunLogs(Iterable<String> logIds) => logIds.any(demoRunLogIds.contains);

/// 移行の前の進捗が、記録の合計より大きい国道について、差の分の調整の
/// 記録を計画する。作る必要がなければ null。
///
/// - [storedKm]: これまでの進捗の距離(端末とクラウドの大きい方)
/// - [facts]: その国道の記録(削除したもの・調整の記録は含めない)
/// - [startedAt]: 挑戦を始めた日(記録が1件も無いときの記録日時に使う)
/// - [storedCompletedAt]: これまで完走していたなら、その完走日
/// - [hasDemoData]: その人の記録にデモの記録があるか([hasDemoRunLogs])。
///   あれば、差からデモの裏付けのない距離([demoUnbackedProgressKm])を除く。
///   デモの距離が、調整の記録として本物の距離にならないようにするため。
///   デモが入ったあとに走った人も、走った分は記録と進捗の両方に入るので、
///   差には残らない
RouteProgressAdjustmentPlan planMigrationAdjustment({
  required String uid,
  required String routeId,
  required double storedKm,
  required List<RunFact> facts,
  required DateTime startedAt,
  DateTime? storedCompletedAt,
  bool hasDemoData = false,
}) {
  final runKm = facts.fold<double>(0, (sum, f) => sum + f.distanceKm);
  final demoKm = hasDemoData ? (demoUnbackedProgressKm[routeId] ?? 0) : 0.0;
  final diff = storedKm - runKm - demoKm;
  if (diff < minMigrationAdjustmentKm) {
    return RouteProgressAdjustmentPlan.notNeeded(demoExcludedKm: demoKm);
  }
  final oldest = facts.isEmpty
      ? null
      : facts.map((f) => f.recordedAt).reduce((a, b) => a.isBefore(b) ? a : b);
  return RouteProgressAdjustmentPlan.create(
    MigrationAdjustment(
      logId: migrationAdjustmentLogId(uid: uid, routeId: routeId),
      routeId: routeId,
      distanceKm: diff,
      // いちばん古い記録より1秒前にする(日時の順で最初に数えるため)。
      recordedAt: oldest == null ? startedAt : oldest.subtract(const Duration(seconds: 1)),
      completedAt: storedCompletedAt,
    ),
    demoExcludedKm: demoKm,
  );
}

/// [planMigrationAdjustment] の結果。
class RouteProgressAdjustmentPlan {
  const RouteProgressAdjustmentPlan.create(MigrationAdjustment this.adjustment, {this.demoExcludedKm = 0});

  const RouteProgressAdjustmentPlan.notNeeded({this.demoExcludedKm = 0}) : adjustment = null;

  /// 作る調整の記録。作らないときは null。
  final MigrationAdjustment? adjustment;

  /// 差から除いた、デモの裏付けのない距離(km)。デモの記録が無い人は 0。
  final double demoExcludedKm;
}

/// 今日・今月の距離、連続日数、ペース、ラン履歴のカレンダーに数える記録だけを
/// 返す(移行時の調整の記録を除く)。
List<T> realRunsOnly<T>(List<T> logs, bool Function(T log) isAdjustment) =>
    logs.where((log) => !isAdjustment(log)).toList();
