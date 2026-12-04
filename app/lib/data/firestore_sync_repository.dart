import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';

import '../models/run_log.dart';
import 'account_deletion.dart';
import 'auth_repository.dart';
import 'route_repository.dart';
import 'sync/sync_rules.dart';

/// 端末内SQLite（[RouteRepository]）とクラウドのFirestoreとの同期処理。
///
/// 設計: docs/sync-redesign.md(2章・5章)。
///
/// - 走行記録だけを正とし、進捗の距離・完走は記録から計算する
/// - 記録は1件ずつ、updated_at の新しい方を採る([decideLogSync])
/// - 削除は users/{uid}/deletedRunLogs に控えを残し、控えは常に勝つ
/// - 進捗の文書は、設定(目標の期日・週の回数・始めた日)だけを後勝ちで取り込む
/// - 取り込みは、行ごとに書き込む時点の端末の値と比べて、トランザクションの中で
///   行う([RouteRepository.applyCloudRunLog] など)
///
/// ドキュメントIDは routeId / logId をそのまま使うので、重複はできない。
/// ログインしていない場合は何もしない(syncNow は即座に戻る)。
class FirestoreSyncRepository {
  FirestoreSyncRepository._({FirebaseFirestore? firestore}) : _firestoreOverride = firestore;

  /// テスト用。偽物の Firestore(fake_cloud_firestore)で動かす。
  @visibleForTesting
  FirestoreSyncRepository.forTesting({required FirebaseFirestore firestore}) : _firestoreOverride = firestore;

  /// 差し替えられるようにしてある(テストで [FirestoreSyncRepository.forTesting] を入れる)。
  static FirestoreSyncRepository instance = FirestoreSyncRepository._();

  final FirebaseFirestore? _firestoreOverride;

  /// 使うときに初めて Firestore を取る(作っただけでは Firebase に触らない。
  /// Firebase を初期化しないウィジェットのテストでも、このクラスを作れるように)。
  FirebaseFirestore get _firestore => _firestoreOverride ?? FirebaseFirestore.instance;

  final RouteRepository _routeRepository = RouteRepository.instance;

  /// 実行中の同期と、その持ち主のuid。
  ///
  /// uidを一緒に覚えておくのは、別のユーザーの同期を「自分の同期が済んだ」と
  /// 取り違えないため。Aさんの同期が走っている最中にログアウトしてBさんで
  /// 入り直すと、uidを見ないかぎりBさんの呼び出しにAさんのFutureを返して
  /// しまい、Bさんのデータが1件も降りていないのに完了したように見える。
  Future<void>? _inFlight;
  String? _inFlightUid;

  /// 同期の途中で、もう一度同期してほしいと頼まれた(記録が増えた、など)。
  /// 走っている同期が終わったあとに、もう一度だけ同期する。途中で読んだ
  /// 端末の記録には、その記録が入っていないことがあるため。
  bool _rerunRequested = false;

  /// 続けて同期し直す回数の上限(書き込みが止まらないときに回り続けないため)。
  static const int _maxRuns = 3;

  /// アカウント削除の実行中かどうか。この間の同期は何もせずに戻る。
  /// 待って走らせると、[deleteCloudData] が消したそばからローカルの記録を
  /// クラウドへ書き戻してしまうため。
  bool _deleting = false;

  /// アカウント削除のとき、進行中の同期の終了を待つ上限。
  static const Duration _syncWaitLimit = Duration(seconds: 5);

  /// テスト用。最後の同期で起きた例外(無ければ null)。同期の例外は
  /// 握りつぶしてログに出すだけなので、テストではここで確かめる。
  @visibleForTesting
  Object? lastErrorForTesting;

  /// ログイン中のユーザーについて、ローカル⇔クラウドの同期を1回実行する。
  /// 未ログイン時とアカウント削除中は何もしない。同じユーザーの同期が既に
  /// 進行中なら、その同期が終わったあとにもう一度同期するよう頼み、
  /// それが終わるのを待つ。
  Future<void> syncNow() {
    if (_deleting) return Future<void>.value();
    final uid = AuthRepository.instance.currentUser?.uid;
    if (uid == null) return Future<void>.value();

    final running = _inFlight;
    if (running != null) {
      if (_inFlightUid == uid) {
        _rerunRequested = true;
        return running;
      }
      // 別のユーザーの同期が走っている。終わるのを待ってから自分の分を始める。
      return running.then((_) => syncNow());
    }

    _inFlightUid = uid;
    return _inFlight = _runSyncLoop(uid).whenComplete(() {
      _inFlight = null;
      _inFlightUid = null;
    });
  }

