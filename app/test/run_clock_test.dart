// 計測の経過時間(RunClock)のテスト。
//
// 端末の時計ではなく、渡された時計(本番では Stopwatch)の値だけで
// 経過時間が決まることを、偽の時計で確かめる。
import 'package:flutter_test/flutter_test.dart';
import 'package:kokudo/utils/run_clock.dart';

/// テスト用の時計。[advance] で進めた分だけ値が増える。
class _FakeMonotonic {
  Duration value = const Duration(hours: 5);
  void advance(Duration d) => value += d;
}

void main() {
  late _FakeMonotonic time;
  late RunClock clock;

  setUp(() {
    time = _FakeMonotonic();
    clock = RunClock(now: () => time.value);
  });

  test('始める前の経過時間は0', () {
    expect(clock.hasStarted, isFalse);
    expect(clock.elapsed, Duration.zero);
    expect(clock.elapsedSeconds, 0);
    expect(clock.sinceSegmentStart, Duration.zero);
  });

  test('始めてから進んだ分が経過時間になる', () {
    clock.start();
    time.advance(const Duration(minutes: 3, seconds: 20));
    expect(clock.elapsed, const Duration(minutes: 3, seconds: 20));
    expect(clock.elapsedSeconds, 200);
  });

  test('経過秒数は秒未満を切り捨てる', () {
    clock.start();
    time.advance(const Duration(seconds: 9, milliseconds: 999));
    expect(clock.elapsedSeconds, 9);
    time.advance(const Duration(milliseconds: 1));
    expect(clock.elapsedSeconds, 10);
  });

  test('一時停止している間は経過時間が増えず、再開後はその分を除いて数える', () {
    clock.start();
    time.advance(const Duration(seconds: 10));
    clock.pause();
    expect(clock.isPaused, isTrue);
    time.advance(const Duration(minutes: 5));
    expect(clock.elapsedSeconds, 10);

    clock.resume();
    time.advance(const Duration(seconds: 3));
    expect(clock.elapsedSeconds, 13);
  });

  test('一時停止と再開を何度くり返しても、止めていた時間はすべて除く', () {
    clock.start();
    for (var i = 0; i < 3; i++) {
      time.advance(const Duration(seconds: 60));
      clock.pause();
      time.advance(const Duration(seconds: 30));
      clock.resume();
    }
    expect(clock.elapsedSeconds, 180);
  });

  test('止まっているときの一時停止や、止まっていないときの再開は何もしない', () {
    clock.start();
    time.advance(const Duration(seconds: 10));
    clock.resume(); // 止まっていない
    clock.pause();
    time.advance(const Duration(seconds: 5));
    clock.pause(); // もう止まっている(止めた時刻を上書きしない)
    time.advance(const Duration(seconds: 5));
    clock.resume();
    expect(clock.elapsedSeconds, 10);
  });

  test('一時停止中に終了して pause() がもう一度呼ばれても、止めた時刻は変わらず、再開後も正しく数える', () {
    // 計測画面の流れ: 一時停止 → しばらく後に終了(_finish が pause を呼ぶ)
    // → 保存に失敗して「あとで」 → 再開。
    clock.start();
    time.advance(const Duration(seconds: 40));
    clock.pause(); // 利用者の一時停止
    time.advance(const Duration(minutes: 2));
    clock.pause(); // 終了処理の pause(二重に呼ばれる)
    expect(clock.isPaused, isTrue);
    expect(clock.elapsedSeconds, 40);

    time.advance(const Duration(seconds: 30));
    clock.resume();
    time.advance(const Duration(seconds: 5));
    // 止めていた 2分30秒 はすべて除かれる
    expect(clock.elapsedSeconds, 45);
  });

  test('始める前の一時停止は何もしない', () {
    clock.pause();
    expect(clock.isPaused, isFalse);
    expect(clock.elapsed, Duration.zero);
  });

  test('区間の経過時間は再開のたびに0から数え直し、一時停止中は止まる', () {
    clock.start();
    time.advance(const Duration(seconds: 8));
    expect(clock.sinceSegmentStart, const Duration(seconds: 8));

    clock.pause();
    time.advance(const Duration(seconds: 20));
    expect(clock.sinceSegmentStart, const Duration(seconds: 8));

    clock.resume();
    expect(clock.sinceSegmentStart, Duration.zero);
    time.advance(const Duration(seconds: 4));
    expect(clock.sinceSegmentStart, const Duration(seconds: 4));
  });

  test('もう一度始めると、前の計測の値は捨てる', () {
    clock.start();
    time.advance(const Duration(seconds: 30));
    clock.pause();
    clock.start();
    expect(clock.isPaused, isFalse);
    expect(clock.elapsed, Duration.zero);
    time.advance(const Duration(seconds: 2));
    expect(clock.elapsedSeconds, 2);
  });

  test('引数を渡さなければ本物の時計(Stopwatch)で進む', () async {
    final real = RunClock()..start();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(real.elapsed, greaterThan(Duration.zero));
  });
}
