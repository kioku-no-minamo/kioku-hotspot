/* 多语言词表：从原版原样抽出 */
import { LATIN, LATIN_RULES, LATIN_LOG } from './latin.js';
import { ES_DICT, ES_RULES, ES_LOG_RULES, ES_UNITS } from './spanish-data.js';

const DICT = {
  '状态': ['Status','状態'], '控制': ['Control','操作'], '配置': ['Config','設定'], '日志': ['Logs','ログ'],
  '刷新': ['Refresh','更新'], '电量': ['Battery','バッテリー'], '热点': ['Hotspot','ホットスポット'],
  '客户端': ['Clients','クライアント'], '条件判定': ['Conditions','条件判定'],
  '客户端详情': ['Client details','クライアント詳細'],
  '基本信息': ['Basic','基本情報'], '详细信息': ['Details','詳細情報'], '统计信息': ['Statistics','統計情報'],
  'IP 地址': ['IP address','IP アドレス'], '未分配': ['Unassigned','未割当'],
  '网络接口': ['Interface','インターフェース'], '连接时间': ['Connected','接続時間'],
  '授权': ['Authorized','認可'], '发送/接收速率': ['TX / RX rate','送信 / 受信レート'],
  '信号': ['Signal','信号'], '移除': ['Remove','削除'],
  '固定访问入口': ['Fixed entry','固定アクセス入口'], '未设置': ['Not set','未設定'],
  '接收': ['RX','受信'], '发送': ['TX','送信'], '包': ['pkts','パケット'],
  '重试/失败': ['Retries / failed','再試行 / 失敗'], '信号均值': ['Signal avg','信号平均'],
  '期望吞吐': ['Expected throughput','期待スループット'], '为该客户端固定访问入口': ['Fixed entry for this client','このクライアントの固定入口'],
  'VIP 地址': ['VIP address','VIP アドレス'],
  '保存后该 MAC 的 VIP 会转发到它当前 DHCP 地址；未开启 VIP 会自动启用。': ['After saving, this MAC’s VIP is forwarded to its current DHCP address; VIP is enabled automatically.', '保存後、この MAC の VIP は現在の DHCP アドレスへ転送されます。VIP は自動で有効になります。'],
  'VIP 地址格式不对或占用了 .1': ['Invalid VIP address or .1 is reserved','VIP アドレスが不正、または .1 を占用しています'],
  '充电 + 电量': ['Charging + level','充電 + 残量'], '温度三源': ['Temperatures','温度（3 系統）'],
  '地理围栏': ['Geo fence','ジオフェンス'], '网络与热点': ['Network & hotspot','ネットワークとホットスポット'],
  'AP 接口': ['AP interface','AP インターフェース'], '手机地址': ['Phone address','端末アドレス'],
  '固定入口': ['Fixed alias','固定アドレス'], '热点所有权': ['Ownership','所有権'],
  'VPN 共享': ['VPN sharing','VPN 共有'], '最近动作': ['Last action','最後の動作'],
  '查看客户端': ['Show clients','クライアント表示'], '收起客户端': ['Hide clients','クライアントを隠す'],
  '快捷操作': ['Quick actions','クイック操作'], '强制开热点': ['Force hotspot on','強制オン'],
  '退出强制模式': ['Exit force mode','強制モード解除'], '重启守护': ['Restart daemon','デーモン再起動'],
  '强制模式': ['Force mode','強制モード'], '守护进程': ['Daemon','デーモン'],
  '运行日志': ['Runtime log','実行ログ'], '客户端与 AP': ['Clients & AP','クライアントと AP'],
  '读取客户端': ['Read clients','クライアント取得'], '读取 AP 配置': ['Read AP config','AP 設定を取得'], '收起 AP 配置': ['Hide AP config','AP 設定を隠す'],
  '热点流量走 VPN': ['Hotspot over VPN','ホットスポットを VPN 経由'],
  '接口 / 规则': ['Interface / rules','インターフェース / ルール'],
  '立即开启': ['Enable now','今すぐ有効化'], '临时关闭': ['Disable temporarily','一時的に無効化'],
  '探测环境': ['Detect environment','環境を検出'], '定位': ['Location','位置情報'],
  '最近坐标': ['Last fix','最新の座標'], '距圆心': ['Distance','中心からの距離'],
  '缓存时间': ['Cached at','キャッシュ時刻'], '立即定位': ['Locate now','今すぐ測位'],
  '复制地图链接': ['Copy map link','地図リンクをコピー'], '设为围栏圆心': ['Set as fence centre','フェンス中心に設定'],
  '配置修改于': ['Config modified','設定の更新'], '修改配置': ['Edit config','設定を編集'],
  '已修改': ['Changed','変更'],
  '触发条件': ['Trigger','トリガー'], '温度上限': ['Temperature limits','温度上限'],
  '热点参数': ['Hotspot params','ホットスポット設定'], '手机固定地址': ['Fixed phone address','端末の固定アドレス'],
  '行为': ['Behaviour','動作'], '通知': ['Notifications','通知'], '其它（原样保留）': ['Others (kept as-is)','その他（そのまま保持）'],
  '最低电量': ['Min battery','最低バッテリー'], '电池温度': ['Battery temp','バッテリー温度'],
  '机身温度': ['Skin temp','筐体温度'], '芯片温度（平均）': ['SoC temp (avg)','SoC 温度（平均）'],
  '芯片瞬时硬上限': ['SoC hard limit','SoC 瞬時上限'], '滑动窗口': ['Window','ウィンドウ'],
  '窗口样本数': ['Samples','サンプル数'], '圆心纬度': ['Centre latitude','中心の緯度'],
  '圆心经度': ['Centre longitude','中心の経度'], '围栏半径': ['Radius','半径'],
  '热点开着时沿用定位': ['Reuse fix while on','稼働中は前回の測位を使用'],
  '定位“新鲜”上限': ['Fresh fix limit','測位の鮮度上限'],
  '定位不可用时回退': ['Fallback when no fix','測位不可時のフォールバック'],
  '最后兜底时长': ['Last-resort window','最終フォールバック'], '安全类型': ['Security','セキュリティ'],
  '密码': ['Password','パスワード'], '强制信道频率': ['Forced channel freq','強制チャネル周波数'],
  '信道带宽': ['Bandwidth','帯域幅'], '别名 IP': ['Alias IP','エイリアス IP'],
  '禁用热点空闲关闭': ['Disable hotspot idle-off', 'ホットスポットのアイドル停止を無効化'],
  '系统默认 10 分钟没有 Wi-Fi 客户端就关热点；模块持有热点时关掉这个超时，避免 USB 共享被连带断网。': ['Android turns the hotspot off after 10 minutes without Wi-Fi clients. When the module owns the hotspot, disable that timeout so USB sharing is not cut off with it.', 'Android は Wi-Fi クライアントが 10 分間無いとホットスポットを切ります。モジュールが所有している間はこのタイムアウトを無効化し、USB 共有が巻き添えで切れないようにします。'],
  '前缀长度': ['Prefix length','プレフィックス長'], '轮询间隔': ['Poll interval','ポーリング間隔'],
  '关闭确认轮数': ['Close confirm rounds','クローズ確認回数'],
  '常驻状态通知': ['Persistent status','常駐ステータス通知'],
  '隐藏系统热点通知': ['Hide system hotspot notice','システム通知を隠す'],
  '降低系统热点通知刷新频率': ['Reduce system hotspot notification refresh rate','システムのホットスポット通知の更新頻度を下げる'],
  '默认开启。把 ColorOS 的 softap.notify.freq 设为 30 秒（系统默认 3 秒）：热点流量通知/流量统计刷新变慢，但可显著减少系统 netd 的配额重算和 iptables-restore 的 CPU 消耗。关闭 = 恢复系统默认 3 秒。修改后需等热点客户端重新连接/断开或重启热点才会生效。': ['On by default. Sets ColorOS softap.notify.freq to 30 seconds (system default: 3 s): hotspot traffic notifications and statistics refresh less often, but this greatly reduces system netd quota recalculation and iptables-restore CPU. Off = restore the system default of 3 s. Takes effect only after a hotspot client connects/disconnects again or the hotspot is restarted.','既定で有効。ColorOS の softap.notify.freq を 30 秒に設定します（システム既定 3 秒）。ホットスポットの通信量通知・統計の更新は遅くなりますが、システム netd のクォータ再計算と iptables-restore の CPU 消費を大幅に減らせます。オフ = システム既定の 3 秒に戻す。変更後はクライアントの再接続/切断、またはホットスポットの再起動後に反映されます。'],
  '自动共享': ['Auto share','自動共有'], '指定 VPN 接口': ['VPN interface','VPN インターフェース'],
  'DNS 劫持目标': ['DNS target','DNS 転送先'], 'DNS 兜底上游': ['DNS fallback upstream','DNS フォールバック上流'], '阻断 IPv6 转发': ['Block IPv6 forwarding','IPv6 転送を遮断'],
  '隧道消失后等待': ['Wait after tunnel loss','トンネル消失後の待機'],
  'USB 网络共享': ['USB tethering','USB テザリング'],
  '手机插 USB 给电脑共享网络时，那台电脑的流量和 DNS 也一起走 VPN（rndis0/usb0/ncm0）。': ['When the phone shares its network over USB, traffic and DNS from that computer also go through the VPN (rndis0/usb0/ncm0).','USB でテザリングしているとき、その PC の通信と DNS も VPN 経由にします（rndis0/usb0/ncm0）。'],
  '手机访问热点设备': ['Phone reaches LAN devices','端末から LAN 機器へ'],
  '让手机自己也能 ping / ssh / 访问热点里的设备。': ['Lets the phone itself ping / ssh / reach devices inside the hotspot.','端末自身がホットスポット内の機器へ ping / ssh / アクセスできるようにします。'],
  '拦截客户端 DoH': ['Block client DoH','クライアントの DoH を遮断'],
  'REJECT 客户端 DoH，逼浏览器回落系统 DNS；把 DoH 钉死的客户端会解析失败，确认能回落再开。': ['Rejects client DoH so browsers fall back to the system DNS; clients with pinned DoH fail to resolve, so confirm the fallback works first.','クライアントの DoH を REJECT してブラウザをシステム DNS に戻します。DoH を固定したクライアントは名前解決に失敗するため、戻れることを確認してから有効にしてください。'],
  '开启': ['On','オン'], '关闭': ['Off','オフ'], '阻断': ['Block','遮断'], '放行': ['Allow','許可'],
  '隐藏': ['Hide','隠す'], '保留': ['Keep','保持'], '自动': ['Auto','自動'],
  '自动判定': ['Auto','自動判定'], '强制模式': ['Force mode','強制モード'],
  '热点已开': ['Hotspot on','ホットスポット稼働中'], '热点待命': ['Standby','待機中'],
  '忽略条件': ['Ignoring rules','条件を無視'], '守护运行中': ['Daemon running','デーモン稼働中'],
  '守护未运行': ['Daemon stopped','デーモン停止'], '运行中': ['Running','稼働中'], '未运行': ['Stopped','停止'],
  '可用性': ['Availability','可用性'], '转发中': ['Relay up','中継中'], '空闲': ['Idle','アイドル'], '规则残留': ['Stale rules','ルール残留'],
  '转发路径': ['Relay path','中継経路'], 'sing-box / VPN': ['sing-box / VPN','sing-box / VPN'],
  '直连域名': ['Direct domains','直結ドメイン'], '在线': ['Online','オンライン'], '离线': ['Offline','オフライン'], '无': ['None','なし'],
  '数据面异常': ['Data path stale','データ経路異常'],
  '稳定性': ['Stability','安定性'], '健康状态': ['Health','ヘルス'],
  '正常': ['Healthy','正常'], '未知': ['Unknown','不明'], '未连接': ['Disconnected','未接続'],
  '最近事件': ['Recent events','最近のイベント'], '暂无事件': ['No events','イベントなし'],
  'fail-open 生效': ['fail-open active','fail-open 有効'], '未触发 fail-open': ['fail-open not active','fail-open 未発動'],
  'stability_start': ['watchdog started','監視開始'], 'vpn_up': ['VPN healthy','VPN 正常'],
  'vpn_down': ['VPN data path down','VPN データ経路ダウン'], 'vpn_absent': ['VPN not connected','VPN 未接続'],
  'failopen_on': ['switched to direct','直結に切替'], 'failopen_off': ['VPN restored','VPN 復旧'],
  'dns_fb_on': ['DNS fallback active','DNS フォールバック有効'], 'dns_fb_off': ['DNS fallback cleared','DNS フォールバック解除'],
  'dns_cell_start': ['cellular DNS started','セルラー DNS 開始'], 'dns_restart': ['DNS proxy restarted','DNS プロキシ再起動'],
  'dns_cell_spin': ['cellular DNS spinning, restarted','セルラー DNS 空転・再起動'],
  /* 1.83 DNS 可观测性（稳定性卡 DNS 块 + 事件） */
  'DNS 可观测性': ['DNS observability', 'DNS 可観測性'],
  'DNS 告警': ['DNS alert', 'DNS 警告'],
  'DNS 状态异常': ['DNS status abnormal', 'DNS 状態に異常があります'],
  '引擎': ['Engine', 'エンジン'],
  '已运行': ['Uptime', '稼働時間'],
  '严格顺序': ['Strict order', '厳格順序'],
  '运行用户': ['Run user', '実行ユーザー'],
  '主上游 / 备上游': ['Primary / backup upstream', '上流 / 予備上流'],
  '重启统计': ['Restarts', '再起動'],
  '重启分类': ['Restart breakdown', '再起動の内訳'],
  '意外失败重启': ['Unexpected failure restarts', '予期しない障害による再起動'],
  '正常上游切换': ['Normal upstream switches', '正常な上流切替'],
  '今日': ['Today', '今日'],
  '近 1 小时': ['last hour', '直近1時間'],
  '最近重启': ['Last restart', '最新の再起動'],
  '暂无重启记录': ['No restarts yet', '再起動の記録なし'],
  'force_fb 剩余': ['force_fb remaining', 'force_fb 残り'],
  '未生效': ['Not active', '未適用'],
  '已停止': ['Stopped', '停止'],
  '系统 dns_tether': ['System dns_tether', 'システム dns_tether'],
  '系统 dns_tether 正在运行': ['System dns_tether is running', 'システム dns_tether が稼働中です'],
  '近 1 小时重启次数达到阈值': ['Restarts in the last hour reached the threshold', '直近1時間の再起動回数がしきい値に達しました'],
  '近 1 小时意外失败重启达到阈值': ['Unexpected failure restarts in the last hour reached the threshold', '直近1時間の予期しない障害による再起動がしきい値に達しました'],
  'force_fb 生效中：已切到备用上游，剩余': ['force_fb active: switched to fallback upstream,', 'force_fb 有効：予備上流に切替済み、残り'],
  'dns_proxy_start': ['DNS proxy started', 'DNS プロキシ起動'],
  'dns_stopped_watch': ['watchdog: DNS proxy frozen/hung → restart', 'ウォッチドッグ: DNS プロキシ凍結/ハング → 再起動'],
  'dns_probe_restart': ['DNS probe failed → restart proxy', 'DNS プローブ失敗 → プロキシ再起動'],
  'dns_upstream_fallback': ['DNS probe failed → switch to fallback upstream', 'DNS プローブ失敗 → 予備上流に切替'],
  'dns_upstream_switch': ['fail-open switched → DNS upstream changed', 'fail-open 切替 → DNS 上流を変更'],
  'dns_restart_storm': ['DNS restart storm (≥ threshold in 1h)', 'DNS 再起動ストーム（1時間以内にしきい値以上）'],
  'tunshare_restart': ['relay restarted','中継再起動'], 'proxy_restart': ['proxy app restarted','プロキシアプリ再起動'],
  /* 1.94 dnsmasq 缓存/TTL（稳定性卡 DNS 块；api.sh stability 透传的 8 个 dns_cache_* 键） */
  'DNS 缓存': ['DNS cache', 'DNS キャッシュ'],
  '缓存命中率': ['Cache hit rate', 'キャッシュヒット率'],
  '日志行级近似': ['log-line approximation', 'ログ行単位の近似'],
  '查询数': ['Queries', 'クエリ数'],
  '缓存大小': ['Cache size', 'キャッシュサイズ'],
  '缓存 TTL': ['Cache TTL', 'キャッシュ TTL'],
  '未限制': ['Unlimited', '無制限'],
  'TTL 上限 / 下限（0 = 未限制）': ['TTL max / min (0 = unlimited)', 'TTL 上限 / 下限（0 = 無制限）'],
  '个后缀': ['suffixes','接尾辞'],
  '已生效': ['Active','有効'], '未启用': ['Disabled','無効'], '已临时关闭': ['Temporarily off','一時停止中'],
  '待下发': ['Pending','適用待ち'], '模块开启（会按条件关闭）': ['Opened by module','モジュールが起動'],
  '手动开启（不干预）': ['Opened manually','手動で起動'],
  '充电中且电量大于此值才开热点。': ['Open only when charging and level is above this.','充電中かつ残量がこの値超のときだけ起動。'],
  '取 thermalservice HAL 的 skin，系统第一档热限是 60℃。': ['Uses the HAL skin sensor; first OEM thermal step is 60℃.','thermalservice HAL の skin を使用。最初の温度制限は 60℃。'],
  '对滑动平均判定，空闲就有 75~79℃，别设太低。': ['Compared against a moving average; idle is already 75~79℃.','移動平均で判定。アイドルでも 75~79℃。'],
  '瞬时值一超过立刻关热点，不等平均。': ['Closes immediately when the instant value exceeds this.','瞬時値が超えたら即座に停止。'],
  '防止 STA 断开导致坐标漂移抖动。': ['Avoids jitter when the STA disconnects.','STA 切断による座標の揺れを防ぐ。'],
  '0 = 严格模式：拿不到定位就不开热点。': ['0 = strict: no fix, no hotspot.','0 = 厳格：測位できなければ起動しない。'],
  '仅在 TetheringManager 开启失败、回退 cmd wifi 时使用。': ['Only used when the TetheringManager path fails.','TetheringManager 失敗時のフォールバックでのみ使用。'],
  '留空 = 固件自动选。5745 = ch149。': ['Empty = firmware auto. 5745 = ch149.','空 = ファームウェア自動。5745 = ch149。'],
  '留空 = 不改动。热点开启后加到 AP 接口，电脑可直接访问。': ['Empty = keep default. Added to the AP interface once the hotspot is up.','空 = 変更しない。起動後に AP インターフェースへ追加。'],
  '非温度类条件连续失败几轮才关热点（防抖动）。': ['Rounds of failure before closing (anti-jitter).','連続失敗がこの回数に達したら停止（揺れ防止）。'],
  '由模块自带 App 发原生通知，显示速率和客户端数；改完重启守护生效。': ['Native notification from the bundled app with rates and client count; restart the daemon to apply.','同梱アプリがネイティブ通知を表示（速度と台数）。デーモン再起動で反映。'],
  '每轮把系统那条“个人热点”snooze 掉；卸载即回滚。': ['Snoozes the system hotspot notice every round; uninstall restores it.','毎回システムの通知を snooze。アンインストールで元に戻る。'],
  'auto / off / 具体 IPv4。off 会有 DNS 泄漏。': ['auto / off / an IPv4. off leaks DNS.','auto / off / IPv4。off は DNS リークあり。'],
  '留空自动挑。装了多个 VPN 时例如 tun0。': ['Empty = auto pick (e.g. tun0 when several VPNs).','空 = 自動選択（複数 VPN なら tun0 など）。'],
  '防止客户端 v6 绕过 VPN 直接走蜂窝。': ['Stops clients bypassing the VPN over IPv6.','クライアントの IPv6 直抜けを防ぐ。'],
  '立即定位最多要等 30~40 秒（会依次询问 passive/fused/gps/network）。': ['Locating can take 30~40s (queries passive/fused/gps/network).','測位は最大 30~40 秒（passive/fused/gps/network の順）。'],
  '只改你动过的键，注释、顺序、其余内容原样保留。保存前会做': ['Only the keys you edit are rewritten; comments and order are kept. Before saving it runs','変更したキーだけ書き換えます。コメントと順序は保持。保存前に'],
  '语法校验，并自动备份为': ['syntax check and makes a backup named','の構文チェックを行い、次としてバックアップします'],
  'config.conf.bak.日期时间': ['config.conf.bak.<datetime>','config.conf.bak.<日時>'],
  '改 config.conf 后必须重启守护才生效；重启会清空状态键与温度历史。': ['Restart the daemon after editing config.conf; it clears state and temperature history.','config.conf の変更はデーモン再起動で反映。状態と温度履歴は消えます。'],
  '无视充电 / 温度 / 位置条件，保持热点开启，直到手动退出。等价于': ['Ignores charging/temperature/location and keeps the hotspot on until you exit. Same as','充電/温度/位置を無視して手動解除まで維持。同等：'],
  '退出强制模式会同时关闭热点，之后由守护按条件重新判定。': ['Exiting force mode also turns the hotspot off; the daemon then applies the rules again.','強制モード解除でホットスポットも停止し、以降は条件判定に戻ります。'],
  '强制模式中：下面的 ✓/✗ 是进入强制模式前的最后一次判定，仅供参考。': ['Force mode: the ✓/✗ below are from before force mode was enabled.','強制モード中：下の ✓/✗ は強制モード前の最後の判定です。'],
  '当前不是 KernelSU 管理器的 WebUI 环境（预览模式）。下面的数据是示例，所有操作都不会执行。': ['Not running inside the KernelSU manager (preview). Data below is sample and nothing is executed.','KernelSU マネージャー内ではありません（プレビュー）。表示はサンプルで実行されません。'],
  '守护超过 1200 行会自动滚动到最近 300 行。': ['The log rolls to the last 300 lines past 1200.','1200 行を超えると直近 300 行に切り詰めます。'],
  '来源': ['Source','取得元'],
  '暂无已关联设备': ['No associated devices','接続中の端末なし'], '邻居表（IP ↔ MAC）': ['Neighbours (IP ↔ MAC)','近隣テーブル（IP ↔ MAC）'],
  '邻居表': ['Neighbors','隣接テーブル'],
  '热点未开启': ['Hotspot is off','ホットスポット停止中'], '正在读取状态…': ['Reading status…','状態を読み込み中…'],
  '正在读取配置…': ['Reading config…','設定を読み込み中…'], '读取中…': ['Loading…','読み込み中…'],
  '正在读取…': ['Reading…','読み込み中…'], '处理中…': ['Working…','処理中…'], '已完成': ['Done','完了'],
  '只看错误': ['Errors only','エラーのみ'], '实时跟随': ['Follow live','リアルタイム追従'],
  '跟随中 · 停止': ['Following · stop','追従中 · 停止'], '放弃': ['Discard','破棄'], '保存': ['Save','保存'],
  '保存并重启': ['Save & restart','保存して再起動'], '后台运行': ['Run in background','バックグラウンドで実行'],
  '好': ['OK','OK'], '预览模式，不执行': ['Preview mode: not executed','プレビューのため実行しません'],
  '正在开启热点（10~20 秒）…': ['Opening hotspot (10~20s)…','ホットスポット起動中（10~20 秒）…'],
  '正在关闭热点…': ['Closing hotspot…','ホットスポット停止中…'], '正在重启守护…': ['Restarting daemon…','デーモン再起動中…'],
  '正在下发 VPN 共享…': ['Applying VPN sharing…','VPN 共有を適用中…'],
  '正在撤销 VPN 共享…': ['Reverting VPN sharing…','VPN 共有を解除中…'],
  '正在探测环境…': ['Detecting environment…','環境を検出中…'],
  '定位中，最多 40 秒…': ['Locating, up to 40s…','測位中、最大 40 秒…'],
  '写入配置…': ['Writing config…','設定を書き込み中…'],
  '已保存': ['Saved','保存しました'], '已放弃修改': ['Changes discarded','変更を破棄しました'],
  '已进入强制模式': ['Force mode enabled','強制モードを有効化'], '已退出强制模式': ['Force mode disabled','強制モードを解除'],
  '已开启热点 VPN 共享': ['Hotspot VPN sharing on','ホットスポットの VPN 共有を有効化'],
  '已临时关闭（重启失效）': ['Temporarily off (until reboot)','一時停止（再起動まで）'],
  '守护已重启': ['Daemon restarted','デーモンを再起動しました'],
  '已填入围栏圆心，记得保存': ['Fence centre filled in — remember to save','フェンス中心を入力しました。保存を忘れずに'],
  '地图链接已复制': ['Map link copied','地図リンクをコピーしました'],
  '还没有可用的定位缓存': ['No cached fix yet','利用できる測位キャッシュがありません'],
  '有字段格式不对，先修好再保存': ['Some fields are invalid — fix them first','不正な項目があります。修正してください'],
  '已转到后台，完成后状态会自动刷新': ['Moved to background; status refreshes when done','バックグラウンドへ。完了後に自動更新されます'],
  '，重启守护后生效': [', restart the daemon to apply', '（再起動で反映）'],
  '，会同时关闭热点。': [' (also turns the hotspot off).','（ホットスポットも停止します）'],
  '；退出 =': ['; exit =',' / 解除 ='],
  '强制模式 =': ['Force mode =','強制モード ='],
  '缓存坐标 ·': ['Cached fix ·','キャッシュ座標 ·'],
  '阈值 电池': ['Limits battery','上限 バッテリー'],
  '暂无可用定位': ['No fix available','利用可能な測位なし'],
  '没有可用的 VPN 接口': ['No usable VPN interface','利用可能な VPN インターフェースなし'],
  '检测到': ['Detected','検出：'], '重启或点“开启”恢复': ['Reboot or tap "Enable" to restore','再起動か「有効化」で復帰'],
  '（室内可到窗边再试）': [' (try near a window)','（窓際で再試行）'],
  '立即重启': ['Restart now','今すぐ再起動'],
  '未设置': ['Not set','未設定'],
  '守护只负责保持热点，不再判定充电/温度/位置': ['The daemon only keeps the hotspot on; charging/temperature/location are not evaluated','デーモンはホットスポット維持のみ。充電/温度/位置は判定しません'],
  '阈值 电池 ': ['Limits battery ','上限 バッテリー '],
  '最低电量（%）': ['Min battery (%)','最低バッテリー（%）'],
  '电池温度（℃）': ['Battery temp (℃)','バッテリー温度（℃）'],
  '机身温度（℃）': ['Skin temp (℃)','筐体温度（℃）'],
  '芯片温度（平均）（℃）': ['SoC temp, avg (℃)','SoC 温度・平均（℃）'],
  '芯片瞬时硬上限（℃）': ['SoC hard limit (℃)','SoC 瞬時上限（℃）'],
  '滑动窗口（秒）': ['Window (s)','ウィンドウ（秒）'],
  '窗口样本数（个）': ['Samples (count)','サンプル数（個）'],
  '围栏半径（米）': ['Radius (m)','半径（m）'],
  '热点开着时沿用定位（秒）': ['Reuse fix while on (s)','稼働中の測位再利用（秒）'],
  '定位“新鲜”上限（秒）': ['Fresh fix limit (s)','測位の鮮度上限（秒）'],
  '定位不可用时回退（秒）': ['Fallback when no fix (s)','測位不可時の代替（秒）'],
  '最后兜底时长（秒）': ['Last-resort window (s)','最終フォールバック（秒）'],
  '强制信道频率（MHz）': ['Forced channel freq (MHz)','強制チャネル周波数（MHz）'],
  '轮询间隔（秒）': ['Poll interval (s)','ポーリング間隔（秒）'],
  '关闭确认轮数（轮）': ['Close confirm (rounds)','クローズ確認（回）'],
  '隧道消失后等待（秒）': ['Wait after tunnel loss (s)','トンネル消失後の待機（秒）'],
  '热点走 VPN': ['Hotspot over VPN','ホットスポットを VPN 経由'],
  '充电 + 电量 + 温度 + 围栏 全部满足才开热点': ['Opens only when charging, level, temperature and location all pass','充電・残量・温度・位置がすべて満たされたときだけ起動'],
  '，守护超过 1200 行会自动滚动到最近 300 行。': [', it rolls to the last 300 lines past 1200.', '。1200 行を超えると直近 300 行に切り詰めます。'],
  '语言：': ['Language: ', 'Language: '],
  '自动待命': ['Standby','待機中'],
  '设备': ['Devices','デバイス'],
  '客户端访问控制': ['Client access','クライアント制御'],
  '白名单已开': ['Allow-list on','許可リスト有効'], '白名单未开': ['Allow-list off','許可リスト無効'],
  '默认关闭时，知道热点密码的设备都能上网；开启白名单后，只有名单里的 MAC 会被放行。':
    ['Off by default: any device with the password gets online. Turn it on and only MACs on the list are allowed.',
     '既定はオフ：パスワードを知っていれば接続可。オンにするとリスト内の MAC のみ許可。'],
  '受限提示页': ['Notice page','制限ページ'],
  '受限提示页：被拦下的设备访问任意网页都会看到本地提示页，关掉则直接断网。':
    ['Notice page: blocked devices see a local page for any web request; turn it off and they simply lose the network.',
     '制限ページ：遮断された端末は任意の Web アクセスでローカルページを表示。オフにすると単に通信不可。'],
  '监听端口': ['Listen port','待受ポート'],
  '客户端上限（0 = 不限）': ['Client limit (0 = no limit)','クライアント上限（0 = 無制限）'],
  '应用': ['Apply','適用'], '热点接口': ['Hotspot interface','ホットスポット IF'], '未开启': ['Off','停止中'],
  '在线设备': ['Online devices','接続中の端末'],
  '暂无设备关联（热点未开启，或还没有设备连上）。':
    ['No devices attached (hotspot is off or nothing has connected yet).','接続中の端末はありません（停止中、または未接続）。'],
  '允许': ['Allow','許可'], '解封': ['Unblock','解除'], '踢出': ['Kick','切断'],
  '手动输入 MAC（aa:bb:cc:11:22:33）': ['Enter a MAC (aa:bb:cc:11:22:33)','MAC を入力（aa:bb:cc:11:22:33）'],
  '封禁': ['Block','遮断'], '白名单与封禁': ['Allow-list & blocks','許可リストと遮断'],
  '白名单为空，白名单关闭时不影响任何设备上网。':
    ['The allow-list is empty. While it is off, nothing is affected.','許可リストは空です。オフの間は影響しません。'],
  '临时封禁': ['Temporary blocks','一時遮断'],
  '端口转发': ['Port forwarding','ポート転送'],
  '把手机的某个端口转发到热点里的设备，例如 tcp 8080 → 192.168.1.2:80。':
    ['Forwards a phone port to a device inside the hotspot, e.g. tcp 8080 → 192.168.1.2:80.',
     '端末のポートをホットスポット内の機器へ転送。例：tcp 8080 → 192.168.1.2:80。'],
  '删除': ['Delete','削除'], '还没有规则。': ['No rules yet.','ルールはまだありません。'],
  '手机端口': ['Phone port','端末ポート'], '目标 IP': ['Target IP','転送先 IP'],
  '目标端口': ['Target port','転送先ポート'], '添加': ['Add','追加'],
  '使用统计': ['Usage stats','使用統計'],
  '还没有数据，守护每轮记录一次，需要热点开过。':
    ['No data yet. The daemon writes one row per round, so the hotspot must have run.',
     'データはまだありません。デーモンが毎回記録します（稼働実績が必要）。'],
  '假死重启代理前必须填写代理应用包名': ['A proxy package is required for stale restart','仮死再起動にはプロキシパッケージが必要です'],
  '开启代理保活前必须填写代理应用包名': ['A proxy package is required for keep-alive','常駐保護にはプロキシパッケージが必要です'],
  '代理应用包名格式不对': ['Invalid proxy package name','プロキシパッケージ名が不正です'],
  'unknown': ['Unknown','不明'],
  '取消': ['Cancel','キャンセル'], '确定': ['OK','OK'],
  '恢复备份': ['Restore backup','バックアップを復元'],
  '已定位': ['Located','位置取得済み'], '定位失败': ['Location failed','位置取得失敗'],
  '端口和目标 IP 要填对': ['Check the port and target IP','ポートと対象 IP を確認してください'],
  '打不开浏览器，链接已复制': ['Could not open the browser; link copied','ブラウザを開けません。リンクをコピーしました'],
  '已填入围栏圆心，去配置页保存': ['Fence center filled; save it on the Config tab','フェンス中心を入力しました。設定タブで保存してください'],
  '需要数字': ['Number required','数値が必要です'], '取值非法': ['Invalid value','値が不正です'],
  '热点名称不能为空': ['Hotspot name cannot be empty','ホットスポット名は必須です'],
  '当前加密方式必须填写热点密码': ['The current security mode requires a hotspot password','現在の暗号化方式にはパスワードが必要です'],
  'DNS 兜底地址格式不对': ['Invalid fallback DNS address','フォールバック DNS アドレスの形式が不正です'],
  '下发的 DNS 地址格式不对': ['Invalid DNS address to hand out','配布する DNS アドレスの形式が不正です'],
  'VIP 地址格式不对或占用了 .1': ['Invalid VIP address (or it is .1)','VIP アドレスが不正、または .1 を占用しています'],
  '电脑 MAC 格式不对': ['Invalid PC MAC','PC の MAC 形式が不正です'],
  '至少填一个电脑 MAC 或 MAC→VIP 映射': ['Fill in a PC MAC or a MAC→VIP mapping','PC MAC または MAC→VIP マッピングを 1 つ入力してください'],
  'MAC→VIP 映射格式不对': ['Invalid MAC→VIP mapping','MAC→VIP マッピングの形式が不正です'],
  '开启围栏前必须填写有效的圆心经纬度': ['A valid center latitude/longitude is required when the geofence is enabled','フェンスを有効にするには有効な中心緯度経度が必要です'],
  '清空统计': ['Clear stats','統計を消去'],
  'DNS 下发': ['DNS hand-out','DNS 配布'], '已下发': ['Active','配布済み'], '待下发': ['Pending','配布待ち'],
  'VIP 固定入口': ['VIP fixed entry','VIP 固定入口'], '已映射': ['Mapped','マップ済み'], '待命': ['Standby','待機'],
  '启用 VIP 固定入口': ['Enable VIP fixed entry','VIP 固定入口を有効化'],
  '启用': ['Enable','有効化'],
  '电脑固定入口 VIP': ['PC fixed-entry VIP','PC 固定入口 VIP'],
  '电脑 MAC': ['PC MAC','PC の MAC'],
  '电脑网卡 MAC，例如 aa:bb:cc:dd:ee:ff。可写多个（逗号分隔）——Wi-Fi 与 USB 网络共享的 MAC 不同。留空则不启用电脑 VIP；改 MAC 后电脑 DHCP 地址变化会自动重定向。': ['PC NIC MAC, e.g. aa:bb:cc:dd:ee:ff. Multiple MACs allowed (comma-separated) — Wi-Fi and USB tethering use different MACs. Leave empty to disable the PC VIP; DHCP address changes are re-resolved automatically.', 'PC の NIC MAC（例 aa:bb:cc:dd:ee:ff）。複数可（カンマ区切り）— Wi-Fi と USB テザリングでは MAC が異なります。空欄なら PC VIP 無効。'],
  'MAC → VIP 映射': ['MAC → VIP mapping','MAC → VIP マッピング'],
  '默认关闭。开启后手机把 VIP 上的入站和本机访问 DNAT 到该 MAC 当前 DHCP 地址；只匹配 VIP，不改 192.168.1.1、DNS、20450。PC 不在线时不会安装 VIP，开启前先确认目标 MAC。': ['Off by default. When enabled, the phone DNATs inbound and local VIP traffic to that MAC’s current DHCP address. Only VIP traffic is matched; 192.168.1.1, DNS, and 20450 are untouched. If the PC is offline the VIP is not installed.', '既定はオフ。有効にすると VIP 宛の受信と本体からの通信を、その MAC の現在の DHCP アドレスへ DNAT します。VIP のみ対象で、192.168.1.1、DNS、20450 は変更しません。PC がオフラインなら VIP はインストールされません。'],
  '给 VIP_PC_MAC 对应的电脑使用；默认 192.168.1.2。不能是 192.168.1.1。': ['Used for the PC matched by VIP_PC_MAC; default 192.168.1.2. Must not be 192.168.1.1.', 'VIP_PC_MAC の PC 用。既定は 192.168.1.2。192.168.1.1 は使用不可。'],
  '电脑网卡 MAC，例如 aa:bb:cc:dd:ee:ff。留空则不启用电脑 VIP；改 MAC 后电脑 DHCP 地址变化会自动重定向。': ['PC NIC MAC, for example aa:bb:cc:dd:ee:ff. Leave empty to disable the PC VIP; DHCP address changes are re-resolved automatically.', 'PC の NIC MAC（例 aa:bb:cc:dd:ee:ff）。空なら PC VIP は無効。DHCP アドレス変更は自動追従します。'],
  '多客户端固定入口，格式 MAC=VIP，逗号分隔。例：aa:bb:cc:dd:ee:ff=192.168.1.3；客户端自身仍是 DHCP 地址，VIP 只是固定访问入口。': ['Fixed entries for multiple clients, MAC=VIP, comma-separated. Example: aa:bb:cc:dd:ee:ff=192.168.1.3. The client keeps its DHCP address; the VIP is only a fixed access entry.', '複数クライアントの固定入口。MAC=VIP をカンマ区切りで指定。例: aa:bb:cc:dd:ee:ff=192.168.1.3。クライアント自身は DHCP アドレスのままで、VIP は固定のアクセス入口です。'],
  '配置备份': ['Config backup','設定バックアップ'],
  '备份 config.conf、clients.allow、portfwd.conf，包内含热点密码与精确坐标，请自行保管。':
    ['Backs up config.conf, clients.allow and portfwd.conf. The archive holds the hotspot password and exact coordinates — keep it private.',
     'config.conf・clients.allow・portfwd.conf を保存。パスワードと正確な座標を含むため厳重に保管してください。'],
  '立即备份': ['Back up now','今すぐバックアップ'], '已有备份': ['Existing backups','既存のバックアップ'],
  '恢复': ['Restore','復元'], '执行中…': ['Working…','実行中…'],
  'MAC 格式不对，应形如 aa:bb:cc:11:22:33':
    ['Invalid MAC, expected aa:bb:cc:11:22:33','MAC の形式が不正です（aa:bb:cc:11:22:33）'],
  '上限要填 0 或正整数': ['Limit must be 0 or a positive integer','上限は 0 または正の整数'],
  '端口要填数字，目标 IP 形如 192.168.1.2':
    ['Ports must be numeric and the IP like 192.168.1.2','ポートは数字、IP は 192.168.1.2 の形式'],
  '会用备份覆盖当前配置，确定恢复？': ['Restoring overwrites the current config. Continue?','現在の設定を上書きします。復元しますか？'],
  '清空全部统计记录？': ['Clear all usage stats?','統計をすべて消去しますか？'],
  '读取设备信息失败': ['Failed to read device info','端末情報の取得に失敗'],
  '移出白名单': ['Remove from allow-list','許可リストから削除'],
  '主题：': ['Theme: ','テーマ：'], '跟随系统': ['Follow system','システムに従う'],
  '浅色': ['Light','ライト'], '深色': ['Dark','ダーク'], '清空': ['Clear','消去'],
  '失败：': ['Failed: ','失敗：'], '重启失败：': ['Restart failed: ','再起動に失敗：'],
  '写入临时文件失败：': ['Failed to write temp file: ','一時ファイルの書き込みに失敗：'],
  '读取 config.conf 失败：': ['Failed to read config.conf: ','config.conf の読み取りに失敗：'],
  '读取状态失败：': ['Failed to read status: ','状態の取得に失敗：'],
  '空内容': ['(empty)','(空)'], '无输出': ['(no output)','(出力なし)'],
  '开启中': ['On','オン'],
  '白名单模式：开': ['Allow-list: on','許可リスト：オン'],
  '白名单模式：关': ['Allow-list: off','許可リスト：オフ'],
  '受限页面：开': ['Notice page: on','制限ページ：オン'],
  '受限页面：关': ['Notice page: off','制限ページ：オフ'],
  '客户端上限': ['Client limit','クライアント上限'],
  '已加入白名单': ['Added to allow-list','許可リストに追加'],
  '已移出白名单': ['Removed from allow-list','許可リストから削除'],
  '已封禁': ['Blocked','遮断しました'], '已解除封禁': ['Unblocked','遮断を解除しました'],
  '已添加转发规则': ['Forwarding rule added','転送ルールを追加しました'],
  '已删除转发规则': ['Forwarding rule deleted','転送ルールを削除しました'],
  '备份完成': ['Backup done','バックアップ完了'],
  '已恢复，重启守护后生效': ['Restored — restart the daemon to apply','復元しました（デーモン再起動で反映）'],
  '统计已清空': ['Stats cleared','統計を消去しました'], '完成': ['Done','完了'],

  /* ---- 拼接文案的碎片（渲染时和动态值粘在同一个文本节点里，只能靠碎片翻译）---- */
  '(无输出)': ['(no output)','(出力なし)'],
  '待命中': ['Standby','待機中'], '无缓存': ['No cache','キャッシュなし'],
  '未解析': ['Unresolved','未解決'], '不阻断': ['No block','遮断しない'],
  '定位不可用：': ['Location unavailable: ','測位できません：'],
  '读取设备信息失败：': ['Failed to read device info: ','端末情報の取得に失敗：'],
  '定位成功：': ['Location OK: ','測位成功：'],
  '保存失败：': ['Save failed: ','保存に失敗：'],
  '语言：跟随系统': ['Language: follow system','言語：システムに従う'],
  '语言：中文': ['Language: Chinese','言語：中国語'],
  /* fmtAge() 的单位碎片：让“1 天前”这类中间值也能跟随语言 */
  ' 秒前': ['s ago',' 秒前'], ' 分钟前': ['m ago',' 分前'],
  ' 小时前': ['h ago',' 時間前'], ' 天前': ['d ago',' 日前'],
  ' 米': [' m',' m'],
  /* api.sh 会以 snackbar 形式冒出来的报错原文 */
  '语法检查未通过，已放弃写入': ['syntax check failed, nothing written','構文チェックに失敗（書き込み中止）'],
  '备份失败': ['Backup failed','バックアップに失敗'],
  '写入失败': ['Write failed','書き込みに失敗'],
  '没有收到新配置': ['No new config received','新しい設定を受信できません'],
  '备份文件名不合法': ['Invalid backup file name','バックアップ名が不正'],
  '缺少关键配置项': ['Missing required keys','必須項目が不足'],
  '未知动作': ['Unknown action','不明な操作'], '未知命令': ['Unknown command','不明なコマンド'],
  '向客户端下发模块 DNS': ['Hand module DNS to clients','クライアントにモジュール DNS を配布'],
  '下发': ['On','配布'], '不下发': ['Off','配布しない'],
  '下发的 DNS 地址': ['DNS address to hand out','配布する DNS アドレス'],
  '通过 DHCP option 6 把 DHCP_DNS_ADDR 下发给热点/USB 客户端；53 DNAT 仍作为兜底，客户端自带静态 DNS 也逃不掉。关闭后恢复系统原 tether DNS（可能需重连热点生效）。': ['Advertise DHCP_DNS_ADDR via DHCP option 6 to hotspot/USB clients. The :53 DNAT remains a fallback, so clients with static DNS still hit the module. Turning it off restores the system tether DNS (reconnect may be needed).', 'DHCP option 6 で DHCP_DNS_ADDR をホットスポット/USB クライアントに配布します。:53 DNAT はフォールバックとして残るため、静的 DNS のクライアントもモジュール経由になります。オフにするとシステムの tether DNS に戻ります（再接続が必要な場合があります）。'],
  '默认模块固定别名 192.168.1.1。只有确实在别名上跑 DNS 时才改；改错会让客户端 DNS 全挂。': ['Default is the module alias 192.168.1.1. Only change it if a DNS server really listens there; a wrong value breaks all client DNS.', '既定はモジュール別名 192.168.1.1。実際にそのアドレスで DNS が動いている場合のみ変更してください。誤ると全クライアントの DNS が停止します。'],
  /* ---- Lit 重写后补的文案（旧词表里没有）---- */
  '复制': ['Copy','コピー'], '已复制': ['Copied','コピーしました'], '复制失败': ['Copy failed','コピーに失敗しました'],
  '还没有规则。': ['No rules yet.','ルールはまだありません。'],
  '还没有数据。': ['No data yet.','データはまだありません。'],
  '未授权': ['Not allowed','未許可'], '允许上网': ['Allowed','許可'],
  '模块开启': ['Opened by module','モジュールが起動'], '手动开启': ['Opened manually','手動で起動'],
  '预览模式：数据是示例，操作不会执行。': ['Preview mode: sample data, actions are not executed.','プレビューモード：表示はサンプルです（操作は実行されません）'],
  '预览模式：数据是示例。': ['Preview mode: sample data.','プレビューモード：表示はサンプルです'],
  '预览模式，不执行': ['Preview mode, nothing executed','プレビューモード（実行しません）'],
  '守护只负责保持热点': ['The daemon only keeps the hotspot alive','デーモンはホットスポットの維持のみ'],
  '强制模式中：下面是最近一次进入强制模式前的判定，仅供参考。':
    ['Force mode: the verdicts below are from the run just before force mode started — for reference only.',
     '強制モード中：以下は強制モードに入る直前の判定です（参考情報）。'],
  '充电 + 电量 + 温度 + 围栏 全满足才开': ['Opens only when charging + level + temps + fence all pass','充電 + 残量 + 温度 + フェンスがすべて満たされたときのみ起動'],
  '无视充电 / 温度 / 位置条件，保持热点开启，直到手动退出。': ['Ignores charging / temperature / location and keeps the hotspot on until you exit manually.','充電 / 温度 / 位置の条件を無視し、手動で解除するまでホットスポットを維持します。'],
  '立即定位最多要等 30~40 秒。': ['A fresh fix can take 30–40 s.','新しい測位には最大 30〜40 秒かかります。'],
  '充电中且电量大于此值才开热点。填 0 或留空 = 不看电量，插着电就开。':
    ['Opens only when charging and the level is above this. 0 or blank = ignore the level, being plugged in is enough.',
     '充電中で残量がこの値を超えたときだけ起動。0 または空欄＝残量を見ません（充電中なら起動）。'],
  '填 0 或留空 = 不查电池温度。': ['0 or blank = skip the battery temperature check.','0 または空欄＝バッテリー温度は判定しません。'],
  '取 thermalservice HAL 的 skin，系统第一档热限是 60℃。填 0 或留空 = 不查。':
    ['Uses the HAL skin sensor; the first OEM thermal step is 60℃. 0 or blank = skip this check.',
     'HAL の skin を使用。OEM の最初の熱制限は 60℃。0 または空欄＝判定しません。'],
  '对滑动平均判定，空闲就有 75~79℃，别设太低。填 0 或留空 = 不查。':
    ['Checked against a moving average; idle is already 75~79℃, so do not set it too low. 0 or blank = skip.',
     '移動平均で判定。アイドル時でも 75〜79℃ になるので低くしすぎないこと。0 または空欄＝判定しません。'],
  '瞬时值一超过立刻关热点，不等平均。填 0 或留空 = 不查。':
    ['Closes the hotspot the moment the instant value exceeds this, without waiting for the average. 0 or blank = skip.',
     '瞬時値が超えたら平均を待たずに即停止。0 または空欄＝判定しません。'],
  '填 0 或留空 = 不做位置限制，连定位都不会去取。':
    ['0 or blank = no location limit at all; the location fixer is not even called.',
     '0 または空欄＝位置の制限なし（測位自体を行いません）。'],
  '留空 = 无密码；此时安全类型要选「开放网络」（open）。':
    ['Leave empty for no password; set the security type to open in that case.',
     '空欄＝パスワードなし（その場合はセキュリティ種別を open に）。'],
  /* 被 <span class="mono"> 切断的句子：按片段登记（前后两个文本节点各一条） */
  '只改你动过的键，注释与顺序原样保留。保存前会做 ':
    ['Only the keys you touched are edited; comments and order stay as they are. Before saving, a ', '変更したキーだけを書き換えます。コメントと並び順はそのまま。保存前に '],
  ' 语法校验，并自动备份。':
    [' syntax check runs and an automatic backup is made.', ' で構文チェックし、自動バックアップします。'],
  '开启白名单后，只有名单里的 MAC 会被放行。':
    ['Once the allow-list is on, only the MACs in it get through.', '許可リストを有効にすると、リスト内の MAC だけが通ります。'],
  '受限提示页：被拦下的设备访问任意网页都会看到本地提示页。':
    ['Notice page: blocked devices see a local page instead of any website they open.', '案内ページ：ブロックされた端末は、どのページを開いてもローカルの案内ページが表示されます。'],
  '暂无设备关联。': ['No devices associated yet.','まだ接続端末はありません。'],
  '白名单为空。': ['The allow-list is empty.','許可リストは空です。'],
  '添加规则': ['Add rule','ルールを追加'],
  '备份 config.conf、clients.allow、portfwd.conf，含热点密码与精确坐标。':
    ['Backs up config.conf, clients.allow and portfwd.conf — including the hotspot password and exact coordinates.',
     'config.conf、clients.allow、portfwd.conf をバックアップします（ホットスポットのパスワードと正確な座標を含みます）。'],
  '频段': ['Band','バンド'], '还没有改动': ['No changes yet','まだ変更はありません'],
  '不限制': ['No limit','制限なし'], '温度不限': ['Temperatures: no limit','温度：制限なし'],
  '耗电统计': ['Power stats','消費電力'],
  '收起': ['Collapse','折りたたむ'], '展开全部': ['Show all','すべて表示'],
  '实时跟随': ['Live','ライブ更新'],
  '分享热点': ['Share hotspot','ホットスポットを共有'],
  '让客人扫码连接，不用念密码。': ['Guests just scan the code — no need to read the password out.',
    'ゲストはスキャンするだけ（パスワードを伝える必要なし）。'],
  '显示二维码': ['Show QR','QR を表示'], '隐藏二维码': ['Hide QR','QR を隠す'],
  '暂停外网': ['Pause internet','インターネット停止'], '恢复外网': ['Resume internet','インターネット再開'],
  '外网已暂停': ['Internet paused','インターネット停止中'],
  '空闲自动关闭': ['Idle auto-off','アイドルで自動停止'],
  '外观': ['Appearance','外観'],
  '作者': ['Author','作者'],
  '自动：跟随系统深浅色。': ['Auto follows the system light/dark setting.','自動はシステムの明暗設定に従います。'],
  /* ---- 彩蛋 ---- */
  '关于': ['About','このアプリについて'], '你点了 7 下': ['You tapped 7 times','7 回タップしました'],
  '版本': ['Version','バージョン'], '更新于': ['Updated','更新日'],
  '累计开启': ['Total on time','累計稼働'], '体量': ['Footprint','サイズ'],
  '最初只是不想让手机在口袋里烤腿。':
    ['It started as a way to stop the phone from roasting in my pocket.',
     '最初は、ポケットの中でスマホが焼けるのを防ぎたかっただけ。'],
  '连续这么久没有客户端就关热点；拔掉充电器后解除。0 = 不启用。':
    ['Turns the hotspot off after this long with no clients; cleared when the charger is removed. 0 = off.',
     'この時間クライアントがいないとホットスポットを停止。充電器を抜くと解除。0＝無効。'],
  '这些键不在界面里，保存时不会被改动。':
    ['These keys are not exposed in the UI and are left untouched when saving.',
     'これらのキーは画面に出しておらず、保存時も変更しません。'],
  /* ---- 流量页 ---- */
  '流量': ['Traffic','通信量'], '今日流量': ['Traffic today','本日の通信量'],
  '含热点所有客户端，按天重置': ['All hotspot clients combined; resets daily','ホットスポット全体・毎日リセット'],
  '下行': ['Down','下り'], '上行': ['Up','上り'],
  '按客户端': ['By client','クライアント別'], '按域名（近似）': ['By domain (approx.)','ドメイン別（概算）'],
  '按域名是近似值：一个连接可能承载多个域名，QUIC / ECH 看不到域名，CDN 共用 IP。':
    ['Domain figures are approximate: one connection can carry several domains, QUIC / ECH hides the name, and CDNs share IPs.',
     'ドメイン別は概算です：1 本の接続が複数ドメインを運ぶことがあり、QUIC / ECH では名前が見えず、CDN は IP を共有します。'],
  '清空流量统计': ['Clear traffic stats','通信統計を消去'],
  '只删除今天的流量记录，不动 config.conf 与日志。':
    ['Deletes today\'s traffic records only; config.conf and logs stay untouched.',
     '本日の通信記録だけを削除します（config.conf とログはそのまま）。'],
  '正在清空…': ['Clearing…','消去中…'], '其它': ['Other','その他'],

  '飞行模式守护': ['Airplane guard','機内モードガード'],
  '接管飞行模式': ['Handle airplane mode','機内モードを引き継ぐ'],
  '打开飞行模式时接管：关热点并关 Wi-Fi/蓝牙/移动数据，优先级高于强制模式。': ['Takes over when airplane mode turns on: closes the hotspot and turns off Wi-Fi/Bluetooth/mobile data. Higher priority than force mode.','機内モードがオンになると引き継ぎます：ホットスポットを閉じ、Wi-Fi／Bluetooth／モバイルデータをオフにします。強制モードより優先。'],
  '飞行模式时关热点': ['Close hotspot in airplane mode','機内モード時にホットスポットを停止'],
  '飞行模式时关掉热点（含手动打开的）。关 = 只关射频、不碰热点。': ['Close the hotspot in airplane mode, including a manually opened one. Off = only radios, do not touch the hotspot.','機内モード時にホットスポットを停止（手動起動も含む）。オフ＝無線のみ、ホットスポットは触らない。'],
  '飞行模式时关 Wi-Fi': ['Close Wi-Fi in airplane mode','機内モード時に Wi-Fi を停止'],
  '飞行模式时关闭 Wi-Fi 射频（否则守护为了定位会自己打开）。': ['Turn the Wi-Fi radio off in airplane mode, otherwise the daemon may re-enable it for location.','機内モード時に Wi-Fi 無線を停止（さもないと測位のためデーモンが再度オンにします）。'],
  '飞行模式时关蓝牙': ['Close Bluetooth in airplane mode','機内モード時に Bluetooth を停止'],
  '飞行模式时关闭蓝牙。': ['Turn Bluetooth off in airplane mode.','機内モード時に Bluetooth を停止。'],
  '飞行模式时关移动数据': ['Close mobile data in airplane mode','機内モード時にモバイルデータを停止'],
  '飞行模式时关闭移动数据。': ['Turn mobile data off in airplane mode.','機内モード時にモバイルデータを停止。'],
  '离开后恢复射频': ['Restore radios on exit','解除時に無線を復元'],
  '离开飞行模式后，按进入前的快照恢复 Wi-Fi/蓝牙/移动数据。': ['After leaving airplane mode, restore Wi-Fi/Bluetooth/mobile data to the state before entering.','機内モード解除後、入る前のスナップショットに従って Wi-Fi／Bluetooth／モバイルデータを復元。'],
  '离开后恢复手动热点': ['Restore manual hotspot on exit','解除時に手動ホットスポットを復元'],
  '进入前是你手动开的热点，离开后自动帮你重新打开。': ['If you opened the hotspot manually before entering, reopen it after leaving.','入る前に手動で起動していたホットスポットを、解除後に自動で再度オンにします。'],
  '流量统计': ['Traffic stats','通信量統計'],
  '统计客户端流量': ['Count client traffic','クライアント通信量を計測'],
  '统计热点客户端的流量（「设备」页的流量）。0 = 完全不采集。': ['Count client traffic, shown on the Devices tab. 0 = do not collect at all.','クライアントの通信量を計測（「デバイス」タブの通信量）。0＝一切収集しない。'],
  '按域名统计': ['Per-domain stats','ドメイン別統計'],
  '额外做按域名的近似统计（多一台只做记录的 dnsmasq）。': ['Also approximate per-domain stats, using one extra dnsmasq that only records.','ドメイン別の概算統計も行う（記録専用の dnsmasq を 1 台追加）。'],
  '内核 conntrack 计费': ['conntrack accounting','conntrack 会計'],
  '让 netmon 打开 nf_conntrack_acct；关掉域名排行只剩域名没有流量。': ['Have netmon enable nf_conntrack_acct. Without it the domain list has names but no bytes.','netmon に nf_conntrack_acct を有効化させます。オフだとドメイン一覧に通信量が付きません。'],
  '记录保留天数': ['Keep days','保持日数'],
  '流量记录保留天数。': ['How many days of traffic records to keep.','通信記録を保持する日数。'],
  '热点 MAC': ['Hotspot MAC','ホットスポット MAC'],
  '固定 AP MAC': ['Stable AP MAC','AP MAC を固定'],
  '固定热点 AP 的 MAC；关掉则每次开热点随机（电脑可能把网关当 ARP 欺骗）。': ['Keep the AP MAC stable. Off = random each start, so a PC may flag the gateway as ARP spoofing.','AP の MAC を固定します。オフ＝起動ごとにランダム（PC がゲートウェイを ARP 詐称と誤検知することがあります）。'],
  '指定 MAC': ['Fixed MAC','固定 MAC'],
  '留空 = 自动持久化随机。指定则用它（形如 aa:bb:cc:dd:ee:ff）。': ['Empty = persistent random. Otherwise use this value, e.g. aa:bb:cc:dd:ee:ff.','空＝永続ランダム。指定するとその値を使います（例 aa:bb:cc:dd:ee:ff）。'],
  'DoH 地址列表': ['DoH addresses','DoH アドレス'],
  '需要关注的公共 DoH 地址，空格分隔；BLOCK_DOH=1 时这些 443 会被 REJECT。': ['Public DoH addresses to watch, space-separated. With BLOCK_DOH=1 their 443 is rejected.','監視する公開 DoH アドレス（空白区切り）。BLOCK_DOH=1 でこれらの 443 を拒否します。'],
  '行明细（点击查看）': ['Row drill-down','行の詳細表示'],
  '开启后，域名行和「其它」可以点开看 IP 明细（默认关）。': ['When on, domain rows and Other can be tapped to list per-IP detail (off by default).','オンのとき、ドメイン行と「その他」をタップすると IP 明細を表示します（既定はオフ）。'],
  'sing-box 域名嗅探': ['sing-box SNI sniffing','sing-box SNI スニッフィング'],
  '用 sing-box 的 SNI 嗅探补域名（Clash API），比只靠 DNS 反查更准；关掉则只用 dnsmasq 的域名表。': ['Use sing-box SNI sniffing (Clash API) to fill in domains; more accurate than DNS reverse lookup alone. Off = dnsmasq table only.','sing-box の SNI スニッフィング（Clash API）でドメインを補完。DNS 逆引きのみより正確です。オフ＝dnsmasq の対応表のみ。'],
  '未映射的 IP': ['Unmapped IPs','未マップの IP'],
  '解析到的 IP': ['Resolved IPs','解決先の IP'],
  '无明细': ['No detail','明細なし'],

  /* 连接 / 分流规则 */
  '连接': ['Connections', '接続'],
  '连接概况': ['Overview', '接続の概要'],
  /* 瞬时提示 / 进度文案（busy overlay + snack；这些不是常驻页面文字，页面级 smoke 抓不到） */
  '保存中…': ['Saving…', '保存中…'],
  '定位中…': ['Locating…', '位置情報取得中…'],
  '读取客户端…': ['Reading clients…', 'クライアントを読み込み中…'],
  '恢复中…': ['Restoring…', '復元中…'],
  '开启强制…': ['Enabling force mode…', '強制モードを有効化中…'],
  '添加中…': ['Adding…', '追加中…'],
  '退出强制…': ['Leaving force mode…', '強制モードを終了中…'],
  '移除中…': ['Removing…', '削除中…'],
  '正在执行…': ['Running…', '実行中…'],
  '重启守护…': ['Restarting daemon…', 'デーモンを再起動中…'],
  '还没有坐标': ['No fix yet', '位置情報がまだありません'],
  '先加载配置页': ['Load the config page first', '先に設定ページを読み込んでください'],
  '已复制地图链接': ['Map link copied', '地図リンクをコピーしました'],
  '（空）': ['(empty)', '（空）'],
  '（备份 ': ['(backup ', '（バックアップ '],
  '）': [')', '）'],
  'BLE 信标': ['BLE beacon', 'BLE ビーコン'],
  '信标': ['Beacon', 'ビーコン'],
  '未发现': ['not seen', '未検出'],
  '在范围内': ['in range', '範囲内'],
  '充电 + 电量 + 温度 + 围栏或信标 全满足才开': ['Charging + battery + temperature + (geofence OR beacon) must all pass to open', '充電・電池・温度・（ジオフェンスまたはビーコン）がすべて満たされたら開きます'],
  '启用信标': ['Enable beacon', 'ビーコンを有効化'],
  '与地理围栏是 OR：围栏内或信标在范围内，位置条件就算满足。': ['OR with the geofence: location passes when inside the fence OR within range of the beacon.', 'ジオフェンスとは OR 条件：フェンス内またはビーコンの範囲内なら位置条件を満たします。'],
  '信标 MAC': ['Beacon MAC', 'ビーコン MAC'],
  '厂商数据': ['Manufacturer data', 'メーカーデータ'],
  '电脑/手机等随机地址的广播会轮换，用这个匹配：公司ID[:数据hex前缀]，如 FFFE 或 FFFE:48656c6c6f，逗号分隔。': ['Phones/PCs use rotating random addresses — match by this instead: company ID[:hex data prefix], e.g. FFFE or FFFE:48656c6c6f, comma-separated.', 'PC やスマホのランダムアドレスは回転するため、こちらで照合：会社 ID[:データ hex 接頭辞]、例 FFFE または FFFE:48656c6c6f、カンマ区切り。'],
  '多个用逗号分隔。设备地址要固定（随机地址的信标匹配不到）。': ['Comma-separated. The address must be static (randomised MACs cannot be matched).', 'カンマ区切り。固定アドレスのみ（ランダム MAC は一致しません）。'],
  'RSSI 门限': ['RSSI threshold', 'RSSI しきい値'],
  '低于这个信号强度的命中不算。越接近 0 越严格。': ['Hits weaker than this do not count. Closer to 0 is stricter.', 'これより弱い信号は無効。0 に近いほど厳しくなります。'],
  '信标宽限': ['Beacon grace', 'ビーコン猶予'],
  '扫到一次后多少秒内都算“在”，避免每轮都扫。': ['Seconds a sighting counts as present, so no rescan every round.', '一度検出した後この秒数は在圏とみなし、毎回のスキャンを避けます。'],
  '每轮扫描时长': ['Scan window', 'スキャン時間'],
  '需要扫的时候扫多久。': ['How long each scan runs when needed.', 'スキャンが必要なときの待ち時間。'],
  '最近的连接': ['Recent connections', '最近の接続'],
  '按时间倒序，最近若干条；数据来自 sing-box 的 Clash API，只在中转运行时采集。点一条可据此创建分流规则。': [
    'Newest first. Source: sing-box Clash API; collected only while the relay runs. Tap a row to build a routing rule from it.',
    '新しい順。データ元は sing-box の Clash API（中継の稼働中のみ収集）。行をタップすると、それを元に振り分けルールを作れます。'],
  '清空': ['Clear', 'クリア'],
  '分流规则': ['Routing rules', '振り分けルール'],
  '规则由 sing-box 执行：拦截=拒绝连接，直连=绕过 VPN 走蜂窝，VPN=强制走隧道。顺序按创建先后。': [
    'Enforced by sing-box: block = reject, direct = bypass the VPN via cellular, VPN = force the tunnel. Evaluated in creation order.',
    'sing-box が実行します：ブロック＝拒否、直通＝VPN を迂回してモバイル回線、VPN＝トンネルを強制。作成順に評価されます。'],
  '还没有连接记录': ['No connections yet', '接続記録はまだありません'],
  '还没有规则': ['No rules yet', 'ルールはまだありません'],
  '进行中': ['Open', '進行中'],
  '已结束': ['Closed', '終了'],
  '已停用': ['Disabled', '無効'],
  '无条件': ['Any', '条件なし'],
  '新建分流规则': ['New routing rule', '振り分けルールを作成'],
  '来自连接': ['From connection', '接続から'],
  '动作': ['Action', '動作'],
  '匹配条件（留空表示不限制）': ['Match (blank = any)', '一致条件（空欄＝制限なし）'],
  '协议': ['Protocol', 'プロトコル'],
  '精确域名': ['Exact domain', '完全一致ドメイン'],
  '域名后缀': ['Domain suffix', 'ドメイン接尾辞'],
  '端口': ['Port', 'ポート'],
  '备注': ['Note', 'メモ'],
  '保存规则': ['Save rule', 'ルールを保存'],
  '直连': ['Direct', '直通'],
  '拦截': ['Block', 'ブロック'],
  '任意': ['Any', '任意'],
  '保存后中转会在几秒内重新加载配置；直连规则需要蜂窝网卡，没有时暂不生效。': [
    'The relay reloads its config within a few seconds. Direct rules need a cellular interface; without one they stay inactive.',
    '保存後、中継は数秒以内に設定を再読み込みします。直通ルールはモバイル回線が必要で、無い場合は無効のままです。'],
  '已清空连接记录': ['Connection log cleared', '接続記録を消去しました'],
  '规则已保存，中转会在几秒内重新加载配置': ['Rule saved; the relay reloads its config in a few seconds', 'ルールを保存しました。中継が数秒以内に再読み込みします'],
  '已删除规则': ['Rule deleted', 'ルールを削除しました'],
  '保存失败': ['Save failed', '保存に失敗しました'],
  '按时间倒序；数据来自 sing-box 的 Clash API，只在中转运行时采集。点一条可据此创建分流规则。': [
    'Newest first. Source: sing-box Clash API; collected only while the relay runs. Tap a row to build a routing rule from it.',
    '新しい順。データ元は sing-box の Clash API（中継の稼働中のみ収集）。行をタップすると、それを元に振り分けルールを作れます。'],
  '全部': ['All', 'すべて'],
  '仅 VPN': ['VPN only', 'VPN のみ'],
  '仅直连': ['Direct only', '直通のみ'],
  '将匹配': ['Matches', '一致条件'],

  /* 展示模式 */
  '展示模式': ['Showcase mode', 'デモ表示モード'],
  '已开启': ['On', 'オン'],
  '已关闭': ['Off', 'オフ'],
  '展示模式，不执行': ['Showcase mode: action skipped', 'デモ表示モード：実行しません'],
  '展示模式已开启：模块功能已暂停，界面为演示数据': [
    'Showcase mode on: module functions paused, showing demo data',
    'デモ表示モードを有効化：機能を停止し、デモデータを表示しています'],
  '展示模式已关闭：模块已恢复': ['Showcase mode off: module restored', 'デモ表示モードを解除：機能を復元しました'],
  '正在切换…': ['Switching…', '切り替え中…'],
  '正在恢复…': ['Restoring…', '復元中…'],
  '切换失败': ['Switch failed', '切り替えに失敗しました'],
  '打开后暂停模块的全部功能，界面里所有数据换成演示数据（域名、设备、日志、坐标都不来自本机），适合截图或演示。': [
    'Pauses every module function and replaces all data with demo values (domains, devices, logs and coordinates never come from this phone). Handy for screenshots or demos.',
    'モジュールの全機能を停止し、表示データをすべてデモ値に置き換えます（ドメイン・端末・ログ・座標は本機のものではありません）。'],
  '本开关不写入 config.conf；模块重启（重启手机或重启守护）会自动关闭并恢复功能。': [
    'This switch never writes config.conf. Restarting the module (rebooting the phone or restarting the daemon) turns it off and restores everything.',
    'このスイッチは config.conf を書き換えません。モジュールの再起動（端末の再起動／デーモンの再起動）で自動的に解除され、機能が戻ります。'],
};

