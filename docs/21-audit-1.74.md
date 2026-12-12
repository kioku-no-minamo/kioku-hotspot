# 1.73/1.74 代码审计记录

范围：`b8e6716..HEAD`（7 条提交）里改动的**全部运行期代码**——`daemon.sh`、`service.sh`、
`post-fs-data.sh`、`tunshare.sh`、`vpnshare.sh`、`tools/{vipmap,stabilityd,stabilityd-guard,
stabilityd-super,dhcpdns,netwatch,proxy_keepalive,restart}.sh`、`webui/src/lib/{i18n,schema}.js`、
`webui/smoke.mjs`、`config.conf.example`。

只查缺陷与稳定性问题，不加新功能。本文档是第一次按「每次审计都留记录」的约定写的，
末尾附了可复用的检查清单。

## 方法

1. 用 `git diff <上次审计的提交>..HEAD` 取改动，先**过滤掉纯日志文案**（这次 407 行改动里
   只有 124 行是实质逻辑），再逐 hunk 读。
2. 对可疑边界做**设备侧实测**（mksh 与 bash 的行为差异，见 §7.24/§7.25）。
3. **全仓日志 i18n 覆盖率扫描**：把每条 `log "..."/vs_log "..."` 的字面量代入样例值，
   在中文/日文下跑 `t()`，断言结果发生变化；不变化的即「英文源文没有规则」。
4. `bash -n`（本地）+ `sh -n`（设备 root 的 mksh）+ WebUI `npm run build:mod` + `smoke.mjs`。
5. 部署后用 `api.sh status`、进程树、监听端口、`ping 192.168.1.2` 复核。

## 本次发现并修复

### 中 · 日志轮转只在守护启动时执行一次

`log_rotate` 只在线程启动、打印横幅之前调用了一次，主循环里没有。1.73 把它从「1200 行」
改成「按字节 512 KB」之后**仍然如此——长跑期间永远不会触发**。旧实现也有同样问题，
这正是那份日志里长期躺着几个月前 289 行的原因（当时误以为是时钟问题，见 §7.25）。

修法：主循环顶部每轮调用一次（30 秒一次 `wc -c`，开销可忽略）。

### 低 · `! SPLIT_CN_LIST=1 …` 的翻译规则漏了开头的 `!`

1.73 补的 68 条 `LOG_RULES` 里，这条写的是 `^SPLIT_CN_LIST=1 …`，而日志正文实际是
`! SPLIT_CN_LIST=1 …`。锚定不匹配 → 中文界面永远显示英文。

### 低 · 轮转提示没有 i18n 规则

`(log rotated: exceeded N KB, kept the last M lines)` 是 1.73 新增的文案，规则漏了。

### 低 · vipmap 在「STATE 为空但规则还在」时不会清理

`if [ "$lines" -gt 0 ]` 只看 STATE 行数。若 STATE 被删而 iptables 规则残留（异常退出、
手工 `rm`、断电），那 3 条指向不存在映射的 DNAT 会一直留着，之后也不会再被清掉。
改成 `lines > 0 || rules_count > 0` 时走撤销分支。

### 低 · `vs_remove` 不清 `PATH_NOTE`

1.74 新增的路径告警去重标记只在「健康快路径」里清。先 `vpn off` 再 `vpn on` 时标记还是
`bad`，恢复后会在**没有任何对应告警**的情况下冒出一行 `clients are back in the tunnel`。
现在 `vs_remove` 一并删掉。

## 已核查、确认没有问题

| 检查项 | 结论 |
| :--- | :--- |
| `set -u` 与未定义变量 | 运行期脚本都没有 `set -u`（只有 `build-release.sh`/`package.sh`/`smoke.sh`/`fetch-singbox.sh` 有），新增变量都有默认值或先赋值 |
| `[ "" -gt 0 ]`（STATE 缺失时） | 设备 mksh 实测静默返回假，不打印错误；vipmap 的早退判断不会产生噪声，且短路后不会进入算术展开 |
| `grep -c . 不存在文件` | 输出空、exit 2，被 `2>/dev/null` 吞掉，判断为假——安全 |
| `VIP_LOST_CONFIRM` / `LOG_MAX_KB` / `LOG_KEEP_LINES` 非法值 | 都有 `case ''\|*[!0-9]*` 归一化，且 `max≥64`、`keep≥50` 兜底 |
| `STATE` 时间戳会被谁用 | 只有「`tun0` 整个消失」那条 idle-teardown 分支（`VPN_SHARE_IDLE_TEARDOWN`，默认 120 s）用它。1.74 的「路径不达标保持现状」分支里 `tun0` 仍在，不会误触 |
| 路径自检新分支的组合条件 | `A \|\| B \| grep` 中管道优先于 `\|\|`，语义正确；`vs_ts_alive` 为纯判断，无副作用 |
| PATH 插入位置 | 7 个脚本均在 shebang 之后、任何外部命令之前；`${PATH:+:$PATH}` 同时兼容「空串」与「未设置」两种；`daemon.sh` 的 PATH 在 `MODDIR`/配置加载之前 |
| 日志解析端 | `api.sh` 的 `last_verdicts()` 只匹配 `✓✗·` 锚点与既有英文句式，`log err` 只匹配大写 `✗/ERROR/FAIL/ERR`；本次改写没有产生新的误命中（新文案均为小写） |
| 日志文案改动的影响面 | 逐条核对：只改 `log`/`vs_log` 的字面量，没有改动被比较的变量、case 分支或管道输出；含 `$(...)`/`$((...))` 的文案已确认插值保留 |
| 语法 | 12 个改动脚本 `bash -n` 全过，设备 root mksh `sh -n` 全过 |
| WebUI | `npm run build:mod` + `smoke.mjs` 全绿（含「带 `[vipmap]` 前缀的日志行也要翻译」断言） |
| i18n 覆盖（本次改动范围） | 新增/改写 72 条日志，71 条命中中文/日文规则；剩 1 条是 `vip_log` 内部的 `log "$*"` 透传，不是文案 |

