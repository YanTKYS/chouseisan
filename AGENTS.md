# AGENTS.md

調整さん（`default.aspx` 単一ファイルの日程調整アプリ）を開発するエージェント向けの最低限のルールです。機能・データ構造・配置手順の正本は [README.md](./README.md) です。ここには重複して書きません。

## 文字コード

- ソースはUTF-8で管理し、`default.aspx` はUTF-8（BOM付き）で保存します（`.editorconfig` で指定。BOMを削除しない）。IISへの配置時に文字コードを変換しません。
- `favicon.ico` などのバイナリは変換しません。

## 前提と構成

- 閉域ネットワークのIIS、HTTP接続、.NET Framework 4.7、Windows認証、jQuery 3.6.0（`./common/jquery-3.6.0.min.js` を別途配置）、`default.aspx` 単一ファイル構成が前提です。依存や構成を、指示なく変更しないでください。
- CDN・外部API・外部フォント等への依存を追加しません。

## 進め方

- Issueの変更範囲を守り、要件外の再設計・デザイン変更・過剰なテストをしません。
- 主要な変更は [CHANGELOG.md](./CHANGELOG.md) に記載します（日付はマージ日ベース、新しい日付を上に）。
- IIS実機で確認できていない事項は、PRに明記します。
- `AGENTS.md` はIISへの配置対象ではありません。
