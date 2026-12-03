import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_auth_mocks/firebase_auth_mocks.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kokudo/data/account_deletion.dart';
import 'package:kokudo/data/auth_repository.dart';
import 'package:kokudo/screens/login_screen.dart';
import 'package:sign_in_with_apple/sign_in_with_apple.dart';

void main() {
  group('AuthRepository.signInWithApple', () {
    test('ユーザーがキャンセルした場合は null を返す', () async {
      final mockAuth = MockFirebaseAuth();
      final repo = AuthRepository.forTesting(
        auth: mockAuth,
        appleCredentialGetter: ({required scopes, nonce}) async {
          throw const SignInWithAppleAuthorizationException(
            code: AuthorizationErrorCode.canceled,
            message: 'User canceled',
          );
        },
      );

      final result = await repo.signInWithApple();

      expect(result, isNull);
      expect(mockAuth.currentUser, isNull);
    });

    test('Apple資格情報を取得できたらSHA-256 nonce付きでFirebaseにサインインする', () async {
      final mockAuth = MockFirebaseAuth();
      String? capturedNonce;
      List<AppleIDAuthorizationScopes>? capturedScopes;

      final repo = AuthRepository.forTesting(
        auth: mockAuth,
        appleCredentialGetter: ({required scopes, nonce}) async {
          capturedScopes = scopes;
          capturedNonce = nonce;
          return const AuthorizationCredentialAppleID(
            userIdentifier: 'apple-user-123',
            givenName: 'Taro',
            familyName: 'Kokudo',
            email: 'taro@example.com',
            authorizationCode: 'auth-code-xyz',
            identityToken: 'id-token-abc',
            state: null,
          );
        },
      );

      final result = await repo.signInWithApple();

      expect(result, isNotNull);
      expect(mockAuth.currentUser, isNotNull);
      expect(capturedScopes, containsAll([
        AppleIDAuthorizationScopes.email,
        AppleIDAuthorizationScopes.fullName,
      ]));
      expect(capturedNonce, isNotNull);
      expect(capturedNonce!.length, 64);
    });

    test('identityToken が null の場合は FirebaseAuthException を投げる', () async {
      final mockAuth = MockFirebaseAuth();
      final repo = AuthRepository.forTesting(
        auth: mockAuth,
        appleCredentialGetter: ({required scopes, nonce}) async {
          return const AuthorizationCredentialAppleID(
            userIdentifier: 'apple-user-123',
            givenName: null,
            familyName: null,
            email: null,
            authorizationCode: 'auth-code-xyz',
            identityToken: null,
            state: null,
          );
        },
      );

      await expectLater(
        repo.signInWithApple(),
        throwsA(
          isA<FirebaseAuthException>().having(
            (e) => e.code,
            'code',
            'missing-apple-id-token',
          ),
        ),
      );
    });
  });

  group('LoginScreen Apple Sign In button', () {
    testWidgets('showAppleSignIn が true のときは Apple ボタンと Google ボタンの両方を表示する', (tester) async {
      final repo = AuthRepository.forTesting(auth: MockFirebaseAuth());
      await tester.pumpWidget(
        MaterialApp(
          home: LoginScreen(
            authRepository: repo,
            showAppleSignIn: true,
          ),
        ),
      );

      expect(find.text('Appleでサインイン'), findsOneWidget);
      expect(find.text('Googleでログイン'), findsOneWidget);
    });

    testWidgets('showAppleSignIn が false のときは Apple ボタンを表示しない', (tester) async {
      final repo = AuthRepository.forTesting(auth: MockFirebaseAuth());
      await tester.pumpWidget(
        MaterialApp(
          home: LoginScreen(
            authRepository: repo,
            showAppleSignIn: false,
          ),
        ),
      );

      expect(find.text('Appleでサインイン'), findsNothing);
      expect(find.text('Googleでログイン'), findsOneWidget);
    });
  });

  group('AuthRepository のアカウント削除(Apple ユーザー)', () {
    test('直近のログインが無く requires-recent-login になる状態でも、再認証 → トークン無効化 → 削除の順で消せる', () async {
      final calls = <String>[];
      final user = _AppleUser(calls);
      final auth = _RecordingAuth(user, calls);
      var getterCalls = 0;
      final repo = AuthRepository.forTesting(
        auth: auth,
        appleCredentialGetter: ({required scopes, nonce}) async {
          getterCalls++;
          return _appleCredential('auth-code-xyz');
        },
      );

      // AccountService と同じく、制限時間に入る前に確認画面を出してから消す。
      final prepared = await repo.prepareAccountDeletion();
      await repo.deleteCurrentUser(appleCredential: prepared);

      expect(calls, ['reauthenticate', 'revoke:auth-code-xyz', 'delete']);
      // 確認画面は1回だけ(準備で取ったものを削除で使い回す)。
      expect(getterCalls, 1);
      // 再認証には idToken だけを使い、無効化に使う authorizationCode は入れない
      // (authorizationCode は1回しか使えないため)。
      final reauthCredential = user.reauthCredentials.single as OAuthCredential;
      expect(reauthCredential.idToken, 'id-token-abc');
      expect(reauthCredential.accessToken, isNull);
    });

    test('Apple の確認画面がキャンセルされたら reauthCancelled を投げ、何も消さない', () async {
      final calls = <String>[];
      final auth = _RecordingAuth(_AppleUser(calls), calls);
      final repo = AuthRepository.forTesting(
        auth: auth,
        appleCredentialGetter: ({required scopes, nonce}) async {
          throw const SignInWithAppleAuthorizationException(
            code: AuthorizationErrorCode.canceled,
            message: 'User canceled',
          );
        },
      );

      await expectLater(
        repo.prepareAccountDeletion(),
        throwsA(isA<AccountDeletionException>()
            .having((e) => e.reason, 'reason', AccountDeletionFailure.reauthCancelled)),
      );
      expect(calls, isEmpty);
    });

    test('別の Apple ID で再認証された(user-mismatch)ら accountMismatch を投げ、無効化も削除もしない', () async {
      final calls = <String>[];
      final auth = _RecordingAuth(
        _AppleUser(calls, reauthError: FirebaseAuthException(code: 'user-mismatch')),
        calls,
      );
      final repo = AuthRepository.forTesting(
        auth: auth,
        appleCredentialGetter: ({required scopes, nonce}) async => _appleCredential('auth-code-xyz'),
      );

      await expectLater(
        repo.deleteCurrentUser(),
        throwsA(isA<AccountDeletionException>()
            .having((e) => e.reason, 'reason', AccountDeletionFailure.accountMismatch)),
      );
      expect(calls, ['reauthenticate']);
    });

    test('トークンの無効化に失敗しても、アカウントの削除は続ける', () async {
      final calls = <String>[];
      final auth = _RecordingAuth(
        _AppleUser(calls),
        calls,
        revokeError: FirebaseAuthException(code: 'invalid-credential'),
      );
      final repo = AuthRepository.forTesting(
        auth: auth,
        appleCredentialGetter: ({required scopes, nonce}) async => _appleCredential('auth-code-xyz'),
      );

      await repo.deleteCurrentUser();

      expect(calls, ['reauthenticate', 'revoke:auth-code-xyz', 'delete']);
    });
  });
}

