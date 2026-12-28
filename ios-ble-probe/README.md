# Muse Smart Display for iPad mini 2 (iOS 12.2+)

iPad mini 2（`iPad4,4` / Apple A7 / RAM 1GB / iOS `12.5.7`）で Muse ガジェットプロトコルをネイティブ動作させるスマートディスプレイアプリです。

## 実装済み機能

- **BLE 発見 & Community Pairing v5**: `CBPeripheralManager` が `0xFFFF` ManufacturerData を省略する制約下でも、Muse アプリから `MuseGadgetXXXXXX` として発見・ペアリング完了まで動作確認済み。
- **Noise XX リンク & トークン自動更新**: `X25519` / `AES-256-GCM` をゼロ依存 C99 で実装。制御リンクと事前接続（prewarmed）音声リンク（`app_id=hatch-web`）を分離し、約 2h50m 周期で `/device_token/refresh`（`device_id` に `pairing.nodeId` を指定）によりトークンをローテーション。
- **ローカル「Hey Muse」ウェイクワード**: `Vendor/libmuse_wakeword.a`（ExecuTorch + ESP-NN、`hey_muse.pte` 埋め込み）を `arm64-apple-ios12.2` でビルドしてリンク（iPad mini 2 実測 **0.4〜0.9 ms**）。
- **24kHz 双方向音声通話 & 字幕**: `AVAudioEngine`（44.1kHz ハードウェアネイティブ取得、半二重マイクゲート、pre-roll 約 1.5s、ゲート分離チャイム、初回プリバッファ＋32ms リードイン）と `/voice/realtime` NDJSON ストリーム（`catchUpRate = 3.0` ペーシング）。
- **メインチャット購読 & 画像表示**: `POST /chat/subscribe`（NDJSON）で自発的なメッセージと活動状態（`思考中...` / `調査中...` など）を待機画面へ反映。`delta.presentation` の画像は `GET /api/gadget/media` → `thumbnail_url` の JPEG を取得してカード表示し、タップで全画面プレビュー。
- **StandBy / アンビエント型 UI**: 横画面 2 カラム（左: 円形オーラアバター・公式 MP4/静止画同期、右: 細身時計・日付・カードまたは上端フェード付き字幕）、通話中フローティング操作ピル、アンバー／赤系夜間モード、Core Graphics ベクターアイコン、焼き付き軽減シフト。
- **設定・診断シート**: 2 カラム構成（音声/WW・感度・2×2 診断タイル・SDK トークン・メンテナンス・ログコピー）。
- **デバイスコマンド**: `device.health` / `display.card` / `media.play` / `media.pause` / `media.stop` / `media.status`。
- **音声・動画の再生**: `media.play` は次のどれか 1 つを受け取る。任意の URL は受け取らない。通話中は再生せず、通話後に開始・再開する。動画は全画面で表示し、右下に停止ボタンを置く。
  - `path`: Muse VM 上のファイル（例 `workspace/song.mp3`、`workspace/clip.mp4`）。Noise リンク経由の `GET /fs/raw/<path>`（Range 分割）で取得する。音声は 20 MB、動画（mp4 / m4v / mov）は 100 MB まで。
  - `file_id`: Litloft（`http://mac-mini.local:8000` 固定）の `main` ドライブにある mp4 / mov、または YouTube への `.loft`。`.loft` は動画 ID だけを取り出し、`youtube_id` と同じ方法で再生する。認証情報は持たず、`main` 以外のファイルは再生しない。
  - `youtube_id`: YouTube の 11 文字の動画 ID。公式の IFrame プレイヤーを `WKWebView` で表示する。
- **再生の音量**: 0〜100 で、初期値は 100（変更はアプリの再起動まで有効）。YouTube は iOS の制約で 0（ミュート）と 100 だけ。

※ ライブ映像通話（`video_call.py` 相当の ICE-lite + SRTP + Opus + H.264 受信）は未実装です。

## 主なファイル構成

| ファイル | 役割 |
|---|---|
| `AppDelegate.swift` | スリープ無効化、ウィンドウ初期化 |
| `BleProbeViewController.swift` | StandBy 型メイン UI・状態遷移・夜間モード・画像ライトボックス |
| `SettingsViewController.swift` | 2 カラム設定・診断・ログ画面（モーダル） |
| `MuseIcons.swift` | カラーパレット・Core Graphics アイコン・押下ボタン・発話波形 |
| `MuseRuntime.swift` | 自動接続・トークン更新・prewarmed 音声セッション・コマンド処理 |
| `ChatSubscriber.swift` | メインチャット購読（`/chat/subscribe`）・サムネイル JPEG 取得 |
| `BleAdvertiser.swift` / `BlePairing.swift` / `PairingCrypto.swift` | BLE GATT 配信・Community Pairing v5 |
| `NoiseStack.swift` / `MuseWebSocket.swift` / `MuseLink.swift` | X25519 / Noise XX / HTTP-over-Noise |
| `X25519.[ch]` / `AesGcm.[ch]` | RFC 7748 X25519・CommonCrypto ベース AES-256-GCM |
| `VoiceCall.swift` | `/voice/realtime` NDJSON・`ReplyGate`・無音タイマー・ペーシング |
| `AudioIO.swift` | PCM16LE 録音/再生、`AVAudioEngine` 自動復旧・競合防止 |
| `MediaPlayback.swift` | `media.*` の実行・再生状態・通話との競合 |
| `MediaSources.swift` | 引数の検査、VM からの取得、Litloft への問い合わせ |
| `MediaBackends.swift` | 音声（`AVAudioPlayer`）と動画（`AVPlayer`）の再生 |
| `YouTubeBackend.swift` | YouTube IFrame プレイヤー（`WKWebView`） |
| `MediaStageView.swift` | 動画の全画面表示と停止ボタン |
| `AvatarSync.swift` / `AvatarView.swift` | 公式アバター同期・映像トラックのみ `AVPlayerLooper`・オーラ表現 |
| `WakeWordBridge.[ch]` / `WakeWordRunner.swift` | `libmuse_wakeword.a` ブリッジ（`aligned_alloc` 互換シム含む） |

