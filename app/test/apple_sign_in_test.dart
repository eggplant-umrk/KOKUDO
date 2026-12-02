import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_auth_mocks/firebase_auth_mocks.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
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
}
