import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:google_sign_in/google_sign_in.dart';
import 'package:meta/meta.dart';
import 'package:sign_in_with_apple/sign_in_with_apple.dart';

import 'account_deletion.dart';

/// テストで Apple ID 認証ダイアログを差し替えるための関数型。
typedef AppleCredentialGetter = Future<AuthorizationCredentialAppleID> Function({
  required List<AppleIDAuthorizationScopes> scopes,
  String? nonce,
});

/// Firebase Authenticationのラッパー。
///
/// GoogleログインおよびiOS向けのAppleログインを提供する。
///
/// Web版では GoogleSignIn.instance.authenticate() が使えない（Google Identity
/// Servicesの仕様上、アプリ側が用意したボタンからのサインインは未対応で、
/// SDKが描画するボタン経由でのみサインインできる）ため、[ensureInitialized]・
/// [authenticationEvents]・[signInWithGoogleUser] をWeb版のログイン画面から
/// 個別に呼び出せるように公開している（PR #13レビュー指摘対応）。
class AuthRepository {
  AuthRepository._({
    FirebaseAuth? auth,
    GoogleSignIn? googleSignIn,
    AppleCredentialGetter? appleCredentialGetter,
  })  : _auth = auth ?? FirebaseAuth.instance,
        _googleSignIn = googleSignIn ?? GoogleSignIn.instance,
        _appleCredentialGetter = appleCredentialGetter ?? _defaultAppleCredentialGetter;

  static Future<AuthorizationCredentialAppleID> _defaultAppleCredentialGetter({
    required List<AppleIDAuthorizationScopes> scopes,
    String? nonce,
  }) {
    return SignInWithApple.getAppleIDCredential(scopes: scopes, nonce: nonce);
  }

  static AuthRepository instance = AuthRepository._();

  @visibleForTesting
  factory AuthRepository.forTesting({
    FirebaseAuth? auth,
    GoogleSignIn? googleSignIn,
    AppleCredentialGetter? appleCredentialGetter,
  }) {
    return AuthRepository._(
      auth: auth,
      googleSignIn: googleSignIn,
      appleCredentialGetter: appleCredentialGetter,
    );
  }

  final FirebaseAuth _auth;
  final GoogleSignIn _googleSignIn;
  final AppleCredentialGetter _appleCredentialGetter;
  bool _googleSignInInitialized = false;

  User? get currentUser => _auth.currentUser;

  /// ログイン状態の変化を監視するストリーム。AuthGateがこれを購読して
  /// ログイン画面／メイン画面を自動的に切り替える。
  Stream<User?> get authStateChanges => _auth.authStateChanges();

  Future<void> _ensureGoogleSignInInitialized() async {
    if (_googleSignInInitialized) return;
    await _googleSignIn.initialize();
    _googleSignInInitialized = true;
  }

  /// Web版のログイン画面で、SDK描画ボタン([signInWithGoogleUser]と組み合わせて
  /// 使う)を表示する前に呼ぶ。何度呼んでも安全（初期化済みなら何もしない）。
  Future<void> ensureInitialized() => _ensureGoogleSignInInitialized();

  /// このプラットフォームで[signInWithGoogle]（ボタン不要のサインイン）が
  /// 使えるかどうか。Web版ではfalseになる。
  bool get supportsButtonlessSignIn => _googleSignIn.supportsAuthenticate();

  /// Web版: SDKが描画するボタン経由のサインイン状態変化を通知するストリーム。
  Stream<GoogleSignInAuthenticationEvent> get authenticationEvents =>
      _googleSignIn.authenticationEvents;

  /// Googleアカウントでサインインする。ユーザーが選択ダイアログを
  /// キャンセルした場合はnullを返す。
  ///
  /// [supportsButtonlessSignIn]がfalseのプラットフォーム（Web）では使えない。
  /// Web版は代わりに[authenticationEvents]を購読し、SDK描画ボタンでの
  /// サインインイベントを[signInWithGoogleUser]に渡す。
  Future<UserCredential?> signInWithGoogle() async {
    await _ensureGoogleSignInInitialized();

    final GoogleSignInAccount googleUser;
    try {
      googleUser = await _googleSignIn.authenticate();
    } on GoogleSignInException catch (e) {
      if (e.code == GoogleSignInExceptionCode.canceled) return null;
      rethrow;
    }

    return signInWithGoogleUser(googleUser);
  }

