import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kDebugMode, kIsWeb;
import 'package:flutter/material.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:sign_in_with_apple/sign_in_with_apple.dart';

import '../data/auth_repository.dart';
import '../data/firestore_sync_repository.dart';
import '../theme/app_colors.dart';
import '../widgets/google_sign_in_button.dart';
import '../widgets/gradient_button.dart';

/// Firebase Authenticationによるログイン画面。
///
/// Android/iOS ではGoogleログインを提供し、iOSではApp Store審査要件に
/// 合わせて「Appleでサインイン」も提供する。
///
/// Web版はGoogle Identity Servicesの仕様上、アプリ側が用意したボタンから
/// authenticate()を呼ぶ方式が使えない（SDKが描画するボタン経由でのみ
/// サインインできる）ため、kIsWebで分岐し、Web版だけ
/// google_sign_in_webのrenderButton()を表示してauthenticationEventsを
/// 購読する方式にしている（PR #13レビュー指摘対応: Web版でログインボタンを
/// 押しても認証画面が開かず失敗していた不具合の修正）。
class LoginScreen extends StatefulWidget {
  const LoginScreen({
    super.key,
    @visibleForTesting this.authRepository,
    @visibleForTesting this.showAppleSignIn,
  });

  final AuthRepository? authRepository;
  final bool? showAppleSignIn;

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  AuthRepository get _auth => widget.authRepository ?? AuthRepository.instance;
  bool get _shouldShowAppleSignIn =>
      widget.showAppleSignIn ?? (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS);
  bool _loading = false;
  bool _webButtonReady = false;

  /// Web版: ログインの初期化に失敗した(「もう一度読み込む」を出す)。
  bool _webInitFailed = false;
  String? _errorMessage;
  StreamSubscription<GoogleSignInAuthenticationEvent>? _webAuthEventsSubscription;

  @override
  void initState() {
    super.initState();
    if (kIsWeb) {
      _initWebSignIn();
    }
  }

  @override
  void dispose() {
    _webAuthEventsSubscription?.cancel();
    super.dispose();
  }

  /// Web版: SDK描画ボタンを表示する前に初期化し、サインインイベントの
  /// 購読を始める。
  ///
  /// 初期化に失敗したら、読み込み中の表示を出したままにせず、理由と
  /// 「もう一度読み込む」を出す(以前は失敗するとボタンが出ないまま
  /// 読み込み中の表示が続いていた)。
  Future<void> _initWebSignIn() async {
    try {
      await _auth.ensureInitialized();
    } catch (e) {
      debugPrint('LoginScreen: Web版のログインを初期化できませんでした: $e');
      if (!mounted) return;
      setState(() {
        _webInitFailed = true;
        _errorMessage = 'ログインの準備ができませんでした。通信環境を確認して、もう一度お試しください。';
      });
      return;
    }
    // 初期化を待っている間に画面が閉じられていたら、購読を始めない。
    // dispose のあとに購読を作ると、解除されずに残ってしまうため。
    if (!mounted) return;
    await _webAuthEventsSubscription?.cancel();
    if (!mounted) return;
    _webAuthEventsSubscription = _auth.authenticationEvents.listen(
      _handleWebAuthenticationEvent,
      onError: (Object _) {
        if (!mounted) return;
        setState(() {
          _loading = false;
          _errorMessage = 'ログインに失敗しました。時間をおいて再度お試しください。';
        });
      },
    );
    setState(() => _webButtonReady = true);
  }

  /// Web版: 初期化に失敗したあと、「もう一度読み込む」で初期化をやり直す。
  void _retryWebSignIn() {
    // 失敗の表示が出ているときだけ受け付ける(連打で初期化を何本も走らせない)。
    if (!_webInitFailed) return;
    setState(() {
      _webInitFailed = false;
      _errorMessage = null;
    });
    _initWebSignIn();
  }

