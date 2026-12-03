import 'dart:convert';

import '../utils/calories.dart';

/// 計測中の途中経過。
///
/// 計測中に定期的に端末へ保存しておき、アプリが強制終了されたり電池が
/// 切れたりして計測が途中で終わったときに、次に開いたときに記録として
/// 追加できるようにする([RouteRepository.saveRunDraft] を参照)。
class RunDraft {
  const RunDraft({
    required this.routeId,
    required this.distanceKm,
    required this.durationSeconds,
    required this.startedAt,
    required this.savedAt,
  });

  /// 計測していた国道。
  final String routeId;

  /// 保存した時点までに走った距離(km)。
  final double distanceKm;

  /// 保存した時点までの経過秒数(一時停止していた時間は除く)。
  final int durationSeconds;

  /// 計測を始めた時刻(表示用)。
  final DateTime startedAt;

  /// 最後に保存した時刻。記録として追加するときの記録日時に使う。
  final DateTime savedAt;

  /// 消費カロリーの推定値。計測画面と同じ [estimateCaloriesKcal] で出す。
  int get caloriesBurned => estimateCaloriesKcal(distanceKm);

  String toJson() => jsonEncode({
        'route_id': routeId,
        'distance_km': distanceKm,
        'duration_seconds': durationSeconds,
        'started_at': startedAt.toIso8601String(),
        'saved_at': savedAt.toIso8601String(),
      });

  /// 保存してあった文字列から読み直す。壊れていたら null を返す
  /// (途中経過が読めないことを理由に、アプリの起動を止めないため)。
  static RunDraft? tryParse(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      return RunDraft(
        routeId: map['route_id'] as String,
        distanceKm: (map['distance_km'] as num).toDouble(),
        durationSeconds: (map['duration_seconds'] as num).toInt(),
        startedAt: DateTime.parse(map['started_at'] as String),
        savedAt: DateTime.parse(map['saved_at'] as String),
      );
    } catch (_) {
      return null;
    }
  }
}