Object.assign(DICT, {
  '手动': ['Custom', '手動'],
});

Object.assign(DICT, {
  '基本': ['Basic', '基本'],
  '高级': ['Advanced', '詳細'],
  '项': ['items', '項目'],
});

Object.assign(DICT, {
  '隧道': ['Tunnel', 'トンネル'],
});

Object.assign(DICT, {
  '链接': ['Links', 'リンク'],
  '项目主页': ['Project page', 'プロジェクトページ'],
  '文档': ['Docs', 'ドキュメント'],
  '许可证': ['License', 'ライセンス'],
  '查看全部': ['Show all', 'すべて表示'],
  '最近 20 行': ['Last 20 lines', '最新 20 行'],
  '暂无日志': ['No entries', 'ログなし'],
  '充电 + 电量 + 温度 + 围栏全满足才开热点；热点流量可选走 VPN 或 sing-box 中转。': ['Opens the hotspot only when charging, battery, temperature and geofence all pass. Hotspot traffic can optionally go through a VPN or the sing-box relay.', '充電・バッテリー・温度・ジオフェンスが全て満たされたときだけホットスポットを開きます。ホットスポットの通信は VPN または sing-box 中継を経由できます。'],
});

/* 1.84 日志归档浏览器（关于页日志卡；归档名/大小为数据，不进词表） */
Object.assign(DICT, {
  '日志归档': ['Log archives', 'ログアーカイブ'],
  '当前日志': ['Live log', '現在のログ'],
  '返回当前日志': ['Back to live log', '現在のログに戻る'],
  '正在查看归档': ['Viewing archive', 'アーカイブを表示中'],
  '归档': ['Archive', 'アーカイブ'],
  '读取归档失败': ['Could not read archive', 'アーカイブの読み込みに失敗しました'],
  '归档为空': ['Archive is empty', 'アーカイブは空です'],
  '暂无日志归档': ['No log archives', 'ログアーカイブはありません'],
  '归档列表读取失败': ['Could not load log archives', 'ログアーカイブ一覧の読み込みに失敗しました'],
  '重试': ['Retry', '再試行'],
  '最近 160 行': ['Last 160 lines', '最新 160 行'],
});

