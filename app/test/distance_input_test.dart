// 手入力の走行距離の読み取り(DistanceInput)と入力欄の整形のテスト。
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kokudo/utils/distance_input.dart';

TextEditingValue _type(String text) {
  return DistanceInputFormatter().formatEditUpdate(
    TextEditingValue.empty,
    TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length)),
  );
}

void main() {
  group('DistanceInput.parse: 受け付ける形', () {
    test('「.」の小数をそのまま読む。「1.000」は 1.0km', () {
      expect(DistanceInput.parse('5.2'), 5.2);
      expect(DistanceInput.parse(' 10 '), 10);
      expect(DistanceInput.parse('1.000'), 1.0);
    });

    test('「1.」は 1.0km、「.5」は 0.5km', () {
      expect(DistanceInput.parse('1.'), 1.0);
      expect(DistanceInput.parse('.5'), 0.5);
    });

    test('「,」の後ろが1〜2桁なら、小数点として読む', () {
      expect(DistanceInput.parse('5,2'), 5.2);
      expect(DistanceInput.parse('5,25'), 5.25);
    });

    test('全角の数字・「．」「，」は半角に直して読む', () {
      expect(DistanceInput.parse('１．５'), 1.5);
      expect(DistanceInput.parse('１０'), 10);
      expect(DistanceInput.parse('５，２'), 5.2);
    });
  });

  group('DistanceInput.parse: 弾く形', () {
    test('「,」の後ろがちょうど3桁だと、小数点か桁区切りか決まらないので読まない', () {
      // 以前は「1,000」を 1.0km として記録していた。
      expect(DistanceInput.parse('1,000'), isNull);
      expect(DistanceInput.parse('5,200'), isNull);
      expect(DistanceInput.parse('１，０００'), isNull);
    });

    test('空欄・「.」だけ・「,」が2つ以上・「,」と「.」が両方・小数点が2つは読まない', () {
      for (final input in ['', '   ', '.', '1,2,3', '1,000.5', '1.2.3']) {
        expect(DistanceInput.parse(input), isNull, reason: '入力: "$input"');
      }
      expect(DistanceInput.parse(null), isNull);
    });

    test('数字と小数点以外の文字を含む入力は読まない(1e3・NaN・マイナスなど)', () {
      for (final input in ['abc', '1e3', 'NaN', 'Infinity', '-1', '1 2']) {
        expect(DistanceInput.parse(input), isNull, reason: '入力: "$input"');
      }
    });
  });

  group('DistanceInput.validate', () {
    test('0より大きく500km以下なら問題なし', () {
      for (final input in ['0.01', '500', '5,2', '１．５', '1.', '.5', '1.000']) {
        expect(DistanceInput.validate(input), isNull, reason: '入力: "$input"');
      }
    });

    test('0以下・空・読めない入力は「正しい距離を入力してください」', () {
      for (final input in ['0', '0.0', '', '   ', '.', 'abc', '1,2,3', '1.2.3']) {
        expect(DistanceInput.validate(input), '正しい距離を入力してください', reason: '入力: "$input"');
      }
    });

    test('500kmを超えたら「大きすぎます」', () {
      expect(DistanceInput.validate('500.01'), '一度に追加できる距離が大きすぎます');
    });

    test('「1,000」は、「.」で入れ直すよう案内する', () {
      expect(DistanceInput.validate('1,000'), contains('小数点は「.」で入力してください'));
      expect(DistanceInput.validate(' 5,200 '), contains('小数点は「.」で入力してください'));
      expect(DistanceInput.validate('１，０００'), contains('小数点は「.」で入力してください'));
    });
  });

  group('DistanceInputFormatter(入力欄の整形)', () {
    test('全角の数字・「．」は半角に直して入る(以前は何も入らなかった)', () {
      final value = _type('１．５');
      expect(value.text, '1.5');
      expect(value.selection, const TextSelection.collapsed(offset: 3));
    });

    test('数字と「.」「,」以外の文字は入らない', () {
      expect(_type('5a.2km').text, '5.2');
      expect(_type('-3').text, '3');
    });

    test('半角の数字だけなら、そのまま通す', () {
      const input = TextEditingValue(text: '12.5', selection: TextSelection.collapsed(offset: 2));
      final value = DistanceInputFormatter().formatEditUpdate(TextEditingValue.empty, input);
      expect(identical(value, input), isTrue);
    });
  });
}
