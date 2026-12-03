import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';

import 'app.dart';
import 'firebase_options.dart';
import 'utils/orientation.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  runApp(const KokudoRunApp());
  // スマートフォンなら縦向きに固定する。画面の大きさが確実に分かるよう、
  // 最初の描画が終わってから判断する(iPad やタブレットでは固定しない)。
  WidgetsBinding.instance.addPostFrameCallback((_) => lockPortraitOnPhones());
}