/* 热点中转（sing-box）配置组 —— 整套放进 DICT，避免被逐词机翻 */
Object.assign(DICT, {
  '热点中转（sing-box）': ['Hotspot relay (sing-box)', 'ホットスポット中継（sing-box）'],
  'sing-box 运行 uid': ['sing-box run uid', 'sing-box 実行 uid'],
  '必须走 VPN': ['Require VPN', 'VPN 必須'],
  '出口自检': ['Egress check', '出口チェック'],
  'VPN 数据面探测': ['VPN data-path probe', 'VPN データ経路プローブ'],
  '探测失败阈值': ['Probe failure threshold', 'プローブ失敗しきい値'],
  '连续失败几次判定假死；默认 1（约 2–4 秒 fail-open）。调大更保守，但恢复更慢。': ['Consecutive failures before marking the VPN stale; default 1 (fail-open in about 2–4 s). Larger is more conservative but slower to recover.', '仮死判定までの連続失敗回数。既定 1（約 2–4 秒で fail-open）。大きくすると保守的になりますが復旧は遅くなります。'],
  '通过 tun0 做真实 HTTP 探测；连续失败达到阈值就判定 VPN 假死，撤 20450 让客户端回直连，并把 DNS 切到蜂窝兜底。只检查路由发现不了「tun0 在、包全丢」。': ['Perform a real HTTP probe through tun0; reaching the failure threshold marks the VPN as stale, withdraw 20450 so clients fall back to direct, and switch DNS to the cellular fallback. Route-only checks cannot detect a live tun0 with all packets dropped.', 'tun0 経由で実際の HTTP プローブを行い、しきい値回数失敗したら VPN を仮死と判定して 20450 を撤回し、クライアントを直結に戻し、DNS をセルラー系フォールバックに切り替えます。ルートだけの確認では「tun0 はあるがパケットが全て落ちる」状態を検出できません。'],
  'VPN 数据面假死时热点 DNS 临时切到这个蜂窝上游；VPN 恢复后自动切回隧道 DNS。建议保持 223.5.5.5。': ['When the VPN data path is stale, temporarily use this cellular upstream for hotspot DNS; switch back to the tunnel DNS after recovery. 223.5.5.5 is recommended.', 'VPN のデータ経路が仮死状態のとき、ホットスポット DNS をこのセルラー上流に一時切替します。復旧後はトンネル DNS に戻ります。223.5.5.5 推奨。'],
  '直连域名后缀': ['Direct-domain suffixes', '直結ドメイン接尾辞'],
  '内置国内域名库': ['Built-in China domain list', '内蔵中国ドメインリスト'],
  '代理应用保活': ['Proxy app keep-alive', 'プロキシアプリの常駐保護'],
  '代理应用包名': ['Proxy app package', 'プロキシアプリのパッケージ名'],
  '被杀后自动拉起': ['Restart if killed', '終了時に再起動'],
  'VPN 假死时重启代理': ['Restart proxy on VPN stale', 'VPN 仮死時にプロキシを再起動'],
  '默认关闭。仅当 tun0 还在、VPN 数据面探测失败时，force-stop 后 monkey 拉起代理应用（120 秒退避）；VPN 主动关闭不会触发。可能弹 UI，且依赖应用自己的自动重连设置。': ['Off by default. Only when tun0 is present and the VPN data-path probe fails: force-stop then launch the proxy app with monkey (120 s backoff). Turning the VPN off yourself does not trigger it. It may show the app UI and relies on the app\'s own reconnect setting.', '既定ではオフ。tun0 があり VPN データ経路プローブが失敗した場合のみ、force-stop 後に monkey でプロキシアプリを起動します（120 秒バックオフ）。自分で VPN を切った場合は発動しません。アプリ UI が出る場合があり、アプリ側の自動再接続設定に依存します。'],
  '默认关闭。开启后只加 doze 白名单、RUN_ANY_IN_BACKGROUND/WAKE_LOCK、降低代理进程 oom 优先级；不会禁用任何厂商清理服务。会增加待机耗电，确认有需要再开。': ['Off by default. When enabled it only adds a Doze whitelist entry, RUN_ANY_IN_BACKGROUND/WAKE_LOCK, and lowers the proxy process oom priority; it never disables vendor cleanup services. It increases standby battery use, so enable only if needed.', '既定ではオフ。有効にすると Doze ホワイトリスト、RUN_ANY_IN_BACKGROUND/WAKE_LOCK、プロキシプロセスの oom 優先度低下のみを行い、ベンダーのクリーンアップサービスは無効化しません。待機電力が増えるため必要な場合のみ有効にしてください。'],
  '开启保活或假死重启时必填，只填一个已安装包名，例如 com.astrill.astrillvpn。填错/未安装会被守护拒绝，并在日志里说明。': ['Required when keep-alive or stale-restart is on; enter one installed package, e.g. com.astrill.astrillvpn. A wrong/uninstalled package is rejected by the daemon and logged.', '常駐保護または仮死再起動を有効にする場合は必須。インストール済みのパッケージを 1 つだけ入力します（例: com.astrill.astrillvpn）。誤りや未インストールの場合、デーモンが拒否してログに記録します。'],
  '默认关闭。进程消失约 10 秒后尝试用 monkey 启动主界面（可能弹出应用 UI，且不保证 VPN 自动重连）；更推荐在代理应用内开启 Auto-start / Reconnect on disconnect。': ['Off by default. About 10 seconds after the process disappears, try to launch its main activity with monkey (may show the app UI and does not guarantee VPN reconnect). Prefer enabling Auto-start / Reconnect on disconnect inside the proxy app.', '既定ではオフ。プロセス消失から約 10 秒後に monkey でメイン画面を起動します（アプリ UI が出る場合があり、VPN の自動再接続は保証しません）。プロキシアプリ内の Auto-start / Reconnect on disconnect を有効にすることを推奨します。'],
  '空格分隔的域名后缀；命中后由 sing-box 绑定蜂窝网卡直连，其余走 VPN。例：deepseek.com baidu.com。留空 = 只用内置库；与内置库都空 = 全部走 VPN。': ['Space-separated domain suffixes. Matches egress directly through the cellular interface; everything else uses the VPN. e.g. deepseek.com baidu.com. Empty = built-in list only; both empty = all through VPN.', '空白区切りのドメイン接尾辞。一致した通信は sing-box がセルラーインターフェースに束縛して直結し、それ以外は VPN 経由。例: deepseek.com baidu.com。空＝内蔵リストのみ、両方空＝すべて VPN。'],
  '加载模块 conf/cn-domains.txt（约 185 个常用国内后缀 + .cn），与上面的手写列表合并去重；关闭后只用手写列表。': ['Load the module\'s conf/cn-domains.txt (common China suffixes + .cn), merge and dedupe with the list above. Off = manual list only.', 'モジュールの conf/cn-domains.txt（中国の常用接尾辞 + .cn）を読み込み、上の手書きリストと統合・重複排除します。オフ＝手書きリストのみ。'],
  '0（root，默认）': ['0 (root, default)', '0（root、既定）'],
  'companion App（自动识别）': ['Companion app (auto)', 'Companion アプリ（自動）'],
  '手动填写': ['Enter manually', '手動入力'],
  '需要整数': ['Digits only', '整数のみ'],
  '例如 10100': ['e.g. 10100', '例: 10100'],
  '0 = 以 root 运行（默认，最省事）。companion App 从 1.50 起已带 INTERNET 权限，可降权运行（仍需在该 VPN 的「分应用」列表里勾选）；旧版 APK 没有权限时模块会自动回退 root。手动 uid 也必须在该 VPN 的放行列表内，否则客户端会静默直连（由下面的自检兜住）。':
    ['0 = root (default, simplest). Since 1.50 the companion app has the INTERNET permission, so it can run sing-box unprivileged too (still add it to the VPN\'s per-app list). An older APK without the permission falls back to root automatically. A manual uid must also be in the VPN\'s allow list, otherwise clients silently bypass it (the egress check below catches this).',
     '0 = root で実行（既定・最も簡単）。companion アプリは 1.50 以降 INTERNET 権限を持つため、非 root でも sing-box を実行できます（上流 VPN のアプリ別リストへの追加は必要）。権限の無い旧 APK では自動で root に戻ります。手動 uid も上流 VPN の許可リストに必要です。'],
  '选「是」：上游 VPN 未连接就暂停共享（宁可断网也不静默直连）。默认「否」，VPN 不在时客户端照旧走蜂窝。':
    ['Yes: pause sharing when the upstream VPN is down (prefer no network over a silent direct route). Default No: clients keep using cellular as before.',
     '「はい」: 上流 VPN 未接続なら共有を停止（黙って直結するより切断を選ぶ）。既定「いいえ」: VPN が無いときは従来どおりモバイル回線を使います。'],
  '每轮检查上面那个 uid 的默认出口是否真的落在 VPN 接口上；不在就告警并暂停共享（fail-closed）。上游 VPN 未连接时不干预。':
    ['Checks every round whether that uid\'s default route really lands on the VPN interface; if not, warn and pause sharing (fail-closed). Does nothing while the upstream VPN is down.',
     '毎ラウンド、その uid の既定経路が本当に VPN インターフェースに向いているか確認します。そうでなければ警告して共有を停止（fail-closed）。上流 VPN が未接続のときは何もしません。'],
});