## 仍存在、本次未动

1. ~~约 107 条历史英文日志没有 `LOG_RULES`~~ —— **已在本次后续补齐，见文末「补记」**。
2. **guard/super 仍是 1 秒轮询**（快速恢复的代价，待机耗电高于 30 秒轮询）。
3. **`spawn` 与子进程写 PID 文件之间仍有理论双开窗口**：父监督拉起后 1 秒内看不到 PID
   文件会再拉一次，子进程自身有单实例检查，正常情况下第二个会立刻退出。旧问题，本次
   只加了退避与 `setsid` 缺失兜底。
4. **「路径不达标保持现状」不刷新 `STATE` 时间戳。** 如果随后 `tun0` 也消失，idle 判断会
   立刻触发撤规则——行为正确，但日志看起来像"突然"撤了。
5. **轮转用 `mv` 换 inode，新文件权限 644**（原文件是 666）。只有 root 写日志，读端也都是
   root，暂无影响。

## 验证（真机）

- 部署后只重启 daemon（`kill`，由 `service.sh` 在 2 秒内拉起），未动 tunshare/stabilityd，
  所以没有断隧道：`alive=1 / ap_up=1 / clients=1 / vpn_rules=4 / vip on`，
  `192.168.1.2` ping 0% 丢包、2.9 ms。
- 新守护运行的是新代码：`daemon.sh` 第 1077 行 `while true; do` 之后紧跟 `log_rotate`。

## 可复用的检查清单（下次审计照此执行）

```sh
# 1) 取改动范围（把 <last> 换成上次审计的提交）
git diff --stat <last>..HEAD -- '*.sh' 'webui/src/*' 'webui/smoke.mjs'

# 2) 只看实质逻辑，先滤掉日志文案与注释
git diff <last>..HEAD -- '*.sh' | grep -E '^[+-]' \
  | grep -vE '^(---|\+\+\+)' | grep -vE '^[+-]\s*#' \
  | grep -vE '^[+-].*(log|vs_log)\s+"'

# 3) 语法（本地 bash + 设备 mksh 各一遍）
bash -n <每个改动的脚本>
su -c 'sh -n /data/adb/modules/auto_hotspot/<脚本>'

# 4) WebUI
cd webui && npm run build:mod && node smoke.mjs

# 5) 日志 i18n 覆盖率：对每条 log 字面量代入样例值，断言 t(行) 在 zh/ja 下发生变化

# 6) 部署后复核
su -c 'sh /data/adb/modules/auto_hotspot/webroot/api.sh status'
```

## 补记：历史英文日志翻译已补齐

审计时发现：全仓 184 条 `log` 调用、去重后 182 条文案，其中 **105 条**在中文/日文下没有
`LOG_RULES`（1.73 只补了当时改动的 70 条，其余是 1.20 之后陆续加的英文行）。中文界面里
这些行一直直接显示英文。已在本次后续一次性补齐。

做法：

- 用脚本从源文件**按原文提取**（跨行文案、`$(...)` 内含引号的情况都能完整取出）；
- 原文里的 `$VAR` / `${...}` / `$(...)` 按出现顺序生成 `(.+)` 捕获组，静态部分做正则转义
  ——**不手写正则**，避免 1.73 那类锚定错误（漏了开头的 `! `）；
- 105 条按「静态文本越长越靠前」排序后追加到 `LOG_RULES` 末尾，既有规则优先级不变
  （例如 `✓ forced hotspot channel X (actual:Y)` 必须排在 `✓ forced hotspot channel X` 之前）；
- 验收：182 条文案在 zh/ja 下**未覆盖 0 条**；另抽查 13 条真机日志在 zh/ja/en 下的输出。

仍然保持英文的只剩**代码拼进消息里的变量值**：`re-applying (… reason: lans changed)` 的
reason 串、`sharing: … DNS proxy, DoH 5 rules` 里的 `$dns_txt`/`$doh_txt`。这些是运行时
变量，和既有的 `✓ location(live) 39.9,116.3 within 200m` 同一处理方式（只翻句式，不翻值）。

以后加日志文案的约定不变：中/日/英三处同步，`LOG_RULES` 靠文末清单里的覆盖率检查兜底。
