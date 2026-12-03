import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:meta/meta.dart';

/// 縦向きに固定するのは、画面の短い辺がこれ未満(論理ピクセル)の端末だけ。
///
/// 600 は、Flutter や Android でスマートフォンとタブレットを分ける目安の値。
/// iPad や大きな画面の Android では固定しない。iPad で向きを固定すると、
/// 画面分割(マルチタスク)と両立しないため(iPad の Info.plist は全ての向きを
/// 許したままにしている)。
const double portraitLockMaxShortestSide = 600;

/// 縦向きに固定するべき端末か(画面の短い辺 [shortestSide] で判断する)。
/// 大きさがまだ分からない(0 以下)ときは固定しない(推測で決めない)。
@visibleForTesting
bool shouldLockPortrait(double shortestSide) {
  return shortestSide > 0 && shortestSide < portraitLockMaxShortestSide;
}

/// スマートフォンなら、画面を縦向きに固定する。
///
/// どの画面も縦向きを前提に作っていて、横にすると計測画面などが崩れる
/// (高さが足りず、距離や操作ボタンがはみ出す)。
///
/// 画面の大きさは、起動の直後にはまだ届いていないことがあるので、最初の
/// 描画が終わってから呼ぶ(main で addPostFrameCallback から呼んでいる)。
/// iPhone は Info.plist でも縦向きだけにしている。Web やデスクトップでは
/// 呼んでも何も起きない。
Future<void> lockPortraitOnPhones() async {
  final dispatcher = WidgetsBinding.instance.platformDispatcher;
  final view = dispatcher.implicitView ?? (dispatcher.views.isEmpty ? null : dispatcher.views.first);
  if (view == null || view.devicePixelRatio <= 0) return;
  final shortestSide = view.physicalSize.shortestSide / view.devicePixelRatio;
  if (!shouldLockPortrait(shortestSide)) return;
  await SystemChrome.setPreferredOrientations(const [DeviceOrientation.portraitUp]);
}