/* ---- 配置表单（schema.js）补全文案（round-4）--------------------------------
   round-3 把表单扩到 113 键 / 22 组，但新增的 4 个组标题、37 个 label、
   38 条 hint、3 个枚举选项标签没有登记，en/ja 下会直接显示中文。
   这里按 schema 分组顺序补全；改 schema 文案时同步改这里，
   webui/tools/check-i18n.mjs 会校验覆盖、空译文、同文与 tf() 实测结果。

   注意 DICT 是子串替换表（长键优先；tf() 只替换一遍，译文不再被二次匹配）：
   - 整句 hint 已登记，其中包含的短 label 不会把它切碎；
   - 不要加单字键：SB_REQUIRE_VPN 的 on/off（是/否）当前 UI 不渲染（布尔项是开关），
     单字键会误伤其它句子，故意不收录。 */
Object.assign(DICT, {
  /* ap —— 热点参数 */
  'SSID': ['SSID', 'SSID'],
  '2.4G': ['2.4G', '2.4G'], '5G': ['5G', '5G'], '6G': ['6G', '6G'],

  /* vpn —— 热点走 VPN */
  '国内域名 DNS': ['DNS for China domains', '中国ドメイン用 DNS'],
  '国内域名在 5353 代理里使用的 DNS（默认走蜂窝直连）。':
    ['DNS used by the 5353 proxy for China domains (cellular direct by default).',
     '5353 プロキシが中国ドメインに使う DNS（既定はセルラー直結）。'],
  '备用 DNS': ['Secondary DNS', '予備 DNS'],
  'DHCP 下发的备用 DNS，空格分隔可多个；模块 DNS 不可用时客户端仍可解析国内站点。':
    ['Secondary DNS handed out via DHCP, space-separated, multiple allowed; clients can still resolve China sites when the module DNS is unavailable.',
     'DHCP で配布する予備 DNS（空白区切りで複数可）。モジュール DNS が使えないときもクライアントは中国のサイトを解決できます。'],
  'TCP MSS（历史键）': ['TCP MSS (legacy key)', 'TCP MSS（旧キー）'],
  '历史键，仅保留配置兼容；netctl 的 sb0 MSS 固定 1300，此项不再生效。':
    ['Legacy key kept only for config compatibility; netctl fixes the sb0 MSS at 1300, so this setting no longer takes effect.',
     '旧キー。設定互換のためだけに残しており、netctl の sb0 MSS は 1300 固定なので、この設定はもう効力を持ちません。'],

  /* vip —— VIP 固定入口 */
  'VIP 挂载接口': ['VIP attach interface', 'VIP 割当インターフェース'],
  '可选：手动指定 VIP 挂载接口；留空 = 自动（AP 优先，其次 USB）。':
    ['Optional: manually choose the VIP attach interface; empty = auto (AP first, then USB).',
     '任意：VIP 割当インターフェースを手動指定。空＝自動（AP 優先、次に USB）。'],
  '连续丢失几次后撤 VIP': ['Withdraw VIP after N misses', 'VIP を外すまでの連続未検出回数'],
  '连续查不到目标这么多次才撤 VIP（必须 ≥1）；单次缺失只保持现状，设 1 容易反复拆建。':
    ['Withdraw the VIP only after this many consecutive misses (must be ≥1); a single miss keeps the current state — setting 1 causes frequent rebuilds.',
     'この回数連続で対象が見つからないときだけ VIP を外します（1 以上必須）。1 回の欠落では現状を維持。1 にすると付け外しが頻発します。'],

  /* tunshare —— 热点中转（sing-box） */
  '连续失败几次判定假死；默认 2（慢速隧道/高延迟下避免单次超时误判）。调大更保守，但恢复更慢。':
    ['Consecutive failures before marking the VPN stale; default 2 (avoids a single timeout on slow or high-latency tunnels). Larger is more conservative but slower to recover.',
     '何回連続で失敗したら仮死と判定するか。既定 2（低速トンネルや高遅延での単発タイムアウト誤判定を避ける）。大きくすると保守的になりますが復旧は遅くなります。'],
  '自定义域名库文件': ['Custom domain list file', 'カスタムドメインリストファイル'],
  '可选：自定义域名库文件路径（一行一个后缀）；留空 = conf/cn-domains.txt。':
    ['Optional: custom domain list file path (one suffix per line); empty = conf/cn-domains.txt.',
     '任意：カスタムドメインリストファイルのパス（1 行 1 接尾辞）。空＝conf/cn-domains.txt。'],
  '直连蜂窝网卡': ['Direct cellular interface', '直結用セルラーインターフェース'],
  '可选：直连用蜂窝网卡；留空 = 自动探测（rmnet*/ccmni* 且有默认路由）。':
    ['Optional: cellular interface for direct egress; empty = auto-detect (rmnet*/ccmni* with a default route).',
     '任意：直結用のセルラーインターフェース。空＝自動検出（rmnet*/ccmni* かつ既定ルートあり）。'],

  /* traffic —— 流量统计 */
  '5353 代理监听端口': ['5353 proxy listen port', '5353 プロキシ待受ポート'],
  '5353 代理 dnsmasq 监听端口（一般不改）。':
    ['Listen port of the 5353 proxy dnsmasq (rarely changed).',
     '5353 プロキシ dnsmasq の待受ポート（通常は変更不要）。'],
  'Clash API 地址': ['Clash API address', 'Clash API アドレス'],
  'sing-box Clash API 地址（host:port），SNI 嗅探用。':
    ['sing-box Clash API address (host:port), used for SNI sniffing.',
     'sing-box の Clash API アドレス（host:port）。SNI スニッフィング用。'],

  /* stable —— DNS 探针 / 稳定性 */
  'DNS 探针 / 稳定性': ['DNS probe / stability', 'DNS プローブ / 安定性'],
  'VPN 断开后延迟放行': ['Fail-open delay after VPN loss', 'VPN 切断後の fail-open 遅延'],
  'VPN 断开后延迟多久 fail-open（默认 10 秒）；期间保留 20450 等隧道重连，DNS 则先切 5354 兜底。':
    ['How long to wait before fail-open after the VPN drops (default 10 s); 20450 is kept while the tunnel reconnects, while DNS switches to the 5354 fallback first.',
     'VPN 切断後、fail-open まで待つ秒数（既定 10 秒）。その間 20450 を残してトンネルの再接続を待ち、DNS は先に 5354 フォールバックへ切り替えます。'],
  'DNS 探针间隔': ['DNS probe interval', 'DNS プローブ間隔'],
  'DNS 主动探针间隔；1.79 默认 1 秒，配合 1 秒主循环让冻结恢复 ≤5 秒。':
    ['Active DNS probe interval; defaults to 1 s in 1.79, paired with the 1 s main loop so recovery from a freeze is ≤5 s.',
     'DNS アクティブプローブ間隔。1.79 では既定 1 秒で、1 秒のメインループと組み合わせてフリーズからの復旧を 5 秒以内にします。'],
  '探针查询域名': ['Probe query domain', 'プローブ問い合わせドメイン'],
  'DNS 探针查询的域名。': ['Domain queried by the DNS probe.', 'DNS プローブが問い合わせるドメイン。'],
  '探针期望 A 记录': ['Expected probe A records', 'プローブの期待 A レコード'],
  '探针期望的 A 记录（空格分隔）；返回不在此列算失败。':
    ['Expected A records of the probe (space-separated); a reply outside this list counts as a failure.',
     'プローブが期待する A レコード（空白区切り）。この一覧にない応答は失敗とみなします。'],
  '重启 5353 的失败次数': ['Failures before restarting 5353', '5353 再起動までの失敗回数'],
  '连续失败几次请 netmon 重启 5353（默认 2；每次失败先 0.3s 复检；T 冻结仍立即）。':
    ['Consecutive failures before asking netmon to restart 5353 (default 2; each failure is rechecked after 0.3s; T-state freeze still restarts immediately).',
     '何回連続で失敗したら netmon に 5353 の再起動を依頼するか（既定 2。各失敗は 0.3 秒後に再確認。T 状態の凍結は引き続き即再起動）。'],
  '置 DNS 降级诊断的失败次数': ['Failures before DNS degradation diagnostics', 'DNS 劣化診断を立てる失敗回数'],
  '连续失败几次置 dns_hint / dns_failover 诊断位（不再切顶层 DNAT）。':
    ['Consecutive failures before setting the dns_hint / dns_failover diagnostic bits (top-level DNAT is no longer switched).',
     '何回連続で失敗したら dns_hint / dns_failover の診断ビットを立てるか（トップレベルの DNAT はもう切り替えません）。'],
  '重启 5353 冷却': ['5353 restart cooldown', '5353 再起動クールダウン'],
  '两次重启 5353 之间的最短间隔。':
    ['Minimum interval between two 5353 restarts.', '5353 を 2 回再起動する間の最短間隔。'],
  '客户端路径探针间隔': ['Client path probe interval', 'クライアント経路プローブ間隔'],
  '检查客户端出口是否真的落在中转路径上的间隔。':
    ['Interval for checking whether client egress really lands on the relay path.',
     'クライアントの出口が本当に中継経路に乗っているか確認する間隔。'],
  'VIP 探针间隔': ['VIP probe interval', 'VIP プローブ間隔'],
  '检查 VIP 目标是否可达的间隔。':
    ['Interval for checking whether the VIP target is reachable.', 'VIP の対象に到達できるか確認する間隔。'],
  'netctl 对账间隔': ['netctl reconcile interval', 'netctl 照合間隔'],
  'netctl 防漂移对账间隔；规则与期望不一致时重放。':
    ['netctl anti-drift reconcile interval; rules are replayed when they differ from the desired state.',
     'netctl のドリフト防止照合間隔。ルールが期待状態と一致しないときに再適用します。'],

  /* cpu —— CPU 看门狗 */
  'CPU 看门狗': ['CPU watchdog', 'CPU ウォッチドッグ'],
  '启用 CPU 看门狗': ['Enable CPU watchdog', 'CPU ウォッチドッグを有効化'],
  '单核持续高占用时，按进程类别重启模块进程 / dnsmasq；系统关键进程只记日志。':
    ['When a single core stays busy, restart module processes / dnsmasq by process class; system-critical processes are only logged.',
     '単一コアが高い使用率を継続したとき、プロセス種別に応じてモジュールのプロセス / dnsmasq を再起動します。システムの重要プロセスはログのみ。'],
  '高水位': ['High-water mark', '高水位しきい値'],
  '单核 CPU 占比连续超过此值才算高负载。':
    ['Counts as high load only when single-core CPU usage stays above this value.',
     '単一コアの CPU 使用率がこの値を連続で超えたときだけ高負荷とみなします。'],
  '低水位（回差）': ['Low-water mark (hysteresis)', '低水位（ヒステリシス）'],
  '回落到此值以下才判定恢复，避免阈值附近抖动。':
    ['Recovery is declared only after usage falls below this value, avoiding flapping around the threshold.',
     'この値を下回って初めて復旧と判定し、しきい値付近の揺れを防ぎます。'],
  '采样间隔': ['Sample interval', 'サンプリング間隔'],
  '每隔多久采样一次各进程 CPU；可填小数。':
    ['How often each process’s CPU is sampled; decimals allowed.', '各プロセスの CPU をサンプリングする間隔。小数可。'],
  '连续超阈值次数': ['Consecutive over-threshold samples', '連続しきい値超過回数'],
  '连续多少次采样都超过高水位才触发处置（默认 5×2s=10s）。':
    ['Consecutive samples above the high-water mark before acting (default 5 × 2 s = 10 s).',
     '高水位しきい値を何回連続で超えたら対処するか（既定 5 × 2 秒＝10 秒）。'],
  '启动宽限': ['Startup grace', '起動猶予'],
  '进程启动后多少秒内不参与判定，避免启动期误判。':
    ['Seconds after a process starts during which it is not evaluated, avoiding startup false positives.',
     'プロセス起動後この秒数は判定の対象外とし、起動時の誤判定を防ぎます。'],
  '动作冷却': ['Action cooldown', 'アクションクールダウン'],
  '同一进程类别两次处置之间的最短间隔。':
    ['Minimum interval between two actions on the same process class.',
     '同じプロセス種別に対する 2 回の対処の最短間隔。'],

  /* clients —— 客户端访问控制 */
  '客户端白名单': ['Client allow-list', 'クライアント許可リスト'],
  '开启后只放行 clients.allow 里的 MAC；设备页也有快捷开关。':
    ['When on, only MACs in clients.allow are allowed; the Devices tab has a quick switch too.',
     'オンにすると clients.allow にある MAC だけを許可します。デバイスページにもクイック切替があります。'],
  '白名单模式下，未授权设备访问网页会重定向到受限提示页；关闭 = 未授权设备完全断网。':
    ['In allow-list mode, unauthorised devices opening a web page are redirected to the notice page; off = unauthorised devices lose all network access.',
     '許可リストモードでは、未許可の端末が Web ページを開くと制限ページへリダイレクトされます。オフ＝未許可の端末は完全に通信不可。'],
  '客户端数上限': ['Client limit', 'クライアント数上限'],
  '只放行前 N 台在线客户端；0 = 不限。':
    ['Allow only the first N online clients; 0 = no limit.', 'オンラインのクライアントを先頭から N 台だけ許可。0＝制限なし。'],
  '受限提示页监听端口': ['Notice page listen port', '制限ページ待受ポート'],
  '受限提示页监听端口（1-65535），一般不改。':
    ['Listen port of the notice page (1–65535), rarely changed.', '制限ページの待受ポート（1〜65535）。通常は変更不要。'],

  /* portfwd —— 端口转发 */
  '启用端口转发': ['Enable port forwarding', 'ポート転送を有効化'],
  '启用端口转发；规则在高级页下方的「端口转发」卡片里维护。缺键按关闭处理，config.conf.example 默认开启。':
    ['Enable port forwarding; rules are managed in the Port forwarding card lower on the Advanced tab. A missing key counts as off; config.conf.example enables it by default.',
     'ポート転送を有効化。ルールは詳細タブ下部の「ポート転送」カードで管理します。キーが無い場合はオフ扱い、config.conf.example では既定で有効です。'],

  /* conn —— 连接记录（CONN） */
  '连接记录（CONN）': ['Connection log (CONN)', '接続記録（CONN）'],
  '采集最近连接': ['Collect recent connections', '最近の接続を収集'],
  '通过 Clash API 采集最近连接（只在中转运行时拉取）；关闭后连接页没有数据。':
    ['Collect recent connections via the Clash API (only fetched while the relay runs); turning it off leaves the Connections page without data.',
     'Clash API 経由で最近の接続を収集します（中継の稼働中のみ取得）。オフにすると接続ページにデータが表示されません。'],
  '采集间隔': ['Collection interval', '収集間隔'],
  '每隔多久拉一次连接记录。': ['How often connection records are fetched.', '接続記録を取得する間隔。'],
  '保留连接条数': ['Connections to keep', '保持する接続数'],
  '只保留最近 N 条连接，超出丢弃最旧的。':
    ['Keep only the latest N connections; older ones are dropped.',
     '最新の N 件の接続だけを保持し、超えた分は古いものから破棄します。'],

  /* stats —— 使用统计 */
  '启用使用统计': ['Enable usage stats', '使用統計を有効化'],
  '启用使用统计。缺键按关闭处理，config.conf.example 默认开启。':
    ['Enable usage stats. A missing key counts as off; config.conf.example enables it by default.',
     '使用統計を有効化。キーが無い場合はオフ扱い、config.conf.example では既定で有効です。'],

  /* log —— 日志轮转 */
  '日志轮转': ['Log rotation', 'ログローテーション'],
  '日志轮转大小': ['Log rotation size', 'ログローテーションサイズ'],
  '主日志超过此大小就轮转（脚本下限 64）。':
    ['Rotate the main log when it exceeds this size (script minimum 64).',
     'メインログがこのサイズを超えたらローテーション（スクリプト下限 64）。'],
  '轮转保留行数': ['Lines kept after rotation', 'ローテーション後に保持する行数'],
  '轮转后保留末尾多少行（脚本下限 50）。':
    ['How many trailing lines to keep after rotation (script minimum 50).',
     'ローテーション後に末尾何行を保持するか（スクリプト下限 50）。'],
/* 2.08：强制模式时长弹窗 / 定时开启 / 倒计时 / 端口转发嵌入提示 */
  '开启时询问关闭时长': ['Ask for auto-off time', '自動終了時間を確認'],
  '开启后，在状态页打开强制模式会先弹出时间选择：直到手动关闭 / 1 小时 / 3 小时 / 自定义小时数；可勾选“不再询问”永久关闭本设置。关闭 = 保持当前行为（直接无限期开启）。':
    ['When enabled, turning on force mode from the Status page first asks for an auto-off time: until manually turned off / 1 hour / 3 hours / custom hours. Tick “Don’t ask again” in the dialog to permanently disable this setting. Off = current behaviour (turn on indefinitely).',
     '有効にすると、状態ページで強制モードをオンにする際に自動終了時間を確認します：手動でオフにするまで／1 時間／3 時間／カスタム時間。ダイアログで「今後確認しない」を選ぶと、この設定を恒久的にオフにします。オフ = 従来の動作（無期限でオン）。'],
  '按时间段自动开启': ['Auto-enable by schedule', '時間帯で自動的に有効化'],
  '开启后，在下面的时间段内自动进入强制模式（手机本地时间）；离开时段会自动退出由计划开启的强制模式，手动开启的不受影响。默认关闭；保存后需重启守护生效。':
    ['When enabled, force mode turns on automatically during the ranges below (phone local time). Leaving a range turns off a force mode started by the schedule; manually started force mode is untouched. Off by default; restart the daemon after saving.',
     '有効にすると、下の時間帯（端末のローカル時刻）に強制モードを自動でオンにします。時間帯を外れると、スケジュールで開始した強制モードだけをオフにします。手動で開始したものはそのままです。既定はオフ。保存後はデーモンを再起動してください。'],
  '自动开启时段': ['Schedule ranges', '自動有効化の時間帯'],
  '格式 HH:MM-HH:MM，多个时段用逗号分隔，例如 07:00-09:00,22:00-23:30；支持跨午夜（22:00-02:00）。留空 = 不自动开启。':
    ['Format HH:MM-HH:MM, separate multiple ranges with commas, e.g. 07:00-09:00,22:00-23:30; overnight ranges like 22:00-02:00 are supported. Empty = never auto-enable.',
     '形式 HH:MM-HH:MM、複数はカンマ区切り（例：07:00-09:00,22:00-23:30）。日またぎ（22:00-02:00）も可。空欄 = 自動有効化しない。'],
  '启用端口转发；开启后在本组下方维护转发规则，关闭时不显示规则编辑区。缺键按关闭处理，config.conf.example 默认开启。':
    ['Enable port forwarding; when on, maintain rules below in this group. The rule editor is hidden while off. A missing key means off; config.conf.example enables it by default.',
     'ポート転送を有効化；オンの場合、このグループの下で転送ルールを編集します。オフのときはルール編集を表示しません。キーがない場合はオフ扱い（config.conf.example は既定でオン）。'],
  '开启按时段自动运行时至少填写一个时段': ['Enter at least one time range to enable scheduled force mode', '時間帯自動有効化には時間帯を 1 つ以上入力してください'],
  '自动开启时段格式不正确': ['Invalid schedule format', '時間帯の形式が正しくありません'],
  '开启强制模式': ['Turn on force mode', '強制モードを有効化'],
  '选择自动关闭时间': ['Choose auto-off time', '自動終了時間を選択'],
  '直到手动关闭': ['Until manually turned off', '手動でオフにするまで'],
  '1 小时后自动关闭': ['Auto-off after 1 hour', '1 時間後に自動オフ'],
  '3 小时后自动关闭': ['Auto-off after 3 hours', '3 時間後に自動オフ'],
  '自定义小时数': ['Custom hours', 'カスタム時間'],
  '请输入大于 0 的小时数（最多 8760）': ['Enter a number of hours greater than 0 (max 8760)', '0 より大きい時間を入力してください（最大 8760）'],
  '以后不再询问（始终直到手动关闭）': ['Don’t ask again (always until manually turned off)', '今後確認しない（常に手動でオフにするまで）'],
  '自动关闭倒计时': ['Auto-off countdown', '自動終了までの残り時間'],
  '保存设置失败': ['Failed to save setting', '設定の保存に失敗しました'],
});

