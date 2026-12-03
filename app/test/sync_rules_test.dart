// 同期の決まり(時刻の書き方、記録と削除の控えの取り込み方)のテスト。
// 設計: docs/sync-redesign.md の 2-2・2-3。
import 'package:flutter_test/flutter_test.dart';
import 'package:kokudo/data/sync/sync_rules.dart';

void main() {
  group('toSyncTimestamp / parseSyncTimestamp', () {
    test('UTC の ISO 8601(末尾 Z)で書く。日本時間の時刻も UTC に直す', () {
      final jst = DateTime.parse('2026-12-01T09:00:00+09:00');
      expect(toSyncTimestamp(jst), '2026-12-01T00:00:00.000Z');
      expect(toSyncTimestamp(DateTime.utc(2026, 12, 1, 0, 0, 0, 123)), '2026-12-01T00:00:00.123Z');
    });

    test('書いた文字列を読み直すと、同じ時刻になる', () {
      final time = DateTime.utc(2026, 12, 1, 7, 30, 15, 250);
      expect(parseSyncTimestamp(toSyncTimestamp(time)), time);
    });

    test('無い・空・読めない時刻は、最も古い時刻として扱う', () {
      expect(parseSyncTimestamp(null), oldestSyncTimestamp);
      expect(parseSyncTimestamp(''), oldestSyncTimestamp);
      expect(parseSyncTimestamp('きのう'), oldestSyncTimestamp);
    });

    test('文字列のままでは順番が狂う形も、DateTime に直して正しく比べる', () {
      // 文字列としては '...10:00:00+09:00' > '...02:00:00Z' だが、時刻としては前。
      final a = parseSyncTimestamp('2026-12-01T10:00:00+09:00'); // UTC 01:00
      final b = parseSyncTimestamp('2026-12-01T02:00:00Z');
      expect(a.isBefore(b), isTrue);
      // 小数点以下の桁数が違っても比べられる
      expect(
        parseSyncTimestamp('2026-12-01T00:00:00.5Z').isAfter(parseSyncTimestamp('2026-12-01T00:00:00.123456Z')),
        isTrue,
      );
    });
  });

  group('decideLogSync: 削除の控え', () {
    const newer = '2026-12-02T00:00:00.000Z';

    test('端末に控えがあれば、記録の方が新しくても消す(時刻にかかわらず控えが勝つ)', () {
      expect(
        decideLogSync(const LogSyncState(localTombstone: true, cloudUpdatedAt: newer)),
        LogSyncAction.delete,
      );
    });

    test('クラウドに控えがあれば、端末の記録の方が新しくても消す', () {
      expect(
        decideLogSync(const LogSyncState(cloudTombstone: true, localUpdatedAt: newer)),
        LogSyncAction.delete,
      );
    });

    test('古いアプリが消した記録を書き戻しても(updated_at なし)、控えが勝つ', () {
      expect(
        decideLogSync(const LogSyncState(cloudTombstone: true, localTombstone: true, cloudUpdatedAt: '')),
        LogSyncAction.delete,
      );
    });

    test('控えが片方にしか無ければ、記録が無くても、控えを両方にそろえるために delete', () {
      expect(decideLogSync(const LogSyncState(localTombstone: true)), LogSyncAction.delete);
      expect(decideLogSync(const LogSyncState(cloudTombstone: true)), LogSyncAction.delete);
    });

    test('控えが両方にあり、記録がどちらにも無ければ、何もしない', () {
      expect(
        decideLogSync(const LogSyncState(localTombstone: true, cloudTombstone: true)),
        LogSyncAction.none,
      );
    });
  });

  group('decideLogSync: 記録の新旧', () {
    const older = '2026-12-01T00:00:00.000Z';
    const newer = '2026-12-02T00:00:00.000Z';

    test('どちらにも無ければ何もしない', () {
      expect(decideLogSync(const LogSyncState()), LogSyncAction.none);
    });

    test('端末にだけあれば送る。クラウドにだけあれば取り込む', () {
      expect(decideLogSync(const LogSyncState(localUpdatedAt: older)), LogSyncAction.pushLocal);
      expect(decideLogSync(const LogSyncState(cloudUpdatedAt: older)), LogSyncAction.takeCloud);
    });

    test('新しい方を採る', () {
      expect(
        decideLogSync(const LogSyncState(localUpdatedAt: older, cloudUpdatedAt: newer)),
        LogSyncAction.takeCloud,
      );
      expect(
        decideLogSync(const LogSyncState(localUpdatedAt: newer, cloudUpdatedAt: older)),
        LogSyncAction.pushLocal,
      );
    });

    test('同じ時刻なら同じ内容とみなし、何もしない', () {
      expect(
        decideLogSync(const LogSyncState(localUpdatedAt: newer, cloudUpdatedAt: '2026-12-02T09:00:00+09:00')),
        LogSyncAction.none,
      );
    });

    test('古いアプリが書いた記録(updated_at なし)より、端末の記録が勝つ', () {
      expect(
        decideLogSync(const LogSyncState(localUpdatedAt: older, cloudUpdatedAt: '')),
        LogSyncAction.pushLocal,
      );
    });

    test('端末の記録も updated_at なし(移行前)で、クラウドも無しなら、同じとみなす', () {
      expect(
        decideLogSync(const LogSyncState(localUpdatedAt: '', cloudUpdatedAt: '')),
        LogSyncAction.none,
      );
    });
  });

  group('isCloudSettingsNewer', () {
    test('クラウドの方が新しければ true。同じ・古い・無いなら false', () {
      const older = '2026-12-01T00:00:00.000Z';
      const newer = '2026-12-02T00:00:00.000Z';
      expect(isCloudSettingsNewer(localUpdatedAt: older, cloudUpdatedAt: newer), isTrue);
      expect(isCloudSettingsNewer(localUpdatedAt: newer, cloudUpdatedAt: newer), isFalse);
      expect(isCloudSettingsNewer(localUpdatedAt: newer, cloudUpdatedAt: older), isFalse);
      expect(isCloudSettingsNewer(localUpdatedAt: newer, cloudUpdatedAt: null), isFalse);
    });
  });
}
