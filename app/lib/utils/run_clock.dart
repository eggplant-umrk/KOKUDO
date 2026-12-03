/// 計測の経過時間を測る時計(一時停止していた時間は除く)。
///
/// 端末の時計(DateTime.now)ではなく、時刻の変更に影響されない時計
/// ([Stopwatch])で測る。端末の時計で測ると、計測中に時刻の自動補正や
/// 手動の変更が入ったときに、経過時間が飛んだりマイナスになったりする。
///
/// 画面の描き直し(Timer.periodic)の回数を数える方式ではないので、
/// アプリが裏に回ってタイマーが間引かれても、経過時間は欠けない。
///
/// 注意: Stopwatch が使う時計は、端末が深いスリープに入ると止まることが
/// ある。計測中の Android は、位置情報のフォアグラウンドサービスが
/// wakelock を持つので CPU が止まらず、時計も進み続ける見立て。
/// 画面を長く消して走ったときに経過時間が欠けないかは、実機で確かめる。
class RunClock {
  /// [now] はテスト用。単調に増える経過時間を返す関数を渡す。
  RunClock({Duration Function()? now}) : _now = now ?? _monotonicNow;

  static final Stopwatch _stopwatch = Stopwatch()..start();
  static Duration _monotonicNow() => _stopwatch.elapsed;

  final Duration Function() _now;

  Duration? _startedAt;
  Duration? _segmentStartedAt;
  Duration? _pausedAt;
  Duration _pausedTotal = Duration.zero;

  /// 時計の今の値。2つの値の差だけが意味を持つ。
  Duration get now => _now();

  bool get hasStarted => _startedAt != null;

  bool get isPaused => _pausedAt != null;

  /// 計測を始める(前の計測の値は捨てる)。
  void start() {
    final now = _now();
    _startedAt = now;
    _segmentStartedAt = now;
    _pausedAt = null;
    _pausedTotal = Duration.zero;
  }

  /// 一時停止する。始まっていない・止まっているときは何もしない。
  void pause() {
    if (_startedAt == null || _pausedAt != null) return;
    _pausedAt = _now();
  }

  /// 一時停止から再開する。止まっていないときは何もしない。
  void resume() {
    final pausedAt = _pausedAt;
    if (pausedAt == null) return;
    final now = _now();
    _pausedTotal += now - pausedAt;
    _pausedAt = null;
    _segmentStartedAt = now;
  }

  /// 開始からの経過時間(一時停止していた時間は除く)。
  Duration get elapsed {
    final startedAt = _startedAt;
    if (startedAt == null) return Duration.zero;
    final until = _pausedAt ?? _now();
    final elapsed = until - startedAt - _pausedTotal;
    return elapsed.isNegative ? Duration.zero : elapsed;
  }

  /// 開始からの経過秒数(一時停止していた時間は除く。秒未満は切り捨て)。
  int get elapsedSeconds => elapsed.inSeconds;

  /// 今の区間(開始または最後の再開)からの経過時間。
  /// 一時停止中は、止めた時点までの長さを返す。
  Duration get sinceSegmentStart {
    final segmentStartedAt = _segmentStartedAt;
    if (segmentStartedAt == null) return Duration.zero;
    final until = _pausedAt ?? _now();
    final elapsed = until - segmentStartedAt;
    return elapsed.isNegative ? Duration.zero : elapsed;
  }
}