  Future<void> _runSyncLoop(String uid) async {
    for (var run = 0; run < _maxRuns; run++) {
      _rerunRequested = false;
      await _runSync(uid);
      if (!_rerunRequested || _deleting) return;
      if (AuthRepository.instance.currentUser?.uid != uid) return;
    }
  }

  /// 同期の本体。失敗しても呼び出し側は止めない(次の同期でやり直す)ので、
  /// ここで握りつぶしてログに残すだけにする。失敗しても、端末とクラウドの
  /// どちらのデータも消さない(消すのは削除の控えがある記録だけ)。
  Future<void> _runSync(String uid) async {
    try {
      lastErrorForTesting = null;
      // 未ログイン時の記録があれば現在のUIDに移す。
      await _routeRepository.migrateFallbackUserIfNeeded(uid);

      // 1. クラウドを読む(まだ何も書き込まない。移行の「これまでの進捗」に、
      //    書き換える前のクラウドの進捗を使うため)。
      final cloud = await _readCloud(uid);

      // 2. 記録と削除の控えを、1件ずつ取り込み合う。
      await _syncRunLogs(uid, cloud);

      // 3. (初回だけ)移行: これまでの進捗が記録の合計より大きい国道に、
      //    調整の記録を足す。
      final adjustments = await _routeRepository.applySyncMigrationIfNeeded(
        uid,
        cloudProgress: cloud.progress,
      );
      if (adjustments.isNotEmpty) await _pushLogs(uid, adjustments);

      // 4. 進捗: 設定を後勝ちで取り込み、記録から計算し直して、クラウドの
      //    文書(古いアプリが読む)を新しい値にする。
      await _syncProgress(uid, cloud);
    } catch (e, stackTrace) {
      lastErrorForTesting = e;
      debugPrint('FirestoreSyncRepository.syncNow error: $e\n$stackTrace');
    }
  }

  CollectionReference<Map<String, dynamic>> _progressCollection(String uid) =>
      _firestore.collection('users').doc(uid).collection('progress');

  CollectionReference<Map<String, dynamic>> _runLogsCollection(String uid) =>
      _firestore.collection('users').doc(uid).collection('runLogs');

  CollectionReference<Map<String, dynamic>> _deletedRunLogsCollection(String uid) =>
      _firestore.collection('users').doc(uid).collection('deletedRunLogs');

  Future<_CloudState> _readCloud(String uid) async {
    final logs = await _runLogsCollection(uid).get();
    final tombstones = await _deletedRunLogsCollection(uid).get();
    final progress = await _progressCollection(uid).get();
    return _CloudState(
      logs: {for (final doc in logs.docs) doc.id: doc.data()},
      tombstones: {for (final doc in tombstones.docs) doc.id: doc.data()},
      progress: {for (final doc in progress.docs) doc.id: doc.data()},
    );
  }

  /// 500件制限を安全に超えないよう、バッチをチャンク分割してcommitするヘルパー
  Future<void> _commitInBatches(
    List<void Function(WriteBatch batch)> operations,
  ) async {
    const chunkSize = 450;
    for (var i = 0; i < operations.length; i += chunkSize) {
      final batch = _firestore.batch();
      final end = (i + chunkSize < operations.length) ? i + chunkSize : operations.length;
      for (var j = i; j < end; j++) {
        operations[j](batch);
      }
      await batch.commit();
    }
  }

