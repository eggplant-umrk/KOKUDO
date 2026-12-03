// 見えていない画面の作り直し・描き直しを減らしたことのテスト。
//
// - 地図タブの入れ物(LazyOffstageTab): 初めて開くまで作らず、一度作ったら
//   別のタブに移っても作り直さない
// - 計測画面: 見えていない間は、毎秒のタイマーや位置情報で描き直さない
import 'dart:async';

import 'package:firebase_auth_mocks/firebase_auth_mocks.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator_platform_interface/geolocator_platform_interface.dart';
import 'package:kokudo/data/active_run_session.dart';
import 'package:kokudo/data/app_database.dart';
import 'package:kokudo/data/auth_repository.dart';
import 'package:kokudo/data/route_repository.dart';
import 'package:kokudo/screens/running_screen.dart';
import 'package:kokudo/widgets/lazy_offstage_tab.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    AppDatabase.databasePathOverrideForTesting = inMemoryDatabasePath;
    AuthRepository.instance = AuthRepository.forTesting(auth: MockFirebaseAuth());
  });

  setUp(() async {
    await AppDatabase.instance.resetForTesting();
    RouteRepository.instance.resetSeedCacheForTesting();
  });

  group('LazyOffstageTab', () {
    Widget tab({required bool active}) {
      return MaterialApp(
        home: LazyOffstageTab(
          active: active,
          builder: (context, isActive) => _CountingScreen(active: isActive),
        ),
      );
    }

    testWidgets('一度も開いていなければ、画面を作らない', (tester) async {
      _CountingScreen.created = 0;
      await tester.pumpWidget(tab(active: false));

      expect(_CountingScreen.created, 0);
      expect(find.byType(_CountingScreen), findsNothing);
    });

    testWidgets('一度作ったら、別のタブに移って戻っても作り直さない(状態が残る)', (tester) async {
      _CountingScreen.created = 0;
      await tester.pumpWidget(tab(active: true));
      expect(_CountingScreen.created, 1);

      // 別のタブへ(画面外に退避)
      await tester.pumpWidget(tab(active: false));
      expect(find.byType(_CountingScreen, skipOffstage: false), findsOneWidget);
      expect(tester.widget<Offstage>(_inTab(Offstage)).offstage, isTrue);
      expect(tester.state<_CountingScreenState>(find.byType(_CountingScreen, skipOffstage: false)).lastActive, isFalse);

      // 戻る
      await tester.pumpWidget(tab(active: true));
      expect(_CountingScreen.created, 1);
      expect(tester.widget<Offstage>(_inTab(Offstage)).offstage, isFalse);
      expect(tester.state<_CountingScreenState>(find.byType(_CountingScreen)).lastActive, isTrue);
    });

    testWidgets('見えていない間は、アニメーション(Ticker)を止める', (tester) async {
      await tester.pumpWidget(tab(active: true));
      await tester.pumpWidget(tab(active: false));

      final tickerMode = tester.widget<TickerMode>(find.descendant(
        of: find.byType(LazyOffstageTab),
        matching: find.byType(TickerMode, skipOffstage: false),
        skipOffstage: false,
      ));
      expect(tickerMode.enabled, isFalse);
    });
  });

  group('計測画面 (見えていないときの描き直し)', () {
    late _FakeGeolocator geolocator;
    late GeolocatorPlatform originalGeolocator;
    var rebuilds = 0;

    setUp(() {
      originalGeolocator = GeolocatorPlatform.instance;
      geolocator = _FakeGeolocator();
      GeolocatorPlatform.instance = geolocator;
      rebuilds = 0;
      debugOnRebuildDirtyWidget = (element, builtOnce) {
        if (element.widget is RunningScreen) rebuilds++;
      };
    });

    tearDown(() {
      debugOnRebuildDirtyWidget = null;
      GeolocatorPlatform.instance = originalGeolocator;
      ActiveRunSession.instance.detach();
    });

    Widget screen({required bool active}) {
      return MaterialApp(home: RunningScreen(onFinish: (_) {}, isActive: active));
    }

    // iOS として動かす。Android だと、計測を始めるときに通知の許可を OS に
    // 問い合わせる(permission_handler)が、テストではそれに誰も答えないので、
    // 計測の開始が途中で止まってしまう。
    testWidgets('見えていない間は、毎秒のタイマーでも位置情報でも描き直さない。表示に戻れば描き直す',
        variant: TargetPlatformVariant.only(TargetPlatform.iOS), (tester) async {
      await tester.runAsync(() => RouteRepository.instance.setActiveRoute('1'));
      await tester.pumpWidget(screen(active: true));
      await _pumpUntil(tester, () => find.text('スタート').evaluate().isNotEmpty);
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('スタート'));
      await tester.tap(find.text('スタート'));
      for (var i = 0; i < 5; i++) {
        await tester.pump();
      }
      expect(find.text('終了'), findsOneWidget, reason: '計測が始まっている');

      // 別のタブへ(計測画面は退避して生きたまま)
      await tester.pumpWidget(screen(active: false));
      rebuilds = 0;

      // 3秒ぶんタイマーが進み、位置情報も届く
      await tester.pump(const Duration(seconds: 1));
      geolocator.emit(_position());
      await tester.pump(const Duration(seconds: 2));

      expect(rebuilds, 0, reason: '見えていない間は描き直さない');

      // 計測画面に戻ると、タイマーで描き直す
      await tester.pumpWidget(screen(active: true));
      rebuilds = 0;
      await tester.pump(const Duration(seconds: 1));

      expect(rebuilds, greaterThan(0));
    });
  });
}

