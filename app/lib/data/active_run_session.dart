import 'package:flutter/foundation.dart';

/// 今、計測中かどうかを、計測画面の外(設定シートなど)に伝える。
///
/// 計測画面は別のタブに移っても裏で生きているので、ホーム画面の設定
/// シートからは計測中かどうかが見えない。ログアウトの前に確認を出すために、
/// 計測画面がここに「計測中」と登録する。
class ActiveRunSession {
  ActiveRunSession._();

  static final ActiveRunSession instance = ActiveRunSession._();

  final ValueNotifier<bool> _active = ValueNotifier<bool>(false);
  Future<void> Function()? _saveDraft;

  /// 計測中なら true。
  ValueListenable<bool> get active => _active;

  bool get isActive => _active.value;

  /// 計測画面が、計測を始めたときに呼ぶ。[saveDraft] には、その時点の
  /// 途中経過を端末に保存する処理を渡す(ログアウトの直前などに呼ばれる)。
  void attach(Future<void> Function() saveDraft) {
    _saveDraft = saveDraft;
    _active.value = true;
  }

  /// 計測画面が、計測を終えたとき・破棄されるときに呼ぶ。
  void detach() {
    _saveDraft = null;
    _active.value = false;
  }

  /// 計測中なら、途中経過を今すぐ端末に保存する。
  /// 保存に失敗しても例外は外に出さない(呼び出し元の操作を止めないため)。
  Future<void> saveDraftNow() async {
    try {
      await _saveDraft?.call();
    } catch (e) {
      debugPrint('ActiveRunSession: 途中経過を保存できませんでした: $e');
    }
  }
}
