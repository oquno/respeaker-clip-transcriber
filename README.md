# reSpeaker Clip Transcriber

Seeed Studio **reSpeaker Clip** の録音データを Android 端末内で自動文字起こしし、Google Drive・Webhook・端末フォルダ・メール等へ自由に連携できるオープンソース Android アプリです（Flutter + Kotlin）。

> On-device Android 13+ speech-to-text & auto-sync companion app for **Seeed reSpeaker Clip**.

## 主な特徴

- **2種類のオンデバイス文字起こし（無料・API キー不要）＋ OpenAI Whisper API**
  - **OS標準（Android 13+）**: 端末内蔵 `SpeechRecognizer` (`EXTRA_AUDIO_SOURCE` + `EXTRA_SEGMENTED_SESSION`) を使い、追加モデルなしでオフライン文字起こしを実行します（[oquno/local-transcriber](https://github.com/oquno/local-transcriber) のエンジンを内蔵）。
  - **TinyASR（端末内・OS 非依存）**: [dkaraush/tinyasr](https://github.com/dkaraush/tinyasr)（Apache-2.0、INT4 Zipformer + Silero VAD + 段落整形）を内蔵。初回のみ設定画面から日本語モデル（約 39 MB）をダウンロードすれば、OS の音声認識サービスに依存せず長時間録音も低メモリ・高速に処理できます。
  - **OpenAI Whisper API (BYOK)**: クラウド高精度モデルへの切り替えにも対応。
- **オフライン録音の自動同期＆ Wi-Fi 高速転送・長時間録音対応**
  - Clip に BLE 接続すると未処理の録音を自動で検出（`AT+LIST`）・取得・文字起こしします。
  - **ハイブリッド Wi-Fi 高速同期 (UDP 8089)**: 大きい録音（既定 1 MB 以上・設定変更可）は自動で Wi-Fi 転送へ切替。設定画面から Clip に自宅/職場の Wi-Fi ルーターを登録（`AT+WSCAN` / `AT+WSTA`）しておけば、スマホの Wi-Fi を切り替えず確認ダイアログなしで同じ LAN から爆速同期でき、外出先では Clip のホットスポット AP（`AT+WIFI=ON`）や BLE レジュームへ自動フォールバックします。
  - チャンク単位レジューム・CRC32 検証・無通信タイムアウト・別 Isolate での Ogg Opus 結合に対応し、長時間の録音でもリアルタイム進捗バー付きで処理できます。
  - ホーム右上の SD カードアイコンから、Clip 本体内の全録音を確認・個別取得できます。
- **柔軟な出力・自動同期**
  - **Google Drive 全件自動同期**: 1タップ Google ログイン（Play Services `AuthorizationClient` / `drive.file` スコープ）、Google Apps Script Web アプリ（GCP 不要）、Drive REST API v3 の 3 方式に対応。
  - **任意 Webhook**: JSON / Slack / Discord フォーマット＋カスタム HTTP ヘッダー（n8n / Make / 自前サーバ等）。
  - **端末フォルダ自動保存 (SAF)**: 選択したフォルダへ `.txt` / `.md` を自動保存。
  - **コピー・共有・個別保存**: 長押し部分選択、ワンタップコピー、Android 共有、Google Drive / SAF 保存。
  - **メール送信＆返信読み上げ（任意）**: Gmail SMTP/IMAP と任意の送信先メールアドレスを設定した場合のみ有効化可能（デフォルト OFF）。
- **Clip / スマホのストレージ管理**
  - Clip 本体の録音件数・バイト単位サイズ・SD 空き容量確認、同期済みデータ掃除（`AT+GC`）、Clip 側自動削除日数（`AT+AUTODEL`）、安全な同期後自動削除（デフォルト OFF）。
  - スマホ内の音声キャッシュ確認・削除（文字起こし履歴は保持）。
- **Clip バッテリー推移・電池切れ予想＆アラート通知**
  - BLE Battery Service (`0x2A19`) 通知と `AT+BATT` から残量・充電状態・電圧・温度を最大 14 日間自動記録。
  - 放電ペース (`%/時`) から電池切れ予想時刻を算出し、ホーム画面チップと 24h / 3日 / 7日 の残量推移グラフで可視化します。
  - 残量しきい値（既定 20% 以下）・予想残り時間しきい値（既定 2 時間以内）・本体 `battery_low` イベントで Android 通知を送信します（充電開始で自動リセット）。

## 動作要件

- **Android 13 (API 33) 以上**（OS 標準オンデバイス文字起こし利用時。**TinyASR** や OpenAI Whisper API 利用時は下位バージョンでも動作）
- **arm64-v8a** 端末（リリース APK はサイズ削減のため `arm64-v8a` 専用で約 11 MB）
- Seeed Studio **reSpeaker Clip**

## インストール

[GitHub Releases](../../releases) から最新の `respeaker-clip-transcriber-vX.Y.Z-arm64.apk` をダウンロードして Android 端末にインストールしてください。

- オンデバイス文字起こしは、初回利用時に端末の日本語音声モデルが導入されている必要があります（設定画面の「端末対応を確認」で確認できます）。

## ソースからビルドする

```bash
flutter pub get
flutter test
flutter build apk --release --target-platform android-arm64 --obfuscate --split-debug-info=build/app/outputs/symbols
```

### 署名キーとパッケージ名 (`applicationId`) のカスタマイズ

このリポジトリには署名キーやクライアントシークレットは一切含まれていません。

- デフォルトの `applicationId` は `com.oquno.respeaker_clip_transcriber` です。`android/key.properties` がない場合は Android デバッグ鍵で署名されます。
- 自分の署名キーや独自 `applicationId` でビルドしたい場合は、`android/key.properties.example` を `android/key.properties` にコピーして設定してください（`android/key.properties` は `.gitignore` 済みです）。
- Gradle プロパティで上書きすることもできます：

```bash
flutter build apk --release --target-platform android-arm64 -PapplicationId=com.example.clip_transcriber
```

`TranscriptExportProvider` の ContentProvider authority は `${applicationId}.export_provider` として動的に構成されるため、`applicationId` を変更しても他のビルドと競合しません。

## Google Drive 自動同期のセットアップ

設定画面で以下の 3 方式から選べます（デフォルトは **Google Apps Script**）：

1. **Google Apps Script（推奨・配布 APK でそのまま利用可能・GCP 不要）**
   - 設定画面の「Apps Scriptコードをコピー」からコードをコピーし、[script.google.com](https://script.google.com/) で Web アプリとしてデプロイ（アクセス権: 全員）して URL を貼るだけで使えます。GCP プロジェクトや OAuth 審査は不要です。
2. **Google アカウント 1タップログイン（自前ビルド向け・Play Services `AuthorizationClient`）**
   - 公開配布 APK には OAuth 審査済み GCP プロジェクトを紐付けていないため、1タップログインを使いたい場合は自前ビルドのうえで Google Cloud Console にて Google Drive API を有効化し、**Android 向け OAuth クライアント ID** に自身の **パッケージ名（`applicationId`）と署名証明書の SHA-1** を登録してください（コード側にクライアント ID やシークレットを埋め込む必要はありません）。
3. **Google Drive API 直接 (OAuth Refresh Token)**
   - 既存の OAuth クライアントとリフレッシュトークンを使って直接アップロードします。

## クレジット・ライセンス

- 本プロジェクトは **MIT License**（[LICENSE](LICENSE)）で公開しています。
- BLE 通信・録音取得には [Seeed-Studio/reSpeaker_Clip](https://github.com/Seeed-Studio/reSpeaker_Clip) の Flutter SDK（Apache-2.0）を使用しています。
- オンデバイス文字起こしエンジンは [oquno/local-transcriber](https://github.com/oquno/local-transcriber)（MIT）および [dkaraush/tinyasr](https://github.com/dkaraush/tinyasr) / [TelegramMessenger/TinyASR](https://huggingface.co/TelegramMessenger/TinyASR)（Apache-2.0）を使用しています。
