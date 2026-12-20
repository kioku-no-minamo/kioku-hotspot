// src/ahnetd/daphase.go —— daemon 主循环优先级/动作纯决策（1.99 / Go 阶段 3b：airplane / force / suspend / normal）
//
// 背景（docs/55、docs/60、docs/63 的「纯决策 + Go 优先/回落」模式）：daemon.sh 每轮主循环在
// check_charging / check_temp / check_location **之前** 有一段优先级早退逻辑：
//
//	# 旧 daemon.sh（实际顺序；注意不是 task-22 描述里写的 suspend→force）
//	if airplane_guard; then     # 返回 0 = 飞行模式接管（内部：log/snapshot/disable/radio off）
//	  fail_count=0; write_daemon_state; poll_sleep; continue
//	fi
//	dhcp_dns_guard; vip_guard
//	if [ -f "$FORCE_FILE" ]; then ... force 分支主体 ...; continue; fi
//	if [ -f "$SUSPEND_FILE" ]; then
//	  case "$(cat .../battery/status)" in
//	    Discharging) rm -f "$SUSPEND_FILE"; log "idle suspend cleared ..." ;;   # 落入正常检查
//	    *) if is_hotspot_on && [ -f "$OWNED" ]; then disable_hotspot; fi
//	       log_group act "suspend" "..."; ...; continue ;;
//	  esac
//	fi
//	# 正常：ok=1; check_charging; check_temp; ensure_wifi_on; check_location; hotpolicy; ...
//
// 也就是说真实优先级是 **airplane > force > suspend > normal**：force 存在时根本不看 SUSPEND_FILE；
// SUSPEND_FILE 只在非 force 时才读电池，Discharging 清除后落入 normal（不是 force）。
// 旧 airplane_guard 的非接管分支还会先清 STATE_DIR/air 去重标记并调用 airplane_restore（读 AP_STATE）：
//   - AP_STATE 存在：清掉它 + 一行 "left airplane mode, restoring: hotspot=... force=... wifi=... bt=... data=..."
//     日志；AIRPLANE_RESTORE=0 → 只 log "restore disabled" 后返回；
//     否则按快照 wifi/bt/data=1 各调 airplane_radio_on；owner=manual && AIRPLANE_RESTORE_HOTSPOT=1 时：
//     hotspot 已开 → log "hotspot is already back on"；否则 log "restoring the manually-opened hotspot" +
//     enable_hotspot + rm OWNED（恢复后仍算手动）；
//   - AP_STATE 不存在：airplane_restore 直接 return 0（no-op）。
//
// 本轮把这套「优先级 + 动作标志」做成 `ah-netd daphase`：**纯函数** + 固定 KV。仍留在 shell 的部分：
//   - 采集输入：airplane_on / AIRPLANE_* / FORCE_FILE / SUSPEND_FILE / battery status / is_hotspot_on /
//     [ -f OWNED ] / AP_STATE 快照（owner/force/wifi/bt/data）；
//   - 执行动作：log_group/log、airplane_snapshot、disable_hotspot、airplane_radio_off/on、enable_hotspot、
//     rm air 状态、rm AP_STATE、rm SUSPEND_FILE、force 分支主体、后续正常检查/动作/日志/状态全部不动；
//   - 回落：DAPHASE_GO=0 / 无 bin / 126|127 / 非 0 / 坏 KV → 原样保留的 airplane_guard / force / suspend 分支。
//
// 用法：
//
//	ah-netd daphase --airplane-on 0|1 --airplane-guard 0|1 \
//	  --airplane-off-hotspot 0|1 --airplane-off-wifi 0|1 --airplane-off-bt 0|1 --airplane-off-data 0|1 \
//	  --airplane-restore 0|1 --airplane-restore-hotspot 0|1 \
//	  --ap-state 0|1 --ap-owner off|manual|ours --ap-wifi 0|1 --ap-bt 0|1 --ap-data 0|1 \
//	  --force 0|1 --suspend 0|1 --battery-status discharging|charging|full|not-charging|unknown \
//	  --owned 0|1 --hotspot-on 0|1
//
// 输出固定 16 行 KV（顺序固定，trailing newline；shell 用 IFS= read 逐行解析）：
//
//	phase=airplane|force|suspend_hold|normal
//	do_clear_air=0|1              非 airplane：清 STATE_DIR/air 去重状态（旧 airplane_guard 非接管分支）
//	do_clear_suspend=0|1          suspend && discharging（且非 force/airplane）：清 SUSPEND_FILE + log
//	do_snapshot=0|1               airplane：调用 airplane_snapshot
//	do_disable_hotspot=0|1        airplane：disable_hotspot airplane；suspend_hold：disable_hotspot
//	do_air_manual=0|1             airplane：热点手开且不关 → log_group air manual（原日志）
//	do_radio_off_wifi/bt/data      airplane：AIRPLANE_OFF_* == 1 → airplane_radio_off <radio>
//	do_restore=0|1                非 airplane 且 AP_STATE 存在：rm AP_STATE + "left airplane mode" 日志
//	do_restore_disabled=0|1       do_restore 且 AIRPLANE_RESTORE=0：只 log "restore disabled"
//	do_radio_on_wifi/bt/data      do_restore 且 restore 开启且 AP_STATE wifi/bt/data=1 → airplane_radio_on
//	do_restore_hotspot=0|1        do_restore && restore 开启 && owner=manual && RESTORE_HOTSPOT=1 &&
//	                              hotspot 当前 off → log + enable_hotspot + rm OWNED
//	do_restore_hotspot_already=0|1 同上但 hotspot 已开 → 只 log "hotspot is already back on"
//
// 退出码：
//   - 0：决策完成（stdout 总是可解析）；
//   - 2：参数/枚举非法（stderr 有原因、无 stdout）→ daemon.sh 回落旧 shell 分支；
//   - 1：写 stdout 失败（stderr 有原因）。
//
// 纯函数、只标准库：不 exec 命令、不读写任何状态文件（AP_STATE / 电池状态 / 热点状态都由 shell 读取后传布尔/枚举）。
package main

