/// 同期の決まり(時刻の書き方と、走行記録・削除の控えの取り込み方)。
///
/// 設計: docs/sync-redesign.md の 2-2・2-3。
/// Flutter にも DB にも依存しない純粋な関数だけを置き、単体テストで固める。
library;

/// 同期で使う時刻を文字列にする(UTC の ISO 8601、末尾は Z)。
///
/// `updated_at` / `deleted_at` は、端末のタイムゾーンによらず比べられるよう、
/// 必ずこの形で保存する。
String toSyncTimestamp(DateTime time) => time.toUtc().toIso8601String();

/// 時刻を持たないもの(古いアプリが書いた記録など)を表す、最も古い時刻。
final DateTime oldestSyncTimestamp = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

/// 同期の時刻の文字列を DateTime にする。比べる前に必ずこれを通す
/// (文字列のまま比べると、Z の有無や小数点以下の桁数で順番が狂う)。
///
/// 無い・空・読めないときは [oldestSyncTimestamp](最も古い)として扱う。
DateTime parseSyncTimestamp(String? raw) {
  if (raw == null || raw.isEmpty) return oldestSyncTimestamp;
  final parsed = DateTime.tryParse(raw);
  return parsed == null ? oldestSyncTimestamp : parsed.toUtc();
}

/// 同じ記録(log_id)の、端末とクラウドの状態。
class LogSyncState {
  const LogSyncState({
    this.localUpdatedAt,
    this.cloudUpdatedAt,
    this.localTombstone = false,
    this.cloudTombstone = false,
  });

  /// 端末にある記録の `updated_at`。端末に記録が無ければ null。
  final String? localUpdatedAt;

  /// クラウドにある記録の `updated_at`。クラウドに記録が無ければ null。
  /// 記録はあるが `updated_at` が無い(古いアプリが書いた)ときは空文字。
  final String? cloudUpdatedAt;

  /// 端末に削除の控えがあるか。
  final bool localTombstone;

  /// クラウドに削除の控えがあるか。
  final bool cloudTombstone;

  bool get hasLocalLog => localUpdatedAt != null;
  bool get hasCloudLog => cloudUpdatedAt != null;
}

/// 記録1件の取り込みで、何をするか。
enum LogSyncAction {
  /// 何もしない(どちらにも無い、または同じもの)。
  none,

  /// 端末の記録をクラウドへ送る。
  pushLocal,

  /// クラウドの記録を端末に取り込む。
  takeCloud,

  /// 消えたものとして扱う(端末とクラウドの記録を消し、控えを両方にそろえる)。
  delete,
}

/// 記録1件の取り込み方を決める。
///
/// - 削除の控えが端末かクラウドのどちらかにあれば、時刻にかかわらず
///   常に消えたものとして扱う(記録の ID は使い回さないので、消した後に
///   同じ ID の記録が新しく作られることはない)
/// - 控えが無ければ、`updated_at` が新しい方を採る。`updated_at` が無い記録は
///   最も古いものとして扱う。同じ時刻なら同じ内容とみなし、何もしない
LogSyncAction decideLogSync(LogSyncState state) {
  if (state.localTombstone || state.cloudTombstone) {
    final nothingLeft = !state.hasLocalLog &&
        !state.hasCloudLog &&
        state.localTombstone &&
        state.cloudTombstone;
    return nothingLeft ? LogSyncAction.none : LogSyncAction.delete;
  }
  if (!state.hasLocalLog && !state.hasCloudLog) return LogSyncAction.none;
  if (!state.hasCloudLog) return LogSyncAction.pushLocal;
  if (!state.hasLocalLog) return LogSyncAction.takeCloud;

  final local = parseSyncTimestamp(state.localUpdatedAt);
  final cloud = parseSyncTimestamp(state.cloudUpdatedAt);
  if (cloud.isAfter(local)) return LogSyncAction.takeCloud;
  if (local.isAfter(cloud)) return LogSyncAction.pushLocal;
  return LogSyncAction.none;
}

/// 進捗の設定(目標の期日・週の回数・始めた日)の後勝ち。
/// クラウドの方が新しければ true(クラウドの設定を取り込む)。
/// 同じ時刻なら端末を残す。
bool isCloudSettingsNewer({required String? localUpdatedAt, required String? cloudUpdatedAt}) {
  return parseSyncTimestamp(cloudUpdatedAt).isAfter(parseSyncTimestamp(localUpdatedAt));
}