## ビルドと実機インストール

`Xcode 27.2` は最小ターゲットが iOS `15.0` のため、必ず **`Xcode 26.5`** を使います。

### 1. ローカル署名設定

`Local.xcconfig.example` を `Local.xcconfig` にコピーし、自分の Team ID と Bundle Identifier を設定してください（`Local.xcconfig` は `.gitignore` 対象です）。

```bash
cp Local.xcconfig.example Local.xcconfig
```

> **注意**: 実機上の `Documents/muse_gadget/pairing.json` を保持するため、再インストール時は同じ Bundle Identifier を維持してください。

### 2. 署名ビルド・IPA 化・転送

```bash
# 1. 署名ビルド
/Applications/Xcode_26.5.app/Contents/Developer/usr/bin/xcodebuild \
  -project MuseBleProbe.xcodeproj \
  -scheme MuseBleProbe \
  -configuration Debug \
  -destination 'generic/platform=iOS' \
  -derivedDataPath /tmp/MuseBleProbeSigned \
  build

# 2. IPA 化
rm -rf /tmp/MuseBleProbeIPA /tmp/MuseBleProbe.ipa
mkdir -p /tmp/MuseBleProbeIPA/Payload
cp -R /tmp/MuseBleProbeSigned/Build/Products/Debug-iphoneos/MuseBleProbe.app /tmp/MuseBleProbeIPA/Payload/
(cd /tmp/MuseBleProbeIPA && zip -qry /tmp/MuseBleProbe.ipa Payload)

# 3. 実機転送（Xcode 26.5 には iOS 12 DDI が無いため pymobiledevice3 を使用）
uvx pymobiledevice3 apps install --udid <DEVICE_UDID> /tmp/MuseBleProbe.ipa
```

初回起動前に、iPad の **設定 > 一般 > デバイス管理** で開発元を信頼してください。

### 3. `libmuse_wakeword.a` の再ビルド（任意）

`Vendor/libmuse_wakeword.a` は同梱済みです。再ビルドする場合は `scripts/build_wakeword_ios.py` を参照してください（`meta/muse-gadget-sdk` のソースが必要です）。

## テスト

引数の検査・分割取得・音声と動画の再生・通話との競合は、Mac 上で無音のファイルを使って確認できます（`ffmpeg` が必要です）。YouTube プレイヤーと画面表示は含みません。

```bash
scripts/test_media_playback.sh
```

## iOS 12 互換・実機メモ

- `libmuse_wakeword.a` は iOS 12 に無い `aligned_alloc` を `posix_memalign` ベースの `muse_aligned_alloc` に差し替えてビルドし、C++ 静的初期化子が落ちないよう `-force_load` でリンクしています。
- 音声通話は `AVAudioSession.Mode.default`（`[.defaultToSpeaker, .allowBluetooth, .mixWithOthers]`）を使用します（`.voiceChat` は iPad mini 2 のスピーカー出力が極端に小さくなるため）。
- `setPreferredSampleRate` は指定せず、ハードウェアネイティブ（44.1kHz）で取得して `AVAudioConverter` で 24kHz に変換しています。
- アバター動画は `AVMutableComposition` で映像トラックのみを取り出してキャッシュし、`AVPlayerLooper` へ渡します。発話開始時はプレーヤーを作り直さず、オーラと波形で状態表現します。
- `AVAudioEngine` は `engineLock` / `dataLock` 分離と `installTap(..., format: nil)` によりクラッシュを防ぎ、自己誘発の構成変更通知を抑止しています。
- `/device_token/refresh` の `device_id` には `pairing.nodeId` を渡す必要があります。`refresh_token` は約 3 時間でローテーションするため、`pairing.json` を別環境へコピーしないでください。
- **既知の制約**: サーバー側で VM が自動休止すると接続が `502`（`unreachable`）になりますが、デバイス用トークンからは `/vm/wake` が許可されない場合があります（公式 SDK と同様、スマホの Muse アプリを開くと起床します）。

## クレジット・ライセンス

本プロジェクトは [meta/muse-gadget-sdk](https://github.com/facebookincubator/muse-gadget-sdk)（Apache-2.0）および [nuitsjp/echo-muse](https://github.com/nuitsjp/echo-muse) のプロトコル実装を参考にしています。`Vendor/libmuse_wakeword.a` には同 SDK の `muse_wakeword` および ExecuTorch / ESP-NN 等の依存コンポーネントが含まれます。