import (
	"fmt"
	"os"
	"strings"
)

// 阶段枚举（对应旧 shell 的五个落点：airplane_guard 接管 / force 早退 / suspend hold 早退 /
// suspend 清除后继续 / 正常条件检查）。
const (
	daphasePhaseAirplane    = "airplane"
	daphasePhaseForce       = "force"
	daphasePhaseSuspendHold = "suspend_hold"
	daphasePhaseNormal      = "normal"
)

// 电池状态枚举：只认 Discharging（与旧 `case "$(cat .../battery/status)" in Discharging)` 一致）；
// 其余值一律按旧 `*)` 分支（suspend hold）。shell 把 sysfs 原值映射到这些枚举（其它 → unknown）。
const (
	daphaseBatteryDischarging = "discharging"
	daphaseBatteryCharging    = "charging"
	daphaseBatteryFull        = "full"
	daphaseBatteryNotCharging = "not-charging"
	daphaseBatteryUnknown     = "unknown"
)

// AP_STATE owner 枚举（旧快照只会写 ours/manual/off；shell 对未知原值统一归一为 off 传入，
// 原值仍由 shell 的 restore 日志原样回显）。
const (
	daphaseOwnerOff    = "off"
	daphaseOwnerManual = "manual"
	daphaseOwnerOurs   = "ours"
)

