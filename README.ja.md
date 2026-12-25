[English](README.md) | [简体中文](README.zh.md) | **日本語** | [Español](README.es.md) | [Latina](README.la.md)

# Auto Hotspot Trigger

**KernelSU** ベースの Android 用自動ホットスポットモジュールです。**充電状態／バッテリー残量**、**温度**、**ジオフェンス**の条件がすべて同時に満たされたときだけホットスポットを自動でオンにし、どれか一つでも外れたら自動でオフにします（オフにするのは本モジュールが開いたホットスポットだけで、**手動で開いたホットスポットには一切触れません**）。

- 検証端末：OnePlus 15T（PLZ110）／Android 16／KernelSU
- Termux のパッケージは不要。実行時に使うのはシステム標準の `sh`、`ip`、`dumpsys`、`cmd`、`app_process` のみ
- テザリングは **TetheringManager** 経由（「設定」アプリと同じ経路）なので DHCP／NAT が正常に動作し、PC からも実際にインターネットへ出られます
- ホットスポット内で端末は固定アドレス **`192.168.1.1`** を保つため、そのまま SSH で入れます

## 機能

| 機能 | 説明 |
| :--- | :--- |
| 接続一覧 | WebUI が最近の接続を新しい順に表示（ドメイン / ポート / プロトコル / 出口 / 通信量、データ元は sing-box の Clash API）。行をタップすると振り分けルール（ブロック / 直通 / VPN 強制）を作成でき、ドメイン・接尾辞・ポート・プロトコルで一致。ルールは `rules.tsv` に保存され、sing-box が内蔵の中国本土リストより先に評価します |
| 条件トリガー | 充電中かつバッテリー > 50 %、温度が許容範囲内、ジオフェンス内 — すべて満たしたときのみオン |
| チャタリング防止 | 温度以外の条件は 2 回連続で失敗してからオフ。温度系は即座にオフ |
| 手動ホットスポットを妨げない | 状態フラグで「スクリプトが開いたもの」と「ユーザーが開いたもの」を区別 |
| 固定ゲートウェイ | 別名 `192.168.1.1` と `local_network` ルートを、ホットスポットと連動して自動維持。AP の MAC は永続ランダム値に固定するため、クライアント側の ARP スプーフィング検出（火绒 / 360）がこのゲートウェイを攻撃者と誤認しなくなります。他インターフェースとサブネットが衝突する場合は別名を追加せずスキップします |
| SSH の自動許可 | ホットスポットのサブネットを `TERMUX_SSHD` の許可リストへ自動追加 |
| 位置情報の再利用 | `loc` / `loc --raw` でいつでも現在座標を取得 |
| 強制モード | `ah on` / `ah off` — 全条件を無視してホットスポットを維持（手動で解除するまで） |
| 機内モードガード | 機内モードをオンにすると強制モードより優先され、ホットスポットを閉じて Wi-Fi / Bluetooth / モバイルデータもオフにします。オンにする直前の状態（ホットスポットの所有元 / 強制モード / 各無線）をスナップショットとして保存し、機内モード解除時に復元します（daemon 再起動後も保持） |
| 統合エントリポイント | `ah` サブコマンド：status / on / off / restart / log / loc / clients / ap / pcip / vpn |
| ホットスポット経由の VPN | VPN を検出すると、クライアントの**通信と DNS** をトンネルへ流し込み、任意で IPv6 を遮断して漏洩を防止。`ah vpn` でいつでも制御。USB テザリングのクライアントも対象 |
| ホットスポット中継（sing-box） | 一部の商用 VPN（Astrill 4.5.0）は、トンネル内で所属 uid を持たない**転送パケット**を破棄します。任意の中継を有効にすると、クライアントの通信は同梱 sing-box の tun（`sb0`）に入り、sing-box が uid 0 でソケットを張り直すため上流 VPN が受け付けます。Wi-Fi + USB 対応、`SB_UID`／出口セルフチェック `SB_PATH_CHECK`／`SB_REQUIRE_VPN` を設定可能。DNS をトンネルに通すため `VPN_SHARE=auto` が必要 |
| クライアント制御 | 許可リスト／最大台数／切断をすべて `iptables -m mac` で実装。**デフォルトはオフ**（パスワードを知っていれば接続できる）。「自分の端末だけ」にしたいときに有効化 |
| 案内ページ | 許可リストを有効にすると、未許可端末の HTTP アクセスは黙って遮断されるのではなく、モジュール同梱のローカル案内ページへリダイレクト。配信はシステム標準の 
c` で、追加依存はゼロ |
| WebUI | モジュール WebUI（Material 3）：**状態／設定／デバイス／情報** の 4 タブ。設定は「基本／詳細」に分割、デバイスタブでクライアント制御・接続端末と通信量・消費電力、情報タブでドキュメントリンク・ドメイン統計・実行ログ。すべて同一のスクリプトを再利用し、判定ロジックの二重実装はありません |
| ランチャーアイコン | インストール時に約 21 KB のコンパニオンアプリを導入。アプリドロワーのアイコンから WebUI を直接開けます（ホーム画面への追加は自動では促しません — ドロワーからドラッグするか `tools/pin.sh` を実行）。初回はマネージャーで root を一度許可してください |
| 常駐通知 | ネイティブの常駐通知（コンパニオンアプリが発行）：状態、**クライアント数**、**上り／下り速度**、バッテリー、VPN、「WebUI を開く」「強制切替」。システムのホットスポット通知を置き換えます |
| 多言語 | アプリ／通知文案：简体中文／日本語／English、WebUI：简体中文／日本語／English／Español（おまけでラテン語オーバーレイ `la` も）。WebUI は最初にシステム言語へ追従し、言語ボタンは 中文 → 日本語 → Español → Latina → English の順に切り替わります（localStorage に保存）。 |

## クイックスタート

日常操作はすべて `ah` 一つにまとまっています（Termux で直接実行）：

```bash
ah status     # 概要：モード／デーモン／バッテリー／ホットスポット／アドレス／クライアント／位置
ah on         # ホットスポットを強制オン（全条件を無視）
ah off        # 強制モードを解除
ah vpn status # ホットスポットの通信が VPN 経由か（on / off / detect）
ah restart    # 設定変更後にデーモンを再起動
ah loc        # 現在の位置
ah help       # すべてのサブコマンド
```

詳細は [03 日常操作](docs/03-operations.md) を参照。コマンドを打ちたくない場合は **KernelSU マネージャー → モジュール → Kioku Hotspot → WebUI** から操作できます（WebUI の使い方とトラブルシューティングは § 6.2）。

インストールすると「Kioku Hotspot」コンパニオンアプリが導入され、アプリドロワーにアイコンが現れます。アイコンをタップすると WebUI が開きます。ホーム画面への追加は自動では促されません — ドロワーからドラッグするか `tools/pin.sh` を実行してください。root を求められたら、マネージャーの「スーパーユーザー」で「Kioku Hotspot」を有効にすれば、以後はすぐ開きます。§ 6.3 参照。

> **このリポジトリから直接インストールする場合の注意**：`companion/AutoHotspot.apk` は `.gitignore` で除外されているため、clone しただけでは存在せず、上記のアイコン導入は**静かにスキップ**されます（モジュール自体は問題なく動作します）。アイコンが必要なら一度ビルドしてください：`cd companion && ./build.sh`。詳細は [05 コンポーネントの再ビルド](docs/05-build.md) §9。

```bash
# 1) 設定を編集：ジオフェンスの中心／半径、バッテリーしきい値、温度しきい値
vi /data/adb/modules/auto_hotspot/config.conf