/* 词表本身也导出给 webui/tools/check-i18n.mjs 做覆盖检查（只读，运行时不受影响）。 */
export { DICT };

const RULES = [
  [/^每 (\d+) 秒一轮$/, 'every {1}s', '{1} 秒ごと'],
  [/^(\d+) 台$/, '{1} client(s)', '{1} 台'],
  [/^(\d+) 米 \/ 半径 (\d+) 米$/, '{1} m / radius {2} m', '{1} m / 半径 {2} m'],
  [/^(\d+) 米$/, '{1} m', '{1} m'],
  [/^(\d+) 行$/, '{1} lines', '{1} 行'],
  [/^(\d+) 条规则$/, '{1} rules', '{1} ルール'],
  [/^(.+) · (\d+) 条规则$/, '{1} · {2} rules', '{1} · {2} ルール'],
  [/^已修改 (\d+) 项$/, '{1} changed', '{1} 件変更'],
  [/^（备份 (.*)）$/, '(backup {1})', '（バックアップ {1}）'],
  [/^(\d+) 秒前$/, '{1}s ago', '{1} 秒前'],
  [/^(\d+) 分钟前$/, '{1}m ago', '{1} 分前'],
  [/^(\d+) 小时前$/, '{1}h ago', '{1} 時間前'],
  [/^(\d+) 天前$/, '{1}d ago', '{1} 日前'],
  [/^每 (\d+) 秒$/, 'every {1}s', '{1} 秒ごと'],
  [/^(\d+) 秒$/, '{1}s', '{1} 秒'],
  [/^电池 (.+)$/, 'Battery {1}', 'バッテリー {1}'],
  [/^允许上网 · 信号 (.+) dBm · 空闲 (.*)$/, 'Allowed · {1} dBm · idle {2}', '許可 · {1} dBm · アイドル {2}'],
  [/^已封禁 · 信号 (.+) dBm · 空闲 (.*)$/, 'Blocked · {1} dBm · idle {2}', 'ブロック · {1} dBm · アイドル {2}'],
  [/^未授权 · 信号 (.+) dBm · 空闲 (.*)$/, 'Not allowed · {1} dBm · idle {2}', '未許可 · {1} dBm · アイドル {2}'],
  [/^自动解封剩余 (.+)$/, '{1} until auto-unblock', '自動解除まで {1}'],
  [/^第 (\d+) 条$/, 'rule {1}', '第 {1} 条'],
  [/^(\d+) 条$/, '{1} rules', '{1} 件'],
  [/^(\d+) 个$/, '{1}', '{1} 個'],
  [/^最近 (\d+) 天$/, 'last {1} days', '直近 {1} 日'],
  [/^(.+) · (\d+) 次 · 峰值 (\d+) 台$/, '{1} · {2} sessions · peak {3}', '{1} · {2} 回 · ピーク {3}'],
  [/^([\d.]+) mAh · 最高 ([\d.]+)℃$/, '{1} mAh · max {2}℃', '{1} mAh · 最高 {2}℃'],

  /* ---- 前端自己拼的整句（日志里没有结论行时用于兜底）---- */
  [/^当前 (.+) · (.+)%$/, 'Now {1} · {2}%', '現在 {1} · {2}%'],
  [/^阈值 电池 (.+)℃ \/ 机身 (.+)℃ \/ 芯片 (.+)℃$/,
   'Limits battery {1}℃ / skin {2}℃ / SoC {3}℃',
   '上限 バッテリー {1}℃ / 筐体 {2}℃ / SoC {3}℃'],
  [/^缓存坐标 · (.+) · (.+), (.+)$/, 'Cached fix · {1} · {2}, {3}', 'キャッシュ座標 · {1} · {2}, {3}'],
  [/^信号 (.+) dBm · 空闲 (.*)$/, 'Signal {1} dBm · idle {2}', '信号 {1} dBm · アイドル {2}'],
  [/^检测到 (.+)$/, 'Detected {1}', '検出：{1}'],
  [/^格式不对：需要整数$/, 'Invalid: integer expected', '形式不正：整数が必要'],
  [/^格式不对：需要数字$/, 'Invalid: number expected', '形式不正：数値が必要'],
  [/^格式不对：取值非法$/, 'Invalid value', '形式不正：不正な値'],
  [/^缓存坐标 · (.+)$/, 'Cached fix · {1}', 'キャッシュ座標 · {1}'],
  [/^最近 (\d+) 行$/, 'Last {1} lines', '直近 {1} 行'],
  [/^下行 (.+) · 上行 (.+)$/, 'Down {1} · Up {2}', '下り {1} · 上り {2}'],
  [/^展开全部（(\d+)）$/, 'Show all ({1})', 'すべて表示（{1}）'],
  [/^还差 (\d+) 次$/, '{1} more', 'あと {1} 回'],
  [/^(.+) · (\d+) 次$/, '{1} · {2} runs', '{1} · {2} 回'],
  [/^shell (\d+) 行 · 前端 (\d+) KB$/, 'shell {1} lines · UI {2} KB', 'shell {1} 行 · UI {2} KB'],
  [/^允许上网 · 信号 (.+) dBm$/, 'Allowed · {1} dBm', '許可 · {1} dBm'],
  [/^已封禁 · 信号 (.+) dBm$/, 'Blocked · {1} dBm', 'ブロック · {1} dBm'],
  [/^未授权 · 信号 (.+) dBm$/, 'Not allowed · {1} dBm', '未許可 · {1} dBm'],

  /* 1.84：配置表单数值越界（整句动态拼；避免用短词「范围」进 DICT 误伤别句） */
  [/^范围 (-?\d+(?:\.\d+)?)–(-?\d+(?:\.\d+)?)$/, 'Range {1}–{2}', '範囲 {1}–{2}'],
  /* 1.84：日志归档多于 12 个时只显示最近的若干个 */
  [/^仅显示最近 (\d+) 个归档$/, 'Showing the latest {1} archives', '最新 {1} 件のみ表示'],

];

