import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:permission_handler/permission_handler.dart' as ph;

import '../data/active_run_session.dart';
import '../data/route_repository.dart';
import '../models/national_route.dart';
import '../models/route_checkpoint.dart';
import '../models/run_draft.dart';
import '../models/run_log.dart';
import '../theme/app_colors.dart';
import '../utils/calories.dart';
import '../utils/pace_utils.dart';
import '../utils/run_clock.dart';
import '../utils/run_distance_tracker.dart';
import '../widgets/completion_celebration.dart';
import '../widgets/gradient_button.dart';
import '../widgets/progress_bar.dart';
import '../widgets/stat_tile.dart';

/// ランニング計測画面。バッテリー消費を抑えるため純黒の背景を使う（OLED対策）。
class RunningScreen extends StatefulWidget {
  final ValueChanged<RunResult> onFinish;

  /// この画面がいま表示されているかどうか。
  ///
  /// 計測中に他のタブへ移ってもStateを保持する（＝画面外に退避させたまま
  /// 生かしておく）ため、初期化時の一度きりの読み込みだけでは、退避中に
  /// 挑戦する国道が変更された場合に古い路線を掴んだままになってしまう。
  /// 再表示されたタイミングを知るためにこのフラグを受け取る。
  final bool isActive;

  const RunningScreen({
    super.key,
    required this.onFinish,
    this.isActive = true,
  });

  @override
  State<RunningScreen> createState() => _RunningScreenState();
}

