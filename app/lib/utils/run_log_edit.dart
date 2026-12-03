import 'calories.dart';
import 'distance_input.dart';

/// ラン履歴の記録の編集で、保存する値を決める。
///
/// 編集シートの距離の入力欄には、元の距離を小数2桁に丸めて出している
/// (GPS の記録は 5.2468km のような細かい値になるため)。以前はそのまま
/// 保存すると丸めた値(5.25km)で上書きされ、差の分だけ国道の進捗もずれて
/// いた。また、距離を変えても消費カロリーは古い値のままだった。
class RunLogEdit {
  RunLogEdit._();

  /// 元の距離を入力欄に出すときの文字列。小数2桁に丸め、末尾の不要な0を
  /// 削る(例: 5.2468 → "5.25"、5.20 → "5.2"、5.00 → "5")。
  static String formatDistanceForInput(double km) {
    var s = km.toStringAsFixed(2);
    if (s.contains('.')) {
      s = s.replaceFirst(RegExp(r'0+$'), '');
      s = s.replaceFirst(RegExp(r'\.$'), '');
    }
    return s;
  }

  /// 保存する距離を決める。
  ///
  /// 入力された距離が、入力欄に最初に出した値([formatDistanceForInput])と
  /// 同じなら、利用者は距離を変えていないので、丸める前の元の距離
  /// ([originalKm])をそのまま返す。「5.250」のように書き方だけ違う同じ値も、
  /// 変えていないとみなす。変えていれば、入力された距離を返す。
  /// 入力が読めないときは null(呼び出し側の検証で弾かれている前提)。
  static double? resolveDistanceKm({required double originalKm, required String input}) {
    final entered = DistanceInput.parse(input);
    if (entered == null) return null;
    final shown = DistanceInput.parse(formatDistanceForInput(originalKm));
    if (shown != null && entered == shown) return originalKm;
    return entered;
  }

  /// 保存する消費カロリーを決める。
  ///
  /// 距離が変わっていなければ、元の値を残す(元の値が無い古い記録は、
  /// 元の距離から計算する)。距離が変わっていれば、新しい距離から
  /// 計算し直す。計算は計測画面などと同じ [estimateCaloriesKcal] で行う。
  static double resolveCalories({
    required double originalKm,
    required double? originalCalories,
    required double newKm,
  }) {
    if (newKm == originalKm) {
      return originalCalories ?? estimateCaloriesKcal(originalKm).toDouble();
    }
    return estimateCaloriesKcal(newKm).toDouble();
  }
}
