# KOKUDO

走った距離を全国の国道に重ねて、国道を1本ずつ走り切っていく、ランニング・ウォーキングの記録アプリです。

- Google Play：https://play.google.com/store/apps/details?id=com.zerotomedapp.KOKUDO
- 紹介ページ（ポートフォリオ）：https://eggplant-portfolio-rho.vercel.app/kokudo

<img src="app/assets/icon/app_icon.png" alt="KOKUDO のアイコン" width="120">

## 困りごと

ランニングは三日坊主になりやすいです。走った距離が数字で増えるだけだと、どこまで来たのかが見えにくく、続けるきっかけになりません。

KOKUDO は「見えないと続かない」という考えから、走った距離が日本地図の上で進んでいく形にしました。

## できること

- **走った距離を、国道の進み具合にする**：GPS で測った距離を、挑戦中の国道の距離に足していきます。全国 459 路線から、挑戦する国道を選べます。
- **期日から逆算する**：目標の期日を決めると、1日あたりに必要な距離をホームの画面で示します。
- **地図で走破状況を見る**：未走破・挑戦中・完走を色で分けて、日本地図に表示します。
- **ラン履歴を残す**：走った記録をカレンダーの形で見られます。トレッドミルなどで走った分は、距離を手で入れられます。記録は、あとから直すことも消すこともできます。
- **画面を消しても測り続ける**：計測中は通知を出して動き続けるので、スマホをしまったままで走れます。
- **完走を画像でシェアする**：国道を走り切ると、完走の記録を画像にして共有できます。
- **ログインして同期する**：Google でログインすると、進捗と走行記録をクラウドに同期します。アカウントは、設定からいつでも削除できます。

## 画面

Android 版を Google Play で公開しています。画面の写真は、[Google Play のページ](https://play.google.com/store/apps/details?id=com.zerotomedapp.KOKUDO)で見られます。

| 画面 | 中身 | ファイル（`app/lib/screens/`） |
|---|---|---|
| ホーム | キャラクター、期日からの逆算、進み具合 | `home_screen.dart` |
| 計測 | 距離・時間・ペース | `running_screen.dart` |
| 地図 | 全国の国道の走破状況 | `map_collection_screen.dart`、`map_fullscreen_screen.dart` |
| ラン履歴 | カレンダーと記録の一覧 | `run_history_screen.dart` |
| 路線の変更 | 挑戦する国道の切り替え | `change_route_screen.dart` |
| 完走のシェア | シェア用の画像 | `share_completion_screen.dart` |

デモ動画は [`docs/pitch/KOKUDO_demo.mp4`](docs/pitch/KOKUDO_demo.mp4) にあります。

## しくみ

![構成図](docs/portfolio/architecture.png)

HTML の版：[architecture.html](docs/portfolio/architecture.html)

### 記録と同期

- 走行記録と進捗は、端末の中の SQLite（`sqflite`）に保存します。
- Google でログインすると、進捗と走行記録を Cloud Firestore に同期します。
- 同期の考え方は [`docs/sync-redesign.md`](docs/sync-redesign.md) に、Firestore のセキュリティルールは [`app/firestore.rules`](app/firestore.rules) にあります。

### 位置情報の扱い

- 位置情報は、計測中にだけ取ります。計測を始めるときに、利用の許可を求めます。
- 位置情報は、端末の中で走行距離を計算するためにだけ使います。緯度・経度や走った経路は、端末にも保存せず、外にも送りません。
- くわしくは [`docs/privacy-policy.md`](docs/privacy-policy.md) にあります。

### 地図と国道のデータ

- 地図は MapLibre GL（`maplibre_gl`）で描き、国土地理院のベクトルタイルを表示します。地図を表示するときに、国土地理院のサーバーへ通信します。
- 国道の形は、GeoJSON としてアプリに同梱しています（`app/assets/routes/`）。路線の一覧は `national_routes.json` で、459 路線あります。
- 路線の線は OpenStreetMap のデータをもとにしています。

### 配布

- Android 版は、署名したビルドを Google Play に登録して公開しています。
- iOS 版はまだ公開していません。
- 版ごとの変更は [`CHANGELOG.md`](CHANGELOG.md) に書いています。

## テスト

```
cd app
flutter analyze
flutter test
```

テストは `app/test/` に 24 ファイルあります。GitHub Actions（`.github/workflows/flutter-ci.yml`）が、main への Pull Request と push のたびに、解析とテストを実行します。

## 技術

- アプリ：Flutter（Dart）
- 計測：`geolocator`、`permission_handler`
- 地図：MapLibre GL（`maplibre_gl`）、国土地理院ベクトルタイル
- 端末のデータ：SQLite（`sqflite`）
- 認証：Firebase Authentication（Google でログイン。Apple でのログインは iOS 版のためのもの）
- クラウドのデータ：Cloud Firestore
- CI：GitHub Actions
- 配布：Google Play
- デモ動画：Remotion（`demo-video/`）
- 発表資料：pptxgenjs（`docs/pitch/`）

## 開発の始め方

```
cd app
flutter pub get
flutter run
```

```
KOKUDO/
├── app/         # Flutter のアプリ本体
├── demo-video/  # デモ動画（Remotion）
├── docs/        # 設計の資料、発表資料、プライバシーポリシー、構成図
└── README.md
```

Git と GitHub の運用ルールは [`docs/GitHub運用ルール.md`](docs/GitHub運用ルール.md) にあります。

## チーム

100Program 第10期（2026夏期）の参加プロジェクトです。3人のチームで開発しました。

## 図のロゴと、地図の出どころ

- 構成図は [stack-diagram](https://github.com/caru-ini/stack-diagram)（MIT）のテンプレートで作りました。
- ロゴの出どころ：svgl（Flutter・Firebase・SQLite・Google Play・Android）、devicon（GitHub Actions）、Lucide（ほかの絵）、stack-diagram の generic（利用者）。ロゴは各社の商標です。
- 地図：国土地理院ベクトルタイル ／ 路線：© OpenStreetMap contributors