AuthorizationCredentialAppleID _appleCredential(String authorizationCode) {
  return AuthorizationCredentialAppleID(
    userIdentifier: 'apple-user-123',
    givenName: null,
    familyName: null,
    email: null,
    authorizationCode: authorizationCode,
    identityToken: 'id-token-abc',
    state: null,
  );
}

/// providerData に入れる、Apple でログインしたことを表す情報。
/// UserInfo のコンストラクタは @protected なので、implements で用意する。
class _AppleProviderInfo implements UserInfo {
  @override
  String get providerId => 'apple.com';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// 呼ばれた順番を [calls] に記録する Apple ユーザー。
///
/// 本物の Firebase と同じく、直近に再認証していないと削除を
/// requires-recent-login で拒否する。
///
/// このクラスのフィールドはすべて final だが、親の MockUser が final でない
/// フィールドを持つため must_be_immutable が出る(MockUser 自身も同じ理由で
/// ファイル全体に ignore を付けている)。
// ignore: must_be_immutable
class _AppleUser extends MockUser {
  _AppleUser(this.calls, {this.reauthError})
      : super(uid: 'apple-uid', providerData: [_AppleProviderInfo()]);

  final List<String> calls;
  final FirebaseAuthException? reauthError;

  /// 再認証に渡された資格情報。中身(authorizationCode を含めていないか)を確かめる。
  final List<AuthCredential?> reauthCredentials = [];

  @override
  Future<UserCredential> reauthenticateWithCredential(AuthCredential? credential) async {
    calls.add('reauthenticate');
    reauthCredentials.add(credential);
    final error = reauthError;
    if (error != null) throw error;
    return super.reauthenticateWithCredential(credential);
  }

  @override
  Future<void> delete() async {
    calls.add('delete');
    if (!calls.contains('reauthenticate')) {
      throw FirebaseAuthException(code: 'requires-recent-login');
    }
  }
}

/// トークンの無効化を [calls] に記録する FirebaseAuth。
/// firebase_auth_mocks は revokeTokenWithAuthorizationCode を実装していない。
class _RecordingAuth extends MockFirebaseAuth {
  _RecordingAuth(_AppleUser user, this.calls, {this.revokeError})
      : super(signedIn: true, mockUser: user);

  final List<String> calls;
  final FirebaseAuthException? revokeError;

  @override
  Future<void> revokeTokenWithAuthorizationCode(String authorizationCode) async {
    calls.add('revoke:$authorizationCode');
    final error = revokeError;
    if (error != null) throw error;
  }
}