  /// 記録と削除の控えを、log_id ごとに [decideLogSync] で取り込み合う。
  ///
  /// クラウドへの書き込み(送る・消す・控えを置く)をまとめて commit してから、
  /// 端末の送信の印を外す。端末への取り込みは1件ずつ、トランザクションの中で
  /// 端末の値と比べ直して行う。
  Future<void> _syncRunLogs(String uid, _CloudState cloud) async {
    final localLogs = {for (final l in await _routeRepository.syncLogsOf(uid)) l.log.logId: l};
    final localTombstones = {for (final t in await _routeRepository.syncTombstonesOf(uid)) t.logId: t};

    final ids = {...localLogs.keys, ...localTombstones.keys, ...cloud.logs.keys, ...cloud.tombstones.keys};
    final operations = <void Function(WriteBatch batch)>[];
    final pushedLogs = <LocalSyncLog>[];
    final pushedTombstones = <String>[];
    final cloudLogsToTake = <Map<String, Object?>>[];
    final tombstonesToApply = <String, String>{};

    for (final id in ids) {
      final local = localLogs[id];
      final localTombstone = localTombstones[id];
      final cloudLog = cloud.logs[id];
      final cloudTombstone = cloud.tombstones[id];
      final action = decideLogSync(LogSyncState(
        localUpdatedAt: local?.updatedAtRaw,
        cloudUpdatedAt: cloudLog == null ? null : (cloudLog['updated_at'] as String? ?? ''),
        localTombstone: localTombstone != null,
        cloudTombstone: cloudTombstone != null,
      ));
      switch (action) {
        case LogSyncAction.delete:
          // 控えの時刻: クラウドにあればそれ、無ければ端末の控え(UTC にそろえる)。
          final deletedAt = cloudTombstone?['deleted_at'] as String? ??
              toSyncTimestamp(parseSyncTimestamp(localTombstone?.deletedAtRaw));
          if (cloudTombstone == null) {
            final doc = _deletedRunLogsCollection(uid).doc(id);
            operations.add((batch) => batch.set(doc, {'log_id': id, 'user_id': uid, 'deleted_at': deletedAt}));
          }
          if (cloudLog != null) {
            final doc = _runLogsCollection(uid).doc(id);
            operations.add((batch) => batch.delete(doc));
          }
          if (localTombstone == null || local != null) tombstonesToApply[id] = deletedAt;
          if (localTombstone?.pendingPush ?? false) pushedTombstones.add(id);
        case LogSyncAction.pushLocal:
          final doc = _runLogsCollection(uid).doc(id);
          final data = _cloudDataOf(uid, local!);
          operations.add((batch) => batch.set(doc, data));
          pushedLogs.add(local);
        case LogSyncAction.takeCloud:
          cloudLogsToTake.add(cloudLog!);
        case LogSyncAction.none:
          if (local != null && local.pendingPush) pushedLogs.add(local);
          if (localTombstone?.pendingPush ?? false) pushedTombstones.add(id);
      }
    }

    await _commitInBatches(operations);
    for (final local in pushedLogs) {
      await _routeRepository.markRunLogPushed(local.log.logId, local.updatedAtRaw);
    }
    await _routeRepository.markRunLogDeletionsPushed(pushedTombstones);

    for (final entry in tombstonesToApply.entries) {
      await _routeRepository.applyTombstone(uid, entry.key, deletedAtRaw: entry.value);
    }
    for (final data in cloudLogsToTake) {
      await _routeRepository.applyCloudRunLog(uid, data);
    }
  }

  /// 端末の記録を、クラウドへ送る形にする(user_id はログイン中の uid、
  /// updated_at は端末に書いてあるとおり)。
  Map<String, Object?> _cloudDataOf(String uid, LocalSyncLog local) {
    final data = {...local.log.toCloudMap(), 'user_id': uid};
    if (local.updatedAtRaw.isEmpty) {
      data.remove('updated_at');
    } else {
      data['updated_at'] = local.updatedAtRaw;
    }
    return data;
  }

  /// 移行で作った調整の記録を送る。
  Future<void> _pushLogs(String uid, List<RunLog> logs) async {
    final locals = [
      for (final log in logs)
        LocalSyncLog(log: log, updatedAtRaw: toSyncTimestamp(log.updatedAt!), pendingPush: true),
    ];
    await _commitInBatches([
      for (final local in locals)
        (batch) => batch.set(_runLogsCollection(uid).doc(local.log.logId), _cloudDataOf(uid, local)),
    ]);
    for (final local in locals) {
      await _routeRepository.markRunLogPushed(local.log.logId, local.updatedAtRaw);
    }
  }

