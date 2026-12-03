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

/// デモのデータ(2026年9月24日より前の版で、初回起動時に入れていたもの)の、
/// 国道ごとの進捗の距離。この値とちょうど同じ進捗は、デモのデータとみなして、
/// 調整の記録を作らない(作ると、デモの距離が本物の距離になってしまうため)。
const Map<String, double> demoProgressSignatureKm = {
  '174': 0.187,
  '130': 0.5,
  '1': 42.5,
};

/// [routeId] の進捗の距離 [storedKm] が、デモのデータのものか。
bool looksLikeDemoProgress({required String routeId, required double storedKm}) {
  final demoKm = demoProgressSignatureKm[routeId];
  return demoKm != null && (storedKm - demoKm).abs() < 1e-9;
}

/// 移行の前の進捗が、記録の合計より大きい国道について、差の分の調整の
/// 記録を計画する。作る必要がなければ null。
///
/// - [storedKm]: これまでの進捗の距離(端末とクラウドの大きい方)
/// - [facts]: その国道の記録(削除したもの・調整の記録は含めない)
/// - [startedAt]: 挑戦を始めた日(記録が1件も無いときの記録日時に使う)
/// - [storedCompletedAt]: これまで完走していたなら、その完走日
RouteProgressAdjustmentPlan planMigrationAdjustment({
  required String uid,
  required String routeId,
  required double storedKm,
  required List<RunFact> facts,
  required DateTime startedAt,
  DateTime? storedCompletedAt,
}) {
  if (looksLikeDemoProgress(routeId: routeId, storedKm: storedKm)) {
    return const RouteProgressAdjustmentPlan.skippedAsDemo();
  }
  final runKm = facts.fold<double>(0, (sum, f) => sum + f.distanceKm);
  final diff = storedKm - runKm;
  if (diff < minMigrationAdjustmentKm) {
    return const RouteProgressAdjustmentPlan.notNeeded();
  }
  final oldest = facts.isEmpty
      ? null
      : facts.map((f) => f.recordedAt).reduce((a, b) => a.isBefore(b) ? a : b);
  return RouteProgressAdjustmentPlan.create(MigrationAdjustment(
    logId: migrationAdjustmentLogId(uid: uid, routeId: routeId),
    routeId: routeId,
    distanceKm: diff,
    // いちばん古い記録より1秒前にする(日時の順で最初に数えるため)。
    recordedAt: oldest == null ? startedAt : oldest.subtract(const Duration(seconds: 1)),
    completedAt: storedCompletedAt,
  ));
}

/// [planMigrationAdjustment] の結果。
class RouteProgressAdjustmentPlan {
  const RouteProgressAdjustmentPlan.create(MigrationAdjustment this.adjustment)
      : skippedAsDemo = false;

  const RouteProgressAdjustmentPlan.notNeeded()
      : adjustment = null,
        skippedAsDemo = false;

  const RouteProgressAdjustmentPlan.skippedAsDemo()
      : adjustment = null,
        skippedAsDemo = true;

  /// 作る調整の記録。作らないときは null。
  final MigrationAdjustment? adjustment;

  /// デモのデータとみなして、調整の記録を作らなかったか。
  final bool skippedAsDemo;
}

/// 今日・今月の距離、連続日数、ペース、ラン履歴のカレンダーに数える記録だけを
/// 返す(移行時の調整の記録を除く)。
List<T> realRunsOnly<T>(List<T> logs, bool Function(T log) isAdjustment) =>
    logs.where((log) => !isAdjustment(log)).toList();