const LOG_RULES = [
  [/^✓ on charger \((.+)\), battery (.+)% > (.+)% \((.+)W\)$/,
   '✓ 已接电({1})，电量 {2}% > {3}%（{4}W）', '✓ 充電中（{1}）{2}% > {3}%（{4}W）'],
  [/^✓ fully charged \(status=5\), battery (.+)%$/,
   '✓ 已充满 (status=5)，电量 {1}%', '✓ 満充電（status=5）{1}%'],
  [/^✗ battery too low: charging but (.+)% <= (.+)%$/,
   '✗ 电量不足：充电中但 {1}% <= {2}%', '✗ 残量不足：充電中だが {1}% <= {2}%'],
  [/^✗ no charger connected \(status=(.+)\)$/,
   '✗ 未接充电器 (status={1})', '✗ 充電器なし（status={1}）'],
  [/^✗ not charging \(status=(.+)\)$/,
   '✗ 未充电 (status={1})', '✗ 充電していない（status={1}）'],
  [/^✓ temps: battery (.+)℃ \/ skin (.+)℃ \/ die avg (.+)℃ \(peak (.+)℃\)$/,
   '✓ 温度 电池 {1}℃ / 机身 {2}℃ / 芯片 均{3}℃（瞬{4}℃）',
   '✓ 温度 バッテリー {1}℃ / 筐体 {2}℃ / SoC 平均 {3}℃（瞬間 {4}℃）'],
  [/^✗ battery temp (.+)℃ > (.+)℃$/,
   '✗ 电池温度 {1}℃ > {2}℃', '✗ バッテリー温度 {1}℃ > {2}℃'],
  [/^✗ skin temp (.+)℃ > (.+)℃$/,
   '✗ 机身温度 {1}℃ > {2}℃', '✗ 筐体温度 {1}℃ > {2}℃'],
  [/^✗ die temp avg (.+)℃ \(peak (.+)℃\) > (.+)℃$/,
   '✗ 芯片温度均 {1}℃（瞬 {2}℃）> {3}℃', '✗ SoC 温度平均 {1}℃（瞬間 {2}℃）> {3}℃'],
  [/^✗ die temp spike (.+)℃ > hard limit (.+)℃$/,
   '✗ 芯片温度骤升 {1}℃ > 硬上限 {2}℃', '✗ SoC 温度急上昇 {1}℃ > 上限 {2}℃'],
  [/^✓ location\((.+)\) (.+) within (.+)m$/,
   '✓ 位置({1}) {2} 在 {3}m 内', '✓ 位置（{1}）{2} は {3}m 以内'],
  [/^✗ location\((.+)\) (.+) outside (.+)m geofence$/,
   '✗ 位置({1}) {2} 超出 {3}m 围栏', '✗ 位置（{1}）{2} は {3}m の外'],
  [/^✗ location unavailable: (.*)$/, '✗ 位置不可用: {1}', '✗ 測位不可：{1}'],
  [/^· force mode \(ignoring charge\/temperature\/location conditions\)$/,
   '· 强制模式（忽略充电/温度/位置条件）', '· 強制モード（条件を無視）'],
  [/^· conditions met, hotspot kept \(opened by this script\)$/,
   '· 条件满足，热点保持（本脚本开启）', '· 条件を満たし継続（モジュールが起動）'],
  [/^· conditions met, hotspot was opened manually, leaving it alone$/,
   '· 条件满足，热点是手动开的，不干预', '· 条件を満たすが手動起動のため放置'],
  [/^· hotspot state: opened by this script$/,
   '· 热点状态：本脚本开启', '· モジュールがホットスポットを起動'],
  [/^· hotspot state: off$/, '· 热点状态：已关闭', '· ホットスポット停止中'],
  [/^✓ geofence disabled \(GEO_RADIUS_M=(.*)\), location not required$/,
   '✓ 围栏已关闭（GEO_RADIUS_M={1}），不需要定位', '✓ ジオフェンス無効（GEO_RADIUS_M={1}）、測位不要'],
  [/^✓ on charger \((.+)\), battery (.+)% \(no level limit\) \((.+)\)$/,
   '✓ 已接电({1})，电量 {2}%（不设下限，{3}）', '✓ 充電中（{1}）{2}%（下限なし、{3}）'],
  [/^✗ charging but battery level unknown \(no level limit\)$/,
   '✗ 充电中但读不到电量（不设下限）', '✗ 充電中だが残量が読めない（下限なし）'],

  /* VIP 固定入口（tools/vipmap.sh）。这些行是英文源文（§7.19），中文/日文界面
     靠这里反向查表；加新日志时必须同步补一条，否则中文界面会冒出英文。 */
  [/^✓ vip: (.+)$/, '✓ 固定入口：{1}', '✓ 固定入口：{1}'],
  [/^· vip: target not resolvable, keeping the current mapping$/,
   '· 固定入口：暂时查不到目标，保持现有映射', '· 固定入口：目標を解決できないため現状維持'],
  [/^· vip: forwarding withdrawn \(target not resolvable\)$/,
   '· 固定入口：查不到目标，已撤销映射', '· 固定入口：目標を解決できず解除'],
  [/^· vip: forwarding withdrawn \(no shared interface\)$/,
   '· 固定入口：没有共享接口，已撤销', '· 固定入口：共有インターフェース無しで解除'],
  [/^· vip: forwarding withdrawn \(disabled\)$/,
   '· 固定入口：已关闭', '· 固定入口：無効化'],
  [/^· vip: no resolvable target \(PC offline\?\), nothing to map$/,
   '· 固定入口：查不到目标（电脑离线？），无可映射', '· 固定入口：目標なし（PC オフライン？）、マップ無し'],
  [/^· vip: MAC→VIP (.+)$/, '· 固定入口：MAC→VIP {1}', '· 固定入口：MAC→VIP {1}'],
  [/^· vip: forwarding stopped$/, '· 固定入口：转发已停止', '· 固定入口：転送を停止'],

  /* ---- tunshare.sh ---- */
  [/^! SPLIT_CN_LIST=1 but (.+) not found; using SPLIT_DIRECT only$/,
   '! SPLIT_CN_LIST=1 但找不到 {1}，只使用 SPLIT_DIRECT', '! SPLIT_CN_LIST=1 だが {1} が見つからず SPLIT_DIRECT のみ使用'],
  [/^companion app \((.+)\) uid = (.+)$/,
   'companion App（{1}）的 uid = {2}', 'companion アプリ（{1}）の uid = {2}'],
  [/^! companion app \((.+)\) uid not found; falling back to root$/,
   '! 找不到 companion App（{1}）的 uid，回落 root 运行', '! companion アプリ（{1}）の uid が見つからず root で実行'],
  [/^service\.sh start hook written$/, 'service.sh 启动钩子已写入', 'service.sh 起動フックを書き込み'],
  [/^sing-box binary restored$/, 'sing-box 二进制已恢复', 'sing-box バイナリを復元'],
  [/^script restored$/, '脚本已恢复', 'スクリプトを復元'],
  [/^direct domains: (.+) suffixes \((.+)\) → (.+)$/,
   '域名直连：{1} 个后缀（{2}） → {3}', 'ドメイン直結：{1} 個のサフィックス（{2}） → {3}'],
  [/^direct domains off \(SPLIT_DIRECT\/built-in list empty, or no cellular iface\)$/,
   '域名直连已关闭（SPLIT_DIRECT/内置库为空或找不到蜂窝网卡）', 'ドメイン直結を停止（SPLIT_DIRECT／内蔵リストが空、またはセルラー NIC 無し）'],
  [/^! (.+) direct suffixes configured but no cellular iface; direct domains off for now$/,
   '! 已配置 {1} 个直连后缀但找不到蜂窝网卡，暂不启用域名直连', '! 直結サフィックス {1} 個を設定したがセルラー NIC が無いため保留'],
  [/^! bin\/sbwrap missing; falling back to root$/, '! 缺 bin/sbwrap，回落 root 运行', '! bin/sbwrap が無く root で実行'],
  [/^! failed to stage for the run uid; falling back to root$/,
   '! 降权暂存失败，回落 root 运行', '! 実行 uid への配置に失敗し root で実行'],
  [/^sing-box started \(uid (.+), pid (.+)\)$/,
   'sing-box 已启动 (uid {1}, pid {2})', 'sing-box 起動 (uid {1}, pid {2})'],
  [/^sing-box failed to start \(uid (.+)\)$/,
   'sing-box 启动失败 (uid {1})', 'sing-box の起動に失敗 (uid {1})'],
  [/^ip rule (.+) installed \(iif (.+)\)$/, '已下发 ip rule {1} (iif {2})', 'ip rule {1} を設定 (iif {2})'],
  [/^ip rule (.+) removed$/, '已撤销 ip rule {1}', 'ip rule {1} を解除'],
  [/^⚠ VPN data plane unhealthy: DNS fallback (.+) via (.+) \(pref (.+)\)$/,
   '⚠ VPN 数据面异常：DNS 兜底 {1} via {2}（pref {3}）', '⚠ VPN データプレーン異常：DNS フォールバック {1} via {2}（pref {3}）'],
  [/^! VPN unhealthy but no usable cellular table; DNS fallback not enabled$/,
   '! VPN 异常但找不到可用蜂窝表，DNS 兜底未启用', '! VPN 異常だがセルラー表が無く DNS フォールバック未設定'],
  [/^VPN data plane recovered: fail-open marker cleared$/,
   'VPN 数据面恢复：fail-open 标记已撤销', 'VPN データプレーン回復：fail-open マーカー解除'],
  [/^tunshare started \(embedded mode, MODDIR=(.+)\)$/,
   'tunshare 启动（内嵌模式, MODDIR={1}）', 'tunshare 起動（組み込みモード, MODDIR={1}）'],
  [/^shared interfaces changed: (.+) → (.+)$/, '共享接口变更：{1} → {2}', '共有インターフェース変更：{1} → {2}'],
  [/^· split config changed; restarting sing-box$/, '· 分流配置变更，重启 sing-box', '· 分流設定の変更、sing-box を再起動'],
  [/^· run uid changed \((.+) → (.+)\); restarting sing-box$/,
   '· 运行 uid 变更（{1} → {2}），重启 sing-box', '· 実行 uid 変更（{1} → {2}）、sing-box を再起動'],
  [/^sharing active \((.+)\)$/, '共享已生效（{1}）', '共有を有効化（{1}）'],
  [/^⚠ sharing paused: (.+)$/, '⚠ 已暂停共享：{1}', '⚠ 共有を一時停止：{1}'],
  [/^\s*it resumes automatically once fixed$/, '  修好后自动恢复', '  修正後は自動で復帰'],
  [/^! start failed as uid (.+): that uid lacks INTERNET or cannot create a tun; falling back to root$/,
   '! 非 root 启动失败（uid {1}）：该 uid 没有 INTERNET 权限或无法建 tun，回退 root 运行',
   '! uid {1} で起動失敗：INTERNET 権限が無いか tun を作れず、root で再実行'],

  /* ---- vpnshare.sh ---- */
  [/^· tunshare took over forwarding; 20500 demoted to a direct fallback \((.+)\)$/,
   '· tunshare 接管转发；20500 已降级为直连兜底（{1}）', '· tunshare が転送を引き継ぎ、20500 は直結フォールバックへ（{1}）'],
  [/^⚠ clients are not in (.+) yet; keeping the current rules \(the tunnel is probably reconnecting\)$/,
   '⚠ 客户端还没回到 {1}；保持现有规则（隧道大概在重连）',
   '⚠ クライアントがまだ {1} に入っていません。現状のルールを維持（トンネル再接続中と思われます）'],
  [/^· clients are back in the tunnel$/, '· 客户端已回到隧道', '· クライアントがトンネルに戻りました'],

  /* ---- daemon.sh ---- */
  [/^\(log rotated: exceeded (.+) KB, kept the last (.+) lines\)$/,
   '（日志轮转：超过 {1} KB，保留最后 {2} 行）', '（ログローテーション：{1} KB 超、末尾 {2} 行を保持）'],
  [/^⚠ tunshare is not running; withdrew 20450\/2001\/20500 \(clients go direct\)$/,
   '⚠ tunshare 进程不在，已撤销 20450/2001/20500（客户端回直连）', '⚠ tunshare が不在、20450/2001/20500 を解除（クライアントは直結）'],
  [/^· tunshare daemon respawned$/, '· tunshare 守护已重新拉起', '· tunshare デーモンを再起動'],
  [/^· proxy keep-alive daemon started$/, '· 代理保活守护已启动', '· プロキシ常駐デーモン起動'],
  [/^· stabilityd parent supervisor started$/, '· stabilityd 父监督已启动', '· stabilityd 親監督を起動'],

  /* ---- tools/dhcpdns.sh ---- */
  [/^! ndc not found; cannot advertise DHCP DNS$/, '! ndc 不存在，无法下发 DHCP DNS', '! ndc が無く DHCP DNS を通知できない'],
  [/^! ndc tether dns set failed: (.+)$/, '! ndc tether dns set 失败：{1}', '! ndc tether dns set 失敗：{1}'],
  [/^tether DNS restored: (.+)$/, '已恢复 tether DNS：{1}', 'tether DNS を復元：{1}'],
  [/^failed to restore upstream; tether DNS cleared$/,
   '恢复 upstream 失败，已 clear tether DNS', 'upstream を戻せず tether DNS を消去'],
  [/^tether DNS cleared$/, '已清除 tether DNS', 'tether DNS を消去'],
  [/^! invalid DHCP DNS address: (.+)$/, '! DHCP DNS 地址非法：{1}', '! DHCP DNS アドレスが不正：{1}'],
  [/^DHCP DNS advertised: option6=(.+) \(iface (.+), upstream=(.+)\)$/,
   'DHCP DNS 下发：option6={1}（接口 {2}，upstream={3}）', 'DHCP DNS 通知：option6={1}（IF {2}, upstream={3}）'],

  /* ---- tools/netwatch.sh ---- */
  [/^all shared interfaces gone; withdrew (.+)\/(.+)$/,
   '共享接口全部消失，已撤 {1}/{2}', '共有 IF が全て消失、{1}/{2} を解除'],
  [/^started \(ip monitor link\)$/, '启动（ip monitor link）', '起動（ip monitor link）'],
  [/^interface (.+) gone; withdrew (.+) alone$/,
   '接口 {1} 消失，已单独撤 {2}', 'IF {1} が消失、{2} のみ解除'],

  /* ---- tools/proxy_keepalive.sh ---- */
  [/^enabled: (.+) \(allowlist \+ AppOps, auto-relaunch=(.+)\)$/,
   '已启用：{1}（白名单+AppOps，自动拉起={2}）', '有効化：{1}（許可リスト+AppOps、自動起動={2}）'],
  [/^stopped; system settings restored$/, '已停止并恢复系统设置', '停止しシステム設定を復元'],
  [/^daemon started \(initial pkg=(.+), restart=(.+)\)$/,
   '守护启动（初始 pkg={1}, restart={2}）', 'デーモン起動（初期 pkg={1}, restart={2}）'],
  [/^disabled in config; exiting$/, '配置已关闭，退出', '設定で無効のため終了'],
  [/^! invalid or missing package: (.+) \(set the package of an installed proxy app\)$/,
   '! 包名无效或未安装：{1}（需要手动填写已安装的代理应用包名）',
   '! パッケージ名が無効または未インストール：{1}（インストール済みの代理アプリ名を入力）'],
  [/^proxy process not running: (.+)$/, '代理进程不在：{1}', '代理プロセスが不在：{1}'],
  [/^trying to relaunch (.+) \(monkey\)$/, '尝试拉起 {1}（monkey）', '{1} の再起動を試行（monkey）'],
  [/^! cannot set oom_score_adj: pid=(.+)$/, '! 无法设置 oom_score_adj: pid={1}', '! oom_score_adj を設定できない: pid={1}'],

  /* ---- tools/stabilityd-guard.sh / stabilityd-super.sh ---- */
  [/^stopped$/, '已停止', '停止'],
  [/^parent supervisor started$/, '父监督已启动', '親監督を起動'],
  [/^stabilityd-super missing; respawned$/, 'stabilityd-super 不在，已重新拉起', 'stabilityd-super が不在、再起動'],
  [/^stabilityd missing; respawned$/, 'stabilityd 不在，已重新拉起', 'stabilityd が不在、再起動'],
  [/^· (stabilityd-super|stabilityd) is back \(respawn attempts: (.+)\)$/,
   '· {1} 已恢复（重启尝试 {2} 次后）', '· {1} が復帰（再起動試行 {2} 回）'],
  [/^· (stabilityd-super|stabilityd) still missing after (.+) attempts; respawn retried$/,
   '· {1} 仍不在（已重试 {2} 次，继续尝试）', '· {1} が不在のまま（{2} 回再試行、継続）'],

  /* ---- tools/stabilityd.sh ---- */
  [/^⚠ duplicate 5353 resolver: killed (.+), kept (.+)$/,
   '⚠ 清理重复 5353（kill {1}，保留 {2}）', '⚠ 5353 の重複を整理（{1} を kill、{2} を残す）'],
  [/^! dnsmasq not found; cannot start the DNS fallback instance$/,
   '! dnsmasq 不存在，DNS 备用实例无法启动', '! dnsmasq が無く DNS 予備インスタンスを起動できない'],
  [/^DNS fallback started: (.+) → (.+) \(pid (.+)\)$/,
   'DNS 备用实例启动：{1} → {2}（pid {3}）', 'DNS 予備を起動：{1} → {2}（pid {3}）'],
  [/^⚠ DNS fallback on 5354 is spinning \((.+) ticks\/3s\); restarting$/,
   '⚠ DNS 备用实例 5354 CPU 空转（{1} ticks/3s），重启', '⚠ DNS 予備 5354 が空転（{1} ticks/3s）、再起動'],
  [/^! no cellular default-route table; DNS fallback rule not installed$/,
   '! 找不到蜂窝默认路由表，DNS 兜底规则未下发', '! セルラーの既定ルート表が無く DNS フォールバック未設定'],
  [/^DNS fallback policy: (.+) via (.+) \(pref (.+)\)$/,
   'DNS 兜底策略：{1} via {2}（pref {3}）', 'DNS フォールバック方針：{1} via {2}（pref {3}）'],
  [/^⚠ fail-open: marker written; tunshare \(single writer\) withdraws 20450$/,
   '⚠ fail-open：已写标记，由 tunshare 单写者撤 20450', '⚠ fail-open：マーカーを書き、tunshare（単一書き手）が 20450 を解除'],
  [/^VPN\/DNS recovered: fail-open off$/, 'VPN/DNS 恢复：fail-open 关闭', 'VPN/DNS 回復：fail-open 解除'],
  [/^DNS proxy refreshed: (.+)$/, 'DNS 代理刷新：{1}', 'DNS 代理を更新：{1}'],
  [/^! proxy package empty or unusable; skipping stale-proxy relaunch$/,
   '! 代理包名为空或不可用，跳过假死重启', '! 代理パッケージが空か使用不可、再起動を省略'],
  [/^! proxy app not installed: (.+)$/, '! 代理应用未安装：{1}', '! 代理アプリが未インストール：{1}'],
  [/^VPN stale: relaunching proxy app (.+)$/, 'VPN 假死：重启代理应用 {1}', 'VPN 停止：代理アプリ {1} を再起動'],
  [/^tunshare missing; respawned$/, 'tunshare 不在，已重新拉起', 'tunshare が不在、再起動'],
  [/^stopped; DNS fallback and fail-open cleaned up$/,
   '已停止并清理 DNS 备用实例/fail-open', '停止し DNS 予備と fail-open を整理'],
  [/^started \(probe=(.+) fallback=(.+)\)$/, '启动（probe={1} fallback={2}）', '起動（probe={1} fallback={2}）'],

  /* ---- 历史英文日志补齐：由审计脚本按原文生成（正则自动转义），改文案时要同步这一块 ---- */
  [/^\s*⚠ voltage\/current fields unavailable \(ROM difference\); power display skipped, decisions unaffected$/,
   '⚠ 读不到电压/电流字段（ROM 差异），跳过功率显示，判定不受影响', '⚠ 電圧/電流が取得できません（ROM 差異）。電力表示のみ省略、判定は影響なし'],
  [/^\s*TetheringManager failed, falling back to cmd wifi start-softap \(clients may have no internet\)$/,
   '  TetheringManager 失败，回退 cmd wifi start-softap（客户端可能没有网络）', '  TetheringManager 失敗。cmd wifi start-softap にフォールバック（クライアントは通信できない場合あり）'],
  [/^\s*⚠ this root solution lacks su <uid> -c: location and TetheringManager control unavailable$/,
   '⚠ 当前 root 方案不支持 su <uid> -c：定位与 TetheringManager 控热点不可用', '⚠ この root 環境では su <uid> -c が使えません：測位と TetheringManager によるホットスポット制御は不可'],
  [/^\s*⚠ cannot enable nf_conntrack_acct \(permission\/SELinux\), domain ranking will lack bytes$/,
   '⚠ 无法启用 nf_conntrack_acct（权限/SELinux），域名排行将没有字节数', '⚠ nf_conntrack_acct を有効化できません（権限/SELinux）。ドメイン別集計にバイト数が付きません'],
  [/^\s*no client for (.+) min, turning hotspot off \(resumes after the charger is removed\)$/,
   '连续 {1} 分钟没有客户端，关闭热点（拔掉充电器后解除）', '{1} 分間クライアントが無いため停止（充電器を外すと解除）'],
  [/^\s*· status=(.+) \(paused\/bypass\) but a charger is present, treating as plugged in$/,
   '· status={1}（暂停/旁路）但检测到充电器，按已接电处理', '· status={1}（停止/バイパス）だが充電器を検出、接続中として扱う'],
  [/^\s*· VPN down for (.+)s, withdrawing sharing \(clients fall back to cellular\)$/,
   '· VPN 已断开 {1}s，撤销共享（客户端回退到蜂窝）', '· VPN 断が {1}s 継続、共有を解除（クライアントはモバイル回線へ）'],
  [/^\s*· sharing disabled manually \(temporary; undo with restart or vpn on\)$/,
   '· 已手动关闭共享（临时；重启或 vpn on 可解除）', '· 共有を手動で停止（一時的、再起動か vpn on で解除）'],
  [/^\s*· ✈ snapshot before airplane mode: hotspot=(.+?) force=(.+?) wifi=(.+?) bt=(.+?) data=(.+)$/,
   '· ✈ 进入飞行模式前的快照：热点={1} 强制={2} Wi-Fi={3} 蓝牙={4} 数据={5}', '· ✈ 機内モード前のスナップショット：ホットスポット={1} 強制={2} Wi-Fi={3} BT={4} データ={5}'],
  [/^\s*· ✈ left airplane mode, restoring: hotspot=(.+?) force=(.+?) wifi=(.+?) bt=(.+?) data=(.+)$/,
   '· ✈ 已退出飞行模式，正在恢复：热点={1} 强制={2} Wi-Fi={3} 蓝牙={4} 数据={5}', '· ✈ 機内モード解除、復元中：ホットスポット={1} 強制={2} Wi-Fi={3} BT={4} データ={5}'],
  [/^\s*✗ hotspot did not turn off \(marker kept, retrying next round\)$/,
   '✗ 热点没有关掉（保留标记，下一轮重试）', '✗ ホットスポットが停止しない（マーカーを保持し次回再試行）'],
  [/^\s*nf_conntrack_acct enabled \(per-flow bytes for domain ranking\)$/,
   '已启用 nf_conntrack_acct（域名排行需要每流字节数）', 'nf_conntrack_acct を有効化（ドメイン別集計にフロー毎のバイト数が必要）'],
  [/^\s*✗ alias (.+) skipped: another interface already uses that subnet$/,
   '✗ 别名 {1} 已跳过：另一个接口已占用同一网段', '✗ 別名 {1} をスキップ：別インターフェースが同じサブネットを使用中'],
  [/^\s*· channel forcing cancelled, hotspot back to ACS auto-select$/,
   '· 已取消信道强制，热点恢复 ACS 自动选择', '· チャネル固定を解除、ACS 自動選択に戻す'],
  [/^\s*· skipping TetheringManager \(root solution lacks su <uid>\)$/,
   '  · 跳过 TetheringManager（root 方案不支持 su <uid>）', '  · TetheringManager をスキップ（root 環境が su <uid> 非対応）'],
  [/^\s*dns proxy failed to restart \(upstream (.+)\), no rules installed$/,
   'DNS 代理重启失败（上游 {1}），未安装任何规则', 'DNS プロキシの再起動に失敗（上流 {1}）、ルールは未設定'],
  [/^\s*· SoftAP idle timeout disabled \(soft_ap_timeout_enabled=0\)$/,
   '· SoftAP 空闲超时已关闭（soft_ap_timeout_enabled=0）', '· SoftAP のアイドルタイムアウトを無効化（soft_ap_timeout_enabled=0）'],
  [/^\s*→ airplane mode: disabling hotspot \(force mode overridden\)$/,
   '→ 飞行模式：关闭热点（强制模式让位）', '→ 機内モード：ホットスポットを停止（強制モードより優先）'],
  [/^\s*dns proxy failed to start \(upstream (.+)\), no rules installed$/,
   'DNS 代理启动失败（上游 {1}），未安装任何规则', 'DNS プロキシの起動に失敗（上流 {1}）、ルールは未設定'],
  [/^\s*· Wi-Fi radio is off \(airplane mode\?\), enabling it first$/,
   '· Wi-Fi 射频处于关闭状态（飞行模式？），先打开', '· Wi-Fi 無線がオフ（機内モード？）、先に有効化'],
  [/^\s*⚠ force mode: framework AP (.+) present, subnet 10\.42\.0\.1\/24$/,
   '⚠ 强制模式：框架 AP {1} 存在，网段 10.42.0.1/24', '⚠ 強制モード：フレームワーク AP {1} あり、サブネット 10.42.0.1/24'],
  [/^\s*· no sharing interface \(hotspot\/USB off\), clearing rules$/,
   '· 没有共享接口（热点/USB 都关着），清除规则', '· 共有インターフェースが無い（ホットスポット/USB ともオフ）、ルールを消去'],
  [/^\s*⚠ no new fix for (.+)s, falling back to last known position$/,
   '⚠ {1}s 内没有新定位，回退到最后已知位置', '⚠ {1}s 以内に新しい測位が無く、最後の既知位置にフォールバック'],
  [/^\s*✗ no sharing interface \(hotspot\/USB off\), nothing to do$/,
   '✗ 没有共享接口（热点/USB 都关着），无事可做', '✗ 共有インターフェースが無い（ホットスポット/USB ともオフ）'],
  [/^\s*✗ tetherctrl_FORWARD not found \(tethering not up yet\?\)$/,
   '✗ 找不到 tetherctrl_FORWARD（tethering 还没起来？）', '✗ tetherctrl_FORWARD が見つからない（テザリング未起動？）'],
  [/^\s*consider KernelSU \/ APatch for the full feature set$/,
   '  需要完整功能请换 KernelSU / APatch', '  フル機能には KernelSU / APatch を使用してください'],
  [/^\s*geofence (.+?) \| battery (.+?) \| batt(.+?)℃ skin(.+?)℃ die(.+?)℃ \| interval (.+)s$/,
   '围栏 {1} | 电量 {2} | 电池{3}℃ 机身{4}℃ 芯片{5}℃ | 间隔 {6}s', 'ジオフェンス {1} | バッテリー {2} | 電池{3}℃ 筐体{4}℃ SoC{5}℃ | 間隔 {6}s'],
  [/^\s*· MacRandomizationSetting not "2" \((.+)\), left untouched$/,
   '· MacRandomizationSetting 不是 "2"（{1}），保持原样', '· MacRandomizationSetting が "2" ではない（{1}）、変更しない'],
  [/^\s*✓ hotspot enabled \(marked as opened by this script\)$/,
   '✓ 热点已开启（已标记为本脚本开启）', '✓ ホットスポット有効化（本スクリプトが起動したと記録）'],
  [/^\s*restricted access enabled: blocking \[(.+?)\], port 80 → (.+?):(.+)$/,
   '受限访问已启用：拦截 [{1}]，80 端口 → {2}:{3}', '制限アクセスを有効化：ブロック [{1}]、ポート 80 → {2}:{3}'],
  [/^\s*· cannot pin AP MAC on (.+?) \(driver refused\), left as (.+)$/,
   '· 无法在 {1} 上钉住 AP MAC（驱动拒绝），保持 {2}', '· {1} で AP MAC を固定できず（ドライバ拒否）、{2} のまま'],
  [/^\s*daemon already running \(PID (.+)\), this instance exits$/,
   '守护已在运行（PID {1}），本实例退出', 'デーモンは既に稼働中（PID {1}）、このインスタンスは終了'],
  [/^\s*✓ sharing: (.+?) → (.+?) \(table (.+?) #(.+?)\), DNS (.+?), IPv6 block (.+?), DoH (.+)$/,
   '✓ 共享：{1} → {2}（表 {3} #{4}），DNS {5}，IPv6 阻断 {6}，DoH {7}', '✓ 共有：{1} → {2}（テーブル {3} #{4}）、DNS {5}、IPv6 遮断 {6}、DoH {7}'],
  [/^\s*· force mode active, cancelling hotspot shutdown$/,
   '· 强制模式生效，取消关闭热点', '· 強制モードのため停止を中止'],
  [/^\s*================ daemon started ================$/,
   '================ 守护已启动 ================', '================ デーモン起動 ================'],
  [/^\s*· AP MAC randomization → non-persistent \(manual\)$/,
   '· AP MAC 随机化 → 非持久（手动）', '· AP MAC ランダム化 → 非永続（手動）'],
  [/^\s*client policy applied: allow \[(.+?)\] block \[(.+?)\] \(IPv4(.+)\)$/,
   '客户端策略已应用：放行 [{1}] 拦截 [{2}]（IPv4{3}）', 'クライアントポリシー適用：許可 [{1}] ブロック [{2}]（IPv4{3}）'],
  [/^\s*✗ dnsmasq failed \(udp\/67 busy or config error\)$/,
   '✗ dnsmasq 启动失败（udp/67 被占用或配置错误）', '✗ dnsmasq の起動に失敗（udp/67 使用中か設定エラー）'],
  [/^\s*· heartbeat #(.+?): conditions=(.+?) hotspot=(.+?) battery=(.+)%$/,
   '· 心跳 #{1}: 条件={2} 热点={3} 电量={4}%', '· ハートビート #{1}: 条件={2} ホットスポット={3} 残量={4}%'],
  [/^\s*dns proxy skipped: bad dns field in (.+?) \(dns=\[(.+)\]\)$/,
   'DNS 代理已跳过：{1} 里的 dns 字段不合法（dns=[{2}]）', 'DNS プロキシを省略：{1} の dns フィールドが不正（dns=[{2}]）'],
  [/^\s*→ force mode: hotspot is off, enabling again$/,
   '→ 强制模式：热点是关的，再开一次', '→ 強制モード：ホットスポットが停止中のため再度有効化'],
  [/^\s*✓ AP MAC randomization → persistent \(manual\)$/,
   '✓ AP MAC 随机化 → 持久（手动）', '✓ AP MAC ランダム化 → 永続（手動）'],
  [/^\s*restored from (.+?): (.+?) \(previous config saved to (.+)\)$/,
   '已从 {1} 恢复：{2}（原配置已存到 {3}）', '{1} から復元：{2}（元の設定は {3} に保存）'],
  [/^\s*· (.+) table not ready yet, retrying next round$/,
   '· {1} 的路由表还没准备好，下一轮重试', '· {1} のルート表が未準備、次回再試行'],
  [/^\s*· ✈ airplane mode: turning mobile data off$/,
   '· ✈ 飞行模式：关闭移动数据', '· ✈ 機内モード：モバイルデータをオフ'],
  [/^\s*dns proxy spinning \((.+) ticks\/1s\), restarting$/,
   'DNS 代理空转（{1} ticks/1s），重启', 'DNS プロキシが空転（{1} ticks/1s）、再起動'],
  [/^\s*dns proxy started \(port (.+?), upstream (.+?), ap (.+?)\/(.+)\)$/,
   'DNS 代理已启动（端口 {1}，上游 {2}，AP {3}/{4}）', 'DNS プロキシ起動（ポート {1}、上流 {2}、AP {3}/{4}）'],
  [/^\s*· restore disabled \(AIRPLANE_RESTORE=0\)$/,
   '  · 已关闭恢复（AIRPLANE_RESTORE=0）', '  · 復元は無効（AIRPLANE_RESTORE=0）'],
  [/^\s*· restoring the manually-opened hotspot$/,
   '  · 正在恢复手动打开的热点', '  · 手動で開いたホットスポットを復元'],
  [/^\s*· ✈ airplane mode: turning Bluetooth off$/,
   '· ✈ 飞行模式：关闭蓝牙', '· ✈ 機内モード：Bluetooth をオフ'],
  [/^\s*· AP MAC pin off \(PHONE_AP_MAC_STABLE=0\)$/,
   '· AP MAC 钉住已关闭（PHONE_AP_MAC_STABLE=0）', '· AP MAC 固定は無効（PHONE_AP_MAC_STABLE=0）'],
  [/^\s*✗ cannot edit softap config store \(rc=(.+)\)$/,
   '✗ 无法修改 SoftAP 配置存储（rc={1}）', '✗ SoftAP 設定ストアを編集できない（rc={1}）'],
  [/^\s*⚠ no upstream route yet, NAT left empty$/,
   '⚠ 还没有上游路由，NAT 暂留空', '⚠ 上流ルートが未確定、NAT は空のまま'],
  [/^\s*left force mode but hotspot is still on$/,
   '已退出强制模式，但热点仍然开着', '強制モードを解除したがホットスポットは稼働中'],
  [/^\s*dns proxy spinning on stdin, restarting$/,
   'DNS 代理在 stdin 上空转，重启', 'DNS プロキシが stdin で空転、再起動'],
  [/^\s*✗ (.+) has no default-route table, skipping$/,
   '✗ {1} 没有默认路由表，跳过', '✗ {1} に既定ルート表が無くスキップ'],
  [/^\s*· sharing disabled manually \(temporary\)$/,
   '· 已手动关闭共享（临时）', '· 共有を手動で停止（一時的）'],
  [/^\s*idle suspend cleared \(charger removed\)$/,
   '空闲挂起已解除（充电器已拔）', 'アイドル停止を解除（充電器を抜いた）'],
  [/^\s*✓ AP MAC randomization → persistent \((.+)\)$/,
   '✓ AP MAC 随机化 → 持久（{1}）', '✓ AP MAC ランダム化 → 永続（{1}）'],
  [/^\s*✗ tetherctrl_nat_POSTROUTING not found$/,
   '✗ 找不到 tetherctrl_nat_POSTROUTING', '✗ tetherctrl_nat_POSTROUTING が見つからない'],
  [/^\s*· VPN_SHARE=off, sharing rules cleared$/,
   '· VPN_SHARE=off，共享规则已清除', '· VPN_SHARE=off、共有ルールを消去'],
  [/^\s*→ enabling hotspot \(TetheringManager\)$/,
   '→ 正在开启热点（TetheringManager）', '→ ホットスポットを有効化中（TetheringManager）'],
  [/^\s*· softap config store not found, skip$/,
   '· 找不到 SoftAP 配置存储，跳过', '· SoftAP 設定ストアが見つからずスキップ'],
  [/^\s*· ✈ airplane mode: turning Wi-Fi off$/,
   '· ✈ 飞行模式：关闭 Wi-Fi', '· ✈ 機内モード：Wi-Fi をオフ'],
  [/^\s*✓ forced hotspot channel (.+?) \(actual:(.+)\)$/,
   '✓ 已强制热点信道 {1}（实际 {2}）', '✓ ホットスポットのチャネルを {1} に固定（実際 {2}）'],
  [/^\s*· no usable VPN interface, skipping$/,
   '· 没有可用的 VPN 接口，跳过', '· 使用可能な VPN インターフェースが無くスキップ'],
  [/^\s*✓ diy off: (.+) removed, rules flushed$/,
   '✓ diy 已关闭：{1} 已移除，规则已清理', '✓ diy 停止：{1} を削除、ルールを消去'],
  [/^\s*✗ failed to install ip rule for (.+?): (.+)$/,
   '✗ 为 {1} 安装 ip rule 失败：{2}', '✗ {1} 用の ip rule 設定に失敗：{2}'],
  [/^\s*· re-applying \((.+?) table (.+?) #(.+?), reason:(.+)\)$/,
   '· 重新下发（{1} 表 {2} #{3}，原因：{4}）', '· 再適用（{1} テーブル {2} #{3}、理由：{4}）'],
  [/^\s*✗ refused: framework AP on (.+) is up$/,
   '✗ 已拒绝：框架 AP {1} 正在运行', '✗ 拒否：フレームワークの AP {1} が稼働中'],
  [/^\s*captive notice page serving on (.+?):(.+)$/,
   '受限提示页已在 {1}:{2} 上提供服务', '制限案内ページを {1}:{2} で提供中'],
  [/^\s*· lock busy, skipping this apply$/,
   '· 锁被占用，跳过本次下发', '· ロック中のため今回の適用をスキップ'],
  [/^\s*✗ iw phy (.+?) interface add (.+) failed$/,
   '✗ iw phy {1} 添加接口 {2} 失败', '✗ iw phy {1} でインターフェース {2} の追加に失敗'],
  [/^\s*· VPN_SHARE_USB set to (.+) via CLI$/,
   '· 已通过 CLI 设置 VPN_SHARE_USB={1}', '· CLI で VPN_SHARE_USB={1} を設定'],
  [/^\s*✓ added route (.+) → local_network$/,
   '✓ 已添加路由 {1} → local_network', '✓ ルート {1} → local_network を追加'],
  [/^\s*✗ failed to add fixed address (.+)$/,
   '✗ 添加固定地址 {1} 失败', '✗ 固定アドレス {1} の追加に失敗'],
  [/^\s*· hotspot is already back on$/,
   '  · 热点已经重新开着', '  · ホットスポットは既に再開済み'],
  [/^\s*· diy off: nothing was running$/,
   '· diy 关闭：本来就没在运行', '· diy 停止：元々稼働していない'],
  [/^\s*✗ hostapd failed on channel (.+)$/,
   '✗ hostapd 在信道 {1} 上启动失败', '✗ チャネル {1} で hostapd の起動に失敗'],
  [/^\s*✓ diy on complete: (.+?) ch(.+?) (.+?)\/(.+?) up=(.+)$/,
   '✓ diy 开启完成：{1} ch{2} {3}/{4} up={5}', '✓ diy 有効化完了：{1} ch{2} {3}/{4} up={5}'],
  [/^\s*· AP MAC already persistent$/,
   '· AP MAC 已是持久值', '· AP MAC は既に永続値'],
  [/^\s*· created AP interface (.+?) on (.+)$/,
   '· 已在 {2} 上创建 AP 接口 {1}', '· {2} に AP インターフェース {1} を作成'],
  [/^\s*✓ dnsmasq up on (.+?) \((.+?)\.10-(.+)\.200\)$/,
   '✓ dnsmasq 已在 {1} 上启动（{2}.10-{2}.200）', '✓ dnsmasq を {1} で起動（{2}.10-{2}.200）'],
  [/^\s*failed to enable force mode$/,
   '开启强制模式失败', '強制モードの有効化に失敗'],
  [/^\s*captive notice page stopped$/,
   '受限提示页已停止', '制限案内ページを停止'],
  [/^\s*✓ AP MAC pinned to (.+?) \(was (.+)\)$/,
   '✓ AP MAC 已钉住为 {1}（原为 {2}）', '✓ AP MAC を {1} に固定（元 {2}）'],
  [/^\s*✓ added fixed address (.+?) to (.+)$/,
   '✓ 已给 {2} 添加固定地址 {1}', '✓ {2} に固定アドレス {1} を追加'],
  [/^\s*✓ firewall allowed (.+) → 8022$/,
   '✓ 防火墙已放行 {1} → 8022', '✓ ファイアウォールで {1} → 8022 を許可'],
  [/^\s*✗ failed to enable hotspot$/,
   '✗ 开启热点失败', '✗ ホットスポットの有効化に失敗'],
  [/^\s*✓ forced hotspot channel (.+)$/,
   '✓ 已强制热点信道 {1}', '✓ ホットスポットのチャネルを {1} に固定'],
  [/^\s*· ✈ restoring mobile data$/,
   '· ✈ 恢复移动数据', '· ✈ モバイルデータを復元'],
  [/^\s*port forwarding applied: (.+)$/,
   '端口转发已应用：{1}', 'ポート転送を適用：{1}'],
  [/^\s*· ✈ restoring Bluetooth$/,
   '· ✈ 恢复蓝牙', '· ✈ Bluetooth を復元'],
  [/^\s*· sharing rules cleared$/,
   '· 共享规则已清除', '· 共有ルールを消去'],
  [/^\s*· removed stale alias (.+)$/,
   '· 已移除过期的别名地址 {1}', '· 古い別名アドレス {1} を削除'],
  [/^\s*→ disabling hotspot$/,
   '→ 正在关闭热点', '→ ホットスポットを停止中'],
  [/^\s*· ✈ restoring Wi-Fi$/,
   '· ✈ 恢复 Wi-Fi', '· ✈ Wi-Fi を復元'],
  [/^\s*force mode disabled$/,
   '强制模式已关闭', '強制モードを無効化'],
  [/^\s*✓ hotspot disabled$/,
   '✓ 热点已关闭', '✓ ホットスポット停止'],
  [/^\s*force mode enabled$/,
   '强制模式已开启', '強制モードを有効化'],
  [/^\s*dns proxy stopped$/,
   'DNS 代理已停止', 'DNS プロキシを停止'],
  [/^\s*backed up (.+?) -> (.+)$/,
   '已备份 {1} -> {2}', 'バックアップ {1} -> {2}'],
  [/^\s*tethering: (.+)$/,
   '  tethering 返回：{1}', '  tethering 応答：{1}'],
  [/^\s*missing page (.+)$/,
   '找不到提示页 {1}', '案内ページ {1} が見つからない'],
  [/^\s*✓ AP up: (.+?) ch(.+)$/,
   '✓ AP 已启动：{1} ch{2}', '✓ AP 起動：{1} ch{2}'],
];

/* 2.07: Spanish l10n data lives in spanish-data.js (generated by webui/.es-l10n/merge.mjs).
   DICT becomes [en, ja, es], RULES [regex, en, ja, es], LOG_RULES [regex, zh, ja, es].
   Latin (la) remains a separate whole-sentence overlay in latin.js. */
for (const k of Object.keys(DICT)) {
  if (ES_DICT[k] !== undefined) DICT[k][2] = ES_DICT[k];
}
for (let i = 0; i < RULES.length; i++) {
  if (ES_RULES[i] !== undefined) RULES[i][3] = ES_RULES[i];
}
for (let i = 0; i < LOG_RULES.length; i++) {
  if (ES_LOG_RULES[i] !== undefined) LOG_RULES[i][3] = ES_LOG_RULES[i];
}
/* 计量单位：单独一张表，精确匹配。
   不能放进 DICT —— DICT 是子串替换，单字键（秒/米/个）会把别的词也改掉。 */
const UNITS = {
  '%': ['%', '%'], '℃': ['℃', '℃'], '秒': ['s', '秒'], '分钟': ['min', '分'], '个': ['', '個'],
  '米': ['m', 'm'], '轮': ['rounds', '回'], '天': ['days', '日'], 'MHz': ['MHz', 'MHz'], 'dBm': ['dBm', 'dBm'],
  /* round-3 新增字段用到的单位：原先不在表里，en 下会把「次/字节/台/条/行」原样漏到 UI。
     计数类 en/ja 直接省略（label 本身已表达数量，如 “Connections to keep”），zh 仍原样返回。 */
  '台': ['', ''], '条': ['', ''], '次': ['', ''], '行': ['', ''],
  '字节': ['bytes', 'バイト'], 'KB': ['KB', 'KB'],
};
for (const k of Object.keys(UNITS)) {
  if (ES_UNITS[k] !== undefined) UNITS[k][2] = ES_UNITS[k];
}
export { UNITS, RULES, LOG_RULES };
/** 单位翻译；en 下没有对应单位时返回空串（调用方据此省掉括号） */
export function unit(u) {
  const lg = curLang();
  if (!u || lg === 'zh') return u || '';
  const e = UNITS[u];
  return e ? e[langCol(lg)] : u;
}

let LANG = 'auto';
export function setLang(l) { LANG = l; }
export function getLang() { return LANG; }
export function curLang() {
  if (LANG !== 'auto') return LANG;
  const l = String((navigator && navigator.language) || 'en').toLowerCase();
  if (l.indexOf('ja') === 0) return 'ja';
  if (l.indexOf('zh') === 0) return 'zh';
  if (l.indexOf('es') === 0) return 'es';
  return 'en';
}
function langCol(lg) { return lg === 'ja' ? 1 : lg === 'es' ? 2 : 0; }
function trLog(s, col) {
  // 日志行基本都带 "[12-03 22:00:00] " 前缀，规则只描述后面的正文，
  // 所以先把前缀剥掉、翻完再接回去（状态页那几行是已经去掉前缀的）。
  const pm = String(s).match(/^(\[[^\]]*\]\s*)([\s\S]*)$/);
  let pre = pm ? pm[1] : '';
  let body = pm ? pm[2] : s;
  // 组件前缀（[vipmap] / [stabilityd-guard] …）同样不参与匹配：
  // 规则只写消息本体，否则每条都得把组件名抄进正则。
  const cm = body.match(/^(\[[a-z0-9_-]+\]\s+)([\s\S]*)$/);
  if (cm) { pre += cm[1]; body = cm[2]; }
  for (let i = 0; i < LOG_RULES.length; i++) {
    const m = body.match(LOG_RULES[i][0]);
    if (m) return pre + LOG_RULES[i][col].replace(/\{(\d)\}/g, (_, k) => m[+k]);
  }
  return s;
}
/** 单条文案翻译 */
/* 日志行（英文）→ 拉丁语；返回 null 表示没命中 */
function latinLog(s) {
  const pm = String(s).match(/^(\[[^\]]*\]\s*)([\s\S]*)$/);
  const pre = pm ? pm[1] : '';
  const body = pm ? pm[2] : s;
  for (let i = 0; i < LATIN_LOG.length; i++) {
    const m = body.match(LATIN_LOG[i][0]);
    if (m) return pre + LATIN_LOG[i][1].replace(/\{(\d)\}/g, (_, k) => m[+k]);
  }
  return null;
}