// daphaseState 是一次决策的全部输入（与 daemon.sh 主循环变量/文件读取一一对应）：
//
//	AirplaneOn ↔ airplane_on；AirplaneGuard ↔ AIRPLANE_GUARD == 1；
//	AirplaneOff* ↔ AIRPLANE_OFF_* == 1；AirplaneRestore ↔ AIRPLANE_RESTORE == 1；
//	AirplaneRestoreHotspot ↔ AIRPLANE_RESTORE_HOTSPOT == 1；
//	AP* ↔ AP_STATE 快照（APState = 文件存在；owner 归一为 off|manual|ours；wifi/bt/data == 1）；
//	Force ↔ [ -f FORCE_FILE ]；Suspend ↔ [ -f SUSPEND_FILE ]；
//	BatteryStatus ↔ /sys/class/power_supply/battery/status 归一；
//	Owned ↔ [ -f OWNED ]；HotspotOn ↔ is_hotspot_on。
type daphaseState struct {
	AirplaneOn             bool
	AirplaneGuard          bool
	AirplaneOffHotspot     bool
	AirplaneOffWifi        bool
	AirplaneOffBTO         bool
	AirplaneOffData        bool
	AirplaneRestore        bool
	AirplaneRestoreHotspot bool

	APState bool
	APOwner string
	APWifi  bool
	APBTO   bool
	APData  bool

	Force         bool
	Suspend       bool
	BatteryStatus string
	Owned         bool
	HotspotOn     bool
}

// daphaseDecision 是纯决策结果：phase + 15 个 do_* 标志（字段名 ↔ KV key ↔ daemon.sh 的 DAPHASE_GO_DO_*）。
// 所有 bool 都输出 0|1；不同 phase 下只有对应的标志可为 1（见 decideDaphase / helper 自洽校验）。
type daphaseDecision struct {
	Phase                   string
	DoClearAir              bool
	DoClearSuspend          bool
	DoSnapshot              bool
	DoDisableHotspot        bool
	DoAirManual             bool
	DoRadioOffWifi          bool
	DoRadioOffBTO           bool
	DoRadioOffData          bool
	DoRestore               bool
	DoRestoreDisabled       bool
	DoRadioOnWifi           bool
	DoRadioOnBTO            bool
	DoRadioOnData           bool
	DoRestoreHotspot        bool
	DoRestoreHotspotAlready bool
}

// decideDaphase 是纯决策函数，逐分支对齐旧 daemon.sh（实际顺序 airplane > force > suspend > normal）。
// 不读文件、不看环境、不 exec。
//
// 顺序（与旧代码一致）：
//  1. airplane：AirplaneGuard==1 && AirplaneOn → phase=airplane，后续 force/suspend 不再看
//     （旧 airplane_guard 返回 0 后直接 continue）；热点关不关只看 hotspot_on 与
//     (airplane_off_hotspot || owned || force)；radio off 标志 = AIRPLANE_OFF_*。
//  2. 非 airplane：旧 airplane_guard 的非接管分支一定先清 air 去重状态 + airplane_restore
//     （AP_STATE 存在才真正 restore；manual/restore_hotspot/hotspot_on 决定是否 enable/已开/无操作）。
//  3. force：旧代码在 suspend 之前检查 FORCE_FILE → phase=force（即使 SUSPEND_FILE 存在也不清不 hold）。
//  4. suspend：仅非 force。电池 Discharging → 清 SUSPEND_FILE 并落入 normal（旧 case 的 Discharging
//     分支 break 出 case，继续执行正常检查）；否则 suspend_hold，hotspot_on && owned → disable。
//  5. 其它 → normal。
func decideDaphase(st daphaseState) daphaseDecision {
	d := daphaseDecision{Phase: daphasePhaseNormal}

	// ---- 1. 飞行模式守护（最高优先；旧 airplane_guard 的接管分支）----
	if st.AirplaneGuard && st.AirplaneOn {
		d.Phase = daphasePhaseAirplane
		d.DoSnapshot = true
		if st.HotspotOn {
			// 旧：if [ "${AIRPLANE_OFF_HOTSPOT:-1}" = "1" ] || [ -f "$OWNED" ] || [ -f "$FORCE_FILE" ]。
			// 注意：这里用 force 输入（旧代码在判断时现读 FORCE_FILE）；不是 phase=force。
			if st.AirplaneOffHotspot || st.Owned || st.Force {
				d.DoDisableHotspot = true
			} else {
				d.DoAirManual = true
			}
		}
		d.DoRadioOffWifi = st.AirplaneOffWifi
		d.DoRadioOffBTO = st.AirplaneOffBTO
		d.DoRadioOffData = st.AirplaneOffData
		return d
	}

	// ---- 2. 非 airplane：清 air 去重状态 + airplane_restore（旧 airplane_guard 的 return 1 分支）----
	d.DoClearAir = true
	if st.APState {
		d.DoRestore = true
		if !st.AirplaneRestore {
			// 旧：rm AP_STATE + "left airplane mode" 日志后，AIRPLANE_RESTORE != 1 → log + return 0。
			d.DoRestoreDisabled = true
		} else {
			d.DoRadioOnWifi = st.APWifi
			d.DoRadioOnBTO = st.APBTO
			d.DoRadioOnData = st.APData
			if st.APOwner == daphaseOwnerManual && st.AirplaneRestoreHotspot {
				if st.HotspotOn {
					d.DoRestoreHotspotAlready = true
				} else {
					d.DoRestoreHotspot = true
				}
			}
		}
	}

	// ---- 3. 强制模式（旧：在 SUSPEND_FILE 之前检查；force 存在时不清 suspend、不 hold）----
	if st.Force {
		d.Phase = daphasePhaseForce
		return d
	}

	// ---- 4. 空闲挂起（仅非 force）----
	if st.Suspend {
		if st.BatteryStatus == daphaseBatteryDischarging {
			// 旧 case 的 Discharging 分支：rm SUSPEND_FILE + log，随后落入正常检查（不是 continue）。
			d.Phase = daphasePhaseNormal
			d.DoClearSuspend = true
		} else {
			d.Phase = daphasePhaseSuspendHold
			// 旧：if is_hotspot_on && [ -f "$OWNED" ]; then disable_hotspot; fi（无 airplane 参数）。
			d.DoDisableHotspot = st.HotspotOn && st.Owned
		}
		return d
	}

	// ---- 5. 正常 ----
	d.Phase = daphasePhaseNormal
	return d
}

