import 'dart:async';

import 'package:flutter/material.dart';

import '../data/firestore_sync_repository.dart';
import '../data/route_repository.dart';
import '../models/run_draft.dart';
import '../utils/pace_utils.dart';
import 'completion_celebration.dart';

/// [offerRunDraftRestore] が動いている間は true。同時に2回動かさないため
/// (2つのダイアログからそれぞれ追加されないようにする)。
bool _restoreInProgress = false;

/// 前回の計測が途中で終わっていたら(アプリの強制終了・電池切れなど)、
/// その途中経過を記録に追加するかを聞く。
///
/// アプリの起動時(メイン画面を出した直後)に呼ぶ。途中経過が無ければ
/// 何もしない。距離が0kmの途中経過は、聞かずに捨てる。
///
/// 記録は、途中経過に残っている国道(実際に走っていた国道)に追加する。
/// 今挑戦中の国道と違っていてもそのまま追加し、挑戦中の国道は変えない。
/// 国道のデータが見つからないときは、追加できないことを知らせて捨てる。
///
/// 記録に追加したら true を返す(呼び出し元が画面の表示を読み直すため)。
Future<bool> offerRunDraftRestore(
  BuildContext context, {
  RouteRepository? repository,
  bool syncAfterRecord = true,
}) async {
  if (_restoreInProgress) return false;
  _restoreInProgress = true;
  try {
    return await _offerRunDraftRestore(context, repository ?? RouteRepository.instance, syncAfterRecord);
  } finally {
    _restoreInProgress = false;
  }
}

Future<bool> _offerRunDraftRestore(
  BuildContext context,
  RouteRepository repo,
  bool syncAfterRecord,
) async {
  final messenger = ScaffoldMessenger.maybeOf(context);

  RunDraft? loaded;
  try {
    loaded = await repo.loadRunDraft();
  } catch (e) {
    debugPrint('offerRunDraftRestore: 途中経過を読めませんでした: $e');
    return false;
  }
  if (loaded == null) return false;
  final RunDraft draft = loaded;
  if (draft.distanceKm <= 0) {
    await _clearDraftBestEffort(repo);
    return false;
  }

  final route = await repo.getRoute(draft.routeId);
  if (route == null) {
    // 路線データの更新で国道が無くなった、など。進捗の積み上げ先が無い。
    await _clearDraftBestEffort(repo);
    messenger?.showSnackBar(
      const SnackBar(
        content: Text('前回の途中で終わった計測は、国道のデータが見つからないため記録に追加できませんでした。'),
        behavior: SnackBarBehavior.floating,
        duration: Duration(seconds: 6),
      ),
    );
    return false;
  }

  if (!context.mounted) return false;
  final save = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) => AlertDialog(
      title: const Text('途中で終わった計測があります'),
      content: Text(
        '前回の計測が、保存される前に終わっていました。\n\n'
        '${route.name}\n'
        '${draft.distanceKm.toStringAsFixed(2)}km / ${formatDurationClock(draft.durationSeconds)}'
        '(${_formatDateTime(draft.savedAt)} 時点)\n\n'
        'ここまでの記録を${route.name}に追加しますか？',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('捨てる'),
        ),
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const Text('記録に追加する', style: TextStyle(fontWeight: FontWeight.w700)),
        ),
      ],
    ),
  );

  if (save != true) {
    await _clearDraftBestEffort(repo);
    return false;
  }

  final RunDraftRecordResult outcome;
  try {
    outcome = await repo.recordRunDraft(draft);
  } catch (e) {
    debugPrint('offerRunDraftRestore: 記録を追加できませんでした: $e');
    // 途中経過は(トランザクションごと取り消されて)残っているので、
    // 次に開いたときにもう一度聞く。
    messenger?.showSnackBar(
      const SnackBar(
        content: Text('記録を追加できませんでした。次にアプリを開いたときに、もう一度確認します。'),
        behavior: SnackBarBehavior.floating,
        duration: Duration(seconds: 6),
      ),
    );
    return false;
  }

  switch (outcome.status) {
    case RunDraftRecordStatus.alreadyHandled:
      // すでに追加済み、または捨てられていた。二重には追加しない。
      return false;
    case RunDraftRecordStatus.routeMissing:
      messenger?.showSnackBar(
        const SnackBar(
          content: Text('国道のデータが見つからないため、記録に追加できませんでした。'),
          behavior: SnackBarBehavior.floating,
          duration: Duration(seconds: 6),
        ),
      );
      return false;
    case RunDraftRecordStatus.recorded:
      break;
  }

  if (syncAfterRecord) unawaited(FirestoreSyncRepository.instance.syncNow());
  messenger?.showSnackBar(
    SnackBar(
      content: Text('${draft.distanceKm.toStringAsFixed(2)}km を記録に追加しました'),
      behavior: SnackBarBehavior.floating,
      duration: const Duration(seconds: 3),
    ),
  );

  // この記録で国道を走り切っていたら、計測を終えたときと同じお祝いを出す。
  final recordResult = outcome.recordResult;
  if (recordResult != null && recordResult.justCompleted && context.mounted) {
    await handleRouteCompletion(
      context: context,
      completedRoute: route,
      initialResult: recordResult,
      repository: repo,
    );
  }
  return true;
}

Future<void> _clearDraftBestEffort(RouteRepository repo) async {
  try {
    await repo.clearRunDraft();
  } catch (e) {
    debugPrint('offerRunDraftRestore: 途中経過を消せませんでした: $e');
  }
}

String _formatDateTime(DateTime t) {
  final hh = t.hour.toString().padLeft(2, '0');
  final mm = t.minute.toString().padLeft(2, '0');
  return '${formatDate(t)} $hh:$mm';
}
