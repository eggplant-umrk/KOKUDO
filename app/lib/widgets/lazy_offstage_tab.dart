import 'package:flutter/widgets.dart';

/// タブの画面を、初めて開いたときに作り、そのあとは別のタブに移っても
/// 画面外に退避させたまま残しておく入れ物。
///
/// 毎回作り直すと、地図(MapLibre)の初期化や国道の線の描き直しが、タブを
/// 開くたびに走ってしまう。一度作ったら残しておき、表示・非表示だけを
/// 切り替える。
///
/// - [active] が一度も true になっていなければ、[builder] は呼ばない
///   (開いていないタブのために重い画面を作らない)。
/// - 見えていない間は Offstage で描画とタップを止め、TickerMode で
///   アニメーションも止める。状態(State)はそのまま残る。
class LazyOffstageTab extends StatefulWidget {
  const LazyOffstageTab({super.key, required this.active, required this.builder});

  /// このタブが今表示されているか。
  final bool active;

  /// タブの画面を作る。[active] は、画面が今表示されているか(再表示に
  /// 合わせて内容を読み直すのに使う)。
  final Widget Function(BuildContext context, bool active) builder;

  @override
  State<LazyOffstageTab> createState() => _LazyOffstageTabState();
}

class _LazyOffstageTabState extends State<LazyOffstageTab> {
  late bool _built = widget.active;

  @override
  void didUpdateWidget(covariant LazyOffstageTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active) _built = true;
  }

  @override
  Widget build(BuildContext context) {
    if (!_built) return const SizedBox.shrink();
    return Offstage(
      offstage: !widget.active,
      child: TickerMode(
        enabled: widget.active,
        child: widget.builder(context, widget.active),
      ),
    );
  }
}
