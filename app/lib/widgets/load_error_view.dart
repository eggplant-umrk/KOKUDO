import 'package:flutter/material.dart';

import '../theme/app_colors.dart';

/// 画面の読み込みに失敗したときに、読み込み中の表示の代わりに出す表示。
///
/// 以前は読み込みに失敗すると、読み込み中の表示がいつまでも続き、
/// 利用者には「固まった」ように見えていた。失敗したことを伝え、
/// その場でもう一度読み込めるようにする。
class LoadErrorView extends StatelessWidget {
  const LoadErrorView({
    super.key,
    required this.onRetry,
    this.message = '読み込めませんでした。',
    this.dark = false,
  });

  /// 「もう一度読み込む」を押したときに呼ぶ。
  final VoidCallback onRetry;

  /// 何が読み込めなかったかを伝える文。
  final String message;

  /// 暗い背景の画面で使うときは true(文字色を明るくする)。
  final bool dark;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.error_outline,
              size: 40,
              color: dark ? Colors.white70 : AppColors.textTertiary,
            ),
            const SizedBox(height: 12),
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                height: 1.6,
                color: dark ? Colors.white : AppColors.textPrimary,
              ),
            ),
            const SizedBox(height: 16),
            OutlinedButton.icon(
              onPressed: onRetry,
              icon: const Icon(Icons.refresh),
              label: const Text('もう一度読み込む'),
            ),
          ],
        ),
      ),
    );
  }
}
