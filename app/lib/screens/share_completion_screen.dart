import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';

import '../data/prefecture_shapes.dart';
import '../data/route_catalog.dart';
import '../data/route_geometry.dart';
import '../data/route_repository.dart';
import '../data/sync/route_progress_calc.dart';
import '../models/national_route.dart';
import '../models/run_log.dart';
import '../theme/app_colors.dart';
import '../widgets/gradient_button.dart';
import '../widgets/load_error_view.dart';
import '../widgets/share_card.dart';

/// 完走画像のプレビューを開く。
///
/// 呼び出し元が先にダイアログを閉じることがあるため、[BuildContext] ではなく
/// [NavigatorState] を受け取る(閉じた後の context は使えないため)。
Future<void> pushShareCompletion(NavigatorState navigator, NationalRoute route) {
  return navigator.push(
    MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => ShareCompletionScreen(route: route),
    ),
  );
}

/// [routeId] の走行記録のうち、いちばん古いものの記録日時。記録が無ければ null。
/// 完走シェア画像の「かかった日数」の起点に使う。
@visibleForTesting
DateTime? firstRunAtOf(List<RunLog> logs, String routeId) {
  DateTime? first;
  for (final log in logs) {
    if (log.routeId != routeId) continue;
    if (first == null || log.recordedAt.isBefore(first)) first = log.recordedAt;
  }
  return first;
}

/// 完走をSNSに投稿するための画像を作って共有する画面。
///
/// 画像はその場で組み立てて PNG にするだけで、どこにも保存しない。
/// 共有先の選択はOSの共有シートに任せる(Instagram/X/Facebookを
/// 個別に呼び分けない)。
class ShareCompletionScreen extends StatefulWidget {
  final NationalRoute route;

  const ShareCompletionScreen({super.key, required this.route});

  @override
  State<ShareCompletionScreen> createState() => _ShareCompletionScreenState();
}

class _ShareCompletionScreenState extends State<ShareCompletionScreen> {
  final GlobalKey _cardKey = GlobalKey();

  ShareCardFormat _format = ShareCardFormat.story;
  bool _showCharacter = false;
  bool _sharing = false;
  ShareCardData? _data;

  /// 読み込みに失敗した。読み込み中の表示の代わりに「もう一度読み込む」を出す。
  bool _loadFailed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  /// 画像に載せる内容を読み込む。失敗しても例外は外に出さず、
  /// [_loadFailed] を立てて「もう一度読み込む」を出す。
  Future<void> _load() async {
    try {
      await _loadData();
    } catch (e) {
      debugPrint('ShareCompletionScreen: 読み込めませんでした: $e');
      if (!mounted) return;
      setState(() => _loadFailed = true);
    }
  }

  /// 「もう一度読み込む」。失敗の表示が出ているときだけ受け付ける
  /// (連打で読み込みが同時に何本も走らないように。_loadFailed は
  /// setState の中ですぐ下りる)。
  void _retryLoad() {
    if (!_loadFailed) return;
    setState(() => _loadFailed = false);
    _load();
  }

  Future<void> _loadData() async {
    final route = widget.route;
    await RouteCatalog.load();
    await PrefectureShapes.load();
    final lines = await RouteGeometry.load(route.geojsonPath);
    final progress = await RouteRepository.instance.getProgress(route.routeId);
    // 「かかった日数」は走った記録だけで数える(移行時の調整の記録を除く)。
    final logs = realRunsOnly(await RouteRepository.instance.getRunLogs(), (l) => l.isAdjustment);

    // 完走日が入っていない古いデータもあるので、その場合は今日にする。
    final completedAt = progress?.completedAt ?? DateTime.now();
    // 「かかった日数」は、この国道を最初に走った日から数える。
    // progress.startedAt は国道を選んだ日なので、前日に選んで翌日1日で
    // 走り切ると「2日」になっていた。走行記録が見つからない古いデータ
    // (記録だけ消した等)では、これまでどおり選んだ日を使う。
    final startedAt = firstRunAtOf(logs, route.routeId) ?? progress?.startedAt;
    // 初日を1日目として数える。開始日が無ければ1日にしておく。
    final days = startedAt == null
        ? 1
        : _dateOnly(completedAt).difference(_dateOnly(startedAt)).inDays + 1;

    if (!mounted) return;
    setState(() {
      _data = ShareCardData(
        routeNumber: route.routeNumber,
        routeName: route.name,
        segmentLabel: _segmentLabel(route),
        totalDistanceKm: route.totalDistanceKm,
        days: days < 1 ? 1 : days,
        completedAt: completedAt,
        routeLines: lines,
        prefectureRings: PrefectureShapes.ringsOf(RouteCatalog.prefecturesOf(route.routeId)),
        // GeoJSONの線は複数本に分かれていて順番もばらばらなので、
        // 起点・終点はカタログの座標から取る。線の端から推測すると
        // 路線によって起点とゴールが入れ替わる。
        startPoint: Offset(route.startPoint.lng, route.startPoint.lat),
        goalPoint: Offset(route.endPoint.lng, route.endPoint.lat),
      );
    });
  }