# 2) デーモンを再起動（設定変更後は必須）
su -c 'sh /data/adb/modules/auto_hotspot/tools/restart.sh'

# 3) ログを追う
tail -f /data/local/tmp/auto_hotspot.log

# 4) 状態を確認（インスタンス／バッテリー／ホットスポット／位置／直近のログ）
su -c 'sh /data/adb/modules/auto_hotspot/tools/status.sh'
```

起動時に自動で動き出します。追加の操作は不要です。

## ドキュメント

完全な索引は **[docs/README.md](docs/README.md)** にあります（用途別／番号順／推奨の読む順）。

> 以下のドキュメントは現在、簡体字中国語で書かれています。

| ドキュメント | 内容 |
| :--- | :--- |
| [01 仕組みとディレクトリ構成](docs/01-architecture.md) | 実行フロー、モジュールのファイルツリー、実行時ファイル |
| [02 設定と判定ロジック](docs/02-config.md) | 全設定項目、充電／温度／位置のアルゴリズム、ホットスポットの所有権 |
| [03 日常操作](docs/03-operations.md) | 再起動、状態確認、位置の自己テスト、アンインストール、WebUI の使い方とトラブルシューティング |
| [04 実装上の要点と落とし穴](docs/04-internals.md) | 21 項目の実装メモ（秘匿化、uid 1000、ルーティングテーブル、サーマルゾーンの単位 …） |
| [05 コンポーネントの再ビルド](docs/05-build.md) | `GetLoc` / `StartTether` のソースとビルド手順、sing-box の取得、`sbwrap` のビルド、リリース zip |
| [06 FAQ／プライバシー／互換性](docs/06-faq.md) | 症状別の対処表、プライバシー上の注意、バージョン互換性 |
| [07 トラブルシューティング](docs/07-troubleshooting.md) | 実際に起きた 15 の不具合：症状 → 判断 → 対処 |
| [08 診断コマンド早見表](docs/08-commands.md) | 端末側／PC 側のよく使うコマンド |
| [09 セルフチェック表](docs/09-checklist.md) | 症状 → まず確認する場所 → よくある原因 |
| [12 ホットスポットの通信を VPN 経由に](docs/12-vpn-share.md) | 仕組み、設定、`ah vpn` の使い方、実測の記録、トラブルシューティング |
| [14 ROM／端末をまたぐ互換性](docs/14-portability.md) | 依存の階層化、互換性マトリクス、機種変更時の適用手順 |
| [15 クライアント制御／案内ページ／ポート転送／統計／バックアップ](docs/15-advanced.md) | 許可リスト／上限／切断、未許可端末のリダイレクト案内ページ、DNAT ポート転送、消費電力の統計、設定バックアップ、WebUI のデバイスタブ |
| [16 ホットスポット中継（sing-box）](docs/16-tunshare.md) | Astrill が転送パケットを捨てる理由、`sb0` 中継の構成、`SB_UID`／出口チェック／切断時の方針、サードパーティライセンス |

**追加ドキュメント**（元々の調査記録）

| ドキュメント | 内容 |
| :--- | :--- |
| [10 Wi-Fi レイテンシのスパイク調査](docs/10-latency-case.md) | 実測記録：原因は Windows の WLAN AutoConfig によるバックグラウンドスキャン。
etsh wlan set autoconfig enabled=no` の後、p90 が 100 ms から 6 ms に低下 |
| [11 レイテンシ・フィンガープリント集](docs/11-latency-fingerprints.md) | 「症状 → 疑うもの → 確認コマンド」の早見リスト |