  /// 既にGoogleアカウントの選択が済んだ[googleUser]を使ってFirebaseに
  /// サインインする。[signInWithGoogle]（非Web）と、Web版の
  /// [authenticationEvents]経由のサインインの両方から共通で使う。
  Future<UserCredential> signInWithGoogleUser(GoogleSignInAccount googleUser) async {
    final idToken = googleUser.authentication.idToken;
    final credential = GoogleAuthProvider.credential(idToken: idToken);
    return _auth.signInWithCredential(credential);
  }

  /// Apple IDでサインインする（iOS向け）。
  /// ユーザーが認証ダイアログをキャンセルした場合はnullを返す。
  Future<UserCredential?> signInWithApple() async {
    final appleResult = await _requestAppleCredential();
    if (appleResult == null) return null;

    final userCredential = await _auth.signInWithCredential(appleResult.oauthCredential);
    await _syncAppleDisplayNameIfNeeded(userCredential.user, appleResult.appleId);
    return userCredential;
  }

  Future<
      ({
        OAuthCredential oauthCredential,
        AuthorizationCredentialAppleID appleId,
        String idToken,
        String rawNonce,
      })?> _requestAppleCredential() async {
    final rawNonce = _generateNonce();
    final nonce = _sha256ofString(rawNonce);

    final AuthorizationCredentialAppleID appleCredential;
    try {
      appleCredential = await _appleCredentialGetter(
        scopes: const [
          AppleIDAuthorizationScopes.email,
          AppleIDAuthorizationScopes.fullName,
        ],
        nonce: nonce,
      );
    } on SignInWithAppleAuthorizationException catch (e) {
      if (e.code == AuthorizationErrorCode.canceled) return null;
      rethrow;
    }

    final idToken = appleCredential.identityToken;
    if (idToken == null || idToken.isEmpty) {
      throw FirebaseAuthException(
        code: 'missing-apple-id-token',
        message: 'Apple ID の認証トークンを取得できませんでした。',
      );
    }

    final oauthCredential = OAuthProvider('apple.com').credential(
      idToken: idToken,
      rawNonce: rawNonce,
      accessToken: appleCredential.authorizationCode,
    );
    return (
      oauthCredential: oauthCredential,
      appleId: appleCredential,
      idToken: idToken,
      rawNonce: rawNonce,
    );
  }

  /// Appleは初回ログイン時のみ氏名を返すため、Firebase側に未設定なら補完する。
  Future<void> _syncAppleDisplayNameIfNeeded(
    User? user,
    AuthorizationCredentialAppleID appleCredential,
  ) async {
    if (user == null || (user.displayName?.isNotEmpty ?? false)) return;
    final parts = [
      appleCredential.familyName?.trim(),
      appleCredential.givenName?.trim(),
    ].whereType<String>().where((s) => s.isNotEmpty).toList();
    if (parts.isEmpty) return;
    try {
      await user.updateDisplayName(parts.join(' '));
    } catch (_) {
      // 表示名の反映に失敗してもサインイン自体は成立させる。
    }
  }

  static String _generateNonce([int length = 32]) {
    const charset = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-._';
    final random = Random.secure();
    return List.generate(length, (_) => charset[random.nextInt(charset.length)]).join();
  }

  static String _sha256ofString(String input) {
    final bytes = utf8.encode(input);
    return sha256.convert(bytes).toString();
  }

  /// 開発中の動作確認用: GoogleのOAuth設定(承認済みオリジン等)に依存せず
  /// ログインを完了させたい場合に使う匿名サインイン。
  Future<UserCredential> signInAnonymously() {
    return _auth.signInAnonymously();
  }

  /// ログアウトする。
  ///
  /// 順番に意味がある。以前はGoogle側のサインアウトを先にawaitしていたため、
  /// そこで止まるとFirebase側のsignOut()に到達せず、認証状態が残ったままに
  /// なっていた(「ログアウトを押しても何も起きない」状態)。Google側は例外を
  /// 投げるとは限らず、Web版では初期化が済んでいないと完了しないFutureを返す
  /// ことがあるため、try/catchだけでは足りない。
  ///
  /// アプリとしてのログアウトはFirebase側で決まるので、そちらを先に確実に
  /// 行う。Google側は「次回どのアカウントで入るか」に効くだけなので、
  /// 失敗しても待ち続けても、ログアウト自体は成立させる。
  Future<void> signOut() async {
    await _auth.signOut();
    await _signOutGoogleBestEffort();
  }

