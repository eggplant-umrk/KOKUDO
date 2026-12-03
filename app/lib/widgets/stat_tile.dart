import 'package:flutter/material.dart';

import '../theme/app_colors.dart';

/// ラベル＋数値のミニ統計カード。ホーム画面の本日/今月の距離、地図画面の
/// サマリーバー、ランニング計測画面のペース／カロリー表示などで共用する。
class StatTile extends StatelessWidget {
  final String label;
  final String value;
  final double valueFontSize;
  final bool centered;
  final bool dark;
  final EdgeInsetsGeometry padding;

  const StatTile({
    super.key,
    required this.label,
    required this.value,
    this.valueFontSize = 20,
    this.centered = false,
    this.dark = false,
    this.padding = const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
  });

  @override
  Widget build(BuildContext context) {
    final labelColor = dark ? Colors.white.withValues(alpha: 0.5) : AppColors.textSecondary;
    final valueColor = dark ? Colors.white : AppColors.textPrimary;
    final bg = dark ? Colors.white.withValues(alpha: 0.06) : AppColors.bgSurfaceRaised;
    final borderColor = dark ? Colors.white.withValues(alpha: 0.14) : AppColors.borderSubtle;

    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: bg,
        border: Border.all(color: borderColor),
        borderRadius: BorderRadius.circular(AppColors.radiusSm),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: centered ? CrossAxisAlignment.center : CrossAxisAlignment.start,
        children: [
          Text(
            label,
            textAlign: centered ? TextAlign.center : TextAlign.start,
            style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: labelColor),
          ),
          SizedBox(height: centered ? 2 : 4),
          // 文字サイズを大きくしている・タイルが狭いときに、数値(「6'30"」
          // 「1234 kcal」など)が入りきらずにはみ出していた。入りきらない
          // ときだけ縮めて1行で出す(入りきるときは今までどおりの大きさ)。
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: centered ? Alignment.center : Alignment.centerLeft,
            child: Text(
              value,
              maxLines: 1,
              textAlign: centered ? TextAlign.center : TextAlign.start,
              style: TextStyle(fontSize: valueFontSize, fontWeight: FontWeight.w900, color: valueColor),
            ),
          ),
        ],
      ),
    );
  }
}