  /// 進捗の同期。
  ///
  /// 1. クラウドの文書から設定を取り込む(端末に無い国道の行は作る。あれば、
  ///    クラウドの updated_at の方が新しいときだけ)
  /// 2. すべての国道の進捗を、記録から計算し直す
  /// 3. 端末の設定の方が新しい、またはクラウドの距離・完走・完走日が計算した
  ///    値と違う国道の文書を書き直す(古いアプリが読むため)
  Future<void> _syncProgress(String uid, _CloudState cloud) async {
    for (final data in cloud.progress.values) {
      await _routeRepository.applyCloudProgressSettings(uid, data);
    }
    await _routeRepository.recomputeAllProgressOf(uid);

    final operations = <void Function(WriteBatch batch)>[];
    for (final (:progress, :updatedAtRaw) in await _routeRepository.syncProgressOf(uid)) {
      final data = {...progress.toMap(), 'user_id': uid, 'updated_at': updatedAtRaw};
      if (updatedAtRaw.isEmpty) data['updated_at'] = progress.updatedAt.toIso8601String();
      final cloudData = cloud.progress[progress.routeId];
      if (cloudData != null && !_progressDocChanged(cloudData, data)) continue;
      final doc = _progressCollection(uid).doc(progress.routeId);
      operations.add((batch) => batch.set(doc, data));
    }
    await _commitInBatches(operations);
  }

  /// クラウドの進捗の文書を書き直す必要があるか。
  static bool _progressDocChanged(Map<String, Object?> cloud, Map<String, Object?> local) {
    if (isCloudSettingsNewer(
          localUpdatedAt: cloud['updated_at'] as String?,
          cloudUpdatedAt: local['updated_at'] as String?,
        )) {
      return true; // 端末の設定の方が新しい
    }
    final cloudKm = (cloud['current_distance_km'] as num?)?.toDouble();
    final localKm = (local['current_distance_km'] as num).toDouble();
    if (cloudKm == null || (cloudKm - localKm).abs() > 1e-9) return true;
    final cloudCompleted = cloud['is_completed'] == 1 || cloud['is_completed'] == true;
    if (cloudCompleted != (local['is_completed'] == 1)) return true;
    final cloudCompletedAt = cloud['completed_at'] as String?;
    final localCompletedAt = local['completed_at'] as String?;
    if ((cloudCompletedAt == null) != (localCompletedAt == null)) return true;
    if (cloudCompletedAt != null &&
        !parseSyncTimestamp(cloudCompletedAt).isAtSameMomentAs(parseSyncTimestamp(localCompletedAt))) {
      return true;
    }
    return false;
  }

  /// アカウント削除時に、[uid] のクラウド上のデータ(進捗・走行ログ・
  /// 削除の控え・ユーザードキュメント)をすべて消す。
  ///
  /// 認証が消える前(Firebase Authのユーザー削除より前)に呼ぶ必要がある。
  /// ユーザー削除後はセキュリティルールで本人のデータに触れなくなるため。
  /// 同期の途中で消すと消した端から書き戻されるので、同期中は待つ。
  /// ただし待ちっぱなしにはしない。オフラインだと Firestore の
  /// batch.commit() はオンラインに戻るまで完了しないため、走っている同期が
  /// いつまでも終わらないことがある。[_syncWaitLimit] を過ぎたら
  /// syncBusy として中断する(待たずに削除に進むと、その同期の push が
  /// 消したドキュメントを書き戻して、認証だけ消えたデータがクラウドに
  /// 取り残されてしまう)。
  Future<void> deleteCloudData(String uid) async {
    final deadline = DateTime.now().add(_syncWaitLimit);
    while (_inFlight != null) {
      if (!DateTime.now().isBefore(deadline)) {
        throw const AccountDeletionException(AccountDeletionFailure.syncBusy);
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    // 削除している間、同期は何もせずに戻る(消したそばから書き戻さないため)。
    _deleting = true;
    try {
      final operations = <void Function(WriteBatch batch)>[];
      for (final collection in [
        _progressCollection(uid),
        _runLogsCollection(uid),
        _deletedRunLogsCollection(uid),
      ]) {
        final snapshot = await collection.get();
        for (final doc in snapshot.docs) {
          operations.add((batch) => batch.delete(doc.reference));
        }
      }
      operations.add((batch) => batch.delete(_firestore.collection('users').doc(uid)));
      await _commitInBatches(operations);
    } finally {
      _deleting = false;
    }
  }
}

/// 同期の始めに読んだクラウドの状態(文書 ID → 中身)。
class _CloudState {
  const _CloudState({required this.logs, required this.tombstones, required this.progress});

  final Map<String, Map<String, Object?>> logs;
  final Map<String, Map<String, Object?>> tombstones;
  final Map<String, Map<String, Object?>> progress;
}