  /// Google側のサインアウト。失敗しても、返ってこなくても、呼び出し側は
  /// 止めない。
  ///
  /// タイムアウトは初期化の手前から掛ける。止まりうるのは signOut() だけで
  /// なく initialize() も同じで、そこだけ無防備だと結局固まるため
  /// (PR #38 レビュー指摘)。
  Future<void> _signOutGoogleBestEffort() async {
    try {
      await _signOutGoogle().timeout(_googleSignOutTimeout);
    } catch (_) {
      // Googleのアカウント選択状態が残るだけなので、ここでは何もしない。
    }
  }

  Future<void> _signOutGoogle() async {
    await _ensureGoogleSignInInitialized();
    await _googleSignIn.signOut();
  }

  /// Google側のサインアウトを待つ上限。戻ってこない実装を踏んでも
  /// 呼び出し側を固めないための保険。
  static const Duration _googleSignOutTimeout = Duration(seconds: 5);

  /// アカウント削除の前に、Apple の確認画面を出して本人確認の材料を取っておく。
  ///
  /// Apple でサインインしたユーザーは、削除のたびに Apple のトークンを
  /// 無効化する必要がある(App Store 審査ガイドライン 5.1.1(v))。無効化には
  /// Apple の確認画面で得られる authorizationCode が要るので、削除のたびに
  /// 確認画面を出すことになる。
  ///
  /// 呼び出し元(AccountService)は削除全体に制限時間を掛けている。確認画面を
  /// その中で出すと、利用者の操作を待っている間に時間切れになりうるので、
  /// 制限時間に入る前にこれを呼ぶ。結果は [deleteCurrentUser] に渡す。
  ///
  /// Apple ユーザーでなければ何もせず null を返す。確認画面がキャンセル
  /// されたら [AccountDeletionFailure.reauthCancelled] を投げる。
  Future<AppleReauthCredential?> prepareAccountDeletion() async {
    final user = _auth.currentUser;
    if (user == null || !_isAppleUser(user)) return null;
    return _requestAppleReauthCredential();
  }

  /// ログイン中のユーザーを Firebase Authentication から削除する。
  ///
  /// Apple ユーザーは、再認証 → Apple のトークン無効化 → 削除 の順に行う
  /// ([_deleteAppleUser])。[appleCredential] には [prepareAccountDeletion] の
  /// 結果を渡す。渡されなければ、ここで Apple の確認画面を出す。
  ///
  /// Google ユーザーは、まず削除を試す。Firebase は最後のログインから時間が
  /// 経っていると削除を `requires-recent-login` で拒否するので、その場合は
  /// Google アカウントの選択ダイアログを出して再認証してからもう一度削除する。
  ///
  /// 再認証が完了しなかったときは、理由を持たせた [AccountDeletionException]
  /// を投げる(キャンセル／Web版で出せない／別のアカウントが選ばれた、の3通り)。
  ///
  /// 成功すると authStateChanges が null を流し、AuthGate がログイン画面に戻す。
  ///
  /// 最後のGoogle側サインアウトは [_signOutGoogleBestEffort] を通す。ここで
  /// 例外が漏れると、呼び出し元(AccountService)が「認証を消せなかった=まだ
  /// ログイン中」と誤判定し、実際には削除できているのに「失敗しました」と
  /// 伝えたうえで端末内の記録を消さずに残してしまう(PR #38 レビュー指摘)。
  Future<void> deleteCurrentUser({AppleReauthCredential? appleCredential}) async {
    final user = _auth.currentUser;
    if (user == null) return;

    if (_isAppleUser(user)) {
      await _deleteAppleUser(user, appleCredential ?? await _requestAppleReauthCredential());
      return;
    }

    try {
      await user.delete();
    } on FirebaseAuthException catch (e) {
      if (e.code != 'requires-recent-login') rethrow;
      await _reauthenticateWithGoogle(user);
      await user.delete();
    }
    await _signOutGoogleBestEffort();
  }

