import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/firestore_sync_repository.dart';
import '../data/route_repository.dart';
import '../models/national_route.dart';
import '../models/route_checkpoint.dart';
import '../models/user_route_progress.dart';
import '../theme/app_colors.dart';
import '../utils/calories.dart';
import '../utils/distance_input.dart';
import '../utils/pace_utils.dart';
import '../widgets/completion_celebration.dart';
import '../widgets/gradient_button.dart';
import '../widgets/hero_stage.dart';
import '../widgets/load_error_view.dart';
import '../widgets/save_failed_snack_bar.dart';
import '../widgets/route_sign_badge.dart';
import '../widgets/stat_tile.dart';
import 'change_route_screen.dart';

class HomeScreen extends StatefulWidget {
  final VoidCallback onStartRunning;

  const HomeScreen({super.key, required this.onStartRunning});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final RouteRepository _repo = RouteRepository.instance;

  bool _loading = true;

  /// 読み込みに失敗した。読み込み中の表示の代わりに「もう一度読み込む」を出す。
  bool _loadFailed = false;

  /// 手入力の距離を保存している間は true。
  bool _savingManualDistance = false;

  /// 保存の失敗の知らせ。画面を閉じるときに一緒に閉じる。
  final SaveFailedSnackBar _saveFailedSnackBar = SaveFailedSnackBar();

