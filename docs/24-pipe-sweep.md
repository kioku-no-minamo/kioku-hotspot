# 管道卫生：不要 `… | grep -q`

> [← 返回 README](../README.md) · [展示模式](23-demo-mode.md) · [审计记录](21-audit-1.74.md)

---

## 1. 为什么

2026-12-13 晚上出过一次真实故障：客户端（电脑）打不开 YouTube，手机正常。

根因链条里有一环是 **stabilityd 卡死在管道上**：

```sh
tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q -- "--port=5353"
```

5353 那个 dnsmasq 的命令行有 **4KB 多**（几百个 `--server=`），写端 `tr` 与读端 `grep -q`
在真机上互相等死：`grep` 停在 `pipe_read`，`tr` 停在 `R` 空转，二十多分钟不结束。
stabilityd 主循环因此停摆，健康文件不再更新，`tunshare.failopen` 标记再也没人清，
tunshare 每轮都按「标记存在」暂停共享 —— 客户端被永久钉在直连上。

结论：**读端会提前退出的管道（`grep -q`/`grep -m1`/`head -1`）+ 大输出或长命令行的写端**
是这类挂死的温床。命令行的长度不受我们控制（dnsmasq、sing-box 的参数会越来越长），
所以不要依赖「它很短」。

## 2. 规则

**不要写** `CMD | grep -q PAT`。等价、且不会互等的写法有两种：

```sh
# ① case 匹配（首选，无子进程管道）
case "$(CMD)" in *"PAT"*) true;; *) false;; esac

# ② 落地成文件再 grep（需要正则/精确行匹配时）
CMD > "$tmp" 2>/dev/null
grep -qx "package:$1" "$tmp"
```

`case … esac` 是**复合命令**，可以直接放在 `&&` 链、`||` 链和 `if` 条件里，语义与
`grep -q` 完全等价（返回 0/1），所以转换是局部的、不改控制流的。

`^` 锚定与 `.*` 可以这样表达：

```sh
case "$(ip rule)" in *"20450:"*)            ;; esac   # 规则 id 唯一，不必真的锚行首
case "$(ps -A -o ARGS)" in *"dnsmasq"*"--port=$PORT"*) ;; esac   # A.*B → 顺序两段
```

## 3. 这一轮改了什么

22 个脚本、**约 75 处**管道改成 `case` 匹配：

| 类别 | 例子 | 数量 |
| :--- | :--- | :--- |
| `/proc/PID/cmdline` 判定 | `tr … < /proc/$p/cmdline \| grep -q tunshare` | ~30 |
| `ip rule` / `ip route show table` 判定 | `ip rule \| grep -q '^20450:'` | ~12 |
| `ip -4 addr show … 'inet '` | 接口是否有地址 | ~10 |
| `iptables -S` / `ss -lun` / `ps` | 规则或监听存在性 | ~8 |
| `pm list packages` / `dumpsys` | 包是否存在、doze 白名单 | 3 |
| 其它（`iw dev`、`ip link` flags） | 手工改写 | 4 |

**保留 `-x` / `-E` 的少数几处**（`echo "$var" | grep -Eq '^([0-9]{1,3}\.){3}…$'` 这类校验、
`pm list packages | grep -qx`）：写端是 `echo`/`printf` 的**单次小写入**，塞得进管道缓冲
（64 KB），读端提前退出只会让写端收到 SIGPIPE，不存在互等；而正则/精确行语义用 `case`
表达不了。要改它们得先落文件，收益不抵风险，故保留并在此记录。

## 4. 防回归

`tools/smoke.sh` 增加了一条静态检查：

```
✓ 没有提前退出的 grep -q 管道（统一用 case 匹配）
```

它扫描 `*.sh` / `tools/*.sh` / `webroot/*.sh`，发现新的 `… | grep -q`（不含 `-x`/`-E`）
就判失败，所以这类写法进不了仓库。

## 5. 验证

- 全部脚本 `sh -n` 通过（本机 + 设备）；
- `tools/smoke.sh`：**81 项通过、0 失败**；
- 行为探针：`status.sh` / `api dev` / `api vpn` / `api net` / `vipmap status` 输出正常；
- stabilityd 健康循环持续（`ts` 单调增长），`vpn.health` 为 `state=up`；
- 中继恢复：`20450=1`、`table 2001` 两条路由、无 `tunshare.failopen`；
- 客户端实测：youtube 200 / baidu 200。

## 6. 教训

1. **`grep -q` 不是「查询」，是「可能不读完就退出」**——只要写端输出不确定，就别用管道；
2. 命令行长度不受控（VPN、dnsmasq、sing-box 的参数会增长），4 KB 的 cmdline 已经出过事；
3. 监督进程（stabilityd/super/guard）里的任何一次阻塞都不会自愈，必须用**有界**操作；
4. 自动改写脚本本身也要验证：这轮转换器第一版漏了 `case` 模式结尾的 `*`（会让所有判断
   静默变成 false），第二版又把函数定义 `alias_up() { … }` 改坏了——两处都是靠
   `bash -n` + `git diff` 逐条 review + 真机 smoke 才抓住的。
