import 'dart:math' as math;

import 'geo_utils.dart';

/// 計測中に受け取った位置情報の1点。
///
/// 画面や geolocator に依存せずに距離の計算を試せるよう、必要な値だけを持つ。
class GpsFix {
  const GpsFix({
    required this.latitude,
    required this.longitude,
    required this.accuracyMeters,
    required this.timestamp,
  });

  final double latitude;
  final double longitude;

  /// 水平方向の精度(メートル)。端末が「実際の位置はこの半径の中にある
  /// 見込みが高い」と見積もった値で、小さいほど正確。
  final double accuracyMeters;

  /// 測位した時刻(端末ではなく測位の時刻)。区間の速度の計算に使う。
  final DateTime timestamp;
}

/// [RunDistanceTracker.addFix] が、受け取った位置情報をどう扱ったか。
enum GpsFixResult {
  /// 前の基準位置からの距離を加算した。
  counted,

  /// 区間の最初の基準位置にした(距離は加算しない)。
  baselineSet,

  /// 計測開始・再開の直後なので使わなかった。
  warmingUp,

  /// 精度が悪いので使わなかった。
  poorAccuracy,

  /// 移動が小さく、測位の誤差と区別できないので、まだ加算しなかった。
  tooSmall,

  /// 走っては出せない速度になるので使わなかった。
  implausibleSpeed,

  /// ありえない速度が続いたので、基準位置のほうが誤っていたとみなして
  /// 基準位置を置き直した(距離は加算しない)。
  baselineReset,
}

/// GPS の位置情報から走行距離を積み上げる。
///
/// 位置情報には誤差や飛びが混じるので、次のものは距離の計算に使わない。
/// 基準値はすべてこのクラスの定数にまとめてあり、実機の結果を見て調整する。
///
/// - 計測の開始・再開から [warmUpDuration] の間に届いたもの
/// - 精度が [maxAccuracyMeters] より悪いもの
/// - 前の基準位置からの速度が [maxSpeedMetersPerSecond] を超えるもの
///
/// また、前の基準位置からの移動が「[minMovementMeters] と、その位置情報の
/// 精度の大きいほう」より小さいときは、まだ加算しない。基準位置は動かさない
/// ので、少しずつの移動も、基準からの距離が閾値を超えた時点でまとめて
/// 加算される(止まっている間の誤差のふらつきだけが加算されなくなる)。
class RunDistanceTracker {
  /// 使う位置情報の精度の上限(メートル)。
  ///
  /// 屋外で GPS をつかめているときのスマートフォンの精度は、おおむね
  /// 5〜15m。25m を超えるのは、測位の直後・建物の陰・屋内などで、
  /// 位置が大きくずれやすい状態とみなす。
  static const double maxAccuracyMeters = 25;

  /// 走って出せる速度の上限(メートル/秒)。
  ///
  /// 12m/s(時速 約43km)は、100m 走の世界記録の最高速度(約12.4m/s)に近い。
  /// 区間の速度がこれを超えるのは、人の移動ではなく位置の飛びとみなす。
  /// なお、乗り物での移動を弾く目的の値ではない。
  static const double maxSpeedMetersPerSecond = 12;

  /// 計測の開始・再開の直後に、位置情報を使わない時間。
  ///
  /// 開始直後は、端末に残っていた古い位置や、つかみ始めの精度の悪い位置が
  /// 届きやすい。その点を基準にすると、最初の1本で数百 m 増えることがある。
  /// 5 秒は、測位が落ち着くまでの目安。代わりに、開始直後の 5 秒ほどの
  /// 移動(走っていれば 15〜25m 程度)は距離に入らない。
  static const Duration warmUpDuration = Duration(seconds: 5);

  /// 加算する最小の移動距離(メートル)。精度がこれより悪い位置情報では、
  /// その精度の値を閾値に使う。
  static const double minMovementMeters = 3;

  /// ありえない速度の位置情報が、この回数続いたら基準位置を置き直す。
  ///
  /// 基準位置そのものが飛んだ点だった場合、以後の正しい位置情報がすべて
  /// 「速すぎる」と判定されて、距離が増えなくなってしまうのを防ぐ。
  static const int resetBaselineAfterImplausibleCount = 3;

  /// 位置情報がこの時間届かなければ、受信が止まっているかもしれないと
  /// 利用者に知らせる。
  ///
  /// 位置情報は一定距離(OS に渡す distanceFilter)を動いたときにしか届か
  /// ないので、信号待ちなどで止まっていても途切れる。止まっていても
  /// 鳴りにくいよう、60 秒と長めにしている。
  static const Duration staleFixWarningAfter = Duration(seconds: 60);

  double _distanceMeters = 0;
  GpsFix? _baseline;
  int _implausibleInARow = 0;

  /// これまでに積み上げた距離(メートル)。
  double get distanceMeters => _distanceMeters;

  /// これまでに積み上げた距離(km)。
  double get distanceKm => _distanceMeters / 1000;

  /// 計測の開始・再開のときに呼ぶ。距離はそのままで、基準位置だけを捨てる
  /// (一時停止していた間の移動を距離に含めないため)。
  void startSegment() {
    _baseline = null;
    _implausibleInARow = 0;
  }

  /// 位置情報を1点受け取る。
  ///
  /// [sinceSegmentStart] は、計測の開始(または再開)からの経過時間。
  GpsFixResult addFix(GpsFix fix, {required Duration sinceSegmentStart}) {
    if (sinceSegmentStart < warmUpDuration) return GpsFixResult.warmingUp;

    final accuracy = fix.accuracyMeters;
    // NaN や負の値(iOS は無効な測位で -1 を返す)は、精度不明として扱う。
    if (accuracy.isNaN || accuracy < 0 || accuracy > maxAccuracyMeters) {
      return GpsFixResult.poorAccuracy;
    }

    final baseline = _baseline;
    if (baseline == null) {
      _baseline = fix;
      return GpsFixResult.baselineSet;
    }

    final meters = haversineDistanceMeters(
      baseline.latitude,
      baseline.longitude,
      fix.latitude,
      fix.longitude,
    );
    if (meters < math.max(minMovementMeters, accuracy)) {
      return GpsFixResult.tooSmall;
    }

    final seconds = fix.timestamp.difference(baseline.timestamp).inMicroseconds / 1000000;
    // 時刻が進んでいない・戻っている場合は速度を出せないので、速すぎる扱いにする。
    if (seconds <= 0 || meters / seconds > maxSpeedMetersPerSecond) {
      _implausibleInARow++;
      if (_implausibleInARow >= resetBaselineAfterImplausibleCount) {
        _baseline = fix;
        _implausibleInARow = 0;
        return GpsFixResult.baselineReset;
      }
      return GpsFixResult.implausibleSpeed;
    }

    _implausibleInARow = 0;
    _distanceMeters += meters;
    _baseline = fix;
    return GpsFixResult.counted;
  }

  /// 最後に位置情報を受け取ってから [sinceLastFix] が経ったとき、
  /// 受信が止まっているかもしれないと知らせるべきか。
  static bool isStale(Duration sinceLastFix) => sinceLastFix >= staleFixWarningAfter;
}