/* 拉丁语：先查覆盖层，查不到就回落到英文，保证不会漏中文 */
function trLatin(s) {
  if (Object.prototype.hasOwnProperty.call(LATIN, s)) return LATIN[s];
  for (let i = 0; i < LATIN_RULES.length; i++) {
    const m = s.match(LATIN_RULES[i][0]);
    if (m) return LATIN_RULES[i][1].replace(/\{(\d)\}/g, (_, k) => m[+k]);
  }
  const ll = latinLog(s);
  if (ll) return ll;
  if (Object.prototype.hasOwnProperty.call(DICT, s)) return DICT[s][0];
  for (let i = 0; i < RULES.length; i++) {
    const m = s.match(RULES[i][0]);
    if (m) return RULES[i][1].replace(/\{(\d)\}/g, (_, k) => m[+k]);
  }
  return s;
}

/* DICT 子串替换：key 长度降序、整段只扫一遍。
   单遍很关键：替换出来的译文不能再被更短的 key 二次命中 —— 否则 ja 译文里的
   「固定入口」会被 key「固定入口」的旧译「固定アドレス」再改一遍
   （VIP 固定入口 → VIP 固定アドレス，round-4 修复）。
   “短 label 是整句 hint 的一部分”（高水位 / 高水位しきい値 等）靠长键优先命中整句。 */