## モジュール構成

```
/data/adb/modules/auto_hotspot/
├── module.prop
├── README*.md           説明書（English / 中文 / 日本語 / Español / Latina）
├── config.conf          設定（座標とパスワードを含むので公開しないこと）
├── config.conf.example  設定テンプレート
├── daemon.sh            メインループ：条件判定とホットスポットの開閉
├── vpnshare.sh          ホットスポットの通信を VPN 経由に（適用／解除／状態／検出）
├── service.sh           起動エントリポイント：実行環境を整えてデーモンを起動
├── customize.sh         インストールフック：アイコン／通知アプリの導入と通知権限の事前付与
├── uninstall.sh         アンインストールフック：通知の撤回とコンパニオンアプリの削除
├── companion/           ランチャーアイコン用アプリ（ソース＋ビルド済み APK）
│   ├── AutoHotspot.apk  約 21 KB、アイコンをタップ → root で WebUI を開く。ネイティブ通知も保有
│   ├── build.sh         aapt2 + d8 + apksigner による一括ビルド
│   └── src/ res/        Java ソースとリソース
├── webroot/             WebUI の成果物（マネージャー／ランチャーアイコンが実際に読み込むもの）
│   ├── index.html       シェルページ。下のバンドルを読み込む
│   ├── assets/          index-<hash>.js + style-<hash>.css — webui/ のビルド成果物
│   └── api.sh           バックエンド：参照専用の状態取得＋既存スクリプトへの処理委譲（ロジックの再実装なし）
├── docs/                ドキュメント（01〜79；索引は docs/README.md）
├── portal/
│   └── index.html       案内ページ（未許可端末が目にする画面）
├── tools/
│   ├── ah.sh            `ah` の全サブコマンド
│   ├── restart.sh       デーモンを再起動
│   ├── killdaemon.sh    全インスタンスを正確に終了
│   ├── status.sh        状態を一目で確認
│   ├── smoke.sh         デプロイ前後のスモークテスト（構文／ファイル／実行時の整合性）
│   ├── forceap.sh       強制モード：条件を無視してホットスポットを維持（on/off/status）
│   ├── pcip.sh          MAC からホットスポット内クライアントの現在 IP を引く
│   ├── clients.sh       クライアント制御：許可リスト／上限／切断／案内ページ
│   ├── portal.sh        案内ページのサーバー（toybox nc、単一ポート）
│   ├── portfwd.sh       ポート転送（nat DNAT + FORWARD 許可）
│   ├── stats.sh         日別集計：稼働時間／セッション数／ピーク／消費電力／最高温度
│   ├── netmon.sh        通信量統計：クライアント別バイト数＋ドメイン別の概算ランキング
│   ├── diy.sh           手動ソフト AP スタック（system_server 不要）；`ah diy`
│   ├── backup.sh        設定のバックアップ／復元
│   ├── notify.sh        常駐通知（アプリへブロードキャスト）＋システムのホットスポット通知の抑制
│   ├── ui.sh            WebUI を開く（ランチャーアイコンのタップと等価）
│   ├── pin.sh           ホーム画面にアイコンを手動で追加
│   ├── l10n.sh          言語判定／モジュールカードの説明をシステム言語に追従させる
│   ├── vpn.sh           ホットスポット経由 VPN のコマンドライン入口
│   └── package.sh       ホワイトリスト方式で書き込み用 zip を作る（開発側、05 §11）
├── getloc/classes.dex   位置取得コンポーネント
└── tether/classes.dex   ホットスポット開閉コンポーネント（TetheringManager）
```

