/// 1kmあたりの消費カロリー(kcal)の簡易換算。
///
/// 体重や速さによらない目安の値。計測画面・手入力の追加・計測の途中経過・
/// ラン履歴の編集・距離の引き継ぎは、すべて [estimateCaloriesKcal] を通して
/// この値を使う(場所ごとに式を書かない)。
const double kcalPerKm = 62;

/// 走った距離([distanceKm])から、消費カロリーの推定値(kcal、整数に丸める)を出す。
int estimateCaloriesKcal(double distanceKm) => (distanceKm * kcalPerKm).round();
