/// プライバシーポリシーの本文(リリース前修正項目 2-4)。
///
/// アプリ内の [PrivacyPolicyScreen] と、ストア掲載用の
/// `docs/privacy-policy.md` はどちらもこの内容を元にしている。
/// 文面を変えるときは両方を更新すること(md は手で同じ内容に揃える)。
library;

const String privacyPolicyTitle = 'KOKUDO プライバシーポリシー';
const String privacyPolicyRevised = '制定日: 2026年9月22日';
const String privacyPolicyOperator = '共通点ゼロの医療アプリ開発チーム';
const String privacyPolicyContact = 'zerotomedapp@gmail.com';

/// 見出しと本文の組。本文の各要素は1段落。
class PrivacyPolicySection {
  final String heading;
  final List<String> paragraphs;

  const PrivacyPolicySection(this.heading, this.paragraphs);
}

const List<PrivacyPolicySection> privacyPolicySections = [
  PrivacyPolicySection('はじめに', [
    '共通点ゼロの医療アプリ開発チーム(以下「当チーム」)は、ランニングアプリ「KOKUDO」(以下「本アプリ」)における利用者の情報の取り扱いについて、以下のとおりプライバシーポリシーを定めます。',
  ]),
  PrivacyPolicySection('1. 取得する情報', [
    '(1) アカウント情報: Googleアカウントまたは Apple ID でログインした際に、Firebase Authenticationを通じてユーザーID、メールアドレス、表示名、プロフィール画像のURL(Googleアカウントの場合)を取得します。Apple ID でログインした場合、メールアドレスは Apple の「メールを非公開」機能による転送用のアドレスになることがあります。',
    '(2) 走行記録: 走行距離、走行時間、消費カロリーの推定値、記録日時、挑戦中の国道と進捗、目標(期日・週あたりの回数)を取得します。',
    '(3) 位置情報: ランニング計測中に、端末のGPSなどから位置情報を取得します。位置情報は端末内で走行距離の計算にのみ使用し、緯度・経度や走行経路そのものは端末内に保存せず、外部にも送信しません。計測中は画面を閉じていても計測を続けるため、バックグラウンドでも位置情報を取得します(Androidでは計測中であることを通知に表示します)。',
  ]),
  PrivacyPolicySection('2. 利用目的', [
    '取得した情報は、次の目的で利用します。',
    '・走行記録を国道の走破進捗として表示するため',
    '・複数の端末で同じ記録を利用できるようにするため(アカウントと記録の紐付け)',
    '・本アプリの不具合の調査および品質の改善のため',
    '・利用者からのお問い合わせに対応するため',
  ]),
  PrivacyPolicySection('3. 情報の保存先と外部サービス', [
    'アカウント情報と走行記録は、Google LLCが提供するFirebase(Authentication、Cloud Firestore)に保存します。Firebaseにおける情報の取り扱いはGoogleのプライバシーポリシー(https://policies.google.com/privacy)に従います。',
    '走行記録は端末内のデータベースにも保存します。',
    '地図の表示には国土地理院のベクトルタイルを使用しており、地図を表示する際に国土地理院のサーバーへ通信が行われます(IPアドレスなどの通信に必要な情報が送信されます)。国道の経路データはアプリに同梱しており、経路の取得のための通信は行いません。',
    '画面の文字の表示に使用するフォントを、Googleのサーバーから取得することがあります。',
    'これらの外部サービスのほかに、利用者の情報を第三者に提供することはありません。ただし、法令に基づく場合はこの限りではありません。',
  ]),
  PrivacyPolicySection('4. 情報の保存期間と削除', [
    '取得した情報は、利用者がアカウントを削除するまで保存します。',
    '本アプリの「設定」→「アカウントを削除」から、いつでもアカウントを削除できます。アカウントを削除すると、Firebase上のアカウント情報と走行記録、および端末内の走行記録がすべて削除され、元に戻すことはできません。',
    'アプリを利用できない状態でのデータ削除のご希望は、下記の連絡先までお問い合わせください。',
  ]),
  PrivacyPolicySection('5. 位置情報の権限について', [
    '本アプリは、ランニング計測を開始するときに位置情報の利用許可を求めます。許可しない場合、計測機能は利用できませんが、そのほかの機能は利用できます。権限は端末の設定からいつでも変更できます。',
  ]),
  PrivacyPolicySection('6. 本ポリシーの変更', [
    '本ポリシーの内容は、必要に応じて変更することがあります。重要な変更を行う場合は、本アプリ内またはストアの掲載ページでお知らせします。',
  ]),
  PrivacyPolicySection('7. お問い合わせ', [
    '本ポリシーおよび利用者の情報の取り扱いに関するお問い合わせは、下記までご連絡ください。',
    '運営者: $privacyPolicyOperator',
    '連絡先: $privacyPolicyContact',
  ]),
];