以下のソースはリポジトリで管理していますが、`/data/adb/modules/auto_hotspot/` には**インストールされません**：

| パス | 内容 |
| :--- | :--- |
| `webui/` | WebUI のソース（Vite + Lit + `@material/web`）。
pm run build:mod` で `webroot/` を再生成 |
| `src/` | `getloc/` と `tether/` の Java ソース |
| `legacy/` | 1.22 以前の単一ファイル版 WebUI（参照用） |

`webroot/` は**ビルド成果物**です。UI を変えるときは `webui/src/` を編集し、`webroot/assets/*.js` を直接編集しないでください。詳細は [05 コンポーネントの再ビルド](docs/05-build.md) §10。

## 変更履歴

最近のリリースのみ掲載。全履歴は [docs/CHANGELOG.ja.md](docs/CHANGELOG.ja.md)（日本語アーカイブ）・[English](docs/CHANGELOG.md)・[中文](docs/CHANGELOG.zh.md)、各版の詳細と現在のドキュメント索引は [docs/README.md](docs/README.md) を参照。

| バージョン | 変更内容 |
| :--- | :--- |
| 2.08 | **強制モードの時間帯自動有効化 + 自動終了カウントダウン**：詳細設定に「時間帯で自動的に有効化」（複数のローカル時間帯・日またぎ対応、手動強制は影響なし）と「有効化時に終了時間を確認」（手動まで／1時間／3時間／カスタム時間、チェックで今後確認しない）を追加。カウントダウンは Status と通知に表示。ポート転送ルール編集は「ポート転送」グループ内に折り込み、オフ時は非表示。通知はホットスポット稼働中は最大 60 秒ごと、待機中は周期更新せず、WebUI／強制モードボタン付きの静的待機表示。 Status ページの「可用性」「安定性」は折りたたみ、「ホットスポット経由 VPN」「位置情報」の後に移動。 [docs/80](docs/80-force-mode-schedule-auto-off-notify.md) |
| 2.07 | **ドキュメントと多言語の整理**：README に Español / Latina を追加（全 5 言語）。各版は最近のリリースだけを載せ、完全な履歴は `docs/CHANGELOG*.md` にアーカイブ。WebUI は辞書・動的ルール・ログ・単位のスペイン語（`es`）l10n を完備し、言語ボタンは 中文 → 日本語 → Español → Latina → English の循環に変更（システム英語の重複を解消）。[docs/79](docs/79-multilingual-readmes-spanish-l10n-language-cycle.md) |
| 2.06 | **fail-open 復旧時にトンネル経路を確認 + DNS 再起動アラートを分離**：復旧は pending を経由（`fail_open=0` で netctl に経路復元を依頼しつつ latch は保持、DNS は予備上流のまま）。`path=relay`（20450→sb0）を確認して初めて復旧完了・トンネル DNS へ切替、120 秒でタイムアウトして fail-open に戻る。`dns_restarts_unexpected_1h` / `dns_restarts_switch_1h` で予期しない障害による再起動と正常な上流切替を分離し、アラートは前者のみ集計。 |
| 2.05 | **DNS S-hang の根本原因を修正**：dnsmasq の `--no-daemon` は TCP で fork しないデバッグモードで、唯一のメインループが上流 TCP 応答待ちに詰まり UDP 5353 Recv-Q が滞留していた。`--keep-in-foreground`、同梱版の `--log-facility=-`、明示的 `--pid-file` に変更。5354 も同様に修正。 |
| 2.04 | **ブランド移行**：アプリ／モジュール／パッケージ名を **Kioku Hotspot** / `com.kiokunominamo.autohotspot` に変更。ランチャー、通知、ショートカット、WebUI、About カードを更新。 |
| 2.03 | **ホットスポット通知のポーリング負荷を低減**：`SOFTAP_NOTIFY_OPT`（既定オン）で ColorOS の通知ポーリングを 3 秒→30 秒に延長。WebUI → 詳細設定 → 通知 で変更可能。 |

詳細は [docs/76](docs/76-dns-s-hang-tcp-no-daemon-fix.md)・[docs/78](docs/78-failopen-recovery-confirm-and-dns-alert-split.md)・[docs/75](docs/75-companion-rebrand-kioku-hotspot.md)・[docs/73](docs/73-softap-notify-adv-config.md) を参照。

## プライバシーに関する注意

`config.conf` には**小数点以下 8 桁の位置情報**（ミリメートル級）と**ホットスポットのパスワード**が含まれます。

- リポジトリにコミットされるのは `config.conf.example` のみ（座標 `0.0`、パスワード `CHANGE_ME`）。`.gitignore` が `config.conf` を除外しています
- トラブルシューティングのログを共有する前に、`geofence ...` の行と `✓ location ...` の座標行を削除してください

## 開発について

本プロジェクトは作者が設計し、AI コーディングアシスタントの支援を受けて実装されました。

- アーキテクチャ設計、判定ロジック、デバッグとトラブルシューティング：作者
- コードの一部執筆、ドキュメントの整理、リファクタリング：AI の支援によるもので、作者がレビューし実機で検証済み
- すべてのコードは実機（OnePlus 15T / Android 16 / KernelSU）で動作を確認済み

AI は道具であり、責任は人にあります。プログラムの正確性と安全性については作者が責任を負います。

## ライセンス

本プロジェクトの**独自コード**は [MIT License](LICENSE) で公開されています。

同梱の第三者のコンポーネントはそれぞれのライセンスを保持します。`sing-box`（GPL-3.0-or-later）と `dnsmasq`（GPL-2.0-or-later）は独立したプロセスとして同梱される集約物で、WebUI のビルド成果物に含まれるフロントエンドライブラリ（Lit、Material Web など）は BSD-3-Clause / Apache-2.0 / MIT / 0BSD です。詳細と全文は [THIRD-PARTY.md](THIRD-PARTY.md) と [LICENSES/](LICENSES/) を参照してください。`59cf6e3`（2.05 修正コミット）以前のリリースは GPL-3.0 のままです。

---

*最終更新：2026-12-25（v2.08）*
