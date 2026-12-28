# aws-vpn：使い捨て個人 VPN（AWS＋WireGuard）

**言語**：[繁體中文](README.md) ｜ [English](README.en.md) ｜ 日本語

> **このドキュメントは人間向けです**：仕組みと構成をゼロから説明し、AWS コンソールで**一歩ずつ手作業で構築する**手順（[第 5 章](#5-ゼロから構築する手順)）も載せています。前提知識は要りません。
>
> **AI エージェント（Claude Code、Codex など）に構築・保守させたい場合**：このドキュメントは不要です。[AGENTS.md](AGENTS.md) を読むよう指示してください。AI が手順どおりに操作するためのページです。

VPN が必要になったら、Web ページを開いてログイン（Google アカウントかパスワードのどちらか。デプロイ時に選択）し、「起動」を押すと、AWS が東京に小さな仮想マシンを立ち上げて VPN の出口にします。約 70 秒後にページに設定ファイルが表示されるので、WireGuard に取り込めば接続できます。使い終わったら「停止」を押すと、仮想マシンは鍵ごと丸ごと削除されます。

- **使わない時はほぼ無料**：AWS に残るのはネットワーク設定・プログラム・権限など、料金のかからないものだけ
- **起動中は 1 時間あたり約 US$0.012（約 2 円）**、加えて通信料（1 GB あたり約 US$0.114（約 18 円））
- **消し忘れても大丈夫**：30 分使わないか、起動から 2 時間たつと、マシンは自動で削除されます
- **出口の国を変えられる**：このドキュメントは東京（`ap-northeast-1`）とデフォルト値（アイドル 30 分、上限 2 時間）を例にしています。米国・シンガポール・欧州などから出たい場合は、第 5 章「[リージョンの変更と複数リージョン](#リージョンの変更と複数リージョン)」を参照。複数の国を同時に持つこともできます

> 価格は 2026-12 に AWS 公式の料金 API で調べた東京リージョンの定価です。円換算は 1 ドル ≈ 155 円の概算で、実際の請求は AWS の請求書が正です。
>
> **コントロールページの表示は繁体字中国語です。** ボタン：開機＝起動、狀態＝状態、關機＝停止。メッセージ：目前沒有 VPN 機器＝VPN サーバーなし、開機中＝起動中、VPN 已就緒＝準備完了、下載設定檔＝設定ファイルをダウンロード、已關機＝停止しました、使用 Google 帳戶登入＝Google でログイン、密碼＝パスワード。`deploy.ps1` のメッセージも中国語です。

## 目次

1. [概要と設計の考え方](#1-概要と設計の考え方)
2. [構成の全体像](#2-構成の全体像)
3. [仕組み](#3-仕組み)
4. [料金](#4-料金)
5. [ゼロから構築する手順](#5-ゼロから構築する手順)
6. [普段の使い方](#6-普段の使い方)
7. [検証結果](#7-検証結果)
8. [保守とトラブルシューティング](#8-保守とトラブルシューティング)

---

## 1. 概要と設計の考え方

### 一般的な VPN の仕組み

VPN の本質は、自分のパソコンとリモートのサーバーの間に暗号化されたトンネルを作ることです。通信はすべてそのサーバーから外に出るので、Web サイトから見えるのは自分ではなくサーバーの IP になります。

よくある方法は 2 つです。

| 方法 | 欠点 |
|---|---|
| 商用 VPN を契約する | 月額料金がかかる。通信が他人のサーバーを通るので、プライバシーは事業者を信頼するしかない。IP を大勢で共有するため、サイトにブロックされたり認証を求められたりしやすい |
| クラウドサーバーを借りて自分で VPN を立てる | サーバーが 24 時間動いているので、使っていなくてもお金がかかる。長期稼働のサーバーは自分で更新・防御する必要がある |

### この方式：使う時だけ作り、使い終わったら捨てる

この方式はその逆です。**普段、AWS に VPN サーバーはまったく存在しません。** 使う時に新品のサーバーを作り、使い終わったら丸ごと削除します。

- **安い**：サーバーが存在しなければ、サーバー・IP・ディスクの料金はかからない
- **安全**：毎回まっさらなサーバーとまっさらな鍵。サーバーを消せば鍵も無効になり、長期保管や更新が必要なものがない
- **IP を他人と共有しない**：毎回新しい AWS のグローバル IP を使う

「ワンクリックで作り、ワンクリックで消す」には、常駐する「スイッチ」が必要です。それが Lambda です（後述）。Lambda は使っていない間は料金がかからないので、スイッチはずっと置いておけます。

---

## 2. 構成の全体像

![aws-vpn 構成図](docs/architecture-ja.png)

> 元ファイル [docs/architecture-ja.drawio](docs/architecture-ja.drawio) は draw.io で開いて編集できます。編集後は PNG を書き出し直してください。

| コンポーネント | ひとことで | 常駐？ | 未使用時に課金？ |
|---|---|---|---|
| **あなたの端末** | ブラウザでコントロールページを開き、WireGuard クライアントで VPN に接続 | — | — |
| **Google ログイン**（任意） | 操作しているのが本人か確認する。Google を使わない場合はパスワード | — | なし |
| **Lambda コントローラー** | コントロールページ本体＋起動・状態確認・停止・お掃除 | はい | なし |
| **起動テンプレート＋user data** | 「VPN サーバーを 1 台立てる」ための仕様書と起動スクリプト | はい | なし |
| **EC2 VPN サーバー** | VPN 本体。使う時だけ存在する | いいえ | — |
| **S3** | 今回の起動で作られた設定ファイルと QR コードを一時保管 | はい（空） | なし（空なら無料） |
| **EventBridge** | 10 分ごとに Lambda を呼び、消し忘れのサーバーがないか確認 | はい | なし |
| **VPC／サブネット／Internet Gateway** | サーバーが置かれる専用ネットワークと外への出口 | はい | なし |
| **セキュリティグループ** | サーバーのファイアウォール。VPN 用のポートだけ開ける | はい | なし |
| **IAM ロール** | Lambda とサーバーがそれぞれ何をしてよいかを決める | はい | なし |
| **Systems Manager** | 必要な時にサーバーへリモートで入ってデバッグ（SSH 不要） | — | なし |
| **CloudFormation**（任意） | 上記の AWS リソースを 1 つのテンプレートでまとめて作る。コンソールで手作業構築する場合は使わない | はい | なし |

---

## 3. 仕組み

### 1. 用語

| 用語 | ひとことで |
|---|---|
| **EC2** | AWS の仮想マシン。ここでは最小の `t4g.nano`（ARM CPU、メモリ 0.5 GB）を使う。VPN には十分 |
| **AMI（イメージ）** | 仮想マシンの OS イメージ。ここでは Ubuntu 24.04 の公式イメージ |
| **起動テンプレート（Launch Template）** | 「マシンを 1 台立てる」ための完全な仕様書：インスタンスタイプ、イメージ、ネットワーク、権限、起動スクリプト…。起動時は「これで立てて」と言うだけ |
| **user data** | 起動テンプレートに書く起動スクリプト。マシンの初回起動時に root で自動実行される |
| **IMDS** | 各 EC2 に内蔵された情報照会サービス（`169.254.169.254`）。マシンが自分のグローバル IP・ID・リージョンを調べられる。ここでは安全な v2（トークン必須）を強制 |
| **WireGuard** | 新世代の VPN プロトコル。Linux カーネルに内蔵され、OpenVPN より設定が簡単で速く、スマホの電池にも優しい |
| **Lambda** | AWS の「関数」サービス。プログラムをアップロードしておくと呼ばれた時だけ実行され、実行回数で課金。呼ばれなければ無料 |
| **Function URL** | Lambda に固定の HTTPS アドレスを付ける機能。ブラウザで開くとその Lambda が実行される。コントロールページの正体 |
| **S3** | AWS のファイルストレージ。ファイルは「バケット」に入れる |
| **署名付き URL（presigned URL）** | 電子署名と有効期限の付いた S3 のダウンロード URL。バケットは非公開で、この URL を持つ人だけが期限内にそのファイル 1 つをダウンロードできる |
| **EventBridge** | AWS のスケジュール／イベントサービス。ここでは「10 分ごとの目覚まし時計」として使う |
| **IAM ロール** | 権限設定。Lambda と EC2 にそれぞれロールがあり、呼び出せる AWS の機能を決める |
| **CloudFormation** | すべての AWS リソースを 1 つのテンプレート（`template.yaml`）に書き、コマンド 1 つで作成・変更・削除できる |
| **OAuth／ID トークン** | Google ログインの標準。ログインすると Google が「ID トークン」を発行する。中にメールアドレスが書かれ、Google が署名しているので偽造できない |

### 2. 「起動」を押してから VPN につながるまで

```mermaid
sequenceDiagram
    autonumber
    participant U as あなたのブラウザ
    participant G as Google
    participant L as Lambda
    participant E as EC2
    participant S as S3
    U->>G: ログイン（ID トークンを取得）
    U->>L: 「起動」を押す（ID トークン付き）
    L->>G: トークン検証、許可メールの照合
    L->>E: 起動テンプレートでサーバーを起動
    L-->>U: 「起動中」と返す（以後 10 秒ごとに状態を確認）
    E->>E: 起動スクリプト：WireGuard 導入、鍵生成、VPN 開始
    E->>S: QR コードと client.conf をアップロード
    U->>L: 状態を確認
    L->>S: client.conf はある？
    L-->>U: 準備完了：QR コード＋10 分有効のダウンロードリンク
    U->>E: WireGuard に設定を取り込んで接続
```

各ステップ：

1. **ログイン**：コントロールページの Google ログインボタンが Google に ID トークンを求める（パスワード方式ではブックマークのパスワードを読む。第 6 節参照）。上の図は Google 方式の例
2. **起動を押す**：ブラウザが「起動」の指示を ID トークンと一緒に Lambda へ送る
3. **検証**：Lambda はトークンを Google に送り、本物であること、このサイト向けに発行されたこと、メールが許可リストにあることを確認
4. **起動**：Lambda が EC2 の `RunInstances` を呼び、「起動テンプレートで立てて」と指定（第 3 節参照）
5. **応答**：Lambda はサーバーの完成を待たずにすぐ「起動中」と返し、ページは以後 10 秒ごとに問い合わせる
6. **サーバーの自己設定**：サーバーは起動後に user data スクリプトを実行（約 45 秒）
7. **設定ファイルのアップロード**：サーバーがあなた用の設定ファイルと QR コードを S3 にアップロード（第 5 節参照）
8. **状態確認**：ページが 10 秒ごとに Lambda に問い合わせる
9. **チェック**：Lambda が S3 にこのサーバーの `client.conf` があるか確認。あれば準備完了
10. **リンクを渡す**：Lambda が 10 分有効のダウンロードリンクを作り、QR コードと一緒に返す
11. **接続**：設定ファイルをダウンロードして WireGuard に取り込み、有効化する

### 3. EC2 の起動方法：起動テンプレート＋user data

EC2 を 1 台立てるには、決めることがたくさんあります（インスタンスタイプ、OS、ネットワーク、ファイアウォール、権限、起動時の処理）。これらはすべて**起動テンプレート**に書いておき、Lambda は毎回「これで立てて」と言うだけです。

| 起動テンプレートの設定 | 値 | 理由 |
|---|---|---|
| インスタンスタイプ | `t4g.nano` | 最も安いクラスで、VPN 1 つには十分 |
| イメージ | `resolve:ssm:/aws/service/canonical/ubuntu/server/24.04/stable/current/arm64/hvm/ebs-gp3/ami-id` | 特定のイメージ ID を固定せず、「Canonical が公開している最新の Ubuntu 24.04」と書く。毎回最新版で起動する |
| シャットダウン動作 | `terminate`（シャットダウン＝削除） | サーバーが自分でシャットダウンすれば（アイドル・時間切れ・失敗のどれでも）、AWS がディスクごと丸ごと削除する |
| IMDS | v2 を強制 | サーバー上の脆弱性経由で権限を盗まれるのを防ぐ |
| IAM ロール | このセットの S3 へのアップロードのみ＋Systems Manager で管理可能 | 乗っ取られても他のことはできない |
| セキュリティグループ | UDP 51820 のみ | WireGuard 以外は外から一切つながらない。SSH も開けない |
| タグ | `aws-vpn=<このセットの名前>`（CloudFormation＝スタック名、手作業構築＝`wg`） | Lambda はこのタグで「このセットが立てたサーバー」を探し、このタグの付いたサーバーしか削除できない。同じリージョンに 2 セットあっても互いに消し合わない |
| user data | 起動スクリプト（下表） | サーバーが起動後に自分で VPN を組み立てる |

**起動スクリプト（user data）の処理順：**

| ステップ | 内容 | 詳細 |
|---|---|---|
| 1 | 「失敗したら自爆」を設定 | どこか 1 行でもエラーになれば `shutdown -h now`。シャットダウン＝削除なので、中途半端なサーバーが課金され続けることはない |
| 2 | 上限のシャットダウンを予約 | `shutdown -h +120`：120 分後に必ずシャットダウン |
| 3 | パッケージのインストール | Ubuntu 公式リポジトリから `wireguard-tools`、`iptables`、`qrencode`（QR コード生成）、`python3-boto3`（S3 アップロード用）を入れる。サードパーティのインストールスクリプトは使わない |
| 4 | 自分の情報を取得 | IMDS でグローバル IP・インスタンス ID・リージョンを取得。グローバル IP が取れなければ失敗扱い（IP のない設定ファイルではつながらない） |
| 5 | 鍵の生成 | サーバー用とクライアント用の鍵ペア各 1 組と、事前共有鍵（PSK）。すべてサーバー上でその場で生成 |
| 6 | 設定ファイルの作成 | サーバー用の `wg0.conf` と、あなた用の `client.conf`（第 4 節参照） |
| 7 | VPN の開始 | IP 転送を有効化、NAT を設定、WireGuard を起動 |
| 8 | アイドルチェックの導入 | 1 分ごとに最終接続時刻をチェック（第 7 節参照） |
| 9 | アップロード | 先に QR コード（`client.svg`）、次に `client.conf` を S3 へ |

鍵が起動ログに出ないよう、スクリプトはあえてデバッグ出力（`set -x`）を使っていません。

### 4. WireGuard の仕組みと設定ファイルの中身

WireGuard は「公開鍵／秘密鍵」のペアを使います。それぞれの側が秘密鍵（自分で保管）と公開鍵（相手に渡す）を持ち、互いに相手の公開鍵を持っている時だけトンネルが作れます。アカウントやパスワードはありません。さらに双方共通の PSK で保護を 1 段重ねます。

ダウンロードする `client.conf` はこんな形です（鍵は伏せています）。

```ini
[Interface]
PrivateKey = <あなた側の秘密鍵>
Address = 10.66.66.2/32          # VPN 内でのあなたのアドレス
DNS = 1.1.1.1, 8.8.8.8           # 接続中に使う DNS
MTU = 1420                       # パケットサイズ。分割を避ける

[Peer]
PublicKey = <サーバーの公開鍵>
PresharedKey = <PSK>
Endpoint = 13.x.x.x:51820        # 今回のサーバーのグローバル IP
AllowedIPs = 0.0.0.0/0, ::/0     # IPv4・IPv6 の全通信を VPN に通す
PersistentKeepalive = 25         # 25 秒ごとに小さなパケットを送って接続を維持
```

| 設定 | 理由 |
|---|---|
| `AllowedIPs = 0.0.0.0/0, ::/0` | 「全通信を VPN に通す」という意味。IPv4 だけだと、IPv6 のあるネットワーク（多くのモバイル回線）で IPv6 の通信が VPN を迂回し、本当の IP が見えてしまう。サーバーは IPv6 を転送しないので、トンネルに入った IPv6 パケットは捨てられ、サイトやアプリは自動的に IPv4 を使う |
| `PersistentKeepalive = 25` | 家庭用ルーターや会社のファイアウォールが、しばらく通信がないとトンネルを切ってしまうのを防ぐ。副作用：トンネルを開いている間、サーバーは「使用中」とみなす（第 7 節参照） |
| `MTU = 1420` | VPN のパケットは外側にもう 1 枚包まれるので、大きすぎると分割されて遅くなる。1420 は WireGuard の推奨値 |

サーバー側では IP 転送を有効にし、NAT（`iptables MASQUERADE`）で VPN から来た通信をサーバー自身の IP に書き換えて送り出します。そのため Web サイトから見えるのはサーバーの東京の IP です。

### 5. 設定ファイルの受け渡し：S3＋期限付きダウンロードリンク

**課題**：設定ファイルはサーバー上で作られ、中にあなたの秘密鍵が入っています。どうやって安全に渡すか？

**方法**：サーバーがファイルを**非公開**の S3 バケットにアップロードし、コントロールページが **10 分間だけ有効なダウンロードリンク**を渡します。

```mermaid
flowchart LR
    E[EC2 サーバー<br/>client.conf を生成] -- "アップロード（アップロード権限のみ）" --> S[(非公開 S3 バケット<br/>インスタンスID/client.conf<br/>インスタンスID/client.svg)]
    L[Lambda] -- "ファイルの有無を確認<br/>署名付き URL を作成" --> S
    L -- "ダウンロードリンク（10 分有効）" --> U[あなたのブラウザ]
    U -- "リンクで直接ダウンロード" --> S
```

**なぜ安全か：**

| 仕組み | 説明 |
|---|---|
| 非公開バケット | パブリックアクセスをすべてブロック。署名のないリクエストはすべて拒否 |
| 署名付き URL | Lambda が自分の権限で「このファイル 1 つ、10 分間有効」と署名して URL を作る。URL そのものが通行証で、期限が切れれば無効 |
| 署名できるのは Lambda だけ | そして Lambda はあなたが認証（Google またはパスワード）を通過した後にしか署名しない |
| サーバーはアップロードのみ | サーバーの権限は「このバケットへのアップロード」だけ。読み取りも削除もできない |
| 暗号化と HTTPS | ファイルは S3 で暗号化保存。バケットポリシーで HTTPS 以外のアクセスを拒否 |
| URL を漏らさない | コントロールページは `Referrer-Policy: no-referrer` を付けているので、QR 画像の読み込みやダウンロード時にコントロールページの URL が外に伝わらない |
| メールを使わない | 設定ファイルはメールで送らないので、メールサーバーや受信箱に残らない |

**ファイルの保存期間：**

| 状況 | ファイルが消えるタイミング |
|---|---|
| 「停止」を押した | すぐ（Lambda がサーバーを削除すると同時にバケットを空にする） |
| サーバーが自動削除された（アイドル・時間切れ・失敗） | S3 のライフサイクルルール「1 日で期限切れ」で削除。S3 は 1 日 1 回まとめて処理するので、実際は 1～2 日以内 |

自動削除の後にファイルが 1～2 日残っても危険はありません。その鍵に対応するサーバーはもう存在しないので、手に入れても何にもつながりません。

**S3 の料金：** 「何 GB をどれだけの期間置いたか」と「リクエスト数」で課金されます。

- 保存：東京リージョンで US$0.025／GB・月。1 回の起動で置くのは 2 ファイル、合計約 120 KB（0.00012 GB）。2 日置いても約 US$0.0000002 で、実質 0
- リクエスト：1 回の起動でアップロード数回、確認数十回程度。1,000 リクエストあたり 1 セント未満
- 空のバケットは無料

### 6. コントロールページとログイン認証（2 方式から選択）

コントロールページは Lambda の Function URL です。Function URL 自体は「認証なし」（誰でもページを開ける）に設定し、**認証はプログラムの中で行います**。

| リクエスト | 使える人 | 内容 |
|---|---|---|
| `GET`（ページを開く） | 誰でも | ページ本体（ログインボタンまたはパスワード欄）を返すだけ。AWS リソースには一切触れない |
| `POST`（ボタンを押す） | 認証を通過した人 | 起動・状態確認・停止 |

認証方式は 2 つあり、デプロイ時に決めます。

| | Google ログイン | パスワード |
|---|---|---|
| 有効にする方法 | Google クライアント ID（`GOOGLE_CLIENT_ID`）を設定 | Google クライアント ID を設定せず、パスワード（`ACCESS_KEY`）を設定 |
| 事前準備 | Google Cloud で OAuth クライアントを作る（手順が 2 つ増える） | 不要 |
| URL が漏れたら | 問題なし。許可された Google アカウントがなければ入れない | `#key=` を含まない URL なら問題なし。パスワード入りの URL は鍵そのもの |
| 使える人 | 許可リストのメールアドレスのみ | パスワードを知っている人 |
| 向いている用途 | 長期の自分用、安全性重視 | お試し、Google の設定をしたくない場合 |

#### パスワード方式の仕組み

1. デプロイ時に 16 文字以上のパスワードを設定（デプロイスクリプトを使えば自動生成）
2. ブックマークを `コントロールページ URL/#key=パスワード` にする。URL の `#` 以降は「フラグメント」と呼ばれ、**ブラウザはこれをサーバーに送らない**ので、パスワードは AWS のアクセスログに残らず、Referer でも漏れない
3. ページの JavaScript が `#key=` のパスワードを読み、ボタンを押すたびに `Authorization` ヘッダーに入れて Lambda へ送る
4. Lambda は固定時間比較（応答時間からパスワードを推測されないように）で一致を確認
5. URL に `#key=` がない時はパスワード入力欄を表示
6. パスワードが違えば 401 を返し、ページに「密碼錯誤」（パスワードが違います）と表示

パスワードは Lambda の環境変数に保存されるので、あなたの AWS コンソールにログインできる人には見えます。パスワードを変えるにはこの環境変数を変更します（デプロイスクリプトなら `.\deploy.ps1 -RotateKey`）。

#### Google ログインの仕組み

1. ページが Google 公式のログイン部品を読み込み、ログインを押すと、Google が本人確認したうえで **ID トークン**をページに渡す
2. ID トークンには、メールアドレス、どのサイト向けに発行したか（OAuth クライアント ID）、有効期限（約 1 時間）が書かれ、Google の電子署名が付いている
3. ボタンを押すたびに、ページは ID トークンを `Authorization` ヘッダーに入れて Lambda へ送る
4. Lambda はトークンを Google の検証サービス（`oauth2.googleapis.com/tokeninfo`）に送り、Google が中身を返して本物であることを保証する
   - 別の方法として、Google の公開鍵を使って Lambda 内でトークンの署名を自分で検証し、毎回 Google に問い合わせない方法もある。tokeninfo は毎回ネットワークの往復が増え、呼び出し回数の制限もあるため、Google は本番ではこちらを推奨している
   - ここで tokeninfo を選んだのは、Python の標準機能だけで済み、Lambda のプログラムを 1 ファイルに保てるので、手作業構築ではコンソールにそのまま貼り付けられるため。個人利用の呼び出し回数は制限よりはるかに少ない
5. Lambda は 3 点を確認：
   - `aud`（発行先）がこのセットのクライアント ID と一致：他のサイト向けのトークンの流用を防ぐ
   - `email_verified` が true
   - メールアドレスが許可リスト（デプロイ時の `AllowedEmails` パラメータ）にある

| 結果 | 応答 | ページの表示 |
|---|---|---|
| トークンなし、偽物、期限切れ | 401 | 請重新登入（再ログインしてください） |
| トークンは本物だがメールがリストにない | 403 | 此帳號（xxx）沒有權限（このアカウントには権限がありません） |
| 通過 | 200 | 操作を実行 |

**URL が漏れても問題ない理由**：URL で開けるのはログインページだけです。許可された Google アカウントがなければ何もできません。

**Google 側で必要な設定**：OAuth クライアント（種類は「ウェブ アプリケーション」）を作り、コントロールページの URL を「承認済みの JavaScript 生成元」に追加します。Google は、ここに載っているサイトにだけこのクライアントのログイン部品の使用を許可します（第 5 章の手順 1・10 参照）。

### 7. 自動削除：4 つの安全装置

サーバーは「シャットダウン＝削除」に設定されているので、以下のどれかでシャットダウンが起きれば、サーバーは丸ごと削除されます。

```mermaid
flowchart TD
    B([サーバー起動]) --> U{起動スクリプトの<br/>全ステップが成功？}
    U -- いいえ --> X[即シャットダウン＝削除]
    U -- はい --> R[準備完了、上限のシャットダウンを予約]
    R --> M{1 分ごとにチェック}
    M --> T{起動から 120 分たった？}
    T -- はい --> X
    T -- いいえ --> H{WireGuard の最終ハンドシェイクから<br/>30 分以上たった？}
    H -- はい（トンネルを閉じた） --> X
    H -- いいえ（トンネルが開いている） --> M
    L([EventBridge 10 分ごと<br/>またはボタン操作時]) --> C{上限を 5 分過ぎても動いている？<br/>または起動 10 分後も準備未完了？}
    C -- はい --> K[Lambda がサーバーを削除]
    C -- いいえ --> N[何もしない]
    P([「停止」を押す]) --> D[サーバー削除＋S3 を空に]
```

| 安全装置 | 実行者 | 条件 | 防ぐもの |
|---|---|---|---|
| ① アイドル削除 | サーバー自身、1 分ごとにチェック | WireGuard の最終ハンドシェイクから 30 分以上 | 使い終わって停止を押し忘れる |
| ② 上限削除 | サーバー自身、起動時に予約 | 起動から 120 分、**使用中かどうかに関係なく** | トンネルを開いたまま忘れる |
| ③ 起動失敗時の自爆 | サーバー自身 | 起動スクリプトのどこかでエラー | 中途半端なサーバーが課金され続ける |
| ④ 外部チェック | Lambda（EventBridge 10 分ごと＋ボタン操作のたび） | 上限を 5 分過ぎても動いている、または起動 10 分後も準備未完了 | AWS の再起動で予約が消える、起動スクリプトが固まる |

**「アイドル」の判定方法**：トンネルが開いている間、WireGuard クライアントは 25 秒ごとに接続維持のパケットを送るので、トンネルが開いている限りサーバーにはハンドシェイクが見え続け、使用中とみなされます。**「アイドル」＝ WireGuard で無効化した（またはパソコンの電源を切った・ネットが切れた）後の 30 分です。** 無効化しないままなら、② の 120 分上限で削除されます。

**④ が必要な理由**：①②③ はすべてサーバーの中で動きます。AWS のメンテナンスでサーバーが再起動されると予約したシャットダウンは消えますし、起動スクリプトが固まればアイドルチェックはまだ入っていません。そうした場合は、外部の Lambda が定期的に見て、いるべきでないサーバーを消すしかありません。

### 8. セキュリティ設計のまとめ

| 項目 | 方法 |
|---|---|
| 操作できる人 | Google ログイン＋メール許可リスト、またはパスワード（URL の `#` フラグメントに置き、サーバーのログに残らない） |
| 誤操作 | ページを開くだけでは何も起きない。起動・停止はボタン（POST） |
| 鍵 | 起動のたびにサーバー上で生成。サーバーの秘密鍵はサーバーの外に出ない。ログに残らない。サーバー削除で無効 |
| 設定ファイルの受け渡し | 非公開 S3＋暗号化＋HTTPS のみ＋10 分の署名付き URL＋メールなし |
| 外部への公開 | UDP 51820 のみ。SSH は開けず、サーバーに入るには Systems Manager |
| IPv6 | すべてトンネルに流し、VPN を迂回しない |
| Lambda の権限 | この起動テンプレートでの起動、`aws-vpn` タグ（値はこのセットの名前）付きサーバーの削除、このセットの S3 の読み書きのみ |
| サーバーの権限 | このセットの S3 へのアップロードのみ |
| 最悪の場合 | Google アカウントが乗っ取られる（またはパスワードが漏れる）と、相手はこの VPN を起動・停止して通信量を使えるが、AWS アカウント内の他のものには一切触れない |

#### コントロールページに大量リクエストが来るリスク

コントロールページの URL には入口の制限がなく、認証は Lambda のプログラム内で行うため、**ログインしていないリクエストでも Lambda が 1 回呼ばれます**（判定して 401 を返す）。呼び出し回数で課金されます。

- **料金**：100 万回あたり約 US$0.2、加えてわずかな実行時間とログの料金。毎月最初の 100 万回は無料。誰かがプログラムで一日中リクエストを送り続けても、アカウントの Lambda 同時実行数の上限（新しいアカウントは多くの場合 10）で頭打ちになり、最悪でも 1 日あたり約 US$2～3。相手がやめるか、あなたが対処するまで続く。その間は同じアカウントの他の Lambda も実行枠を取れなくなることがある
- **推測は不可能**：URL の中央は 32 文字のランダム文字列（約 6×10⁴⁹ 通り）。AWS は共通のワイルドカード証明書（`*.lambda-url.<リージョン>.on.aws`）を使うので、あなたの URL が公開の証明書ログに載ることはない。相手が URL を知る方法は流出だけ
- **流出を防ぐ**：コントロールページの URL を公開の場に貼らない。スクリーンショットではアドレスバーを隠す。ページは Referer で URL を他サイトに渡さない設定済み
- **早く気づく**：「Billing and Cost Management」→「Budgets」で月額の費用アラートを作る（例：US$5 を超えたらメール）。異常な料金が出れば通知が来る
- **まず止血**：Lambda →「Configuration」→「Function URL」→「Edit」→ Auth type を **AWS_IAM** に変更 → Save。コントロールページはすぐ開けなくなり、リクエストは Lambda が呼ばれる前に拒否されるので課金も止まる。同じ URL に戻すなら **NONE** に戻せばよい（CloudFormation でデプロイした場合、`deploy.ps1` を再実行しても自動では戻らない）。URL を変える場合は次の項目
- **新しい URL にする**：
  - コンソールで手作業構築した場合：同じ画面で Function URL を「Delete」し、手順 9 どおりに作り直す。新しい URL は別のランダム文字列になり、古い URL は以後使えない。ブックマークを更新し、Google 方式なら新しい URL を OAuth クライアントの JavaScript 生成元に追加（手順 10）
  - CloudFormation でデプロイした場合：スタックごと削除して `deploy.ps1` で作り直す（約 5 分）。ブックマークファイルに新しい URL が書かれ、パスワード方式ならパスワードも新しくなる。Google 方式は同様に JavaScript 生成元を更新

---

## 4. 料金

AWS は使った分だけ課金されます。以下は東京リージョン（ap-northeast-1）の 2026-12 時点の公式定価です（円は 1 ドル ≈ 155 円の概算）。

### 起動中だけかかる料金

| 項目 | 単価 | 1 時間あたり |
|---|---|---|
| EC2 t4g.nano | US$0.0054／時間 | US$0.0054 |
| パブリック IPv4 アドレス | US$0.005／時間 | US$0.0050 |
| ルートディスク gp3 8 GB | US$0.096／GB・月 | US$0.0011 |
| **合計** | | **約 US$0.0115 ≈ 1.8 円** |

### 通信量でかかる料金

| 項目 | 単価 |
|---|---|
| AWS からインターネットへ | US$0.114／GB ≈ 18 円／GB（毎月 100 GB まで AWS 全体の無料枠あり） |
| AWS への受信 | 無料 |

VPN の通信は「サーバーに 1 回入って 1 回出る」ので、**課金されるのはサーバーが送り出す量**です。あなたが 1 GB ダウンロードすれば、サーバーはその 1 GB をあなたに送るので、1 GB の送信として数えられます。

### 起動していない時

| 項目 | 料金 |
|---|---|
| Lambda、Function URL | 毎月最初の 100 万回は無料。EventBridge が 10 分ごとに呼ぶので月約 4,300 回で、無料枠よりはるかに少ない |
| EventBridge のスケジュールルール | 追加料金なし |
| VPC、サブネット、Internet Gateway、セキュリティグループ、起動テンプレート、IAM、CloudFormation | 無料 |
| S3 | 空なら無料。ファイルがある時は第 3 章第 5 節参照で、実質 0 |
| CloudWatch Logs | Lambda のログは月に数 MB、保存 30 日で無料枠内 |

### 試算

| 使い方 | 料金の目安 |
|---|---|
| 1 か月まったく使わない | ほぼ 0 |
| 1 時間使って 1 GB ダウンロード | サーバー 1.8 円＋通信 18 円（無料枠を超えた場合）≈ 20 円 |
| 停止を忘れ、トンネルも開いたまま | 最長 2 時間で自動削除：サーバー約 3.6 円 |

---

## 5. ゼロから構築する手順

この章では、**AWS コンソール**（Web 画面）をクリックしながら一式を構築する手順を一歩ずつ説明します。プログラミングも AWS CLI のインストールも不要で、所要時間は 40～60 分ほどです。貼り付けるプログラムと権限設定はこのリポジトリの `lambda/`、`manual/` フォルダにあるので、コピーして貼るだけです。

> 画面の項目名は、AWS コンソールと Google Cloud Console を**英語表示**にした時の表記です。日本語表示の場合は対応する項目を選んでください。

仕組みはもうわかっていて、コマンド 1 つで済ませたい場合は、最後の「[近道 CloudFormation で一括デプロイ](#近道-cloudformation-で一括デプロイ)」へ。AI エージェントに構築させるなら、[AGENTS.md](AGENTS.md) を読むよう指示してください。

```mermaid
flowchart TD
    S0[0. 事前準備<br/>認証方式を決める] --> S1[1. Google OAuth クライアント<br/>Google 方式のみ]
    S1 --> S2[2. VPC ネットワーク]
    S2 --> S3[3. セキュリティグループ]
    S3 --> S4[4. S3 バケット]
    S4 --> S5[5. EC2 用 IAM ロール]
    S5 --> S6[6. 起動テンプレート＋起動スクリプト]
    S6 --> S7[7. Lambda 用 IAM ロール]
    S7 --> S8[8. Lambda 関数]
    S8 --> S9[9. Function URL]
    S9 --> S10[10. Google にコントロールページ URL を追加<br/>Google 方式のみ]
    S10 --> S11[11. EventBridge 定期お掃除]
    S11 --> S12[12. テスト]
    S12 --> S13[13. ブックマーク]
```

### 構築中にメモしておく値

途中で作られる ID のうち、後の手順で使うものがあります。メモ帳を開いておき、作業しながら埋めていくのがおすすめです。

| 項目 | どの手順で作られるか | 形式の例 |
|---|---|---|
| AWS アカウント ID | コンソール右上のアカウントメニュー | `123456789012`（12 桁） |
| リージョンコード | コンソール右上のリージョンメニュー | `ap-northeast-1`（東京） |
| Google クライアント ID（Google 方式） | 手順 1 | `数字-ランダム文字列.apps.googleusercontent.com` |
| コントロールページのパスワード（パスワード方式） | 手順 0 で自分で生成 | 英数字 16 文字以上 |
| サブネット A、B の ID | 手順 2 | `subnet-0abc...` |
| バケット名 | 手順 4 | `aws-vpn-config-<ランダム文字列>` |
| 起動テンプレート ID | 手順 6 | `lt-0abc...` |
| コントロールページの URL（Function URL） | 手順 9 | `https://xxxx.lambda-url.ap-northeast-1.on.aws` |

### 手順 0：事前準備

1. **AWS アカウント**：クレジットカード登録済みのもの。[AWS コンソール](https://console.aws.amazon.com/)にログイン
2. **リージョンを切り替える**：コンソール右上のリージョンメニューで「Asia Pacific (Tokyo) ap-northeast-1」を選ぶ。**以後の手順はすべて同じリージョンで行う**（IAM はリージョンがないので除く）。別の国から出たい場合は全手順でそのリージョンを選ぶ。全リージョンのコードと注意点は、この章の後半「リージョンの変更と複数リージョン」を参照
3. **WireGuard クライアント**：[wireguard.com/install](https://www.wireguard.com/install/) からダウンロードしてインストール（Windows、macOS、iOS、Android 対応）
4. **コントロールページの認証方式を決める**（違いは第 3 章第 6 節）：
   - **Google ログイン**：より安全。手順 1 と 10 が増え、Google アカウントが必要
   - **パスワード**：より簡単。手順 1 と 10 は飛ばす。ここで**英数字 16 文字以上**のパスワードを作ってメモしておく（パスワードマネージャーで生成可。英字・数字・`-`・`_` のみ）

### 手順 1：Google OAuth クライアントを作る（Google 方式のみ）

**目的**：コントロールページで「Google ログイン」により本人確認できるようにする。**パスワード方式なら手順 2 へ。**

1. [Google Cloud Console](https://console.cloud.google.com/) を開き、左上のプロジェクトメニュー →「New project」、名前を `aws-vpn` にして作成し、そのプロジェクトに切り替える
2. 左メニュー（☰）→「Google Auth Platform」→「Get started」：
   - App information：名前 `aws-vpn`、ユーザーサポートメールは自分
   - Audience：**External**
   - Contact information：自分のメールアドレス
   - ポリシーに同意 → Create
3. 左「Audience」→「Test users」→「Add users」→ ログインに使う Google アカウントを入力 → Save
   （アプリが「Testing」状態の間は、ここに載っているアカウントしかログインできない。ちょうどよい第一関門になる）
4. 左「Clients」→「Create client」：
   - Application type：**Web application**
   - Name：`aws-vpn`
   - Authorized JavaScript origins：**いったん空欄**（手順 10 で戻って追加）
   - Create
5. 「**Client ID**」をコピーしてメモ。クライアントシークレットは使わない

> クライアント ID は秘密情報ではなく、もともと Web ページのソースに出るものです。このセットは Google ログインを本人確認（openid、email）にしか使わないので、Google の審査は不要です。

### 手順 2：VPC ネットワークを作る

**目的**：VPN サーバー専用のネットワークで、直接インターネットに出られるサブネットを 2 つ用意する（2 つのアベイラビリティゾーン。片方に空きがなければもう片方を使う）。

1. コンソールで「**VPC**」を検索 → 左「Your VPCs」→ 右上の「**Create VPC**」
2. 設定：

   | 項目 | 値 |
   |---|---|
   | Resources to create | **VPC and more**（VPC、サブネット、ルート、Internet Gateway を一度に作る） |
   | Name tag auto-generation | チェックして `aws-vpn` と入力 |
   | IPv4 CIDR block | `10.200.0.0/16` |
   | IPv6 CIDR block | No IPv6 CIDR block |
   | Number of Availability Zones (AZs) | **2** |
   | Number of public subnets | **2** |
   | Number of private subnets | **0** |
   | NAT gateways | **None**（NAT Gateway は高額で、このセットには不要） |
   | VPC endpoints | **None** |

3. 右下の「**Create VPC**」、すべて完了するのを待って →「View VPC」
4. **グローバル IP の自動割り当てを有効にする**：左「**Subnets**」→ 名前に `aws-vpn` と `public` を含む 2 つのサブネットの**それぞれ**で：
   - 選択 → 右上「Actions」→「**Edit subnet settings**」
   - 「**Enable auto-assign public IPv4 address**」にチェック → Save
5. 2 つのサブネットの **Subnet ID**（`subnet-...`）をメモ

> グローバル IP を自動で割り当てる理由：VPN サーバーにグローバル IP がないと、あなたの WireGuard から接続できず、サーバーも通信をインターネットに送り出せません。

### 手順 3：セキュリティグループ（サーバーのファイアウォール）を作る

**目的**：WireGuard の接続だけを通し、それ以外はすべて遮断する（SSH も開けない）。

1. コンソールで「**EC2**」を検索 → 左「Network & Security」→「**Security Groups**」→「**Create security group**」
2. 設定：

   | 項目 | 値 |
   |---|---|
   | Security group name | `aws-vpn-wg` |
   | Description | `WireGuard only` |
   | VPC | 手順 2 で作った `aws-vpn-vpc` |
   | Inbound rules | Add rule → Type **Custom UDP**、Port range **51820**、Source **Anywhere-IPv4**（`0.0.0.0/0`） |
   | Outbound rules | デフォルトのまま（すべて許可。サーバーがインターネットに出るため） |

3. 「**Create security group**」

### 手順 4：S3 バケット（設定ファイルの一時置き場）を作る

**目的**：サーバーが作った設定ファイルをここに置き、コントロールページが期限付きのダウンロードリンクを作る。

1. コンソールで「**S3**」を検索 →「**Create bucket**」
2. 設定：

   | 項目 | 値 |
   |---|---|
   | Bucket type | General purpose |
   | Bucket name | `aws-vpn-config-` の後にランダムな英小文字・数字を 5～8 文字（全世界で一意である必要がある） |
   | Object Ownership | ACLs disabled（デフォルト） |
   | Block all public access | **チェック**（デフォルト） |
   | Bucket Versioning | Disable（デフォルト） |
   | Default encryption | SSE-S3（デフォルト） |

3. 「**Create bucket**」、**バケット名**をメモ
4. **1 日で自動削除する設定**：バケットを開く →「**Management**」タブ →「**Create lifecycle rule**」
   - Lifecycle rule name：`expire-configs`
   - Choose a rule scope：**Apply to all objects in the bucket**、下の確認欄にもチェック
   - Lifecycle rule actions：「**Expire current versions of objects**」にチェック
   - Days after object creation：**1**
   - 「Create rule」
5. **HTTPS だけ許可する**：バケット →「**Permissions**」タブ →「Bucket policy」→「**Edit**」→ [`manual/bucket-policy.json`](manual/bucket-policy.json) の中身を貼り、`<你的 bucket 名稱>`（バケット名）を実際の名前に置き換える →「Save changes」

> `manual/` のファイルのプレースホルダーは中国語です：`<你的 bucket 名稱>`＝バケット名、`<區域>`＝リージョン、`<帳號 ID>`＝アカウント ID、`<啟動範本 ID>`＝起動テンプレート ID、`<EC2 角色名稱>`＝EC2 ロール名、`<你的 S3 bucket 名稱>`＝S3 バケット名。

### 手順 5：EC2 用の IAM ロールを作る

**目的**：VPN サーバーに最小限の権限を与える。あなたのバケットへの設定ファイルのアップロードと、必要な時に Systems Manager でリモートからデバッグに入れることだけ。

1. コンソールで「**IAM**」を検索 → 左「**Roles**」→「**Create role**」
2. Trusted entity type：**AWS service**、Use case：**EC2** → Next
3. Permissions：**`AmazonSSMManagedInstanceCore`** を検索してチェック → Next
4. Role name：`aws-vpn-ec2-role` →「**Create role**」
5. 作ったロールを開く →「**Add permissions**」→「**Create inline policy**」→「**JSON**」に切り替え
6. [`manual/ec2-role-policy.json`](manual/ec2-role-policy.json) の中身を貼り、`<你的 bucket 名稱>` を置き換え → Next
7. Policy name：`put-config` →「**Create policy**」

### 手順 6：起動テンプレート＋起動スクリプトを作る

**目的**：「VPN サーバーを 1 台立てる」仕様書を書く。以後、Lambda は「これで立てて」と言うだけになる。

1. 先に起動スクリプトを準備：[`manual/user-data.sh`](manual/user-data.sh) を開き、先頭の `BUCKET="<你的 S3 bucket 名稱>"` を手順 4 のバケット名に変える。他の 3 つの設定（上限 120 分、アイドル 30 分、ポート 51820）はデフォルトのままでよい
2. EC2 コンソール → 左「Instances」→「**Launch Templates**」→「**Create launch template**」
3. 設定：

   | 区分 | 項目 | 値 |
   |---|---|---|
   | 名前 | Launch template name | `aws-vpn-wg` |
   | Application and OS Images | イメージ | Quick Start →「**Ubuntu**」→「Ubuntu Server 24.04 LTS」、Architecture は **64-bit (Arm)** |
   | Instance type | | **t4g.nano** |
   | Key pair | | **Don't include in launch template**（SSH は使わない） |
   | Network settings | Subnet | **Don't include in launch template**（Lambda が起動時に指定） |
   | | Firewall (security groups) | Select existing → **aws-vpn-wg** |
   | Storage | | デフォルトのまま（8 GiB gp3） |
   | Resource tags | 1 つ目 | Key `aws-vpn`、Value `wg`、Resource types は **Instances** と **Volumes** |
   | | 2 つ目 | Key `Name`、Value `aws-vpn-wg`、Resource types は **Instances** |
   | Advanced details | IAM instance profile | **aws-vpn-ec2-role** |
   | | Shutdown behavior | **Terminate**（シャットダウン＝削除。最も重要な設定） |
   | | Metadata accessible | Enabled |
   | | Metadata version | **V2 only (token required)** |
   | | User data | 1 で編集した `user-data.sh` を丸ごと貼る |

4. 「**Create launch template**」、**Launch template ID**（`lt-...`）をメモ

> **タグ `aws-vpn=wg` は必須**：Lambda はこのタグでサーバーを探し、権限もこのタグの付いたサーバーの削除しか許していません。
>
> **バケット名は必ず変更**：変えないと、サーバーは起動直後に停止して自爆します（起動ログに「BUCKET が設定されていない」と出ます）。
>
> **イメージは古くなる**：ここで選ぶのは「今」の Ubuntu で、新版が出ても自動では切り替わりません。ときどき起動テンプレートの「Actions → Modify template (Create new version)」で最新の Ubuntu 24.04 を選び直してください（Lambda は常に最新バージョンのテンプレートを使います）。

### 手順 7：Lambda 用の IAM ロールを作る

**目的**：コントローラーにこのセットで必要なことだけを許す。この起動テンプレートでの起動、サーバーの照会、タグ付きサーバーの削除、設定ファイルの読み書き。

1. IAM →「Roles」→「**Create role**」
2. Trusted entity type：**AWS service**、Use case：**Lambda** → Next
3. Permissions：**`AWSLambdaBasicExecutionRole`**（ログ用）を検索してチェック → Next
4. Role name：`aws-vpn-lambda-role` →「Create role」
5. ロールを開く →「Add permissions」→「Create inline policy」→「JSON」
6. [`manual/lambda-role-policy.json`](manual/lambda-role-policy.json) を貼り、以下のプレースホルダーをすべて置き換える（メモ帳の「すべて置換」が便利）：

   | プレースホルダー | 置き換える値 |
   |---|---|
   | `<區域>`（リージョン） | `ap-northeast-1` |
   | `<帳號 ID>`（アカウント ID） | 12 桁のアカウント ID |
   | `<啟動範本 ID>`（起動テンプレート ID） | 手順 6 の `lt-...` |
   | `<你的 bucket 名稱>`（バケット名） | 手順 4 のバケット名 |
   | `<EC2 角色名稱>`（EC2 ロール名） | 手順 5 のロール名 `aws-vpn-ec2-role` |

7. Next → Policy name：`control-vpn` →「Create policy」

### 手順 8：Lambda 関数（コントローラー）を作る

**目的**：コントロールページと起動・停止のプログラムを置く。

1. コンソールで「**Lambda**」を検索 →「**Create function**」
2. 設定：

   | 項目 | 値 |
   |---|---|
   | | **Author from scratch** |
   | Function name | `aws-vpn-controller` |
   | Runtime | **Python 3.13** |
   | Architecture | **arm64** |
   | Permissions → Change default execution role | **Use an existing role** → `aws-vpn-lambda-role` |

3. 「**Create function**」
4. **プログラムを貼る**：「Code」タブで `lambda_function.py` を開き、中身をすべて消して [`lambda/index.py`](lambda/index.py) の全文を貼る →「**Deploy**」
5. **エントリポイントを変更**：「Code」タブの下のほう →「Runtime settings」→「Edit」→ Handler を **`lambda_function.handler`** に → Save
6. **タイムアウトを変更**：「Configuration」タブ →「General configuration」→「Edit」→ Timeout を **15 sec** に → Save
7. **環境変数を設定**：「Configuration」→「Environment variables」→「Edit」→「Add environment variable」で 1 つずつ：

   | Key | Value |
   |---|---|
   | `GOOGLE_CLIENT_ID` | **Google 方式**：手順 1 のクライアント ID。パスワード方式では**この変数を追加しない** |
   | `ALLOWED_EMAILS` | **Google 方式**：ログインを許可する Google アカウント。複数ならカンマ区切り |
   | `ACCESS_KEY` | **パスワード方式**：手順 0 で作ったパスワード |
   | `LAUNCH_TEMPLATE_ID` | 手順 6 の `lt-...` |
   | `SUBNET_IDS` | 手順 2 の 2 つのサブネット ID をカンマ区切り（`subnet-aaa,subnet-bbb`） |
   | `CONFIG_BUCKET` | 手順 4 のバケット名 |
   | `MAX_MINUTES` | `120`（起動スクリプトと同じ値に） |
   | `IDLE_MINUTES` | `30`（起動スクリプトと同じ値に） |

   → Save

### 手順 9：Function URL（コントロールページの URL）を作る

1. 同じ Lambda →「Configuration」→「**Function URL**」→「**Create function URL**」
2. Auth type：**NONE**（誰でもページを開ける。本当の認証はプログラム内で行う）
3. Save し、表示された **Function URL** をコピーしてメモ

> 「URL 経由での呼び出しを許可する」権限はコンソールが自動で付けるので、別途の設定は不要です。

### 手順 10：Google にコントロールページの URL を追加する（Google 方式のみ）

パスワード方式ならこの手順は飛ばします。

1. Google Cloud Console に戻る →「Google Auth Platform」→「Clients」→ 手順 1 の `aws-vpn` をクリック
2. 「Authorized JavaScript origins」→「Add URI」→ Function URL を貼り、**末尾の `/` を消す** → Save
3. 反映まで数分待つ（すぐ試すとログインで「origin not authorized」と出る）

### 手順 11：EventBridge の定期お掃除を設定する

**目的**：10 分ごとに Lambda を呼んでチェックし、時間切れや固まったサーバーを削除する（第 3 章第 7 節の安全装置 ④）。

1. コンソールで「**Amazon EventBridge**」を検索 → 左「Scheduler」→「**Schedules**」→「**Create schedule**」
2. 設定：

   | 項目 | 値 |
   |---|---|
   | Schedule name | `aws-vpn-sweep` |
   | Occurrence | **Recurring schedule** |
   | Schedule type | **Rate-based schedule**：`10` **minutes** |
   | Flexible time window | **Off** |

3. Next → Target：**AWS Lambda — Invoke** → Lambda function に `aws-vpn-controller` → Payload に `{}` → Next
4. Permissions：**Create new role for this schedule** → Next →「**Create schedule**」

（任意）Lambda が一度呼ばれた後、**CloudWatch** →「Log groups」→ `/aws/lambda/aws-vpn-controller` →「Actions → Edit retention setting」→ **1 month** にすると、ログが際限なく溜まるのを防げます。

### 手順 12：テスト

1. ブラウザで Function URL を開く：
   - Google 方式：「使用 Google 帳戶登入」（Google でログイン）を押す
   - パスワード方式：Function URL の直後に `#key=パスワード` を付ける。例：`https://xxxx.lambda-url.ap-northeast-1.on.aws/#key=パスワード`（Function URL の末尾にはもともと `/` があるので、もう 1 つ足さない）。Function URL だけを開いてパスワード欄に入力してもよい

   →「目前沒有 VPN 機器」（VPN サーバーなし）と表示されればよい
2. 「**開機**」（起動）を押す →「開機中…」（起動中）と表示され、約 70 秒後に QR コードと「下載設定檔」（設定ファイルをダウンロード）が出る
3. 設定ファイルをダウンロード → WireGuard「ファイルからトンネルをインポート」→ 有効化
4. https://checkip.amazonaws.com を開く → AWS の IP（自宅の IP ではない）が表示されればよい
5. WireGuard で無効化 → コントロールページで「**關機**」（停止）を押す →「已關機」（停止しました）と表示されればよい
6. EC2 コンソールの「Instances」→ そのサーバーの状態が **Terminated** になればよい

うまくいかない時は第 8 章のトラブルシューティング表を参照してください。

### 手順 13：ブックマークする

コントロールページをブラウザのブックマークに入れれば、以後はここから起動・停止できます。完成です！

- Google 方式：Function URL をブックマーク
- パスワード方式：手順 12 の `#key=パスワード` 付き URL をブックマークすれば、開くだけで入れる。このブックマークは鍵そのものなので共有しないこと。パスワードをブックマークに入れたくなければ Function URL だけを保存し、毎回パスワード欄に入力する

### 後から設定を変える

| 変えたいもの | 変更する場所 |
|---|---|
| 上限時間、アイドル時間 | **2 か所とも変更**：Lambda の環境変数 `MAX_MINUTES`／`IDLE_MINUTES` と、起動テンプレートの起動スクリプト（起動テンプレートの「Actions → Modify template (Create new version)」で User data を編集） |
| ログインを許可するアカウント（Google 方式） | Lambda の環境変数 `ALLOWED_EMAILS`。Google のアプリがまだ「Testing」状態なら、Google のテストユーザーにも追加 |
| パスワード（パスワード方式） | Lambda の環境変数 `ACCESS_KEY`、そしてブックマークを更新 |
| 認証方式の切り替え | Google → パスワード：`GOOGLE_CLIENT_ID` を削除し `ACCESS_KEY` を追加。パスワード → Google：手順 1・10 を行い、`GOOGLE_CLIENT_ID`、`ALLOWED_EMAILS` を追加 |
| Ubuntu イメージの更新 | 起動テンプレートの新バージョンを作り、最新の Ubuntu 24.04 を選び直す |
| 出口の国を変える | 次節「リージョンの変更と複数リージョン」を参照 |

### すべて削除する

この順番で削除します（逆順だと依存関係で消せません）。

1. コントロールページで「停止」を押し、EC2 にサーバーが動いていないことを確認
2. EventBridge Scheduler：`aws-vpn-sweep` を削除
3. Lambda：`aws-vpn-controller` を削除（Function URL も一緒に消える）。CloudWatch →「Log groups」→ `/aws/lambda/aws-vpn-controller` を削除（Lambda を消してもロググループは残る）
4. S3：先に「Empty」でバケットを空にしてから「Delete」
5. EC2：起動テンプレート `aws-vpn-wg` を削除
6. IAM：ロール `aws-vpn-lambda-role`、`aws-vpn-ec2-role`、Scheduler が自動で作ったロールを削除
7. VPC：`aws-vpn-vpc` を削除（サブネット、Internet Gateway、ルートテーブル、セキュリティグループも一緒に消える）
8. Google Cloud Console：`aws-vpn` プロジェクトを削除（または JavaScript 生成元だけ削除）

### リージョンの変更と複数リージョン

**考え方**：VPN の出口 IP がどの国になるかは、サーバーを立てる AWS リージョンで決まります。セット一式（VPC、サーバー、Lambda、S3）は 1 つのリージョンに結びついているので：

- **国を変える＝別のリージョンにもう 1 セット作る**。元のセットは残しても消してもよい
- **複数のセットを同時に持てる**。セットごとにコントロールページの URL があり、出たい国のブックマークを開けばよい。コントロールページには「出口區域」（出口リージョン）が表示される
- 起動していなければどのセットも無料なので、セットを増やしても費用は増えない

**なぜリージョンごとに一式作り直すのか**：AWS のリソースの多くは「リージョン単位」で、東京に作れば東京にしか存在せず、米国からは見えないし使えません。このセットで使うリソースのうち、グローバルなのは IAM だけです。

| リソース | 範囲 | リージョンを変える時 |
|---|---|---|
| EC2 サーバー、起動テンプレート（起動スクリプトを含む） | リージョン | 作り直す |
| VPC、サブネット、Internet Gateway、セキュリティグループ | リージョン | 作り直す |
| Lambda、Function URL | リージョン | 作り直す（リージョンごとにコントロールページ URL が 1 つ） |
| S3 バケット | リージョン（名前は全世界で一意、データは作成時に選んだリージョンに保存） | 作り直す |
| EventBridge スケジュール | リージョン | 作り直す |
| IAM ロール | **グローバル** | 技術的には共用できるが、ポリシー JSON にリージョン・バケット・起動テンプレート ID が書かれているので、リージョンごとに別に作るのがおすすめ |
| Google OAuth クライアント（Google 方式） | Google 側。AWS のリージョンとは無関係 | 同じものを共用し、新しいコントロールページ URL を「Authorized JavaScript origins」に追加 |

リージョンごとに一式そろえておくと互いに独立するので、あるリージョンで問題が起きても、ある国を削除しても、他には影響しません。

**複数リージョンを作った時の切り替え方：**

1. WireGuard で今のトンネル（例：`aws-vpn-ap-northeast-1`）を無効化
2. 別の国のコントロールページのブックマークを開く →「起動」→ `aws-vpn-<そのリージョン>.conf` をダウンロード → 取り込み → 有効化
3. 元の国を使わなくなったら、そのコントロールページで「停止」（忘れてもトンネルを閉じて 30 分後に自動削除）

- **同時に使える国は 1 つ**：どのトンネルも全通信を流すので、WireGuard で全通信のトンネルを 1 つ有効にすると、もう 1 つは自動で無効になる
- **両方起動していれば両方課金される**ので、使わない国は停止すること

**AWS の全リージョン**（2026-12 に AWS API で照会。「リージョンコード」列はそのままコピーできます）：

| 場所 | AWS での名前 | リージョンコード | 有効化が必要？ | t4g.nano のある AZ 数 |
|---|---|---|---|---|
| 日本・東京 | Asia Pacific (Tokyo) | `ap-northeast-1` | いいえ | 3 |
| 日本・大阪 | Asia Pacific (Osaka) | `ap-northeast-3` | いいえ | 3 |
| 韓国・ソウル | Asia Pacific (Seoul) | `ap-northeast-2` | いいえ | 4 |
| 台湾・台北 | Asia Pacific (Taipei) | `ap-east-2` | **はい** | 3 |
| 香港 | Asia Pacific (Hong Kong) | `ap-east-1` | **はい** | 3 |
| シンガポール | Asia Pacific (Singapore) | `ap-southeast-1` | いいえ | 3 |
| インドネシア・ジャカルタ | Asia Pacific (Jakarta) | `ap-southeast-3` | **はい** | 3 |
| マレーシア | Asia Pacific (Malaysia) | `ap-southeast-5` | **はい** | 未確認 |
| タイ | Asia Pacific (Thailand) | `ap-southeast-7` | **はい** | 未確認 |
| インド・ムンバイ | Asia Pacific (Mumbai) | `ap-south-1` | いいえ | 3 |
| インド・ハイデラバード | Asia Pacific (Hyderabad) | `ap-south-2` | **はい** | 3 |
| オーストラリア・シドニー | Asia Pacific (Sydney) | `ap-southeast-2` | いいえ | 3 |
| オーストラリア・メルボルン | Asia Pacific (Melbourne) | `ap-southeast-4` | **はい** | 3 |
| ニュージーランド | Asia Pacific (New Zealand) | `ap-southeast-6` | **はい** | 未確認 |
| 米国・バージニア北部 | US East (N. Virginia) | `us-east-1` | いいえ | 5 |
| 米国・オハイオ | US East (Ohio) | `us-east-2` | いいえ | 3 |
| 米国・北カリフォルニア | US West (N. California) | `us-west-1` | いいえ | 2 |
| 米国・オレゴン | US West (Oregon) | `us-west-2` | いいえ | 4 |
| カナダ中部 | Canada (Central) | `ca-central-1` | いいえ | 3 |
| カナダ・カルガリー | Canada West (Calgary) | `ca-west-1` | **はい** | 未確認 |
| メキシコ | Mexico (Central) | `mx-central-1` | **はい** | 未確認 |
| ブラジル・サンパウロ | South America (Sao Paulo) | `sa-east-1` | いいえ | 3 |
| チリ | South America (Chile) | `sa-west-1` | **はい** | 未確認 |
| アイルランド | Europe (Ireland) | `eu-west-1` | いいえ | 3 |
| 英国・ロンドン | Europe (London) | `eu-west-2` | いいえ | 4 |
| フランス・パリ | Europe (Paris) | `eu-west-3` | いいえ | 3 |
| ドイツ・フランクフルト | Europe (Frankfurt) | `eu-central-1` | いいえ | 3 |
| スイス・チューリッヒ | Europe (Zurich) | `eu-central-2` | **はい** | 3 |
| スウェーデン・ストックホルム | Europe (Stockholm) | `eu-north-1` | いいえ | 3 |
| イタリア・ミラノ | Europe (Milan) | `eu-south-1` | **はい** | 未確認 |
| スペイン | Europe (Spain) | `eu-south-2` | **はい** | 3 |
| イスラエル・テルアビブ | Israel (Tel Aviv) | `il-central-1` | **はい** | 3 |
| アラブ首長国連邦 | Middle East (UAE) | `me-central-1` | **はい** | 2 |
| バーレーン | Middle East (Bahrain) | `me-south-1` | **はい** | 未確認 |
| 南アフリカ・ケープタウン | Africa (Cape Town) | `af-south-1` | **はい** | 3 |

- **有効化が必要＝はい**：これらのリージョンはデフォルトで無効です。AWS コンソール右上のアカウントメニュー →「Account」→「AWS Regions」→ そのリージョンを選んで「Enable」。使えるようになるまで数分～数時間かかります
- **t4g.nano のある AZ 数**：このセットには**2 つ以上**必要です。「未確認」は照会時にそのリージョンが有効になっていなかったもので、有効化後に自分で確認してください：EC2 コンソールをそのリージョンに切り替え → 左「Instance Types」で `t4g.nano` を検索 →「Availability zones」を見る。またはコマンドで：
  ```powershell
  aws ec2 describe-instance-type-offerings --region <リージョンコード> --location-type availability-zone --filters Name=instance-type,Values=t4g.nano --query "InstanceTypeOfferings[].Location"
  ```
- AWS はリージョンを順次追加しています。最新の一覧は [AWS グローバルインフラストラクチャのページ](https://aws.amazon.com/about-aws/global-infrastructure/regions_az/) か、コマンド `aws ec2 describe-regions --all-regions --query "Regions[].[RegionName,OptInStatus]" --output table` で確認できます
- サーバーと通信の単価はリージョンごとに少しずつ違います（AWS の料金ページが正）。自分に近いリージョンほど遅延が小さくなります

**コンソールで手作業で作る場合：**

1. コンソール右上で新しいリージョンに切り替える
2. 手順 2～11 をやり直す。混乱しないよう名前にリージョンの接尾辞を付けるのがおすすめ（例：`aws-vpn-usw2-vpc`、`aws-vpn-config-usw2-xxxx`）
3. IAM ロール（手順 5・7）は**新しく別に作る**（例：`aws-vpn-ec2-role-usw2`、`aws-vpn-lambda-role-usw2`）。ポリシー JSON のリージョン・バケット・起動テンプレート ID を新しいリージョンのものにし、`<EC2 角色名稱>` も新しい EC2 ロール名（例：`aws-vpn-ec2-role-usw2`）にする（変えないと起動が `iam:PassRole` で拒否される）。古いロールは変更しない
4. Google 方式：新しい Function URL も同じ OAuth クライアントの「Authorized JavaScript origins」に追加（1 つのクライアントに複数の URL を登録できる）
5. 新しいコントロールページを別のブックマークにする（例：「VPN 米国」）

**CloudFormation で作る場合：**

```powershell
# リージョンごとに 1 スタック。名前は重複させない
.\deploy.ps1 -Region us-west-2 -StackName aws-vpn-usw2                                   # パスワード方式
.\deploy.ps1 -Region us-west-2 -StackName aws-vpn-usw2 -GoogleClientId <クライアント ID> -AllowedEmails <Gmail>   # Google 方式
```

- スクリプトは最初に、そのリージョンに t4g.nano のある AZ が 2 つ以上あるか確認し、なければ止まる
- ブックマークファイルはリージョンごとに別（`bookmarks.aws-vpn-usw2-us-west-2.local.txt`）なので、元のリージョンのものは上書きされない。`python make_bookmarks.py` で全リージョンを 1 つのブックマークインポートファイルにまとめられる
- 後でどれかのセットを更新する時は、同じ `-Region` と `-StackName` を付ける
- あるリージョンを削除する：`aws cloudformation delete-stack --stack-name aws-vpn-usw2 --region us-west-2`

---

### 近道 CloudFormation で一括デプロイ

上の 13 手順は、実はコマンド 1 つで済みます。このリポジトリの [`template.yaml`](template.yaml) はすべての AWS リソースを CloudFormation のテンプレートとして記述し、[`deploy.ps1`](deploy.ps1) がそれをデプロイします。違いは次のとおりです。

| | コンソールで手作業 | CloudFormation |
|---|---|---|
| 向いている人 | 初めて学ぶ、各コンポーネントを理解したい | もう理解している、作り直し・リージョン変更 |
| イメージ | 起動テンプレートを作った時点の版 | 毎回の起動で最新の Ubuntu を自動取得（`resolve:ssm`） |
| 設定変更 | 2 か所（Lambda、起動テンプレート）を変更 | パラメータを変えて再実行 |
| 削除 | 8 種類のリソースを順番に削除 | コマンド 1 つ |

**必要なもの**：Windows PowerShell 5.1、[AWS CLI v2](https://aws.amazon.com/cli/) 2.32 以降（`winget install Amazon.AWSCLI`。`aws login` はこの版以降で使える）、Git。Google 方式では手順 1 のクライアント ID も必要です。他のプラットフォームや AI エージェントに操作させる場合は、[AGENTS.md](AGENTS.md) の bash 版コマンドを参照してください。

```powershell
git clone https://github.com/burma2005/aws-vpn.git
cd aws-vpn
aws login                                    # AWS にログイン（または aws configure でアクセスキーを設定）
aws configure set region ap-northeast-1
Set-ExecutionPolicy -Scope Process Bypass    # Windows はデフォルトで .ps1 の実行を許可しない。この行は今のウィンドウだけに有効

# どちらか 1 つ
.\deploy.ps1                                                                   # パスワード方式：パスワードを自動生成
.\deploy.ps1 -GoogleClientId <クライアント ID> -AllowedEmails <あなたの Gmail>   # Google 方式
```

所要時間は 3～5 分。完了するとコントロールページの URL が `bookmarks.<スタック名>-<リージョン>.local.txt` に書かれます（例：`bookmarks.aws-vpn-ap-northeast-1.local.txt`。パスワード方式なら `#key=パスワード` 付き。このファイルはバージョン管理に入りません）。その後、コンソール手順の**手順 12・13** を行います。Google 方式では先に**手順 10** も必要です。

`deploy.ps1` の処理：

```mermaid
flowchart TD
    S([deploy.ps1]) --> R{スタックが<br/>ROLLBACK_COMPLETE で止まっている？}
    R -- はい --> STOP[停止：先にスタックを削除するよう案内]
    R -- いいえ --> CF[aws cloudformation deploy<br/>テンプレートの全リソースを作成／更新]
    CF --> Z[lambda/index.py を zip に圧縮]
    Z --> UP[aws lambda update-function-code<br/>アップロードして更新完了を待つ]
    UP --> LOG[Lambda ログの保存期間を 30 日に]
    LOG --> OUT[コントロールページ URL を<br/>bookmarks.スタック-リージョン.local.txt に書く]
```

- **スタック**とは、CloudFormation が 1 つのテンプレートから作る「リソース一式」で、名前は `aws-vpn` です。初回作成に失敗すると `ROLLBACK_COMPLETE` で止まり、削除しないと作り直せません
- テンプレート内の Lambda のプログラムは仮のもので、実際のプログラムはスクリプトが別途アップロードします。以後の CloudFormation の更新で上書きされることはありません
- `deploy.ps1` は **BOM 付き UTF-8** で保存する必要があります。そうしないと Windows PowerShell 5.1 が中の中国語を読み違えます

**テンプレートのリソースとコンソール手順の対応：**

| テンプレートのリソース | 種類 | 対応する手順 |
|---|---|---|
| `Vpc`、`InternetGateway`、`GatewayAttachment`、`RouteTable`、`DefaultRoute`、`SubnetA`、`SubnetB`（＋ルートの関連付け） | VPC ネットワーク | 手順 2 |
| `VpnSecurityGroup` | セキュリティグループ | 手順 3 |
| `ConfigBucket`、`ConfigBucketPolicy` | S3 | 手順 4 |
| `InstanceRole`、`InstanceProfile` | IAM | 手順 5 |
| `LaunchTemplate` | 起動テンプレート | 手順 6 |
| `ControllerRole` | IAM | 手順 7 |
| `Controller` | Lambda | 手順 8 |
| `ControllerUrl`、`ControllerUrlPermission`、`ControllerInvokePermission` | Function URL | 手順 9 |
| `SweepSchedule`、`SweepPermission` | EventBridge ルール | 手順 11 |

**パラメータ：**

| パラメータ | デフォルト | 説明 |
|---|---|---|
| `GoogleClientId` | 空 | Google OAuth クライアント ID。設定すれば Google 方式 |
| `AllowedEmails` | 空 | Google 方式で必須：起動・停止を許可する Google アカウント。複数ならカンマ区切り |
| `AccessKey` | 空 | パスワード方式で必須：英数字 16 文字以上（`deploy.ps1` が自動生成） |
| `InstanceType` | `t4g.nano` | x86 のインスタンスタイプに変える場合、`AmiParameter` の `arm64` を `amd64` に変更 |
| `AmiParameter` | Ubuntu 24.04 arm64 | イメージ ID を持つ SSM の公開パラメータ |
| `MaxMinutes` | `120` | 起動後の最大存続時間（分、3～1440）。過ぎれば必ず削除 |
| `IdleMinutes` | `30` | トンネルを閉じてから削除までの分数（2～240） |
| `WireGuardPort` | `51820` | WireGuard の UDP ポート（1024～65535） |

`GoogleClientId` と `AccessKey` は少なくともどちらか 1 つが必要で、どちらもないとデプロイ時に拒否されます。サーバーのタグ `aws-vpn` の値は自動的にスタック名になるので、同じリージョンに複数セットあっても互いのサーバーを消し合うことはありません。

**更新と削除：**

```powershell
.\deploy.ps1                                   # template.yaml や lambda/index.py を変更した後
.\deploy.ps1 -MaxMinutes 120 -IdleMinutes 30   # パラメータの変更（指定しないものは現在の値のまま）
.\deploy.ps1 -RotateKey                        # パスワード方式でパスワードを新しくする（古いブックマークは使えなくなる）
aws cloudformation delete-stack --stack-name aws-vpn --region ap-northeast-1   # 一式を削除
```

削除の前に一度「停止」を押し、サーバーが完全に削除されて S3 が空になるまで待ってください。そうしないと削除が止まります。ロググループは `deploy.ps1` がテンプレートの外で作るので、スタックを削除しても消えません。別途削除してください：Lambda コンソールで関数名（`<スタック名>-Controller-` で始まる。例：`aws-vpn-Controller-xxxx`）を確認し、`aws logs delete-log-group --log-group-name /aws/lambda/<関数名> --region ap-northeast-1` を実行します（スタック削除前なら `aws cloudformation describe-stacks` の出力 `ControllerFunction` でも名前がわかります）。

---

## 6. 普段の使い方

1. コントロールページのブックマークを開く → Google 方式ならログイン（ブラウザで Google にログイン済みならワンクリック）。パスワード方式の `#key=` 付きブックマークならそのまま入れる
2. 「**開機**」（起動）を押す → ページに「開機中」（起動中）と表示され、10 秒ごとに自動更新
3. 約 70 秒後に QR コードと「下載設定檔」（設定ファイルをダウンロード）が表示される
4. パソコン：`aws-vpn-<リージョン>.conf`（例：`aws-vpn-ap-northeast-1.conf`）をダウンロード → WireGuard「ファイルからトンネルをインポート」（またはファイルを WireGuard のウィンドウにドラッグ）→ 有効化
   - 起動のたびに鍵が変わるので、**毎回取り込み直す**必要がある。同じリージョンの同名トンネルはそのまま置き換わる
   - トンネル名にリージョンが入るので、複数リージョンを作った場合も WireGuard では国ごとに 1 本ずつになり、上書きし合わない
   - スマホ：WireGuard アプリで、別の画面に表示した QR コードを読み取れる
5. 使い終わったら：WireGuard で無効化 → コントロールページで「**關機**」（停止）（忘れても自動で削除される）

WireGuard が入っていないパソコン向けに、コントロールページの下部に公式のダウンロードリンクがあります。

---

## 7. 検証結果

東京リージョンに実際にデプロイして行ったテストです。自動削除のテストでは、2 時間待たずに済むよう、一時的にアイドル 3 分・上限 5 分に短縮しました。

### 機能

| テスト | 結果 |
|---|---|
| CloudFormation でのデプロイ | 成功 |
| 起動から準備完了まで | 約 70～75 秒（起動スクリプト自体は約 45 秒） |
| 接続 | Windows で設定ファイルを取り込むと、出口 IP はサーバーの東京のグローバル IP。サーバー側でハンドシェイクと通信を確認 |
| 停止 | サーバーは terminated、S3 は空、コントロールページはサーバーなしと表示 |
| 課金の残り | 停止後にサーバー・ディスク・Elastic IP・スナップショットの残りなし |
| サーバーの設定（Systems Manager で確認） | IPv6 もトンネルへ（`::/0`）、MTU 1420、NAT と IP 転送が有効、アイドルチェックが毎分実行、上限シャットダウンが予約済み、起動ログに秘密鍵なし |
| 手作業構築用の起動スクリプト `manual/user-data.sh` | テンプレート版と同じ動作 |

### 認証

| テスト | 結果 |
|---|---|
| Google 方式：トークンなし、偽トークン | 401、何も実行されない |
| Google 方式：許可リストにないアカウントでログイン | 403、「此帳號沒有權限」（このアカウントには権限がありません）と表示 |
| Google 方式：許可されたアカウントでログイン | 成功 |
| パスワード方式：デプロイ | `deploy.ps1` が 32 文字のパスワードを自動生成し、ブックマークを `URL/#key=パスワード` で作成 |
| パスワード方式：コントロールページ | パスワード欄を表示し、Google の部品は読み込まない |
| パスワード方式：パスワードなし／間違い／正しい | 401／401／200 |

### 自動削除

| テスト | 結果 |
|---|---|
| アイドル削除（一時的に 3 分、接続しない） | 準備完了から約 3.5 分でサーバーが自分でシャットダウン |
| 上限削除（一時的に 5 分） | 起動から約 5.5 分でサーバーが自分でシャットダウン（起動スクリプトが起動の約 30 秒後に予約するので計算どおり） |
| 起動スクリプトの失敗 | スクリプトが途中でエラーになるとサーバーは即座に自爆し、課金されるサーバーは残らない |
| 外部の定期チェック | 10 分ごとに実行。起動直後のサーバーを誤って削除しない |

### 設計レビューで見つかり対処済みの問題

開発中、AI エージェントにも独立したレビューを依頼しました。以下の問題は修正済みで、現在の設計の理由にもなっています。

| 問題 | 対処 |
|---|---|
| URL で起動する方式とページの自動更新が重なると、別の場所で停止した直後にまた 1 台起動しかねない | 起動・停止はボタン（POST）にし、ページを開くだけなら状態確認のみ |
| 起動直後の照会では新しいサーバーがまだ見えないことがある（EC2 のデータは数秒遅れる）ため、連打で 2 台起動しうる | 起動 API が返すインスタンス ID をそのまま使う |
| クライアントが IPv4 しかトンネルに通さず、IPv6 が VPN を迂回する | `AllowedIPs` に `::/0` を追加 |
| AWS がサーバーを再起動すると、上限シャットダウンの予約が消える | EventBridge で 10 分ごとに外部チェック |
| 起動スクリプトが途中で失敗すると中途半端なサーバーが残る | 失敗したら自爆。外部チェックで起動 10 分後も準備未完了のサーバーを削除 |
| Lambda の起動権限が広すぎる | この起動テンプレートと関連リソースだけに限定 |
| 同じリージョンに複数セットあると互いのサーバーを誤って消す | サーバーのタグ値をスタック名にし、各セットは自分のサーバーだけを管理 |
| 新しいスタックではロググループがまだなく、保存期間の設定に失敗 | 先にロググループを作ってから設定 |
| 手作業構築で起動スクリプトのバケット名を変え忘れる | スクリプトの冒頭で確認し、未変更ならすぐ停止 |
| パスワード方式のブックマーク URL に `/` が 1 つ多いとボタンが効かない | コントロールページのリクエストは常にサイトのルートへ送る |

---

## 8. 保守とトラブルシューティング

```powershell
# いま VPN サーバーが動いているか
# <リージョン> はこのセットのリージョンコードに置き換える（例：ap-northeast-1）
# タグの値：CloudFormation＝スタック名（デフォルト aws-vpn）、コンソールで手作業構築＝wg
aws ec2 describe-instances --region <リージョン> --filters Name=tag:aws-vpn,Values=aws-vpn Name=instance-state-name,Values=pending,running --query "Reservations[].Instances[].[InstanceId,State.Name,PublicIpAddress,LaunchTime]" --output table

# サーバーに入る（SSH 不要）
aws ssm start-session --region <リージョン> --target <instance-id>
# サーバー上：起動ログ /var/log/aws-vpn.log、トンネルの状態 sudo wg show

# 起動時のコンソール出力（起動に失敗した時に見る）
aws ec2 get-console-output --region <リージョン> --instance-id <instance-id> --latest --output text

# スタックの最近のイベント（デプロイに失敗した時に見る）
aws cloudformation describe-stack-events --region <リージョン> --stack-name aws-vpn --max-items 20
```

| 症状 | 原因と対処 |
|---|---|
| コントロールページが「開機中」（起動中）のまま | 起動スクリプトが失敗したか固まった可能性。10 分以内に外部チェックで削除される。原因はコンソール出力で確認 |
| 「請重新登入」（再ログインしてください）と表示 | ID トークンの期限切れ（約 1 時間）。ページを再読み込みしてログインし直す |
| 「密碼錯誤」（パスワードが違います）と表示 | パスワード方式：ブックマークの `#key=` 以降のパスワードと Lambda の `ACCESS_KEY` が一致していない |
| サーバーが起動直後に消える | 起動スクリプトが失敗して自爆した。手作業構築でいちばん多いのは `user-data.sh` 冒頭のバケット名の変更忘れ |
| 「此帳號沒有權限」（このアカウントには権限がありません）と表示 | ログインした Google アカウントが `AllowedEmails` にない。アカウントを切り替えるか、`-AllowedEmails` を付けてデプロイし直す |
| Google ログインで「origin not authorized」と出る | OAuth クライアントの JavaScript 生成元にコントロールページの URL がない、または追加直後でまだ反映されていない |
| コントロールページを開くと 403 Forbidden | Function URL にはリソースベースのポリシーが 2 つ必要：`lambda:InvokeFunctionUrl` と `lambda:InvokeFunction`。Lambda の「Configuration」→「Permissions」→「Resource-based policy statements」で両方あるか確認（CloudFormation 版には含まれている） |
| つながるがインターネットに出られない | 今回の起動の設定ファイルを取り込んだか確認（鍵は毎回変わる） |
| 自動削除をテストしたい | 一時的に `.\deploy.ps1 -IdleMinutes 3` または `-MaxMinutes 5` でデプロイし、終わったら 30／120 に戻す |

---

## ライセンスと免責

このプロジェクトは [Unlicense](LICENSE) でパブリックドメインに置かれています。誰でも自由にコピー・改変・利用・配布でき、表示義務もありません。

このドキュメントに従ってデプロイした結果の AWS 料金はデプロイした人の負担です。VPN を使う際は、お住まいの地域の法令と AWS の利用規約（Acceptable Use Policy）を守ってください。