  static bool _isAppleUser(User user) {
    return user.providerData.any((info) => info.providerId == 'apple.com');
  }

  Future<AppleReauthCredential> _requestAppleReauthCredential() async {
    final appleResult = await _requestAppleCredential();
    if (appleResult == null) {
      throw const AccountDeletionException(AccountDeletionFailure.reauthCancelled);
    }
    // 再認証用の資格情報には authorizationCode(accessToken)を入れない。
    // authorizationCode は1回しか使えないので、再認証の側で使われてしまうと、
    // そのあとのトークン無効化が失敗するおそれがある。Apple の再認証は
    // idToken と rawNonce だけで足りる。
    final reauthCredential = OAuthProvider('apple.com').credential(
      idToken: appleResult.idToken,
      rawNonce: appleResult.rawNonce,
    );
    return AppleReauthCredential._(
      reauthCredential,
      appleResult.appleId.authorizationCode,
    );
  }

  /// Apple ユーザーを、再認証 → トークン無効化 → 削除 の順に消す。
  ///
  /// 再認証を先にするのは、無効化と削除のどちらも直近のログインを求める
  /// ため。無効化に失敗しても削除は続ける([_revokeAppleTokenBestEffort])。
  Future<void> _deleteAppleUser(User user, AppleReauthCredential credential) async {
    try {
      await user.reauthenticateWithCredential(credential._oauthCredential);
    } on FirebaseAuthException catch (e) {
      if (e.code == 'user-mismatch') {
        throw const AccountDeletionException(AccountDeletionFailure.accountMismatch);
      }
      rethrow;
    }
    await _revokeAppleTokenBestEffort(credential._authorizationCode);
    await user.delete();
  }

  /// Apple のトークンを無効化する。失敗しても例外は外に出さない。
  ///
  /// 無効化に失敗したことを理由に削除まで止めると、利用者は自分の
  /// アカウントとデータを消せなくなる。無効化は Firebase コンソールの
  /// Apple 設定(Services ID・Team ID・鍵)がそろっていないと失敗するため、
  /// 設定の不備で削除ができなくなるのを避ける。
  Future<void> _revokeAppleTokenBestEffort(String authorizationCode) async {
    try {
      await _auth.revokeTokenWithAuthorizationCode(authorizationCode);
    } catch (e) {
      final reason = e is FirebaseAuthException ? e.code : e.runtimeType.toString();
      debugPrint('AuthRepository: Apple のトークン無効化に失敗しました ($reason)');
    }
  }

  Future<void> _reauthenticateWithGoogle(User user) async {
    await _ensureGoogleSignInInitialized();
    if (!supportsButtonlessSignIn) {
      throw const AccountDeletionException(AccountDeletionFailure.reauthUnavailable);
    }

    final GoogleSignInAccount googleUser;
    try {
      googleUser = await _googleSignIn.authenticate();
    } on GoogleSignInException catch (e) {
      if (e.code == GoogleSignInExceptionCode.canceled) {
        throw const AccountDeletionException(AccountDeletionFailure.reauthCancelled);
      }
      rethrow;
    }

    final credential = GoogleAuthProvider.credential(idToken: googleUser.authentication.idToken);
    try {
      await user.reauthenticateWithCredential(credential);
    } on FirebaseAuthException catch (e) {
      // アカウント選択画面で、ログイン中のものとは別のGoogleアカウントが
      // 選ばれた場合。通信の問題ではないので、専用の案内に振り分ける。
      if (e.code == 'user-mismatch') {
        throw const AccountDeletionException(AccountDeletionFailure.accountMismatch);
      }
      rethrow;
    }
  }
}
/// [AuthRepository.prepareAccountDeletion] で取った、Apple の本人確認の結果。
///
/// 中身は [AuthRepository] だけが使う。authorizationCode は Apple の仕様で
/// 5分ほどで使えなくなるので、取ったらすぐに削除へ進む。
class AppleReauthCredential {
  const AppleReauthCredential._(this._oauthCredential, this._authorizationCode);

  final OAuthCredential _oauthCredential;
  final String _authorizationCode;
}
