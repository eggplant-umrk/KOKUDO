// 計測の距離の積み上げ(RunDistanceTracker)と距離の計算(haversine)のテスト。
//
// GPS の誤差や飛びの除外は実機でしか起きない状況が多いので、基準値の
// 境界をここで固定しておく。
import 'package:flutter_test/flutter_test.dart';
import 'package:kokudo/utils/geo_utils.dart';
import 'package:kokudo/utils/run_distance_tracker.dart';

/// テストの基準点(東京駅付近)。
const double _baseLat = 35.681236;
const double _baseLng = 139.767125;

/// 緯度1度あたりのメートル(haversine と同じ地球半径 6371km から求めた値)。
const double _metersPerDegreeLat = 111194.9266;

final DateTime _t0 = DateTime(2026, 12, 1, 7, 0, 0);

/// 基準点から北へ [metersNorth] 進んだ位置の位置情報を作る。
GpsFix _fix({
  double metersNorth = 0,
  double accuracy = 5,
  Duration at = Duration.zero,
}) {
  return GpsFix(
    latitude: _baseLat + metersNorth / _metersPerDegreeLat,
    longitude: _baseLng,
    accuracyMeters: accuracy,
    timestamp: _t0.add(at),
  );
}

/// ウォームアップを過ぎたことにする経過時間。
const Duration _afterWarmUp = Duration(seconds: 10);