  static DateTime _dateOnly(DateTime value) => DateTime(value.year, value.month, value.day);

  static String _segmentLabel(NationalRoute route) {
    final start = route.startPoint.label;
    final end = route.endPoint.label;
    if (start == null || end == null || start.isEmpty || end.isEmpty) return route.name;
    return '$start 〜 $end';
  }

  Future<void> _share() async {
    if (_sharing) return;
    setState(() => _sharing = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      // 変形中のフレームを拾わないよう、描き終わってから画像にする。
      await WidgetsBinding.instance.endOfFrame;
      final Uint8List? bytes = await captureShareCard(_cardKey);
      if (bytes == null) throw StateError('画像を作れませんでした');
      final name = 'kokudo_route${widget.route.routeNumber}_'
          '${_format == ShareCardFormat.story ? 'story' : 'square'}.png';
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile.fromData(bytes, mimeType: 'image/png', name: name)],
          fileNameOverrides: [name],
          text: '${widget.route.name}を完走しました！ #KOKUDO',
        ),
      );
    } catch (_) {
      messenger.showSnackBar(
        const SnackBar(
          content: Text('画像を共有できませんでした。時間をおいて試してください。'),
          behavior: SnackBarBehavior.floating,
        ),
      );
    } finally {
      if (mounted) setState(() => _sharing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final data = _data;
    return Scaffold(
      backgroundColor: AppColors.bgSurface,
      appBar: AppBar(
        backgroundColor: AppColors.bgSurface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        title: const Text(
          '完走をシェア',
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: AppColors.textPrimary),
        ),
      ),
      body: _loadFailed
          ? LoadErrorView(message: 'シェア用の画像を作るための情報を読み込めませんでした。', onRetry: _retryLoad)
          : data == null
          ? const Center(child: CircularProgressIndicator(color: AppColors.routeSignBlue))
          : SafeArea(
              child: Column(
                children: [
                  _formatSwitch(),
                  Expanded(child: _preview(data)),
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 20),
                    child: Text(
                      '画像をタップするとキャラクターの表示を切り替えられます',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 12, color: AppColors.textTertiary),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
                    child: SizedBox(
                      width: double.infinity,
                      child: GradientButton(
                        height: 52,
                        onPressed: _share,
                        child: _sharing
                            ? const SizedBox(
                                width: 20,
                                height: 20,
                                child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                              )
                            : const Text(
                                'この画像を共有',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w800,
                                  fontSize: 15,
                                ),
                              ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
    );
  }

  Widget _formatSwitch() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
      child: Row(
        children: [
          Expanded(child: _formatChip(ShareCardFormat.story, 'ストーリー', 'Instagram')),
          const SizedBox(width: 10),
          Expanded(child: _formatChip(ShareCardFormat.square, '正方形', 'X・Facebook')),
        ],
      ),
    );
  }

  Widget _formatChip(ShareCardFormat format, String title, String note) {
    final selected = _format == format;
    return Material(
      color: selected ? AppColors.routeSignBlue : AppColors.bgSurfaceRaised,
      borderRadius: BorderRadius.circular(AppColors.radiusSm),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => setState(() => _format = format),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 10),
          decoration: BoxDecoration(
            border: Border.all(color: selected ? Colors.transparent : AppColors.borderSubtle),
            borderRadius: BorderRadius.circular(AppColors.radiusSm),
          ),
          child: Column(
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w800,
                  color: selected ? Colors.white : AppColors.textPrimary,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                note,
                style: TextStyle(
                  fontSize: 11,
                  color: selected ? Colors.white70 : AppColors.textTertiary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// プレビュー。カードは常に実寸(1080×1920 など)で組み立て、
  /// 表示だけ FittedBox で縮める。こうすると RepaintBoundary を
  /// `pixelRatio: 1` で画像にしたときに、そのままの解像度で出る。
  Widget _preview(ShareCardData data) {
    return GestureDetector(
      onTap: () => setState(() => _showCharacter = !_showCharacter),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: Center(
          child: FittedBox(
            fit: BoxFit.contain,
            child: RepaintBoundary(
              key: _cardKey,
              child: ShareCard(
                format: _format,
                data: data,
                showCharacter: _showCharacter,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