// daphaseOptions 是 daphase CLI 的输入（flags 解析结果；字段与 daphaseState 一一对应）。
// 单独留一层是为了让默认值（对齐 daemon.sh 的 `${VAR:-1}` 等）集中在 defaultDaphaseOptions。
type daphaseOptions struct {
	AirplaneOn             bool
	AirplaneGuard          bool
	AirplaneOffHotspot     bool
	AirplaneOffWifi        bool
	AirplaneOffBTO         bool
	AirplaneOffData        bool
	AirplaneRestore        bool
	AirplaneRestoreHotspot bool
	APState                bool
	APOwner                string
	APWifi                 bool
	APBTO                  bool
	APData                 bool
	Force                  bool
	Suspend                bool
	BatteryStatus          string
	Owned                  bool
	HotspotOn              bool
}

// defaultDaphaseOptions 对齐旧 shell 的默认/缺省语义：
//   - AIRPLANE_GUARD / AIRPLANE_OFF_* / AIRPLANE_RESTORE / AIRPLANE_RESTORE_HOTSPOT 缺省都是 1
//     （旧 `${VAR:-1} = 1`；只有精确等于 "1" 才生效，shell 已把 "==1" 归一成 0|1 传入）；
//   - 其余开关默认 0/false；APOwner 默认 off（无快照）；battery 默认 unknown（非 discharging → hold）。
func defaultDaphaseOptions() daphaseOptions {
	return daphaseOptions{
		AirplaneGuard:          true,
		AirplaneOffHotspot:     true,
		AirplaneOffWifi:        true,
		AirplaneOffBTO:         true,
		AirplaneOffData:        true,
		AirplaneRestore:        true,
		AirplaneRestoreHotspot: true,
		APOwner:                daphaseOwnerOff,
		BatteryStatus:          daphaseBatteryUnknown,
	}
}