void main() {
  group('haversineDistanceMeters', () {
    test('同じ地点なら0m', () {
      expect(haversineDistanceMeters(_baseLat, _baseLng, _baseLat, _baseLng), 0);
    });

    test('緯度1度はおよそ111.2km', () {
      expect(haversineDistanceMeters(35, 139, 36, 139), closeTo(111195, 1));
    });

    test('赤道上の経度1度もおよそ111.2km', () {
      expect(haversineDistanceMeters(0, 0, 0, 1), closeTo(111195, 1));
    });

    test('向きを入れ替えても同じ距離', () {
      final a = haversineDistanceMeters(35.68, 139.76, 34.70, 135.49);
      final b = haversineDistanceMeters(34.70, 135.49, 35.68, 139.76);
      expect(a, closeTo(b, 0.001));
    });

    test('テスト用の北へのずらし方が実際の距離と合っている', () {
      final fix = _fix(metersNorth: 100);
      expect(haversineDistanceMeters(_baseLat, _baseLng, fix.latitude, fix.longitude), closeTo(100, 0.01));
    });
  });

  group('RunDistanceTracker: 計測開始直後', () {
    test('開始・再開から5秒未満の位置情報は使わない(基準位置にもしない)', () {
      final tracker = RunDistanceTracker();
      expect(
        tracker.addFix(_fix(), sinceSegmentStart: const Duration(milliseconds: 4999)),
        GpsFixResult.warmingUp,
      );
      // 5秒ちょうどからは使う。直前の点は基準にしていないので、これが最初の基準になる。
      expect(
        tracker.addFix(_fix(metersNorth: 300, at: const Duration(seconds: 5)),
            sinceSegmentStart: const Duration(seconds: 5)),
        GpsFixResult.baselineSet,
      );
      expect(tracker.distanceMeters, 0);
    });

    test('開始直後に届いた古い位置が数百m離れていても、距離に入らない', () {
      final tracker = RunDistanceTracker();
      // 端末に残っていた、500m 離れた古い位置
      tracker.addFix(_fix(metersNorth: -500, at: const Duration(minutes: -30)),
          sinceSegmentStart: Duration.zero);
      tracker.addFix(_fix(at: const Duration(seconds: 6)), sinceSegmentStart: const Duration(seconds: 6));
      tracker.addFix(_fix(metersNorth: 20, at: const Duration(seconds: 12)),
          sinceSegmentStart: const Duration(seconds: 12));
      expect(tracker.distanceMeters, closeTo(20, 0.01));
    });
  });

  group('RunDistanceTracker: 精度', () {
    test('精度25mちょうどまでは使い、25mを超えたら使わない', () {
      final tracker = RunDistanceTracker();
      expect(tracker.addFix(_fix(accuracy: 25.01), sinceSegmentStart: _afterWarmUp), GpsFixResult.poorAccuracy);
      expect(tracker.addFix(_fix(accuracy: 25), sinceSegmentStart: _afterWarmUp), GpsFixResult.baselineSet);
    });

    test('精度が NaN や負の値(無効な測位)なら使わない', () {
      final tracker = RunDistanceTracker();
      expect(tracker.addFix(_fix(accuracy: double.nan), sinceSegmentStart: _afterWarmUp), GpsFixResult.poorAccuracy);
      expect(tracker.addFix(_fix(accuracy: -1), sinceSegmentStart: _afterWarmUp), GpsFixResult.poorAccuracy);
    });

    test('精度の悪い点は基準位置にもしない(その点を挟んでも距離は正しく測れる)', () {
      final tracker = RunDistanceTracker();
      tracker.addFix(_fix(), sinceSegmentStart: _afterWarmUp);
      // 200m 飛んだ、精度の悪い点
      expect(
        tracker.addFix(_fix(metersNorth: 200, accuracy: 80, at: const Duration(seconds: 5)),
            sinceSegmentStart: _afterWarmUp),
        GpsFixResult.poorAccuracy,
      );
      expect(
        tracker.addFix(_fix(metersNorth: 30, at: const Duration(seconds: 10)), sinceSegmentStart: _afterWarmUp),
        GpsFixResult.counted,
      );
      expect(tracker.distanceMeters, closeTo(30, 0.01));
    });
  });

  group('RunDistanceTracker: 小さな移動', () {
    test('精度が3m未満のときは、3m未満の移動を加算しない', () {
      final tracker = RunDistanceTracker();
      tracker.addFix(_fix(accuracy: 2), sinceSegmentStart: _afterWarmUp);
      expect(
        tracker.addFix(_fix(metersNorth: 2.99, accuracy: 2, at: const Duration(seconds: 2)),
            sinceSegmentStart: _afterWarmUp),
        GpsFixResult.tooSmall,
      );
      expect(
        tracker.addFix(_fix(metersNorth: 3.01, accuracy: 2, at: const Duration(seconds: 3)),
            sinceSegmentStart: _afterWarmUp),
        GpsFixResult.counted,
      );
      expect(tracker.distanceMeters, closeTo(3.01, 0.01));
    });

    test('精度が3mより悪いときは、精度の値より小さい移動を加算しない', () {
      final tracker = RunDistanceTracker();
      tracker.addFix(_fix(accuracy: 10), sinceSegmentStart: _afterWarmUp);
      expect(
        tracker.addFix(_fix(metersNorth: 9.9, accuracy: 10, at: const Duration(seconds: 3)),
            sinceSegmentStart: _afterWarmUp),
        GpsFixResult.tooSmall,
      );
      expect(
        tracker.addFix(_fix(metersNorth: 10.1, accuracy: 10, at: const Duration(seconds: 4)),
            sinceSegmentStart: _afterWarmUp),
        GpsFixResult.counted,
      );
    });

    test('加算しなかった小さな移動は捨てずに、基準からの距離が閾値を超えたらまとめて加算する', () {
      final tracker = RunDistanceTracker();
      tracker.addFix(_fix(), sinceSegmentStart: _afterWarmUp);
      for (var i = 1; i <= 4; i++) {
        // 1m ずつ進む(精度5m なので、どれも単独では閾値に届かない)
        tracker.addFix(_fix(metersNorth: i.toDouble(), at: Duration(seconds: i)), sinceSegmentStart: _afterWarmUp);
      }
      expect(tracker.distanceMeters, 0);
      tracker.addFix(_fix(metersNorth: 6, at: const Duration(seconds: 6)), sinceSegmentStart: _afterWarmUp);
      expect(tracker.distanceMeters, closeTo(6, 0.01));
    });

    test('止まっている間の誤差のふらつき(精度の範囲内)は距離に入らない', () {
      final tracker = RunDistanceTracker();
      tracker.addFix(_fix(accuracy: 8), sinceSegmentStart: _afterWarmUp);
      const jitter = [4.0, -5.0, 6.0, -3.0, 7.5, -7.0];
      for (var i = 0; i < jitter.length; i++) {
        tracker.addFix(
          _fix(metersNorth: jitter[i], accuracy: 8, at: Duration(seconds: i + 1)),
          sinceSegmentStart: _afterWarmUp,
        );
      }
      expect(tracker.distanceMeters, 0);
    });
  });

  group('RunDistanceTracker: ありえない速度', () {
    test('12m/s 以下なら加算し、12m/s を超えたら使わない', () {
      final ok = RunDistanceTracker();
      ok.addFix(_fix(), sinceSegmentStart: _afterWarmUp);
      // 59.5m / 5秒 = 11.9m/s
      expect(
        ok.addFix(_fix(metersNorth: 59.5, at: const Duration(seconds: 5)), sinceSegmentStart: _afterWarmUp),
        GpsFixResult.counted,
      );

      final tooFast = RunDistanceTracker();
      tooFast.addFix(_fix(), sinceSegmentStart: _afterWarmUp);
      // 61m / 5秒 = 12.2m/s
      expect(
        tooFast.addFix(_fix(metersNorth: 61, at: const Duration(seconds: 5)), sinceSegmentStart: _afterWarmUp),
        GpsFixResult.implausibleSpeed,
      );
      expect(tooFast.distanceMeters, 0);
    });

    test('測位の時刻が進んでいない・戻っている点は使わない', () {
      final tracker = RunDistanceTracker();
      tracker.addFix(_fix(at: const Duration(seconds: 10)), sinceSegmentStart: _afterWarmUp);
      expect(
        tracker.addFix(_fix(metersNorth: 10, at: const Duration(seconds: 10)), sinceSegmentStart: _afterWarmUp),
        GpsFixResult.implausibleSpeed,
      );
      expect(
        tracker.addFix(_fix(metersNorth: 10, at: const Duration(seconds: 9)), sinceSegmentStart: _afterWarmUp),
        GpsFixResult.implausibleSpeed,
      );
      expect(tracker.distanceMeters, 0);
    });

    test('一度だけ飛んだ点は無視され、次の正しい点からは普通に測れる', () {
      final tracker = RunDistanceTracker();
      tracker.addFix(_fix(), sinceSegmentStart: _afterWarmUp);
      tracker.addFix(_fix(metersNorth: 500, at: const Duration(seconds: 3)), sinceSegmentStart: _afterWarmUp);
      expect(
        tracker.addFix(_fix(metersNorth: 15, at: const Duration(seconds: 6)), sinceSegmentStart: _afterWarmUp),
        GpsFixResult.counted,
      );
      expect(tracker.distanceMeters, closeTo(15, 0.01));
    });

    test('速すぎる点が3回続いたら、基準位置を置き直す(距離は加算しない)', () {
      final tracker = RunDistanceTracker();
      tracker.addFix(_fix(), sinceSegmentStart: _afterWarmUp);
      // 基準位置から 300m 離れた場所で、正しい位置情報が続くとする
      expect(
        tracker.addFix(_fix(metersNorth: 300, at: const Duration(seconds: 1)), sinceSegmentStart: _afterWarmUp),
        GpsFixResult.implausibleSpeed,
      );
      expect(
        tracker.addFix(_fix(metersNorth: 305, at: const Duration(seconds: 2)), sinceSegmentStart: _afterWarmUp),
        GpsFixResult.implausibleSpeed,
      );
      expect(
        tracker.addFix(_fix(metersNorth: 310, at: const Duration(seconds: 3)), sinceSegmentStart: _afterWarmUp),
        GpsFixResult.baselineReset,
      );
      expect(tracker.distanceMeters, 0);
      // 置き直した基準位置(310m 地点)からは普通に測れる
      expect(
        tracker.addFix(_fix(metersNorth: 320, at: const Duration(seconds: 6)), sinceSegmentStart: _afterWarmUp),
        GpsFixResult.counted,
      );
      expect(tracker.distanceMeters, closeTo(10, 0.01));
    });

    test('速すぎる点の回数は、正しい点を受け取ったら数え直す', () {
      final tracker = RunDistanceTracker();
      tracker.addFix(_fix(), sinceSegmentStart: _afterWarmUp);
      tracker.addFix(_fix(metersNorth: 500, at: const Duration(seconds: 1)), sinceSegmentStart: _afterWarmUp);
      tracker.addFix(_fix(metersNorth: 500, at: const Duration(seconds: 2)), sinceSegmentStart: _afterWarmUp);
      expect(
        tracker.addFix(_fix(metersNorth: 10, at: const Duration(seconds: 4)), sinceSegmentStart: _afterWarmUp),
        GpsFixResult.counted,
      );
      // 数え直したので、続けて2回速すぎても置き直しにはならない
      expect(
        tracker.addFix(_fix(metersNorth: 600, at: const Duration(seconds: 5)), sinceSegmentStart: _afterWarmUp),
        GpsFixResult.implausibleSpeed,
      );
      expect(
        tracker.addFix(_fix(metersNorth: 600, at: const Duration(seconds: 6)), sinceSegmentStart: _afterWarmUp),
        GpsFixResult.implausibleSpeed,
      );
    });
  });

  group('RunDistanceTracker: 一時停止と再開', () {
    test('再開すると距離はそのままで、止まっていた間の移動は距離に入らない', () {
      final tracker = RunDistanceTracker();
      tracker.addFix(_fix(), sinceSegmentStart: _afterWarmUp);
      tracker.addFix(_fix(metersNorth: 40, at: const Duration(seconds: 10)), sinceSegmentStart: _afterWarmUp);
      expect(tracker.distanceMeters, closeTo(40, 0.01));

      // 一時停止している間に 1km 移動してから再開した
      tracker.startSegment();
      expect(
        tracker.addFix(_fix(metersNorth: 1040, at: const Duration(minutes: 10)),
            sinceSegmentStart: const Duration(seconds: 2)),
        GpsFixResult.warmingUp,
      );
      expect(
        tracker.addFix(_fix(metersNorth: 1040, at: const Duration(minutes: 11)), sinceSegmentStart: _afterWarmUp),
        GpsFixResult.baselineSet,
      );
      tracker.addFix(
        _fix(metersNorth: 1060, at: const Duration(minutes: 11, seconds: 8)),
        sinceSegmentStart: _afterWarmUp,
      );
      expect(tracker.distanceMeters, closeTo(60, 0.01));
    });
  });

  group('RunDistanceTracker.isStale', () {
    test('60秒未満は知らせず、60秒からは知らせる', () {
      expect(RunDistanceTracker.isStale(const Duration(seconds: 59, milliseconds: 999)), isFalse);
      expect(RunDistanceTracker.isStale(const Duration(seconds: 60)), isTrue);
    });
  });
}
