# AGENTS.md

調整さん（`default.aspx` 単一ファイルの日程調整アプリ）を開発するエージェント向けの最低限のルールです。機能・データ構造・配置手順の正本は [README.md](./README.md) です。ここには重複して書きません。

## 文字コード（最重要）

- リポジトリはUTF-8で管理します。IISへ配置する際に `default.aspx` をShift-JIS（Windows CP932）へ変換する既存の運用は変更しません（手順はREADME参照）。
- `default.aspx` のソース全体（UI文言、コメント、CSS、JavaScript、C#）に、CP932で表現できない文字を直接書かないでください。必要な記号は、HTMLなら数値文字参照（例：`&#10003;`）、JavaScript／C#の文字列ならASCIIのエスケープ（例：`\u2713`）を使います。過去にU+2713（✓）でShift-JIS変換時に文字化けした不具合があります（Issue #40、PR #41）。
- `default.aspx` を変更したら、置換なしの厳密なCP932エンコードを確認し、結果をPRに簡潔に書きます。例：
  ```
  python3 -c "s=open('default.aspx',encoding='utf-8').read(); b=s.encode('cp932'); assert b.decode('cp932')==s; print('cp932 ok')"
  ```
  実施できない環境では、その旨をPRに書きます。新規のCI・テスト基盤は追加しません。
- `favicon.ico` などのバイナリは文字コード変換の対象外です（変換せずそのまま配置します）。

## 前提と構成

- 閉域ネットワークのIIS、HTTP接続、.NET Framework 4.7、Windows認証、jQuery 3.6.0（`./common/jquery-3.6.0.min.js` を別途配置）、`default.aspx` 単一ファイル構成が前提です。依存や構成を、指示なく変更しないでください。
- CDN・外部API・外部フォント等への依存を追加しません。

## 進め方

- Issueの変更範囲を守り、要件外の再設計・デザイン変更・過剰なテストをしません。
- 主要な変更は [CHANGELOG.md](./CHANGELOG.md) に記載します（日付はマージ日ベース、新しい日付を上に）。
- IIS実機で確認できていない事項は、PRに明記します。
- `AGENTS.md` 自体はUTF-8のままでよく、IISへの配置対象ではありません。