class _RunningScreenState extends State<RunningScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  static const int _holdToEndMs = 1200;

  /// 計測中に途中経過を端末へ保存する間隔。
  ///
  /// アプリが強制終了されたときに失うのは、最後の保存からこの時間の分だけ
  /// になる。1回の保存は app_settings への1行の書き込みなので、15秒ごと
  /// でも電池や容量への影響は小さい。裏に回るとき・一時停止したときにも
  /// 保存する。
  static const Duration _draftSaveInterval = Duration(seconds: 15);
  // OS側に渡す通知間隔のしきい値。これ未満の移動では位置更新が届かない。
  // 距離に加算するかどうかの判定は RunDistanceTracker が行う。
  static const int _distanceFilterMeters = 3;

  final RouteRepository _repo = RouteRepository.instance;

  bool _loading = true;
  String? _routeId;
  NationalRoute? _route;
  double _startDistanceKm = 0;

  bool _hasStarted = false;
  bool _isPaused = false;
  bool _finishing = false;

  /// 位置情報から走行距離を積み上げる(誤差や飛びの除外もここで行う)。
  final RunDistanceTracker _tracker = RunDistanceTracker();
  double get _distanceKm => _tracker.distanceKm;

  /// 経過時間を測る時計。端末の時計ではなく、時刻の変更に影響されない
  /// 時計で測る。画面の描き直しの回数を数える方式ではないので、アプリが
  /// 裏に回ってタイマーが間引かれても、経過時間は欠けない。
  final RunClock _clock = RunClock();

  /// 開始から現在までの経過秒数（一時停止していた時間は除く）。
  int get _durationSeconds => _clock.elapsedSeconds;

  StreamSubscription<Position>? _positionSub;
  String? _locationError;

  /// 最後に位置情報を受け取った時刻([_clock] の値)。今の区間でまだ
  /// 受け取っていなければ null。
  Duration? _lastFixAt;

  /// 位置情報がしばらく届いていない(受信が止まっているかもしれない)。
  bool _gpsStale = false;

  /// 計測を始めた時刻(途中経過に残す表示用。経過時間の計算には使わない)。
  DateTime? _startedWallAt;

  /// 最後に途中経過を保存した時刻([_clock] の値)。
  Duration? _lastDraftSavedAt;

  /// 書き込み中の途中経過(最後に始めた書き込み。前の書き込みにつないである)。
  ///
  /// [_finish] は、記録を保存する前にこれを待つ。書き込み中の途中経過が、
  /// 記録のトランザクション(途中経過を消す)より後に書き込まれると、
  /// 保存し終えた走りの途中経過が復活し、次に開いたときに二重に記録できて
  /// しまうため。sqflite が受け付けた順に処理することには頼らない。
  Future<void>? _pendingDraftWrite;

  /// 走行記録として保存し終えた。これ以降は途中経過を保存しない
  /// (保存し終えたあとに途中経過が残ると、次に開いたときに二重に
  /// 記録できてしまうため)。
  bool _runSaved = false;

  Timer? _timer;
  late final AnimationController _holdController;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _holdController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: _holdToEndMs),
    )..addStatusListener((status) {
        if (status == AnimationStatus.completed) {
          _finish();
        }
      });
    _load();
  }

  @override
  void didUpdateWidget(covariant RunningScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 非表示から再表示に変わったときは、挑戦する国道が変更されている
    // 可能性があるため読み込み直す。計測を開始したあとは、走行中の路線を
    // 途中ですり替えないよう読み込まない。
    if (!oldWidget.isActive && widget.isActive && !_hasStarted) {
      _load();
    }
  }

  Future<void> _load() async {
    final routeId = await _repo.getActiveRouteId();
    final route = routeId == null ? null : await _repo.getRoute(routeId);
    final progress = routeId == null ? null : await _repo.getProgress(routeId);
    if (!mounted) return;
    setState(() {
      _routeId = routeId;
      _route = route;
      _startDistanceKm = progress?.currentDistanceKm ?? 0;
      _loading = false;
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    // ログアウトなどで計測の途中に破棄される場合も、計測中の登録は外す。
    // 途中経過は直前に保存してある(ログアウトは ActiveRunSession.saveDraftNow
    // を呼んでから行う)。
    if (_hasStarted && !_runSaved) ActiveRunSession.instance.detach();
    _timer?.cancel();
    _positionSub?.cancel();
    _holdController.dispose();
    super.dispose();
  }

  /// アプリが裏に回る・閉じられそうなときは、途中経過をすぐ保存する。
  /// 裏に回ったあとに OS に終了させられても、そこまでの記録を残すため。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(_saveDraft());
    }
  }

  /// 画面の時刻表示を1秒ごとに描き直すだけのタイマー。
  /// 経過時間そのものは [_durationSeconds] が [_clock] から計算するため、
  /// このタイマーが間引かれても記録される時間はずれない。
  /// あわせて、位置情報が届かなくなっていないかを確かめ、
  /// [_draftSaveInterval] ごとに途中経過を保存する。
  void _restartDurationTicker() {
    _timer?.cancel();
    if (!_hasStarted || _isPaused) return;
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      // 見えていない(別のタブを開いている)間は、描き直さない。計測画面は
      // 退避中も生きているので、以前は画面外のまま毎秒描き直していた。
      // 値は更新しておき、再表示されたときの描画で出す(_updateView)。
      _updateView(() => _gpsStale = _isGpsStale());
      final lastSaved = _lastDraftSavedAt;
      if (lastSaved == null || _clock.now - lastSaved >= _draftSaveInterval) {
        unawaited(_saveDraft());
      }
    });
  }

  /// 今の途中経過を端末に保存する。
  ///
  /// 計測が始まっていない・終了の保存が済んだあとは何もしない。保存に
  /// 失敗しても計測は止めない(途中経過が残らないだけで、計測そのものには
  /// 影響しない)。
  ///
  /// 終了の保存処理中([_finishing])も、[force] でなければ何もしない。
  /// 走行記録の保存と同じトランザクションで途中経過を消すので、その後ろに
  /// 途中経過の書き込みが割り込むと(保存中にアプリが裏に回ったときなど)、
  /// 保存し終えた走りの途中経過が残り、次に開いたときに二重に記録できて
  /// しまう。保存に失敗したときだけ、[force] で残す。
  ///
  /// 書き込みは [_pendingDraftWrite] に順につなぎ、前の書き込みが終わって
  /// から次を始める。[_finish] は記録を保存する前にこれを待つ。
  Future<void> _saveDraft({bool force = false}) {
    final routeId = _routeId;
    final startedWallAt = _startedWallAt;
    if (!_hasStarted || _runSaved || routeId == null || startedWallAt == null) {
      return Future<void>.value();
    }
    if (_finishing && !force) return Future<void>.value();
    _lastDraftSavedAt = _clock.now;
    // 書き込む値は、呼ばれた時点のものに決めておく。
    final draft = RunDraft(
      routeId: routeId,
      distanceKm: _distanceKm,
      durationSeconds: _durationSeconds,
      startedAt: startedWallAt,
      savedAt: DateTime.now(),
    );
    final write = _writeDraft(draft, after: _pendingDraftWrite);
    _pendingDraftWrite = write;
    return write;
  }

  /// [draft] を端末に書き込む。[after] があれば、その書き込みが終わってから
  /// 書き込む。
  ///
  /// この Future は失敗で終わらない。前の書き込みの失敗も、この書き込みの
  /// 失敗もここで捕まえる。失敗した Future が [_pendingDraftWrite] に残ると、
  /// 次の書き込みや [_finish] の await に例外が伝わり、終了処理が止まって
  /// しまうため。
  Future<void> _writeDraft(RunDraft draft, {Future<void>? after}) async {
    if (after != null) {
      try {
        await after;
      } catch (_) {
        // 前の書き込みの失敗は、その書き込みの側で記録済み。ここでは次へ進む。
      }
    }
    try {
      await _repo.saveRunDraft(draft);
    } catch (e) {
      debugPrint('RunningScreen: 途中経過を保存できませんでした: $e');
    }
  }

  /// 途中経過を消す。0kmで終えたとき(記録するものが無いとき)に呼ぶ。
  Future<void> _clearDraft() async {
    try {
      await _repo.clearRunDraft();
    } catch (e) {
      // 消せなくても、次に開いたときに「記録しますか」と聞かれるだけ。
      debugPrint('RunningScreen: 途中経過を消せませんでした: $e');
    }
  }

  /// 位置情報が [RunDistanceTracker.staleFixWarningAfter] 以上届いていないか。
  /// 今の区間でまだ1つも届いていなければ、区間の始まりから数える。
  bool _isGpsStale() {
    final lastFixAt = _lastFixAt;
    final sinceLastFix = lastFixAt == null ? _clock.sinceSegmentStart : _clock.now - lastFixAt;
    return RunDistanceTracker.isStale(sinceLastFix);
  }

  /// 位置情報サービスの有効化・権限を確認する。
  /// 問題があれば `_locationError` にメッセージをセットして false を返す。
  Future<bool> _ensureLocationReady() async {
    final serviceEnabled = await Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) {
      if (mounted) {
        setState(() => _locationError = '位置情報サービスがオフになっています。端末の設定でオンにしてください。');
      }
      return false;
    }

    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }
    if (permission == LocationPermission.denied || permission == LocationPermission.deniedForever) {
      if (mounted) {
        setState(() => _locationError = '位置情報の利用が許可されていません。設定アプリから許可してください。');
      }
      return false;
    }

    if (mounted) {
      setState(() => _locationError = null);
    }
    return true;
  }

  /// 計測中の常駐通知を出すための許可を求める(Android 13 以降で必要)。
  ///
  /// Android 13 からは、アプリが明示的に許可を取らないと通知が一切表示
  /// されない。フォアグラウンドサービス自体は通知なしでも動くので計測は
  /// 続くが、「画面を消しても計測が続いている」ことをユーザーが知る手段が
  /// 無くなる。Play の審査でも、位置情報を使うフォアグラウンドサービスは
  /// ユーザーが認識できる状態で動くことを求められる。
  ///
  /// 断られても計測は止めない。通知が出ないだけで、距離の記録には影響しない。
  /// Android 12 以前では許可の概念が無く、即座に granted が返る。
  Future<void> _requestNotificationPermissionIfNeeded() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      final status = await ph.Permission.notification.status;
      if (status.isDenied) {
        await ph.Permission.notification.request();
      }
    } catch (_) {
      // 許可の確認に失敗しても、計測を始められなくする理由にはならない。
    }
  }

  /// 画面を消したりアプリを切り替えたりしても計測が止まらないよう、
  /// プラットフォームごとの設定を組み立てる。
  ///
  /// Android: 位置ストリームの購読中だけフォアグラウンドサービスを動かす。
  /// 常駐通知が出るかわりに、画面消灯中もOSにプロセスを殺されずに測位が続く。
  /// このサービスはユーザーが「スタート」を押した時点＝アプリが前面にある
  /// 状態から開始するため、ACCESS_BACKGROUND_LOCATION は不要で、
  /// Google Play のバックグラウンド位置情報の用途申請も発生しない。
  ///
  /// iOS: バックグラウンドでの位置更新を明示的に許可する。fitness を指定すると
  /// OSがランニング用途として扱い、停止時の自動一時停止も無効化しておく。
  LocationSettings _buildLocationSettings() {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      return AndroidSettings(
        accuracy: LocationAccuracy.high,
        distanceFilter: _distanceFilterMeters,
        foregroundNotificationConfig: const ForegroundNotificationConfig(
          notificationTitle: 'KOKUDO で計測中',
          notificationText: '画面を消しても距離を記録し続けます',
          notificationChannelName: 'ランニング計測',
          enableWakeLock: true,
          setOngoing: true,
        ),
      );
    }
    if (!kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.iOS ||
            defaultTargetPlatform == TargetPlatform.macOS)) {
      return AppleSettings(
        accuracy: LocationAccuracy.high,
        distanceFilter: _distanceFilterMeters,
        activityType: ActivityType.fitness,
        pauseLocationUpdatesAutomatically: false,
        showBackgroundLocationIndicator: true,
        allowBackgroundLocationUpdates: true,
      );
    }
    return const LocationSettings(
      accuracy: LocationAccuracy.high,
      distanceFilter: _distanceFilterMeters,
    );
  }

  /// GPSの位置ストリームの購読を開始する。再開時に基準位置をリセットし、
  /// 一時停止していた間の移動分を距離に含めないようにする。
  void _startPositionStream() {
    _positionSub?.cancel();
    _tracker.startSegment();
    _lastFixAt = null;
    _gpsStale = false;
    _positionSub = Geolocator.getPositionStream(
      locationSettings: _buildLocationSettings(),
    ).listen(
      _handlePosition,
      onError: (Object error) {
        if (!mounted) return;
        // 例外の中身(内部のメッセージ)は画面に出さず、ログにだけ残す。
        debugPrint('RunningScreen: 位置情報の取得に失敗しました: $error');
        setState(() => _locationError = '位置情報の取得に失敗しました。電波の届く場所で、しばらくお待ちください。');
      },
      // ストリームが閉じると、それ以降は位置情報が届かず距離が増えない。
      // 黙って止まらないよう、利用者に知らせる(cancel で閉じた場合は呼ばれない)。
      onDone: () {
        if (!mounted) return;
        setState(() => _locationError = '位置情報の受信が止まりました。一時停止してから再開すると、受信をやり直します。');
      },
    );
  }

  /// 新しい位置情報を受け取るたびに、[RunDistanceTracker] に渡して
  /// 走行距離を積み上げる。誤差や飛びの除外は [RunDistanceTracker] が行う。
  void _handlePosition(Position position) {
    if (!mounted) return;
    _lastFixAt = _clock.now;
    _tracker.addFix(
      GpsFix(
        latitude: position.latitude,
        longitude: position.longitude,
        accuracyMeters: position.accuracy,
        timestamp: position.timestamp,
      ),
      sinceSegmentStart: _clock.sinceSegmentStart,
    );
    _updateView(() {
      // 位置情報が届いた = 受信できているので、前に出ていたエラーは消す。
      // 以前は一度エラーが出ると、正常に測れていても最後まで残っていた。
      _locationError = null;
      _gpsStale = false;
    });
  }

  /// 表示に使う値を [update] で変え、見えているときだけ描き直す。
  ///
  /// 見えていない間は描き直さない(値は変えておく)。再表示されるときは、
  /// 親が isActive を変えて作り直すので、そのときの描画で最新の値が出る。
  void _updateView(VoidCallback update) {
    if (widget.isActive) {
      setState(update);
    } else {
      update();
    }
  }

  Future<void> _handleStart() async {
    final ready = await _ensureLocationReady();
    if (!ready) return;
    // 位置情報の許可が済んでから通知の許可を聞く。ダイアログが2つ続けて
    // 出る形になるが、どちらも初回だけなので許容する。
    await _requestNotificationPermissionIfNeeded();
    if (!mounted) return;
    setState(() {
      _hasStarted = true;
      _isPaused = false;
      _clock.start();
      _startedWallAt = DateTime.now();
      _lastDraftSavedAt = null;
    });
    // 計測中であることを設定シート(ログアウト前の確認)に伝える。
    ActiveRunSession.instance.attach(_saveDraft);
    _startPositionStream();
    _restartDurationTicker();
  }

  Future<void> _togglePause() async {
    // 終了の保存処理中は、一時停止・再開を受け付けない。再開されると、
    // 保存している間に位置情報の受信と常駐通知が復活してしまう。
    if (_finishing) return;
    if (_isPaused) {
      final ready = await _ensureLocationReady();
      if (!ready || _finishing || !mounted) return;
      // 一時停止していた時間は経過時間から除かれる(RunClock が管理する)。
      setState(() {
        _clock.resume();
        _isPaused = false;
      });
      _startPositionStream();
    } else {
      setState(() {
        _clock.pause();
        _isPaused = true;
        _gpsStale = false;
      });
      // 購読を止めるとフォアグラウンドサービスも停止し、常駐通知も消える。
      _positionSub?.cancel();
      _positionSub = null;
      unawaited(_saveDraft());
    }
    _restartDurationTicker();
  }

  void _cancelHold() {
    if (!mounted) return;
    if (_holdController.status == AnimationStatus.completed) return;
    _holdController.stop();
    _holdController.value = 0;
  }

  Future<void> _finish() async {
    _holdController.stop();
    _holdController.value = 0;
    if (_finishing) return;
    // setState で描き直し、一時停止ボタンを押せない見た目にする。
    setState(() => _finishing = true);

    _timer?.cancel();
    // 保存している間に経過時間が進まないよう、時計を止める。保存に失敗して
    // 計測画面に戻るときは、一時停止の状態から再開できる。
    // 一時停止中に終了した場合も呼んでよい(RunClock.pause は、止まっている
    // ときは何もせず、止めた時刻も変えない)。
    _clock.pause();
    // 購読を止めるとフォアグラウンドサービスも終了し、常駐通知が消える。
    _positionSub?.cancel();
    _positionSub = null;

    final routeId = _routeId;
    // 記録と画面表示で1秒ずれないよう、ここで一度だけ確定させる。
    final durationSeconds = _durationSeconds;
    final distanceKm = _distanceKm;
    final caloriesBurned = estimateCaloriesKcal(distanceKm);

    // 書き込み中の途中経過があれば、終わるのを待ってから記録する(0kmで
    // 途中経過を消すときも同じ)。_finishing を立てたので、ここから先に
    // 新しい途中経過の書き込みが始まることは無い。
    final pendingDraftWrite = _pendingDraftWrite;
    if (pendingDraftWrite != null) await pendingDraftWrite;

    RunRecordResult? recordResult;
    if (routeId != null && distanceKm > 0) {
      recordResult = await _recordRunWithRetry(
        routeId: routeId,
        distanceKm: distanceKm,
        durationSeconds: durationSeconds,
        caloriesBurned: caloriesBurned,
      );
      if (recordResult == null) {
        // 保存できず、利用者が「あとで」を選んだ。途中経過は端末に残して
        // あるので、一時停止の状態で計測画面に戻す(もう一度終了も、再開もできる)。
        if (mounted) {
          setState(() {
            _finishing = false;
            _isPaused = true;
          });
        }
        return;
      }
    }

    // 記録として保存し終えた(または0kmで保存するものが無い)ので、以後は
    // 途中経過を保存しない。記録したときの途中経過は、記録と同じ
    // トランザクションで消してある(recordRun の clearRunDraft)。
    _runSaved = true;
    if (recordResult == null) await _clearDraft();
    ActiveRunSession.instance.detach();

    final result = RunResult(
      distanceKm: distanceKm,
      durationSeconds: durationSeconds,
      caloriesBurned: caloriesBurned,
      recorded: recordResult != null,
    );

    if (!mounted) return;
    // この一本で国道を走り切ったときの演出（と残距離の引き継ぎ先選択）。
    // ホームへ戻ると計測画面は破棄されるので、戻る前にここで出し切る。
    final route = _route;
    if (recordResult != null && recordResult.justCompleted && route != null) {
      await handleRouteCompletion(
        context: context,
        completedRoute: route,
        initialResult: recordResult,
        repository: _repo,
      );
      if (!mounted) return;
    }
    widget.onFinish(result);
  }

  /// 走行記録を保存する。失敗したら、途中経過を端末に残したうえで、
  /// もう一度試すかを利用者に聞く(黙って捨てない)。
  ///
  /// 保存できたらその結果を、利用者が「あとで」を選んだら null を返す。
  Future<RunRecordResult?> _recordRunWithRetry({
    required String routeId,
    required double distanceKm,
    required int durationSeconds,
    required int caloriesBurned,
  }) async {
    while (true) {
      try {
        return await _repo.recordRun(
          routeId: routeId,
          distanceKm: distanceKm,
          durationSeconds: durationSeconds,
          caloriesBurned: caloriesBurned,
          clearRunDraft: true,
        );
      } catch (e) {
        debugPrint('RunningScreen: 走行記録を保存できませんでした: $e');
        // ここまでの記録を、次に開いたときに追加できるよう残しておく。
        // トランザクションごと取り消されているので、二重にはならない。
        await _saveDraft(force: true);
        if (!mounted) return null;
        final retry = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (dialogContext) => AlertDialog(
            title: const Text('記録を保存できませんでした'),
            content: Text(
              '${distanceKm.toStringAsFixed(2)}km の記録を保存できませんでした。もう一度試しますか？\n\n'
              '「あとで」を選んだ場合も、ここまでの記録は端末に残ります。'
              'この画面からもう一度終了するか、次にアプリを開いたときに記録できます。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('あとで'),
              ),
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: const Text('もう一度試す', style: TextStyle(fontWeight: FontWeight.w700)),
              ),
            ],
          ),
        );
        if (retry != true || !mounted) return null;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const ColoredBox(
        color: Colors.black,
        child: Center(child: CircularProgressIndicator(color: AppColors.routeSignBlue)),
      );
    }
    if (_route == null) {
      // 挑戦する国道が決まっていないと、走った距離の積み上げ先が無い。
      // ホームで選んでもらう(ここは完走直後に起きうる)。
      return const ColoredBox(
        color: Colors.black,
        child: Center(
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: 40),
            child: Text(
              'ホーム画面で挑戦する国道を選ぶと計測できます',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white70, fontSize: 14, height: 1.6),
            ),
          ),
        ),
      );
    }

    final route = _route!;
    final caloriesBurned = estimateCaloriesKcal(_distanceKm);
    final currentAbsoluteKm = _startDistanceKm + _distanceKm;

    RouteCheckpoint? nextCheckpoint;
    for (final c in route.checkpoints) {
      if (c.distanceKmFromStart > currentAbsoluteKm) {
        nextCheckpoint = c;
        break;
      }
    }
    var prevCheckpointKm = _startDistanceKm;
    for (final c in route.checkpoints) {
      if (c.distanceKmFromStart <= currentAbsoluteKm) {
        prevCheckpointKm = c.distanceKmFromStart;
      }
    }
    var stepRatio = 1.0;
    if (nextCheckpoint != null) {
      final denom = (nextCheckpoint.distanceKmFromStart - prevCheckpointKm);
      final safeDenom = denom < 0.001 ? 0.001 : denom;
      stepRatio = ((currentAbsoluteKm - prevCheckpointKm) / safeDenom).clamp(0.0, 1.0).toDouble();
    }

    return Container(
      color: Colors.black,
      // 注: ノッチ／ステータスバーの回避は常に画面最上部にあるdev-navが
      // 既に確保しているため、ここではボトム（ホームインジケーター）のみ対応する。
      child: SafeArea(
        top: false,
        child: Column(
          children: [
            _buildMiniStepBar(route, nextCheckpoint, currentAbsoluteKm, stepRatio),
            if (_locationError != null)
              _buildLocationErrorBanner(_locationError!)
            else if (_gpsStale)
              _buildLocationErrorBanner(
                '位置情報が${RunDistanceTracker.staleFixWarningAfter.inSeconds}秒以上更新されていません。'
                '止まっている間は更新されないことがあります。',
              ),
            Expanded(child: _buildRunMain()),
            _buildSubstatusGrid(caloriesBurned),
            _buildControls(),
          ],
        ),
      ),
    );
  }

  Widget _buildMiniStepBar(
    NationalRoute route,
    RouteCheckpoint? nextCheckpoint,
    double currentAbsoluteKm,
    double stepRatio,
  ) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 24, 24, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(
                child: Text(
                  '次のチェックポイント：${nextCheckpoint?.name ?? route.endPoint.label ?? ''}',
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: Colors.white.withValues(alpha: 0.55)),
                ),
              ),
              Text(
                nextCheckpoint != null
                    ? 'あと ${(nextCheckpoint.distanceKmFromStart - currentAbsoluteKm).toStringAsFixed(1)}km'
                    : 'ゴール目前',
                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: Colors.white.withValues(alpha: 0.85)),
              ),
            ],
          ),
          const SizedBox(height: 6),
          AppProgressBar(
            ratio: stepRatio,
            height: 3,
            trackColor: Colors.white.withValues(alpha: 0.14),
            fillGradient: AppColors.routeSignGradient,
          ),
        ],
      ),
    );
  }

  Widget _buildLocationErrorBanner(String message) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: AppColors.dangerBgOnDark,
          borderRadius: BorderRadius.circular(AppColors.radiusSm),
        ),
        child: Row(
          children: [
            const Icon(Icons.location_off, color: AppColors.danger, size: 16),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                message,
                style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: AppColors.danger),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildRunMain() {
    // 端末の文字サイズを大きくしている・画面が小さいときに、96pt の距離などが
    // 入りきらずにはみ出していた。入りきらないときだけ、まとめて縮めて表示する
    // (入りきるときは今までどおりの大きさ)。
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24),
      child: Center(
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: _buildRunMainContent(),
        ),
      ),
    );
  }

  Widget _buildRunMainContent() {
    return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(
                _distanceKm.toStringAsFixed(2),
                style: const TextStyle(
                  fontSize: 96,
                  fontWeight: FontWeight.w900,
                  height: 1,
                  letterSpacing: -2,
                  color: Colors.white,
                ),
              ),
              const SizedBox(width: 6),
              Text(
                'km',
                style: TextStyle(fontSize: 28, fontWeight: FontWeight.w700, color: Colors.white.withValues(alpha: 0.6)),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            formatDurationClock(_durationSeconds),
            style: TextStyle(
              fontSize: 32,
              fontWeight: FontWeight.w700,
              color: Colors.white.withValues(alpha: 0.6),
            ),
          ),
          if (!_hasStarted) ...[
            const SizedBox(height: 18),
            Text(
              'スタートをタップして計測を開始',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Colors.white.withValues(alpha: 0.45)),
            ),
          ],
        ],
    );
  }

  Widget _buildSubstatusGrid(int caloriesBurned) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 0, 24, 20),
      child: Row(
        children: [
          Expanded(
            child: StatTile(
              // 中身は開始からの平均(経過時間 ÷ 距離)なので、それに合わせた名前にする。
              label: '平均ペース',
              value: formatPace(_durationSeconds, _distanceKm),
              valueFontSize: 26,
              dark: true,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: StatTile(
              label: '消費カロリー',
              value: '$caloriesBurned kcal',
              valueFontSize: 26,
              dark: true,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildControls() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 0, 24, 40),
      child: SizedBox(
        height: 76,
        child: !_hasStarted
            ? GradientButton(
                onPressed: _handleStart,
                height: 76,
                child: const Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.play_arrow, color: Colors.white, size: 22),
                    SizedBox(width: 8),
                    Text('スタート', style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w900)),
                  ],
                ),
              )
            : Row(
                children: [
                  _buildPauseButton(),
                  const SizedBox(width: 16),
                  Expanded(child: _buildEndButton()),
                ],
              ),
      ),
    );
  }

  Widget _buildPauseButton() {
    // 終了の保存処理中は押せないようにし、薄く表示して押せないことを示す。
    return GestureDetector(
      onTap: _finishing ? null : _togglePause,
      child: AnimatedOpacity(
        opacity: _finishing ? 0.35 : 1,
        duration: const Duration(milliseconds: 150),
        child: Container(
          width: 76,
          height: 76,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: Colors.white.withValues(alpha: 0.08),
            border: Border.all(color: Colors.white.withValues(alpha: 0.2), width: 2),
          ),
          child: Icon(_isPaused ? Icons.play_arrow : Icons.pause, color: Colors.white, size: 26),
        ),
      ),
    );
  }

  Widget _buildEndButton() {
    return Listener(
      onPointerDown: (_) => _holdController.forward(from: 0),
      onPointerUp: (_) => _cancelHold(),
      onPointerCancel: (_) => _cancelHold(),
      child: AnimatedBuilder(
        animation: _holdController,
        builder: (context, child) {
          return ClipRRect(
            borderRadius: BorderRadius.circular(AppColors.radiusFull),
            child: Container(
              height: 76,
              color: const Color(0x2EE4536A),
              child: Stack(
                alignment: Alignment.center,
                children: [
                  Positioned.fill(
                    child: FractionallySizedBox(
                      widthFactor: _holdController.value,
                      alignment: Alignment.centerLeft,
                      child: Container(color: AppColors.danger.withValues(alpha: 0.22)),
                    ),
                  ),
                  child!,
                ],
              ),
            ),
          );
        },
        // 高さ76に2行を入れているので、文字サイズが大きいと入りきらない
        // (3倍で 45+2+33=80)。入りきらないときだけ縮める。
        child: const FittedBox(
          fit: BoxFit.scaleDown,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('終了', style: TextStyle(color: AppColors.danger, fontWeight: FontWeight.w900, fontSize: 15)),
              SizedBox(height: 2),
              Text(
                '長押しで確定',
                style: TextStyle(color: AppColors.danger, fontWeight: FontWeight.w600, fontSize: 11),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