  /// Web版: SDK描画ボタンでユーザーがサインイン操作を完了したときに呼ばれる。
  Future<void> _handleWebAuthenticationEvent(GoogleSignInAuthenticationEvent event) async {
    if (event is! GoogleSignInAuthenticationEventSignIn) return;
    if (!mounted) return;
    setState(() {
      _loading = true;
      _errorMessage = null;
    });
    try {
      await _auth.signInWithGoogleUser(event.user);
      // サインインに成功すると、AuthGateがauthStateChangesを検知して
      // 自動的にメイン画面へ遷移する。
      unawaited(FirestoreSyncRepository.instance.syncNow());
      if (mounted) setState(() => _loading = false);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _errorMessage = 'ログインに失敗しました。時間をおいて再度お試しください。';
      });
    }
  }

  /// 非Web版（Android/iOS）: 共通のサインイン実行ラッパー。
  Future<void> _runSignIn(Future<UserCredential?> Function() signInAction) async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _errorMessage = null;
    });
    try {
      final credential = await signInAction();
      // サインインに成功すると、AuthGateがauthStateChangesを検知して
      // 自動的にメイン画面へ遷移する。キャンセル時はnullが返るのでここで
      // ローディングを解除するだけでよい。
      if (credential != null) {
        // 画面遷移をブロックしないよう、同期は待たずにバックグラウンドで実行する。
        unawaited(FirestoreSyncRepository.instance.syncNow());
      }
      if (mounted) setState(() => _loading = false);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _errorMessage = 'ログインに失敗しました。時間をおいて再度お試しください。';
      });
    }
  }

  Future<void> _handleGoogleSignIn() => _runSignIn(_auth.signInWithGoogle);

  Future<void> _handleAppleSignIn() => _runSignIn(_auth.signInWithApple);

  /// 開発中の動作確認用: GoogleのOAuth「承認済みオリジン」設定に阻まれて
  /// Web版のログインが通らない場合の抜け道。匿名サインインでAuthGateを
  /// 通過し、機能そのもの(今回は完走エフェクトなど)の確認に進めるようにする。
  Future<void> _handleAnonymousSignIn() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _errorMessage = null;
    });
    try {
      await _auth.signInAnonymously();
      if (mounted) setState(() => _loading = false);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _errorMessage =
            '匿名ログインに失敗しました。Firebaseコンソールの Authentication → Sign-in method で '
            'Anonymous を有効化してください。';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bgSurface,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 28),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                width: 84,
                height: 84,
                decoration: const BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: AppColors.routeSignGradient,
                ),
                alignment: Alignment.center,
                child: const Icon(Icons.directions_run, color: Colors.white, size: 40),
              ),
              const SizedBox(height: 20),
              const Text(
                'KOKUDO',
                style: TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.w900,
                  letterSpacing: 2,
                  color: AppColors.textPrimary,
                ),
              ),
              const SizedBox(height: 6),
              const Text(
                '国道完走チャレンジアプリ',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppColors.textSecondary),
              ),
              const SizedBox(height: 40),
              _buildSignInArea(),
              if (_errorMessage != null) ...[
                const SizedBox(height: 14),
                Text(
                  _errorMessage!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 12, color: AppColors.danger, fontWeight: FontWeight.w600),
                ),
              ],
              // Web版でGoogleログインがOAuthオリジン設定などに阻まれる場合の
              // 開発用の抜け道（実プロダクトのUIには含まれない）。
              // kDebugModeでガードし、本番(リリース)ビルドには出さない。
              if (kIsWeb && kDebugMode && !_loading) ...[
                const SizedBox(height: 20),
                TextButton(
                  onPressed: _handleAnonymousSignIn,
                  child: const Text(
                    'ゲストで続ける(開発確認用)',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppColors.textTertiary),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSignInArea() {
    if (kIsWeb) {
      if (_webInitFailed) {
        return SizedBox(
          height: 54,
          child: Center(
            child: OutlinedButton.icon(
              onPressed: _retryWebSignIn,
              icon: const Icon(Icons.refresh),
              label: const Text('もう一度読み込む'),
            ),
          ),
        );
      }
      if (_loading || !_webButtonReady) {
        return const SizedBox(
          height: 54,
          child: Center(
            child: SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(strokeWidth: 2.4, color: AppColors.routeSignBlue),
            ),
          ),
        );
      }
      return SizedBox(height: 54, child: buildGoogleSignInButton());
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_shouldShowAppleSignIn) ...[
          Opacity(
            opacity: _loading ? 0.6 : 1.0,
            child: IgnorePointer(
              ignoring: _loading,
              child: SignInWithAppleButton(
                onPressed: _handleAppleSignIn,
                height: 54,
                text: 'Appleでサインイン',
                borderRadius: const BorderRadius.all(Radius.circular(AppColors.radiusMd)),
              ),
            ),
          ),
          const SizedBox(height: 12),
        ],
        GradientButton(
          onPressed: _handleGoogleSignIn,
          height: 54,
          child: _loading
              ? const SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2.4, color: Colors.white),
                )
              : const Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.login, color: Colors.white, size: 20),
                    SizedBox(width: 8),
                    Text(
                      'Googleでログイン',
                      style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w900),
                    ),
                  ],
                ),
        ),
      ],
    );
  }
}
