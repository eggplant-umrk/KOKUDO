import 'package:flutter/services.dart';

/// 手入力の走行距離(km)の読み取りと検証。
///
/// 受け付ける形と弾く形(テストで固定している):
/// - 「5.2」「10」→ そのまま。「.」は常に小数点として読む(「1.000」は 1.0km)
/// - 「5,2」「5,25」→ 「,」を小数点として読む(小数点に「,」を使う人向け)
/// - 「1,000」のように「,」の後ろがちょうど3桁 → 小数点(1.000km)とも
///   桁区切り(1000km)とも読めるので弾き、「.」で入れ直してもらう。
///   以前は黙って 1.0km として記録していた
/// - 「１．５」(全角)→ 半角に直して 1.5km
/// - 「1.」→ 1.0km、「.5」→ 0.5km
/// - 空欄・「.」だけ・「,」が2つ以上・「,」と「.」が両方・「1.2.3」→ 弾く
/// - 0 以下・500km を超える値 → 弾く
class DistanceInput {
  DistanceInput._();

  /// 一度に追加できる距離の上限(km)。
  static const double maxKm = 500;

  static const Map<String, String> _fullWidthToHalf = {
    '０': '0', '１': '1', '２': '2', '３': '3', '４': '4',
    '５': '5', '６': '6', '７': '7', '８': '8', '９': '9',
    '．': '.', '，': ',',
  };

  /// 全角の数字・「．」「，」を半角にする。それ以外の文字はそのまま。
  static String toHalfWidth(String text) {
    final buffer = StringBuffer();
    for (final rune in text.runes) {
      final char = String.fromCharCode(rune);
      buffer.write(_fullWidthToHalf[char] ?? char);
    }
    return buffer.toString();
  }

  /// 入力を km の数値にする。読めない・読み方が決まらない入力は null。
  /// 0 以下や上限を超える値も、数値としては返す(判定は [validate] が行う)。
  static double? parse(String? raw) {
    final normalized = _normalize(raw);
    if (normalized == null) return null;
    // 数字と小数点1つだけからなり、数字を1つ以上含む形だけを読む。
    // double.tryParse に任せると「1e3」「NaN」なども読めてしまうため。
    if (!RegExp(r'^\d*\.?\d*$').hasMatch(normalized) || !RegExp(r'\d').hasMatch(normalized)) {
      return null;
    }
    var text = normalized;
    if (text.startsWith('.')) text = '0$text';
    if (text.endsWith('.')) text = '${text}0';
    return double.parse(text);
  }

  /// 入力を検証し、問題があればその理由の文を、なければ null を返す。
  static String? validate(String? raw) {
    final text = toHalfWidth((raw ?? '').trim());
    if (_isAmbiguousComma(text)) {
      return '「,」の後ろが3桁だと、小数点か桁区切りか分かりません。小数点は「.」で入力してください(例: 1.5)';
    }
    final value = parse(text);
    if (value == null || value <= 0) return '正しい距離を入力してください';
    if (value > maxKm) return '一度に追加できる距離が大きすぎます';
    return null;
  }

  /// 全角を半角に直し、「,」を小数点として読めるなら「.」に置き換えた
  /// 文字列を返す。読み方が決まらない・形がおかしいときは null。
  static String? _normalize(String? raw) {
    final text = toHalfWidth((raw ?? '').trim());
    if (text.isEmpty) return null;
    if (!text.contains(',')) return text;
    // 「,」と「.」が両方ある(1,000.5 など)・「,」が2つ以上ある・
    // 「,」の後ろがちょうど3桁、のどれかなら読み方が決まらない。
    if (text.contains('.')) return null;
    if (','.allMatches(text).length > 1) return null;
    if (_isAmbiguousComma(text)) return null;
    return text.replaceFirst(',', '.');
  }

  /// 「,」が1つだけあり、その後ろがちょうど3桁の数字か(1,000 など)。
  static bool _isAmbiguousComma(String text) {
    return RegExp(r'^\d+,\d{3}$').hasMatch(text);
  }
}

/// 距離の入力欄に付ける入力の整形。
///
/// 全角の数字・「．」「，」を半角に直してから、数字と「.」「,」だけを通す。
/// 以前は半角だけを通していたので、全角のまま打つと何も入らなかった。
class DistanceInputFormatter extends TextInputFormatter {
  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    final converted = DistanceInput.toHalfWidth(newValue.text);
    final filtered = converted.replaceAll(RegExp(r'[^0-9.,]'), '');
    if (filtered == newValue.text) return newValue;
    if (filtered.length == newValue.text.length) {
      // 全角を半角に直しただけなら、文字数は変わらないのでカーソルもそのまま。
      return newValue.copyWith(text: filtered);
    }
    return TextEditingValue(
      text: filtered,
      selection: TextSelection.collapsed(offset: filtered.length),
    );
  }
}