let DICT_RE = null;
function dictReplace(s, col) {
  if (!DICT_RE) {
    const keys = Object.keys(DICT).sort((a, b) => b.length - a.length);
    DICT_RE = new RegExp(keys.map((k) => k.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')).join('|'), 'g');
  }
  return String(s).replace(DICT_RE, (m) => DICT[m][col]);
}

/** 拉丁语整句：整句命中才用拉丁语，否则整段走英文管道。
    不做子串替换 —— 否则 '电量' 会把 '充电 + 电量 + …' 这种长句切碎，
    长句反而匹配不上 DICT，留下中文残渣。 */
function tfLatin(s) {
  if (Object.prototype.hasOwnProperty.call(LATIN, s)) return LATIN[s];
  for (let i = 0; i < LATIN_RULES.length; i++) {
    const m = String(s).match(LATIN_RULES[i][0]);
    if (m) return LATIN_RULES[i][1].replace(/\{(\d)\}/g, (_, k) => m[+k]);
  }
  const ll = latinLog(s);
  if (ll) return ll;
  let out = dictReplace(s, 0);
  for (let i = 0; i < RULES.length; i++) {
    out = out.replace(RULES[i][0], RULES[i][1].replace(/\{(\d)\}/g, '$$$1'));
  }
  return out;
}

export function t(s) {
  const lg = curLang();
  if (!s) return s;
  if (lg === 'zh') return trLog(s, 1);
  if (lg === 'la') return trLatin(s);
  const col = langCol(lg);
  if (Object.prototype.hasOwnProperty.call(DICT, s)) return DICT[s][col];
  for (let i = 0; i < RULES.length; i++) {
    const m = s.match(RULES[i][0]);
    if (m) return RULES[i][col + 1].replace(/\{(\d)\}/g, (_, k) => m[+k]);
  }
  if (lg === 'ja') return trLog(s, 2);
  if (lg === 'es') return trLog(s, 3);
  return s;
}
/** 拼接出来的整句翻译 */
export function tf(s) {
  const lg = curLang();
  if (lg === 'zh' || !s) return s;
  if (lg === 'la') return tfLatin(s);
  const col = langCol(lg);
  let out = dictReplace(s, col);
  for (let i = 0; i < RULES.length; i++) {
    out = out.replace(RULES[i][0], RULES[i][col + 1].replace(/\{(\d)\}/g, '$$$1'));
  }
  if (lg === 'en' || lg === 'es') out = out.split('，').join(', ');
  return out;
}
/* ---------------------------------------------------------------------------
   渲染后本地化：把模板里写死的中文统一翻掉
   Lit 重写后大量文案是直接写在模板里的，只有少数几处包了 t()/tf()。
   旧版（单文件 HTML）是靠渲染完遍历 DOM 再翻的，这里把那套补回来：
   文本节点走 tf()（词表 + 整句规则），日志行反向查 LOG_RULES。
   ------------------------------------------------------------------------- */
const CJK = /[\u4e00-\u9fff]/;

function walkText(node, fn) {
  for (let n = node.firstChild; n; n = n.nextSibling) {
    if (n.nodeType === 3) fn(n);
    else if (n.nodeType === 1) walkText(n, fn);
  }
}

const ATTRS = ['label', 'placeholder', 'aria-label', 'supporting-text', 'title'];

export function localizeDom(root) {
  if (!root) return;
  const lg = curLang();

  // 日志框不在这里翻：每行都是独立的 <span>（lit 的 part），整块替换 textContent
  // 会把这些节点从 DOM 里摘掉，下次渲染就崩。日志在 logView 里逐行走 t()。

  // 2) 普通文本节点
  walkText(root, (tn) => {
    const p = tn.parentElement;
    if (p && p.closest && p.closest('.log-box')) return;
    const s = tn.nodeValue;
    if (!s) return;
    let out = s;
    if (lg === 'zh') out = trLog(s, 1);            // 界面本来是中文，只补日志行
    else if (lg === 'la' || CJK.test(s)) out = tf(s);  // 拉丁语连英文日志行也要翻

    if (lg === 'ja' && out === s) out = trLog(s, 2); // 日语下再把英文日志行翻掉
    else if (lg === 'es' && out === s) out = trLog(s, 3); // 西语下再把英文日志行翻掉
    if (out !== s) tn.nodeValue = out;
  });

  // 3) 属性里的文案（输入框 label / 提示等）
  if (lg !== 'zh' && root.querySelectorAll) {
    for (const el of root.querySelectorAll('*')) {
      for (const a of ATTRS) {
        const v = el.getAttribute(a);
        if (v && CJK.test(v)) {
          const out = tf(v);
          if (out !== v) el.setAttribute(a, out);
        }
      }
    }
  }
}
