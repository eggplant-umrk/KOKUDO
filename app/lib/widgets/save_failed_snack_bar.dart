import 'package:flutter/material.dart';

/// 保存に失敗したことを知らせる SnackBar(「もう一度」つき)。
///
/// 画面ごとに1つ持ち、画面の dispose で [dismiss] を呼ぶ。画面を閉じた
/// あとに「もう一度」を押せてしまうと、保存の結果を知らせる先も、表示を
/// 読み直す先も無いまま保存だけが走るため、画面と一緒に閉じる。
///
/// 「もう一度」は1回しか反応しない(SnackBarAction の仕様で、押すと
/// SnackBar が閉じ、それ以降は反応しない)。
class SaveFailedSnackBar {
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? _controller;
  bool _open = false;

  /// 失敗を知らせる。例外の中身は出さない(呼び出し側でログにだけ残す)。
  void show(ScaffoldMessengerState messenger, String message, {required VoidCallback onRetry}) {
    final controller = messenger.showSnackBar(
      SnackBar(
        content: Text(message),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 6),
        action: SnackBarAction(label: 'もう一度', onPressed: onRetry),
      ),
    );
    _controller = controller;
    _open = true;
    controller.closed.whenComplete(() {
      if (identical(_controller, controller)) _open = false;
    });
  }

  /// 出したままの知らせを閉じる。画面の dispose から呼ぶ。
  ///
  /// dispose の最中に親(ScaffoldMessenger)の状態を変えないよう、
  /// フレームの終わりに閉じる。
  ///
  /// 描画の途中(dispose はふつうこちら)なら、そのフレームの終わりに閉じる。
  /// 描画の外で呼ばれたときは、次のフレームが来るまで閉じないので、
  /// ensureVisualUpdate でフレームを予定しておく(以前はこれが無く、
  /// ほかに描画が無いと知らせが出たままになっていた)。
  void dismiss() {
    final controller = _controller;
    if (controller == null || !_open) return;
    _open = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      try {
        controller.close();
      } catch (_) {
        // アプリごと閉じられているなど、もう閉じる先が無い。
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }
}
