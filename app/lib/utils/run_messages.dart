import '../models/run_log.dart';

/// 計測を終えたときに出すメッセージ。
///
/// 距離が0kmのときは走行記録を保存しないので、「記録しました」と出すと
/// 実際には何も残っていないのに残ったように見えてしまう。保存しなかった
/// ことが分かる文にする。
String runFinishedMessage(RunResult result) {
  if (!result.recorded) {
    return '走った距離が0kmだったため、記録しませんでした';
  }
  return '${result.distanceKm.toStringAsFixed(2)}km / ${result.caloriesBurned}kcal を記録しました';
}