  @override
  void dispose() {
    // 画面を閉じたあとに「もう一度」を押せないよう、知らせも閉じる。
    _saveFailedSnackBar.dismiss();
    super.dispose();
  }
  String? _routeId;
  NationalRoute? _route;
  UserRouteProgress? _progress;
  double _todayKm = 0;
  double _monthKm = 0;
  int _streakDays = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  /// 表示する内容を読み込む。失敗しても例外は外に出さず、
  /// [_loadFailed] を立てて「もう一度読み込む」を出す。
  Future<void> _load() async {
    try {
      final routeId = await _repo.getActiveRouteId();
      final route = routeId == null ? null : await _repo.getRoute(routeId);
      final progress = routeId == null ? null : await _repo.getProgress(routeId);
      final today = await _repo.todayTotalDistanceKm();
      final month = await _repo.monthTotalDistanceKm();
      final streakDays = await _repo.currentStreakDays();
      if (!mounted) return;
      setState(() {
        _routeId = routeId;
        _route = route;
        _progress = progress;
        _todayKm = today;
        _monthKm = month;
        _streakDays = streakDays;
        _loading = false;
        _loadFailed = false;
      });
    } catch (e) {
      debugPrint('HomeScreen: 読み込めませんでした: $e');
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadFailed = true;
      });
    }
  }

  /// 「もう一度読み込む」。読み込み中は受け付けない(連打で読み込みが
  /// 同時に何本も走らないように。_loading は setState の中ですぐ立つ)。
  void _retryLoad() {
    if (_loading) return;
    setState(() {
      _loading = true;
      _loadFailed = false;
    });
    _load();
  }

  Future<void> _handleChangeRoute() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const ChangeRouteScreen()),
    );
    await _load();
  }

  Future<void> _handleChangeTargetEndDate(DateTime value) async {
    final routeId = _routeId;
    if (routeId == null) return;
    setState(() {
      _progress = _progress == null
          ? UserRouteProgress(
              userId: RouteRepository.userId,
              routeId: routeId,
              currentDistanceKm: 0,
              targetEndDate: value,
              startedAt: DateTime.now(),
              updatedAt: DateTime.now(),
            )
          : UserRouteProgress(
              userId: _progress!.userId,
              routeId: _progress!.routeId,
              currentDistanceKm: _progress!.currentDistanceKm,
              targetEndDate: value,
              runsPerWeekGoal: _progress!.runsPerWeekGoal,
              isCompleted: _progress!.isCompleted,
              startedAt: _progress!.startedAt,
              completedAt: _progress!.completedAt,
              clearedCheckpoints: _progress!.clearedCheckpoints,
              updatedAt: DateTime.now(),
            );
    });
    await _repo.updateGoal(
      routeId: routeId,
      targetEndDate: value,
      runsPerWeekGoal: _progress?.runsPerWeekGoal,
    );
  }

  Future<void> _handleChangeRunsPerWeekGoal(int? value) async {
    final routeId = _routeId;
    final progress = _progress;
    if (routeId == null || progress == null) return;
    setState(() {
      _progress = UserRouteProgress(
        userId: progress.userId,
        routeId: progress.routeId,
        currentDistanceKm: progress.currentDistanceKm,
        targetEndDate: progress.targetEndDate,
        runsPerWeekGoal: value,
        isCompleted: progress.isCompleted,
        startedAt: progress.startedAt,
        completedAt: progress.completedAt,
        clearedCheckpoints: progress.clearedCheckpoints,
        updatedAt: DateTime.now(),
      );
    });
    await _repo.updateGoal(
      routeId: routeId,
      targetEndDate: progress.targetEndDate,
      runsPerWeekGoal: value,
    );
  }

  /// GPS計測を使わず、後から走行距離だけを手動で記録するためのボトムシートを開く。
  /// 記録の仕組み自体はランニング計測画面の終了時([RouteRepository.recordRun])と
  /// 共通で、消費カロリーも同じ簡易換算(距離km × 62)を用いる。
  Future<void> _handleAddDistanceManually() async {
    final routeId = _routeId;
    final route = _route;
    if (routeId == null || route == null) return;

    final result = await showModalBottomSheet<({double distanceKm, int durationSeconds})>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(AppColors.radiusLg)),
      ),
      builder: (sheetContext) => const _AddDistanceSheet(),
    );
    if (result == null || result.distanceKm <= 0 || !mounted) return;
    await _saveManualDistance(
      routeId: routeId,
      route: route,
      distanceKm: result.distanceKm,
      durationSeconds: result.durationSeconds,
    );
  }

  /// 手入力の距離を保存する。
  ///
  /// 失敗したら、黙って終わらせずに SnackBar で知らせ、「もう一度」で
  /// 同じ内容を保存し直せるようにする。保存(recordRun)は1つの
  /// トランザクションなので、失敗したときは何も変わっていない。そのため
  /// 同期は呼ばず、表示も読み直さない(今の表示が保存されている内容のまま)。
  Future<void> _saveManualDistance({
    required String routeId,
    required NationalRoute route,
    required double distanceKm,
    required int durationSeconds,
  }) async {
    // 保存中にもう一度呼ばれても(「もう一度」の連打など)、二重に保存しない。
    if (_savingManualDistance || !mounted) return;
    _savingManualDistance = true;
    final RunRecordResult recordResult;
    // try で囲むのは保存だけ。保存に成功したあとの処理(お祝い・同期・
    // 読み直し)で起きた例外を「保存の失敗」と扱い、「もう一度」で同じ
    // 記録を二重に追加しないようにするため。
    try {
      recordResult = await _repo.recordRun(
        routeId: routeId,
        distanceKm: distanceKm,
        durationSeconds: durationSeconds,
        caloriesBurned: estimateCaloriesKcal(distanceKm),
      );
    } catch (e) {
      debugPrint('HomeScreen: 手入力の距離を保存できませんでした: $e');
      if (!mounted) return;
      _saveFailedSnackBar.show(
        ScaffoldMessenger.of(context),
        '${distanceKm.toStringAsFixed(2)}km を追加できませんでした。もう一度お試しください。',
        onRetry: () => _saveManualDistance(
          routeId: routeId,
          route: route,
          distanceKm: distanceKm,
          durationSeconds: durationSeconds,
        ),
      );
      return;
    } finally {
      _savingManualDistance = false;
    }

    if (!mounted) return;
    // 手動の追加でも完走しうるので、計測で完走したときと同じ演出・残距離引き継ぎを出す。
    if (recordResult.justCompleted) {
      await handleRouteCompletion(
        context: context,
        completedRoute: route,
        initialResult: recordResult,
        repository: _repo,
      );
      if (!mounted) return;
    }

    // 引き継ぎ先も含めてローカル表示を更新し、クラウドへ上げる。
    // 失敗しても次回の同期で拾われるので、ここでは待たない。
    unawaited(FirestoreSyncRepository.instance.syncNow());
    await _load();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('${distanceKm.toStringAsFixed(2)}km を追加しました'),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  /// 挑戦する国道がまだ決まっていないときの表示。
  ///
  /// 起動時なら [RouteSetupGate] が先に選ばせるのでここには来ないが、
  /// アプリを開いたまま路線を完走すると次が未選択になるため、その受け皿。
  Widget _buildNoRouteState() {
    return Container(
      color: AppColors.bgSurface,
      // 横向きや画面の小さい端末でもはみ出さないよう、スクロールできる形にする。
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const RouteSignBadge(
                routeNumber: null,
                size: 72,
                fontSize: 26,
                color: AppColors.routeInactive,
              ),
              const SizedBox(height: 20),
              const Text(
                '挑戦する国道が決まっていません',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w900,
                  color: AppColors.textPrimary,
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                '走った距離を積み上げる国道を選ぶと、ここに進捗が出ます。',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: AppColors.textSecondary, height: 1.6),
              ),
              const SizedBox(height: 24),
              SizedBox(
                width: double.infinity,
                child: GradientButton(
                  height: 48,
                  onPressed: _handleChangeRoute,
                  child: const Text(
                    '国道を選ぶ',
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w800,
                      fontSize: 15,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return Container(
        color: AppColors.bgSurface,
        child: const Center(child: CircularProgressIndicator(color: AppColors.routeSignBlue)),
      );
    }
    if (_loadFailed) {
      return ColoredBox(
        color: AppColors.bgSurface,
        child: LoadErrorView(message: 'ホームの内容を読み込めませんでした。', onRetry: _retryLoad),
      );
    }
    if (_route == null) return _buildNoRouteState();

    final route = _route!;
    final currentDistanceKm = _progress?.currentDistanceKm ?? 0;
    final targetEndDate = _progress?.targetEndDate ?? DateTime.now().add(const Duration(days: 90));
    final runsPerWeekGoal = _progress?.runsPerWeekGoal;

    RouteCheckpoint? nextCheckpoint;
    for (final c in route.checkpoints) {
      if (c.distanceKmFromStart > currentDistanceKm) {
        nextCheckpoint = c;
        break;
      }
    }
    // 次に目指すものを1つだけ出す。チェックポイントが登録されていない路線
    // (大半がそう)では、残り距離がまだ十分あるのに「まもなくゴール」と
    // 出てしまっていたため、本当に近いときだけそう言うようにした。
    final remainingKm = route.totalDistanceKm - currentDistanceKm;
    final String progressLabel;
    if (nextCheckpoint != null) {
      final toNextKm = nextCheckpoint.distanceKmFromStart - currentDistanceKm;
      progressLabel = '次は${nextCheckpoint.name} あと${toNextKm.toStringAsFixed(1)}km';
    } else if (remainingKm <= 0.05) {
      progressLabel = 'ゴール！完走おめでとう';
    } else if (remainingKm < 1) {
      progressLabel = 'まもなくゴール！ あと${(remainingKm * 1000).round()}m';
    } else {
      progressLabel = 'ゴールまであと ${remainingKm.toStringAsFixed(1)}km';
    }

    return Container(
      color: AppColors.bgSurface,
      child: Column(
        children: [
          Expanded(
            child: HeroStage(
              route: route,
              currentDistanceKm: currentDistanceKm,
              targetEndDate: targetEndDate,
              runsPerWeekGoal: runsPerWeekGoal,
              onChangeTargetEndDate: _handleChangeTargetEndDate,
              onChangeRunsPerWeekGoal: _handleChangeRunsPerWeekGoal,
              onChangeRoute: _handleChangeRoute,
              progressLabel: progressLabel,
              streakDays: _streakDays,
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 10, 20, 20),
              child: Column(
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: StatTile(
                          label: '本日の走行距離',
                          value: formatKm(_todayKm, digits: 2),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: StatTile(
                          label: '今月の総走行距離',
                          value: formatKm(_monthKm),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  GradientButton(
                    onPressed: widget.onStartRunning,
                    height: 54,
                    boxShadow: const [
                      BoxShadow(color: Color(0x6122588E), blurRadius: 26, offset: Offset(0, 10)),
                    ],
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.play_arrow, color: Colors.white, size: 20),
                        SizedBox(width: 8),
                        Text(
                          'ランニング開始',
                          style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w900),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 6),
                  TextButton.icon(
                    onPressed: _handleAddDistanceManually,
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    icon: const Icon(Icons.add_circle_outline, size: 16, color: AppColors.textSecondary),
                    label: const Text(
                      '走行距離を手動で追加',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppColors.textSecondary),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// [_HomeScreenState._handleAddDistanceManually] から開く、走行距離(km)だけを
/// 手動入力するためのボトムシート。GPS計測なしで、あとから距離を記録したい
/// ケース(トレッドミルで走った、記録を忘れていた等)向けの簡易入力。
class _AddDistanceSheet extends StatefulWidget {
  const _AddDistanceSheet();

  @override
  State<_AddDistanceSheet> createState() => _AddDistanceSheetState();
}

class _AddDistanceSheetState extends State<_AddDistanceSheet> {
  final _formKey = GlobalKey<FormState>();
  final _distanceController = TextEditingController();
  final _minutesController = TextEditingController();
  final _secondsController = TextEditingController();

  @override
  void dispose() {
    _distanceController.dispose();
    _minutesController.dispose();
    _secondsController.dispose();
    super.dispose();
  }

  void _submit() {
    if (!_formKey.currentState!.validate()) return;
    // validate を通っているので、ここで読めないことは無い。
    final distanceKm = DistanceInput.parse(_distanceController.text)!;
    final minutes = int.tryParse(_minutesController.text.trim()) ?? 0;
    final seconds = int.tryParse(_secondsController.text.trim()) ?? 0;
    final durationSeconds = minutes * 60 + seconds;
    Navigator.of(context).pop((distanceKm: distanceKm, durationSeconds: durationSeconds));
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.fromLTRB(20, 16, 20, MediaQuery.of(context).viewInsets.bottom + 20),
        child: Form(
          key: _formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 16),
                  decoration: BoxDecoration(
                    color: AppColors.borderSubtle,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const Text(
                '走行距離を追加',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900, color: AppColors.textPrimary),
              ),
              const SizedBox(height: 4),
              const Text(
                'アプリ外で走った距離を、あとから記録に追加できます',
                style: TextStyle(fontSize: 12, color: AppColors.textTertiary),
              ),
              const SizedBox(height: 16),
              TextFormField(
                controller: _distanceController,
                autofocus: true,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                inputFormatters: [DistanceInputFormatter()],
                decoration: InputDecoration(
                  hintText: '例: 5.2',
                  suffixText: 'km',
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(AppColors.radiusSm)),
                ),
                validator: DistanceInput.validate,
              ),
              const SizedBox(height: 16),
              const Text(
                '所要時間(任意)',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppColors.textSecondary),
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: TextFormField(
                      controller: _minutesController,
                      keyboardType: TextInputType.number,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      decoration: InputDecoration(
                        hintText: '0',
                        suffixText: '分',
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(AppColors.radiusSm)),
                      ),
                      validator: (value) {
                        final trimmed = (value ?? '').trim();
                        if (trimmed.isEmpty) return null;
                        final parsed = int.tryParse(trimmed);
                        if (parsed == null || parsed < 0) return '正しい分数を入力してください';
                        return null;
                      },
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: TextFormField(
                      controller: _secondsController,
                      keyboardType: TextInputType.number,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      decoration: InputDecoration(
                        hintText: '0',
                        suffixText: '秒',
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(AppColors.radiusSm)),
                      ),
                      validator: (value) {
                        final trimmed = (value ?? '').trim();
                        if (trimmed.isEmpty) return null;
                        final parsed = int.tryParse(trimmed);
                        if (parsed == null || parsed < 0 || parsed > 59) return '0〜59の範囲で入力してください';
                        return null;
                      },
                      onFieldSubmitted: (_) => _submit(),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              GradientButton(
                onPressed: _submit,
                height: 50,
                child: const Text(
                  '追加する',
                  style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w900),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