func (o daphaseOptions) state() daphaseState {
	return daphaseState{
		AirplaneOn:             o.AirplaneOn,
		AirplaneGuard:          o.AirplaneGuard,
		AirplaneOffHotspot:     o.AirplaneOffHotspot,
		AirplaneOffWifi:        o.AirplaneOffWifi,
		AirplaneOffBTO:         o.AirplaneOffBTO,
		AirplaneOffData:        o.AirplaneOffData,
		AirplaneRestore:        o.AirplaneRestore,
		AirplaneRestoreHotspot: o.AirplaneRestoreHotspot,
		APState:                o.APState,
		APOwner:                o.APOwner,
		APWifi:                 o.APWifi,
		APBTO:                  o.APBTO,
		APData:                 o.APData,
		Force:                  o.Force,
		Suspend:                o.Suspend,
		BatteryStatus:          o.BatteryStatus,
		Owned:                  o.Owned,
		HotspotOn:              o.HotspotOn,
	}
}

func parseDaphaseBool(name, v string) (bool, error) {
	switch v {
	case "0":
		return false, nil
	case "1":
		return true, nil
	default:
		return false, fmt.Errorf("invalid %s %q (want 0|1)", name, v)
	}
}

func validDaphaseBattery(v string) bool {
	switch v {
	case daphaseBatteryDischarging, daphaseBatteryCharging, daphaseBatteryFull,
		daphaseBatteryNotCharging, daphaseBatteryUnknown:
		return true
	}
	return false
}

func validDaphaseOwner(v string) bool {
	switch v {
	case daphaseOwnerOff, daphaseOwnerManual, daphaseOwnerOurs:
		return true
	}
	return false
}

// parseDaphaseArgs 解析 `ah-netd daphase ...` 参数；全部 flag 有默认值（见 defaultDaphaseOptions）。
// 支持 `--flag value` 与 `--flag=value`；未知 flag / 缺值 / 非 0|1 / 坏枚举 → error（CLI exit 2）。
func parseDaphaseArgs(args []string) (daphaseOptions, error) {
	o := defaultDaphaseOptions()
	for i := 0; i < len(args); i++ {
		a := args[i]
		name := a
		inline := ""
		hasInline := false
		if j := strings.IndexByte(a, '='); j >= 0 && strings.HasPrefix(a, "--") {
			name = a[:j]
			inline = a[j+1:]
			hasInline = true
		}
		val := func() (string, error) {
			if hasInline {
				return inline, nil
			}
			if i+1 >= len(args) {
				return "", fmt.Errorf("missing value for %s", name)
			}
			i++
			return args[i], nil
		}
		setBool := func(dst *bool) error {
			v, err := val()
			if err != nil {
				return err
			}
			b, err := parseDaphaseBool(name, v)
			if err != nil {
				return err
			}
			*dst = b
			return nil
		}
		switch name {
		case "--airplane-on":
			if err := setBool(&o.AirplaneOn); err != nil {
				return o, err
			}
		case "--airplane-guard":
			if err := setBool(&o.AirplaneGuard); err != nil {
				return o, err
			}
		case "--airplane-off-hotspot":
			if err := setBool(&o.AirplaneOffHotspot); err != nil {
				return o, err
			}
		case "--airplane-off-wifi":
			if err := setBool(&o.AirplaneOffWifi); err != nil {
				return o, err
			}
		case "--airplane-off-bt":
			if err := setBool(&o.AirplaneOffBTO); err != nil {
				return o, err
			}
		case "--airplane-off-data":
			if err := setBool(&o.AirplaneOffData); err != nil {
				return o, err
			}
		case "--airplane-restore":
			if err := setBool(&o.AirplaneRestore); err != nil {
				return o, err
			}
		case "--airplane-restore-hotspot":
			if err := setBool(&o.AirplaneRestoreHotspot); err != nil {
				return o, err
			}
		case "--ap-state":
			if err := setBool(&o.APState); err != nil {
				return o, err
			}
		case "--ap-owner":
			v, err := val()
			if err != nil {
				return o, err
			}
			if !validDaphaseOwner(v) {
				return o, fmt.Errorf("invalid --ap-owner %q (want off|manual|ours)", v)
			}
			o.APOwner = v
		case "--ap-wifi":
			if err := setBool(&o.APWifi); err != nil {
				return o, err
			}
		case "--ap-bt":
			if err := setBool(&o.APBTO); err != nil {
				return o, err
			}
		case "--ap-data":
			if err := setBool(&o.APData); err != nil {
				return o, err
			}
		case "--force":
			if err := setBool(&o.Force); err != nil {
				return o, err
			}
		case "--suspend":
			if err := setBool(&o.Suspend); err != nil {
				return o, err
			}
		case "--battery-status":
			v, err := val()
			if err != nil {
				return o, err
			}
			if !validDaphaseBattery(v) {
				return o, fmt.Errorf("invalid --battery-status %q (want discharging|charging|full|not-charging|unknown)", v)
			}
			o.BatteryStatus = v
		case "--owned":
			if err := setBool(&o.Owned); err != nil {
				return o, err
			}
		case "--hotspot-on":
			if err := setBool(&o.HotspotOn); err != nil {
				return o, err
			}
		default:
			return o, fmt.Errorf("unknown argument %q", a)
		}
	}
	return o, nil
}