/// 入れ物(LazyOffstageTab)の中にある [type] のウィジェットを探す。
/// MaterialApp の中(Navigator の Overlay)にも Offstage などがあるので、
/// 入れ物の中に絞る。
Finder _inTab(Type type) {
  return find.descendant(
    of: find.byType(LazyOffstageTab),
    matching: find.byType(type, skipOffstage: false),
    skipOffstage: false,
  );
}

/// 作られた回数を数える画面。
class _CountingScreen extends StatefulWidget {
  const _CountingScreen({required this.active});

  final bool active;

  static int created = 0;

  @override
  State<_CountingScreen> createState() => _CountingScreenState();
}

class _CountingScreenState extends State<_CountingScreen> {
  bool lastActive = false;

  @override
  void initState() {
    super.initState();
    _CountingScreen.created++;
  }

  @override
  Widget build(BuildContext context) {
    lastActive = widget.active;
    return const Text('画面');
  }
}

/// 位置情報の偽物。位置情報サービスは有効・許可済みとして振る舞い、
/// [emit] で位置情報を流す。
class _FakeGeolocator extends GeolocatorPlatform {
  final StreamController<Position> _positions = StreamController<Position>.broadcast();

  void emit(Position position) => _positions.add(position);

  @override
  Future<bool> isLocationServiceEnabled() async => true;

  @override
  Future<LocationPermission> checkPermission() async => LocationPermission.whileInUse;

  @override
  Future<LocationPermission> requestPermission() async => LocationPermission.whileInUse;

  @override
  Stream<Position> getPositionStream({LocationSettings? locationSettings}) => _positions.stream;
}

Position _position() {
  return Position(
    latitude: 35.681236,
    longitude: 139.767125,
    timestamp: DateTime(2026, 12, 1, 7),
    accuracy: 5,
    altitude: 0,
    altitudeAccuracy: 0,
    heading: 0,
    headingAccuracy: 0,
    speed: 0,
    speedAccuracy: 0,
  );
}

/// DB の処理(実時間で進む)が終わるまで、実時間を進めながら待つ。
Future<void> _pumpUntil(WidgetTester tester, bool Function() done) async {
  await tester.pump();
  for (var i = 0; i < 120 && !done(); i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
    await tester.pump();
  }
  expect(done(), isTrue, reason: '待ち時間内に終わらなかった');
}
