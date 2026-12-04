import '../data/sync/sync_rules.dart';

/// 1回分の走行記録。
class RunLog {
  final String logId;
  final String userId;
  final String routeId;
  final double distanceKm;
  final int durationSeconds;
  final double? caloriesBurned;
  final DateTime recordedAt;

  /// 最後に変えた時刻(同期で、同じ記録のどちらが新しいかを決めるのに使う)。
  /// 古いアプリが書いた記録など、時刻を持たないものは null(最も古いとして扱う)。
  final DateTime? updatedAt;

  /// 移行時の調整の記録か(docs/sync-redesign.md の 5-1)。進捗の距離には
  /// 数えるが、今日・今月の距離、連続日数、ペース、ラン履歴のカレンダーには
  /// 数えない(`realRunsOnly`)。
  final bool isAdjustment;

  /// 調整の記録が持つ、移行の前の完走日。
  final DateTime? adjustmentCompletedAt;

  const RunLog({
    required this.logId,
    required this.userId,
    required this.routeId,
    required this.distanceKm,
    required this.durationSeconds,
    this.caloriesBurned,
    required this.recordedAt,
    this.updatedAt,
    this.isAdjustment = false,
    this.adjustmentCompletedAt,
  });

  /// 端末の DB の行からも、Firestore の文書からも読む。
  /// `is_adjustment` は、DB では 0/1、Firestore では真偽値。
  factory RunLog.fromMap(Map<String, Object?> map) {
    final updatedAtRaw = map['updated_at'] as String?;
    final adjustmentCompletedAtRaw = map['adjustment_completed_at'] as String?;
    final isAdjustmentRaw = map['is_adjustment'];
    return RunLog(
      logId: map['log_id'] as String,
      userId: map['user_id'] as String,
      routeId: map['route_id'] as String,
      distanceKm: (map['distance_km'] as num).toDouble(),
      durationSeconds: (map['duration_seconds'] as num).toInt(),
      caloriesBurned: (map['calories_burned'] as num?)?.toDouble(),
      recordedAt: DateTime.parse(map['recorded_at'] as String),
      updatedAt: (updatedAtRaw == null || updatedAtRaw.isEmpty) ? null : DateTime.tryParse(updatedAtRaw),
      isAdjustment: isAdjustmentRaw == true || isAdjustmentRaw == 1,
      adjustmentCompletedAt: (adjustmentCompletedAtRaw == null || adjustmentCompletedAtRaw.isEmpty)
          ? null
          : DateTime.tryParse(adjustmentCompletedAtRaw),
    );
  }

  /// 記録の中身(古いアプリ 1.0.x と同じ7項目)。
  Map<String, Object?> toMap() {
    return {
      'log_id': logId,
      'user_id': userId,
      'route_id': routeId,
      'distance_km': distanceKm,
      'duration_seconds': durationSeconds,
      'calories_burned': caloriesBurned,
      'recorded_at': recordedAt.toIso8601String(),
    };
  }

  /// Firestore(users/{uid}/runLogs/{logId})に送る形。7項目に、updated_at・
  /// is_adjustment(真偽値)・adjustment_completed_at を足したもの。
  /// 時刻は UTC の ISO 8601(toSyncTimestamp)。updated_at の無い記録は送らない
  /// 前提(同期は updated_at の新しい方を送る)だが、無ければ項目ごと省く。
  ///
  /// フィールドを足す・消すときは app/firestore.rules の isValidRunLog も
  /// 合わせて直すこと(理由は UserRouteProgress.toMap のコメント参照)。
  Map<String, Object?> toCloudMap() {
    final updated = updatedAt;
    final adjustmentCompleted = adjustmentCompletedAt;
    return {
      ...toMap(),
      if (updated != null) 'updated_at': toSyncTimestamp(updated),
      'is_adjustment': isAdjustment,
      'adjustment_completed_at': adjustmentCompleted == null ? null : toSyncTimestamp(adjustmentCompleted),
    };
  }

  /// 端末の DB(run_logs)に書く形。[pendingPush] は「まだクラウドへ送って
  /// いない」の印。
  Map<String, Object?> toDbMap({required bool pendingPush}) {
    final updated = updatedAt;
    final adjustmentCompleted = adjustmentCompletedAt;
    return {
      ...toMap(),
      'updated_at': updated == null ? '' : toSyncTimestamp(updated),
      'pending_push': pendingPush ? 1 : 0,
      'is_adjustment': isAdjustment ? 1 : 0,
      'adjustment_completed_at': adjustmentCompleted == null ? null : toSyncTimestamp(adjustmentCompleted),
    };
  }

  RunLog copyWith({
    double? distanceKm,
    int? durationSeconds,
    double? caloriesBurned,
    DateTime? updatedAt,
  }) {
    return RunLog(
      logId: logId,
      userId: userId,
      routeId: routeId,
      distanceKm: distanceKm ?? this.distanceKm,
      durationSeconds: durationSeconds ?? this.durationSeconds,
      caloriesBurned: caloriesBurned ?? this.caloriesBurned,
      recordedAt: recordedAt,
      updatedAt: updatedAt ?? this.updatedAt,
      isAdjustment: isAdjustment,
      adjustmentCompletedAt: adjustmentCompletedAt,
    );
  }
}

/// ランニング計測画面の終了時に呼び出し元へ渡す結果（DB保存前の一時データ）。
class RunResult {
  final double distanceKm;
  final int durationSeconds;
  final int caloriesBurned;

  /// 走行記録として保存したか。距離が0kmのときなどは保存しない。
  final bool recorded;

  const RunResult({
    required this.distanceKm,
    required this.durationSeconds,
    required this.caloriesBurned,
    this.recorded = true,
  });
}