func daphaseBoolInt(b bool) int {
	if b {
		return 1
	}
	return 0
}

// formatDaphaseResult 输出固定 16 行 KV（trailing newline；顺序固定，helper 按行解析）：
//
//	phase=<4 枚举>\n do_clear_air=<0|1>\n ...（见文件头）...
func formatDaphaseResult(d daphaseDecision) string {
	var b strings.Builder
	fmt.Fprintf(&b, "phase=%s\n", d.Phase)
	fmt.Fprintf(&b, "do_clear_air=%d\n", daphaseBoolInt(d.DoClearAir))
	fmt.Fprintf(&b, "do_clear_suspend=%d\n", daphaseBoolInt(d.DoClearSuspend))
	fmt.Fprintf(&b, "do_snapshot=%d\n", daphaseBoolInt(d.DoSnapshot))
	fmt.Fprintf(&b, "do_disable_hotspot=%d\n", daphaseBoolInt(d.DoDisableHotspot))
	fmt.Fprintf(&b, "do_air_manual=%d\n", daphaseBoolInt(d.DoAirManual))
	fmt.Fprintf(&b, "do_radio_off_wifi=%d\n", daphaseBoolInt(d.DoRadioOffWifi))
	fmt.Fprintf(&b, "do_radio_off_bt=%d\n", daphaseBoolInt(d.DoRadioOffBTO))
	fmt.Fprintf(&b, "do_radio_off_data=%d\n", daphaseBoolInt(d.DoRadioOffData))
	fmt.Fprintf(&b, "do_restore=%d\n", daphaseBoolInt(d.DoRestore))
	fmt.Fprintf(&b, "do_restore_disabled=%d\n", daphaseBoolInt(d.DoRestoreDisabled))
	fmt.Fprintf(&b, "do_radio_on_wifi=%d\n", daphaseBoolInt(d.DoRadioOnWifi))
	fmt.Fprintf(&b, "do_radio_on_bt=%d\n", daphaseBoolInt(d.DoRadioOnBTO))
	fmt.Fprintf(&b, "do_radio_on_data=%d\n", daphaseBoolInt(d.DoRadioOnData))
	fmt.Fprintf(&b, "do_restore_hotspot=%d\n", daphaseBoolInt(d.DoRestoreHotspot))
	fmt.Fprintf(&b, "do_restore_hotspot_already=%d\n", daphaseBoolInt(d.DoRestoreHotspotAlready))
	return b.String()
}

// runDaphaseCLI 处理 `ah-netd daphase ...`：
//   - 0：决策完成，stdout 固定 16 行 KV 总是可解析；
//   - 1：写 stdout 失败（stderr 有原因）；
//   - 2：参数错（stderr 有原因、无 stdout）→ daemon.sh 回落旧 shell 分支。
func runDaphaseCLI(args []string) int {
	o, err := parseDaphaseArgs(args)
	if err != nil {
		fmt.Fprintf(os.Stderr, "daphase: %v\n", err)
		return 2
	}
	res := decideDaphase(o.state())
	if _, err := os.Stdout.WriteString(formatDaphaseResult(res)); err != nil {
		fmt.Fprintf(os.Stderr, "daphase: %v\n", err)
		return 1
	}
	return 0
}
