// src/ahnetd/daphase_test.go —— ah-netd daphase（1.99 / Go 阶段 3b）单测
//
// 覆盖：默认 flags、flags 解析与坏参/坏枚举、airplane guard / airplane restore 全分支、
// force 优先于 suspend、suspend discharging 清除→normal、suspend hold disable、normal、
// 固定 16 行 KV 顺序/格式、CLI exit 0/2（参数错无 stdout）、main.go 子命令派发；
// 以及与旧 shell 逐分支直译参照的 **全量差分**（2^16 × 3 owner × 5 battery = 983040 组）。
package main

import (
	"strings"
	"testing"
)

// ---------------- 公共小工具 ----------------

// daphaseTestState 构造一份「与 daemon.sh 默认值一致」的状态，再按 mut 覆写。
// 默认值对齐 defaultDaphaseOptions：guard/off_*/restore/restore_hotspot 全是 1，owner=off，battery=unknown。
func daphaseTestState(mut func(*daphaseState)) daphaseState {
	st := daphaseState{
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
	if mut != nil {
		mut(&st)
	}
	return st
}

type daphaseCase struct {
	name string
	in   daphaseState
	want daphaseDecision
}

func checkDaphaseCases(t *testing.T, cases []daphaseCase) {
	t.Helper()
	for _, c := range cases {
		c := c
		t.Run(c.name, func(t *testing.T) {
			got := decideDaphase(c.in)
			if got != c.want {
				t.Errorf("decideDaphase(%+v):\n got  %+v\n want %+v", c.in, got, c.want)
			}
		})
	}
}

// daphaseWantKVKeys 是契约里的 16 行 KV 顺序（phase + 15 个 do_*）。
var daphaseWantKVKeys = []string{
	"phase",
	"do_clear_air",
	"do_clear_suspend",
	"do_snapshot",
	"do_disable_hotspot",
	"do_air_manual",
	"do_radio_off_wifi",
	"do_radio_off_bt",
	"do_radio_off_data",
	"do_restore",
	"do_restore_disabled",
	"do_radio_on_wifi",
	"do_radio_on_bt",
	"do_radio_on_data",
	"do_restore_hotspot",
	"do_restore_hotspot_already",
}

// daphaseDecisionFlags 把决策里的 15 个 bool 映射成 KV key（仅测试用）。
func daphaseDecisionFlags(d daphaseDecision) map[string]bool {
	return map[string]bool{
		"do_clear_air":               d.DoClearAir,
		"do_clear_suspend":           d.DoClearSuspend,
		"do_snapshot":                d.DoSnapshot,
		"do_disable_hotspot":         d.DoDisableHotspot,
		"do_air_manual":              d.DoAirManual,
		"do_radio_off_wifi":          d.DoRadioOffWifi,
		"do_radio_off_bt":            d.DoRadioOffBTO,
		"do_radio_off_data":          d.DoRadioOffData,
		"do_restore":                 d.DoRestore,
		"do_restore_disabled":        d.DoRestoreDisabled,
		"do_radio_on_wifi":           d.DoRadioOnWifi,
		"do_radio_on_bt":             d.DoRadioOnBTO,
		"do_radio_on_data":           d.DoRadioOnData,
		"do_restore_hotspot":         d.DoRestoreHotspot,
		"do_restore_hotspot_already": d.DoRestoreHotspotAlready,
	}
}

var daphaseTestOwners = []string{daphaseOwnerOff, daphaseOwnerManual, daphaseOwnerOurs}
var daphaseTestBatteries = []string{
	daphaseBatteryDischarging, daphaseBatteryCharging, daphaseBatteryFull,
	daphaseBatteryNotCharging, daphaseBatteryUnknown,
}

// daphaseStateFromMask 把 16 个 bool 位 + owner/battery 下标还原成 daphaseState（穷举用）。
func daphaseStateFromMask(mask, ownerIdx, batIdx int) daphaseState {
	b := func(bit uint) bool { return mask&(1<<bit) != 0 }
	return daphaseState{
		AirplaneOn:             b(0),
		AirplaneGuard:          b(1),
		AirplaneOffHotspot:     b(2),
		AirplaneOffWifi:        b(3),
		AirplaneOffBTO:         b(4),
		AirplaneOffData:        b(5),
		AirplaneRestore:        b(6),
		AirplaneRestoreHotspot: b(7),
		APState:                b(8),
		APWifi:                 b(9),
		APBTO:                  b(10),
		APData:                 b(11),
		Force:                  b(12),
		Suspend:                b(13),
		Owned:                  b(14),
		HotspotOn:              b(15),
		APOwner:                daphaseTestOwners[ownerIdx],
		BatteryStatus:          daphaseTestBatteries[batIdx],
	}
}

// ---------------- 参数解析 / 默认值 ----------------

func TestParseDaphaseArgs(t *testing.T) {
	// 空 args → 全部默认：guard/off_*/restore/restore_hotspot=1；owner=off；battery=unknown；其余 false。
	o, err := parseDaphaseArgs(nil)
	if err != nil {
		t.Fatalf("nil args: err=%v", err)
	}
	if o != defaultDaphaseOptions() {
		t.Fatalf("nil args: got %+v want default %+v", o, defaultDaphaseOptions())
	}

	// 完整输入（空格形式）：19 个字段逐个落位。
	o, err = parseDaphaseArgs([]string{
		"--airplane-on", "1",
		"--airplane-guard", "0",
		"--airplane-off-hotspot", "0",
		"--airplane-off-wifi", "1",
		"--airplane-off-bt", "0",
		"--airplane-off-data", "1",
		"--airplane-restore", "0",
		"--airplane-restore-hotspot", "1",
		"--ap-state", "1",
		"--ap-owner", "manual",
		"--ap-wifi", "1",
		"--ap-bt", "0",
		"--ap-data", "1",
		"--force", "1",
		"--suspend", "1",
		"--battery-status", "discharging",
		"--owned", "1",
		"--hotspot-on", "0",
	})
	if err != nil {
		t.Fatalf("full args: err=%v", err)
	}
	want := daphaseOptions{
		AirplaneOn: true, AirplaneGuard: false, AirplaneOffHotspot: false,
		AirplaneOffWifi: true, AirplaneOffBTO: false, AirplaneOffData: true,
		AirplaneRestore: false, AirplaneRestoreHotspot: true,
		APState: true, APOwner: daphaseOwnerManual, APWifi: true, APBTO: false, APData: true,
		Force: true, Suspend: true, BatteryStatus: daphaseBatteryDischarging,
		Owned: true, HotspotOn: false,
	}
	if o != want {
		t.Fatalf("full args:\n got  %+v\n want %+v", o, want)
	}

	// --flag=value 形式 + 全部 0。
	o, err = parseDaphaseArgs([]string{
		"--airplane-on=0", "--airplane-guard=0", "--airplane-off-hotspot=0", "--airplane-off-wifi=0",
		"--airplane-off-bt=0", "--airplane-off-data=0", "--airplane-restore=0", "--airplane-restore-hotspot=0",
		"--ap-state=0", "--ap-owner=ours", "--ap-wifi=0", "--ap-bt=0", "--ap-data=0",
		"--force=0", "--suspend=0", "--battery-status=not-charging", "--owned=0", "--hotspot-on=0",
	})
	if err != nil {
		t.Fatalf("inline args: err=%v", err)
	}
	want = daphaseOptions{APOwner: daphaseOwnerOurs, BatteryStatus: daphaseBatteryNotCharging}
	if o != want {
		t.Fatalf("inline args:\n got  %+v\n want %+v", o, want)
	}

	// 所有 --ap-owner 枚举值都接受；所有 --battery-status 枚举值都接受。
	for _, owner := range daphaseTestOwners {
		o, err = parseDaphaseArgs([]string{"--ap-owner", owner})
		if err != nil || o.APOwner != owner {
			t.Errorf("--ap-owner %q: o=%+v err=%v", owner, o, err)
		}
	}
	for _, bat := range daphaseTestBatteries {
		o, err = parseDaphaseArgs([]string{"--battery-status", bat})
		if err != nil || o.BatteryStatus != bat {
			t.Errorf("--battery-status %q: o=%+v err=%v", bat, o, err)
		}
	}

	// 重复 flag：后一个生效（简单覆盖，不累加）。
	o, err = parseDaphaseArgs([]string{"--force", "1", "--force", "0", "--airplane-on=1", "--airplane-on=0"})
	if err != nil {
		t.Fatalf("repeated flags: err=%v", err)
	}
	if o.Force || o.AirplaneOn {
		t.Errorf("repeated flags: last should win, got %+v", o)
	}

	// 非法参数/枚举：全部必须报错（CLI exit 2）。
	bad := [][]string{
		{"--airplane-on"},         // 缺值
		{"--airplane-on", "2"},    // 越界
		{"--airplane-on", "-1"},   // 负数
		{"--airplane-on", "yes"},  // 非 0|1
		{"--airplane-on", "true"}, // 非 0|1
		{"--airplane-on", ""},     // 空
		{"--airplane-on=2"},       // inline 坏值
		{"--airplane-on="},        // inline 空
		{"--airplane-guard", "2"},
		{"--airplane-guard", "off"},
		{"--airplane-off-hotspot", "2"},
		{"--airplane-off-wifi", "2"},
		{"--airplane-off-bt", "2"},
		{"--airplane-off-data", "2"},
		{"--airplane-restore", "2"},
		{"--airplane-restore-hotspot", "2"},
		{"--ap-state", "2"},
		{"--ap-owner", "root"},
		{"--ap-owner", ""},
		{"--ap-owner", "MANUAL"}, // 大小写敏感
		{"--ap-owner"},
		{"--ap-owner=root"},
		{"--ap-wifi", "2"},
		{"--ap-bt", "2"},
		{"--ap-data", "2"},
		{"--force", "2"},
		{"--force", "true"},
		{"--force", "00"},
		{"--force"},
		{"--suspend", "-1"},
		{"--suspend", "1.0"},
		{"--battery-status", "Discharging"}, // 旧 shell 只认首字母大写；CLI 枚举小写
		{"--battery-status", "not_charging"},
		{"--battery-status", "unknown "},
		{"--battery-status", ""},
		{"--battery-status"},
		{"--battery-status=charging0"},
		{"--owned", "2"},
		{"--owned", "yes"},
		{"--hotspot-on", "2"},
		{"--hotspot-on", "-1"},
		{"--hotspot-on", ""},
		{"--bogus"},
		{"--bogus", "1"},
		{"--bogus=1"},
		{"extra"},
		{"--force", "1", "extra"},
		{"--force", "--owned"}, // 缺值：把下一个 flag 当值 → 非法 bool
		{"--ap-owner", "--force"},
		{"-h"},
		{"--"},
	}
	for _, args := range bad {
		if o, err := parseDaphaseArgs(args); err == nil {
			t.Errorf("bad args %q: expected error, got %+v", strings.Join(args, " "), o)
		}
	}
}

func TestDaphaseDefaults(t *testing.T) {
	o := defaultDaphaseOptions()
	if !o.AirplaneGuard || !o.AirplaneOffHotspot || !o.AirplaneOffWifi || !o.AirplaneOffBTO ||
		!o.AirplaneOffData || !o.AirplaneRestore || !o.AirplaneRestoreHotspot {
		t.Errorf("default *-on/restore flags should all be true: %+v", o)
	}
	if o.AirplaneOn || o.APState || o.APWifi || o.APBTO || o.APData || o.Force || o.Suspend || o.Owned || o.HotspotOn {
		t.Errorf("default state flags should all be false: %+v", o)
	}
	if o.APOwner != daphaseOwnerOff {
		t.Errorf("default --ap-owner = %q, want off", o.APOwner)
	}
	if o.BatteryStatus != daphaseBatteryUnknown {
		t.Errorf("default --battery-status = %q, want unknown", o.BatteryStatus)
	}

	// 默认（空 args）决策：guard=1 但 airplane_on=0 → 非 airplane，清 air 去重状态后走 normal。
	d := decideDaphase(o.state())
	want := daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true}
	if d != want {
		t.Errorf("default decision: got %+v want %+v", d, want)
	}

	// 只给 --airplane-on 1：其余默认 → airplane 接管：snapshot + 默认关三射频；热点默认关 → 不 disable。
	o.AirplaneOn = true
	d = decideDaphase(o.state())
	want = daphaseDecision{
		Phase: daphasePhaseAirplane, DoSnapshot: true,
		DoRadioOffWifi: true, DoRadioOffBTO: true, DoRadioOffData: true,
	}
	if d != want {
		t.Errorf("defaults + airplane-on: got %+v want %+v", d, want)
	}
}

// ---------------- 1. airplane guard 全分支 ----------------

func TestDaphaseAirplaneGuard(t *testing.T) {
	checkDaphaseCases(t, []daphaseCase{
		{
			"guard+on：接管（snapshot + 默认关三射频）；热点关 → 不 disable/manual",
			daphaseTestState(func(s *daphaseState) { s.AirplaneOn = true }),
			daphaseDecision{Phase: daphasePhaseAirplane, DoSnapshot: true,
				DoRadioOffWifi: true, DoRadioOffBTO: true, DoRadioOffData: true},
		},
		{
			"guard+on+热点开：默认 off_hotspot=1 → disable + 关三射频",
			daphaseTestState(func(s *daphaseState) { s.AirplaneOn = true; s.HotspotOn = true }),
			daphaseDecision{Phase: daphasePhaseAirplane, DoSnapshot: true, DoDisableHotspot: true,
				DoRadioOffWifi: true, DoRadioOffBTO: true, DoRadioOffData: true},
		},
		{
			"guard+on+热点开+OFF_HOTSPOT=0 且非 owned/force → 手开保留（air_manual）",
			daphaseTestState(func(s *daphaseState) {
				s.AirplaneOn = true
				s.HotspotOn = true
				s.AirplaneOffHotspot = false
			}),
			daphaseDecision{Phase: daphasePhaseAirplane, DoSnapshot: true, DoAirManual: true,
				DoRadioOffWifi: true, DoRadioOffBTO: true, DoRadioOffData: true},
		},
		{
			"guard+on+热点开+OFF_HOTSPOT=0+owned → 仍然 disable（owned 触发）",
			daphaseTestState(func(s *daphaseState) {
				s.AirplaneOn = true
				s.HotspotOn = true
				s.AirplaneOffHotspot = false
				s.Owned = true
			}),
			daphaseDecision{Phase: daphasePhaseAirplane, DoSnapshot: true, DoDisableHotspot: true,
				DoRadioOffWifi: true, DoRadioOffBTO: true, DoRadioOffData: true},
		},
		{
			"guard+on+热点开+OFF_HOTSPOT=0+force → disable（force 只参与 disable 条件，phase 仍 airplane）",
			daphaseTestState(func(s *daphaseState) {
				s.AirplaneOn = true
				s.HotspotOn = true
				s.AirplaneOffHotspot = false
				s.Force = true
			}),
			daphaseDecision{Phase: daphasePhaseAirplane, DoSnapshot: true, DoDisableHotspot: true,
				DoRadioOffWifi: true, DoRadioOffBTO: true, DoRadioOffData: true},
		},
		{
			"guard+on+热点开+OFF_HOTSPOT=0+非 owned/force+热点开 → air_manual（不 disable）",
			daphaseTestState(func(s *daphaseState) {
				s.AirplaneOn = true
				s.HotspotOn = true
				s.AirplaneOffHotspot = false
				s.Owned = false
				s.Force = false
			}),
			daphaseDecision{Phase: daphasePhaseAirplane, DoSnapshot: true, DoAirManual: true,
				DoRadioOffWifi: true, DoRadioOffBTO: true, DoRadioOffData: true},
		},
		{
			"guard+on：radio off 只按 AIRPLANE_OFF_* 各旗标（仅 bt）",
			daphaseTestState(func(s *daphaseState) {
				s.AirplaneOn = true
				s.AirplaneOffWifi = false
				s.AirplaneOffBTO = true
				s.AirplaneOffData = false
			}),
			daphaseDecision{Phase: daphasePhaseAirplane, DoSnapshot: true, DoRadioOffBTO: true},
		},
		{
			"guard+on：OFF_* 全 0 → 不关任何射频；热点开且 OFF_HOTSPOT=0 → air_manual",
			daphaseTestState(func(s *daphaseState) {
				s.AirplaneOn = true
				s.HotspotOn = true
				s.AirplaneOffHotspot = false
				s.AirplaneOffWifi = false
				s.AirplaneOffBTO = false
				s.AirplaneOffData = false
			}),
			daphaseDecision{Phase: daphasePhaseAirplane, DoSnapshot: true, DoAirManual: true},
		},
		{
			"guard+on+force+suspend+discharging → 仍 airplane；不 clear air/suspend、不 restore",
			daphaseTestState(func(s *daphaseState) {
				s.AirplaneOn = true
				s.HotspotOn = true
				s.Force = true
				s.Suspend = true
				s.BatteryStatus = daphaseBatteryDischarging
			}),
			daphaseDecision{Phase: daphasePhaseAirplane, DoSnapshot: true, DoDisableHotspot: true,
				DoRadioOffWifi: true, DoRadioOffBTO: true, DoRadioOffData: true},
		},
		{
			"guard+on+AP_STATE 存在 → 不做 airplane_restore（不碰 AP_STATE / 不 radio_on / 不 restore_hotspot）",
			daphaseTestState(func(s *daphaseState) {
				s.AirplaneOn = true
				s.APState = true
				s.APOwner = daphaseOwnerManual
				s.APWifi = true
				s.APBTO = true
				s.APData = true
			}),
			daphaseDecision{Phase: daphasePhaseAirplane, DoSnapshot: true,
				DoRadioOffWifi: true, DoRadioOffBTO: true, DoRadioOffData: true},
		},
		{
			"guard=0 且 airplane_on=1 → 不接管：clear_air + normal",
			daphaseTestState(func(s *daphaseState) { s.AirplaneOn = true; s.AirplaneGuard = false }),
			daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true},
		},
		{
			"airplane_on=0（guard 默认 1）→ 不接管：clear_air + normal",
			daphaseTestState(nil),
			daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true},
		},
		{
			"guard=0+airplane_on=1+force → 非 airplane，phase=force",
			daphaseTestState(func(s *daphaseState) {
				s.AirplaneOn = true
				s.AirplaneGuard = false
				s.Force = true
			}),
			daphaseDecision{Phase: daphasePhaseForce, DoClearAir: true},
		},
		{
			"guard=0+airplane_on=1+AP_STATE manual → 走非接管分支：clear_air + restore + 手开热点恢复",
			daphaseTestState(func(s *daphaseState) {
				s.AirplaneOn = true
				s.AirplaneGuard = false
				s.APState = true
				s.APOwner = daphaseOwnerManual
				s.APWifi = true
			}),
			daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true, DoRestore: true,
				DoRadioOnWifi: true, DoRestoreHotspot: true},
		},
	})
}

// ---------------- 2. airplane restore 全分支 ----------------

func TestDaphaseAirplaneRestore(t *testing.T) {
	checkDaphaseCases(t, []daphaseCase{
		{
			"AP_STATE 不存在 → 不 restore（no-op）",
			daphaseTestState(func(s *daphaseState) {
				s.APOwner = daphaseOwnerManual
				s.AirplaneRestoreHotspot = true
			}),
			daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true},
		},
		{
			"AP_STATE 存在+restore+owner=manual+三射频快照 1+热点关 → 恢复三射频 + 重开手动热点",
			daphaseTestState(func(s *daphaseState) {
				s.APState = true
				s.APOwner = daphaseOwnerManual
				s.APWifi = true
				s.APBTO = true
				s.APData = true
			}),
			daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true, DoRestore: true,
				DoRadioOnWifi: true, DoRadioOnBTO: true, DoRadioOnData: true, DoRestoreHotspot: true},
		},
		{
			"AP_STATE 存在+owner=manual+热点已开 → hotspot already（不 enable）",
			daphaseTestState(func(s *daphaseState) {
				s.APState = true
				s.APOwner = daphaseOwnerManual
				s.APWifi = true
				s.APBTO = true
				s.APData = true
				s.HotspotOn = true
			}),
			daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true, DoRestore: true,
				DoRadioOnWifi: true, DoRadioOnBTO: true, DoRadioOnData: true, DoRestoreHotspotAlready: true},
		},
		{
			"AP_STATE+owner=manual+RESTORE_HOTSPOT=0 → 恢复快照射频，不重开热点",
			daphaseTestState(func(s *daphaseState) {
				s.APState = true
				s.APOwner = daphaseOwnerManual
				s.AirplaneRestoreHotspot = false
				s.APWifi = true
				s.APData = true
			}),
			daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true, DoRestore: true,
				DoRadioOnWifi: true, DoRadioOnData: true},
		},
		{
			"AP_STATE+owner=ours → 只恢复快照射频，不碰热点（非 manual）",
			daphaseTestState(func(s *daphaseState) {
				s.APState = true
				s.APOwner = daphaseOwnerOurs
				s.APWifi = true
				s.HotspotOn = false
			}),
			daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true, DoRestore: true,
				DoRadioOnWifi: true},
		},
		{
			"AP_STATE+owner=off → 只恢复快照射频，不碰热点",
			daphaseTestState(func(s *daphaseState) {
				s.APState = true
				s.APOwner = daphaseOwnerOff
				s.APBTO = true
				s.HotspotOn = false
			}),
			daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true, DoRestore: true,
				DoRadioOnBTO: true},
		},
		{
			"AP_STATE+owner=manual+快照三射频全 0 → 只 rm AP_STATE + 重开手动热点",
			daphaseTestState(func(s *daphaseState) {
				s.APState = true
				s.APOwner = daphaseOwnerManual
			}),
			daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true, DoRestore: true,
				DoRestoreHotspot: true},
		},
		{
			"AP_STATE+AIRPLANE_RESTORE=0 → rm AP_STATE + restore_disabled；不 radio_on、不重开热点",
			daphaseTestState(func(s *daphaseState) {
				s.APState = true
				s.APOwner = daphaseOwnerManual
				s.APWifi = true
				s.APBTO = true
				s.APData = true
				s.AirplaneRestore = false
				s.HotspotOn = false
			}),
			daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true, DoRestore: true, DoRestoreDisabled: true},
		},
		{
			"AP_STATE+AIRPLANE_RESTORE=0+热点已开 → 仍 restore_disabled（不 Already）",
			daphaseTestState(func(s *daphaseState) {
				s.APState = true
				s.APOwner = daphaseOwnerManual
				s.APWifi = true
				s.AirplaneRestore = false
				s.HotspotOn = true
			}),
			daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true, DoRestore: true, DoRestoreDisabled: true},
		},
		{
			"AP_STATE+force → 先带出 restore 标志，再 phase=force（force 仍走原块）",
			daphaseTestState(func(s *daphaseState) {
				s.APState = true
				s.APOwner = daphaseOwnerManual
				s.APWifi = true
				s.Force = true
			}),
			daphaseDecision{Phase: daphasePhaseForce, DoClearAir: true, DoRestore: true,
				DoRadioOnWifi: true, DoRestoreHotspot: true},
		},
		{
			"AP_STATE+force+AIRPLANE_RESTORE=0 → restore_disabled + phase=force",
			daphaseTestState(func(s *daphaseState) {
				s.APState = true
				s.APOwner = daphaseOwnerManual
				s.APWifi = true
				s.AirplaneRestore = false
				s.Force = true
			}),
			daphaseDecision{Phase: daphasePhaseForce, DoClearAir: true, DoRestore: true, DoRestoreDisabled: true},
		},
		{
			"AP_STATE+suspend+discharging → 带 restore 标志 + clear_suspend + 落 normal",
			daphaseTestState(func(s *daphaseState) {
				s.APState = true
				s.APOwner = daphaseOwnerManual
				s.APWifi = true
				s.Suspend = true
				s.BatteryStatus = daphaseBatteryDischarging
			}),
			daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true, DoClearSuspend: true, DoRestore: true,
				DoRadioOnWifi: true, DoRestoreHotspot: true},
		},
		{
			"AP_STATE+suspend+charging+热点开+owned → restore 标志（already）+ suspend_hold disable",
			daphaseTestState(func(s *daphaseState) {
				s.APState = true
				s.APOwner = daphaseOwnerManual
				s.APWifi = true
				s.Suspend = true
				s.BatteryStatus = daphaseBatteryCharging
				s.HotspotOn = true
				s.Owned = true
			}),
			daphaseDecision{Phase: daphasePhaseSuspendHold, DoClearAir: true, DoRestore: true,
				DoRadioOnWifi: true, DoRestoreHotspotAlready: true, DoDisableHotspot: true},
		},
	})
}

// ---------------- 3. force 优先于 suspend ----------------

func TestDaphaseForcePriority(t *testing.T) {
	checkDaphaseCases(t, []daphaseCase{
		{
			"force+suspend+charging+热点开 owned → phase=force；不清 suspend、不 hold-disable",
			daphaseTestState(func(s *daphaseState) {
				s.Force = true
				s.Suspend = true
				s.BatteryStatus = daphaseBatteryCharging
				s.HotspotOn = true
				s.Owned = true
			}),
			daphaseDecision{Phase: daphasePhaseForce, DoClearAir: true},
		},
		{
			"force+suspend+discharging → phase=force；不 clear_suspend（旧 force 分支先于 SUSPEND_FILE）",
			daphaseTestState(func(s *daphaseState) {
				s.Force = true
				s.Suspend = true
				s.BatteryStatus = daphaseBatteryDischarging
				s.HotspotOn = true
				s.Owned = true
			}),
			daphaseDecision{Phase: daphasePhaseForce, DoClearAir: true},
		},
		{
			"force+suspend+full → phase=force",
			daphaseTestState(func(s *daphaseState) {
				s.Force = true
				s.Suspend = true
				s.BatteryStatus = daphaseBatteryFull
			}),
			daphaseDecision{Phase: daphasePhaseForce, DoClearAir: true},
		},
		{
			"force+suspend+unknown → phase=force",
			daphaseTestState(func(s *daphaseState) {
				s.Force = true
				s.Suspend = true
				s.BatteryStatus = daphaseBatteryUnknown
			}),
			daphaseDecision{Phase: daphasePhaseForce, DoClearAir: true},
		},
		{
			"force 单独存在 → phase=force + clear_air",
			daphaseTestState(func(s *daphaseState) { s.Force = true }),
			daphaseDecision{Phase: daphasePhaseForce, DoClearAir: true},
		},
		{
			"force+热点开 owned（无 suspend）→ phase=force；不在这里 disable（force 块自己处理）",
			daphaseTestState(func(s *daphaseState) {
				s.Force = true
				s.HotspotOn = true
				s.Owned = true
			}),
			daphaseDecision{Phase: daphasePhaseForce, DoClearAir: true},
		},
		{
			"airplane（guard+on）优先于 force → phase=airplane；不 clear_air",
			daphaseTestState(func(s *daphaseState) {
				s.AirplaneOn = true
				s.Force = true
				s.HotspotOn = true
				s.Owned = true
			}),
			daphaseDecision{Phase: daphasePhaseAirplane, DoSnapshot: true, DoDisableHotspot: true,
				DoRadioOffWifi: true, DoRadioOffBTO: true, DoRadioOffData: true},
		},
		{
			"guard=0+on=1+force → 非 airplane → phase=force",
			daphaseTestState(func(s *daphaseState) {
				s.AirplaneOn = true
				s.AirplaneGuard = false
				s.Force = true
			}),
			daphaseDecision{Phase: daphasePhaseForce, DoClearAir: true},
		},
		{
			"force+suspend+discharging+AP_STATE=0 → 只 clear_air + force（不 clear_suspend）",
			daphaseTestState(func(s *daphaseState) {
				s.Force = true
				s.Suspend = true
				s.BatteryStatus = daphaseBatteryDischarging
			}),
			daphaseDecision{Phase: daphasePhaseForce, DoClearAir: true},
		},
	})
}

// ---------------- 4. suspend hold / discharging 清除 ----------------

func TestDaphaseSuspend(t *testing.T) {
	checkDaphaseCases(t, []daphaseCase{
		{
			"suspend+discharging+热点开 owned → clear_suspend 后落 normal；不 disable",
			daphaseTestState(func(s *daphaseState) {
				s.Suspend = true
				s.BatteryStatus = daphaseBatteryDischarging
				s.HotspotOn = true
				s.Owned = true
			}),
			daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true, DoClearSuspend: true},
		},
		{
			"suspend+discharging+热点开 manual → clear_suspend → normal；不 disable",
			daphaseTestState(func(s *daphaseState) {
				s.Suspend = true
				s.BatteryStatus = daphaseBatteryDischarging
				s.HotspotOn = true
				s.Owned = false
			}),
			daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true, DoClearSuspend: true},
		},
		{
			"suspend+charging+热点开 owned → suspend_hold + disable",
			daphaseTestState(func(s *daphaseState) {
				s.Suspend = true
				s.BatteryStatus = daphaseBatteryCharging
				s.HotspotOn = true
				s.Owned = true
			}),
			daphaseDecision{Phase: daphasePhaseSuspendHold, DoClearAir: true, DoDisableHotspot: true},
		},
		{
			"suspend+charging+热点开 非 owned → suspend_hold；不 disable",
			daphaseTestState(func(s *daphaseState) {
				s.Suspend = true
				s.BatteryStatus = daphaseBatteryCharging
				s.HotspotOn = true
				s.Owned = false
			}),
			daphaseDecision{Phase: daphasePhaseSuspendHold, DoClearAir: true},
		},
		{
			"suspend+charging+热点关 owned → suspend_hold；不 disable",
			daphaseTestState(func(s *daphaseState) {
				s.Suspend = true
				s.BatteryStatus = daphaseBatteryCharging
				s.HotspotOn = false
				s.Owned = true
			}),
			daphaseDecision{Phase: daphasePhaseSuspendHold, DoClearAir: true},
		},
		{
			"suspend+full+热点开 owned → suspend_hold + disable（非 discharging 一律 hold）",
			daphaseTestState(func(s *daphaseState) {
				s.Suspend = true
				s.BatteryStatus = daphaseBatteryFull
				s.HotspotOn = true
				s.Owned = true
			}),
			daphaseDecision{Phase: daphasePhaseSuspendHold, DoClearAir: true, DoDisableHotspot: true},
		},
		{
			"suspend+not-charging+热点开 owned → suspend_hold + disable",
			daphaseTestState(func(s *daphaseState) {
				s.Suspend = true
				s.BatteryStatus = daphaseBatteryNotCharging
				s.HotspotOn = true
				s.Owned = true
			}),
			daphaseDecision{Phase: daphasePhaseSuspendHold, DoClearAir: true, DoDisableHotspot: true},
		},
		{
			"suspend+unknown（默认）+热点开 owned → suspend_hold + disable",
			daphaseTestState(func(s *daphaseState) {
				s.Suspend = true
				s.HotspotOn = true
				s.Owned = true
			}),
			daphaseDecision{Phase: daphasePhaseSuspendHold, DoClearAir: true, DoDisableHotspot: true},
		},
		{
			"suspend=0+discharging → normal；不 clear_suspend",
			daphaseTestState(func(s *daphaseState) {
				s.BatteryStatus = daphaseBatteryDischarging
				s.HotspotOn = true
				s.Owned = true
			}),
			daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true},
		},
		{
			"suspend=0+charging+热点开 owned → normal；不 disable",
			daphaseTestState(func(s *daphaseState) {
				s.BatteryStatus = daphaseBatteryCharging
				s.HotspotOn = true
				s.Owned = true
			}),
			daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true},
		},
	})
}

// ---------------- 5. normal ----------------

func TestDaphaseNormal(t *testing.T) {
	checkDaphaseCases(t, []daphaseCase{
		{
			"全默认（airplane_on=0）→ normal + clear_air",
			daphaseTestState(nil),
			daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true},
		},
		{
			"normal+热点开 owned → normal + clear_air；不 disable",
			daphaseTestState(func(s *daphaseState) {
				s.HotspotOn = true
				s.Owned = true
			}),
			daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true},
		},
		{
			"normal+热点开 owned+discharging（无 suspend）→ normal + clear_air；不 clear_suspend",
			daphaseTestState(func(s *daphaseState) {
				s.HotspotOn = true
				s.Owned = true
				s.BatteryStatus = daphaseBatteryDischarging
			}),
			daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true},
		},
		{
			"normal+airplane_on=0+AP_STATE=0+force=0+suspend=0 → 仅 clear_air",
			daphaseTestState(func(s *daphaseState) {
				s.AirplaneOffHotspot = false
				s.AirplaneOffWifi = false
				s.AirplaneOffBTO = false
				s.AirplaneOffData = false
				s.AirplaneRestore = false
				s.AirplaneRestoreHotspot = false
				s.APOwner = daphaseOwnerManual
				s.HotspotOn = true
				s.Owned = true
				s.BatteryStatus = daphaseBatteryDischarging
			}),
			daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true},
		},
	})
}

// ---------------- 汇总状态表（主路径速查） ----------------

func TestDaphaseStateTable(t *testing.T) {
	checkDaphaseCases(t, []daphaseCase{
		{
			"airplane>force>suspend>normal：airplane 接管",
			daphaseTestState(func(s *daphaseState) {
				s.AirplaneOn = true
				s.Force = true
				s.Suspend = true
				s.BatteryStatus = daphaseBatteryDischarging
				s.HotspotOn = true
				s.Owned = true
			}),
			daphaseDecision{Phase: daphasePhaseAirplane, DoSnapshot: true, DoDisableHotspot: true,
				DoRadioOffWifi: true, DoRadioOffBTO: true, DoRadioOffData: true},
		},
		{
			"airplane>force>suspend>normal：force 优先于 suspend（charging）",
			daphaseTestState(func(s *daphaseState) {
				s.Force = true
				s.Suspend = true
				s.BatteryStatus = daphaseBatteryCharging
				s.HotspotOn = true
				s.Owned = true
			}),
			daphaseDecision{Phase: daphasePhaseForce, DoClearAir: true},
		},
		{
			"airplane>force>suspend>normal：force 优先于 suspend（discharging，不清 suspend）",
			daphaseTestState(func(s *daphaseState) {
				s.Force = true
				s.Suspend = true
				s.BatteryStatus = daphaseBatteryDischarging
			}),
			daphaseDecision{Phase: daphasePhaseForce, DoClearAir: true},
		},
		{
			"airplane>force>suspend>normal：suspend hold → disable owned 热点",
			daphaseTestState(func(s *daphaseState) {
				s.Suspend = true
				s.BatteryStatus = daphaseBatteryCharging
				s.HotspotOn = true
				s.Owned = true
			}),
			daphaseDecision{Phase: daphasePhaseSuspendHold, DoClearAir: true, DoDisableHotspot: true},
		},
		{
			"airplane>force>suspend>normal：suspend discharging → clear + normal",
			daphaseTestState(func(s *daphaseState) {
				s.Suspend = true
				s.BatteryStatus = daphaseBatteryDischarging
				s.HotspotOn = true
				s.Owned = true
			}),
			daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true, DoClearSuspend: true},
		},
		{
			"airplane>force>suspend>normal：normal",
			daphaseTestState(func(s *daphaseState) { s.HotspotOn = true; s.Owned = true }),
			daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true},
		},
	})
}

// ---------------- 旧 shell 逐分支直译参照 + 全量差分 ----------------

// oldShellDaphaseRef 是旧 daemon.sh 顺序的逐分支直译（独立于 decideDaphase 的写法）：
//
//	airplane_guard 接管 → return/continue；
//	否则 rm air + airplane_restore（AP_STATE 存在才动；restore 关闭只 log）；
//	if [ -f FORCE_FILE ] → force（先于 SUSPEND_FILE）；
//	if [ -f SUSPEND_FILE ] → Discharging: rm + 落入 normal；否则 hold + (hotspot_on && owned → disable)；
//	否则 normal。
func oldShellDaphaseRef(st daphaseState) daphaseDecision {
	d := daphaseDecision{Phase: daphasePhaseNormal}

	// old airplane_guard: takeover branch.
	if st.AirplaneGuard && st.AirplaneOn {
		d.Phase = daphasePhaseAirplane
		d.DoSnapshot = true
		if st.HotspotOn {
			if st.AirplaneOffHotspot || st.Owned || st.Force {
				d.DoDisableHotspot = true
			} else {
				d.DoAirManual = true
			}
		}
		if st.AirplaneOffWifi {
			d.DoRadioOffWifi = true
		}
		if st.AirplaneOffBTO {
			d.DoRadioOffBTO = true
		}
		if st.AirplaneOffData {
			d.DoRadioOffData = true
		}
		return d
	}

	// old non-takeover branch: rm STATE_DIR/air*, then airplane_restore.
	d.DoClearAir = true
	if st.APState {
		d.DoRestore = true
		if st.AirplaneRestore {
			if st.APWifi {
				d.DoRadioOnWifi = true
			}
			if st.APBTO {
				d.DoRadioOnBTO = true
			}
			if st.APData {
				d.DoRadioOnData = true
			}
			if st.APOwner == daphaseOwnerManual && st.AirplaneRestoreHotspot {
				if st.HotspotOn {
					d.DoRestoreHotspotAlready = true
				} else {
					d.DoRestoreHotspot = true
				}
			}
		} else {
			d.DoRestoreDisabled = true
		}
	}

	// old: FORCE_FILE 在 SUSPEND_FILE 之前。
	if st.Force {
		d.Phase = daphasePhaseForce
		return d
	}

	// old: SUSPEND_FILE。Discharging 分支删除文件后落回正常检查，不是 continue。
	if st.Suspend {
		if st.BatteryStatus == daphaseBatteryDischarging {
			d.Phase = daphasePhaseNormal
			d.DoClearSuspend = true
		} else {
			d.Phase = daphasePhaseSuspendHold
			if st.HotspotOn && st.Owned {
				d.DoDisableHotspot = true
			}
		}
		return d
	}

	d.Phase = daphasePhaseNormal
	return d
}

func TestDaphaseMatchesOldShellSemantics(t *testing.T) {
	const masks = 1 << 16
	count, diffs := 0, 0
	for mask := 0; mask < masks; mask++ {
		for oi := range daphaseTestOwners {
			for bi := range daphaseTestBatteries {
				st := daphaseStateFromMask(mask, oi, bi)
				got := decideDaphase(st)
				want := oldShellDaphaseRef(st)
				count++
				if got != want {
					diffs++
					if diffs <= 10 {
						t.Errorf("differential mismatch (mask=%d owner=%s battery=%s):\n st   %+v\n got  %+v\n want %+v",
							mask, st.APOwner, st.BatteryStatus, st, got, want)
					}
				}
			}
		}
	}
	if count != masks*len(daphaseTestOwners)*len(daphaseTestBatteries) {
		t.Fatalf("differential count = %d, want %d", count, masks*len(daphaseTestOwners)*len(daphaseTestBatteries))
	}
	if diffs != 0 {
		t.Fatalf("daphase old/new differential: %d cases, %d diffs", count, diffs)
	}
	t.Logf("daphase old/new differential: %d cases, %d diffs", count, diffs)
}

// ---------------- 独立不变量（全矩阵） ----------------

// daphaseInvariantErr 返回空串表示满足；否则返回简短原因。
func daphaseInvariantErr(st daphaseState, d daphaseDecision) string {
	switch d.Phase {
	case daphasePhaseAirplane, daphasePhaseForce, daphasePhaseSuspendHold, daphasePhaseNormal:
	default:
		return "phase not in enum"
	}

	isAirplane := st.AirplaneGuard && st.AirplaneOn
	wantPhase := daphasePhaseNormal
	switch {
	case isAirplane:
		wantPhase = daphasePhaseAirplane
	case st.Force:
		wantPhase = daphasePhaseForce
	case st.Suspend && st.BatteryStatus != daphaseBatteryDischarging:
		wantPhase = daphasePhaseSuspendHold
	}
	if d.Phase != wantPhase {
		return "phase mismatch vs priority airplane>force>suspend>normal"
	}
	if d.DoClearAir != !isAirplane {
		return "do_clear_air must be !airplane"
	}
	if d.DoSnapshot != isAirplane {
		return "do_snapshot must be airplane-only"
	}
	if d.DoClearSuspend != (!isAirplane && !st.Force && st.Suspend && st.BatteryStatus == daphaseBatteryDischarging) {
		return "do_clear_suspend mismatch"
	}
	wantDisable := (isAirplane && st.HotspotOn && (st.AirplaneOffHotspot || st.Owned || st.Force)) ||
		(wantPhase == daphasePhaseSuspendHold && st.HotspotOn && st.Owned)
	if d.DoDisableHotspot != wantDisable {
		return "do_disable_hotspot mismatch"
	}
	wantManual := isAirplane && st.HotspotOn && !(st.AirplaneOffHotspot || st.Owned || st.Force)
	if d.DoAirManual != wantManual {
		return "do_air_manual mismatch"
	}
	if d.DoRadioOffWifi != (isAirplane && st.AirplaneOffWifi) {
		return "do_radio_off_wifi mismatch"
	}
	if d.DoRadioOffBTO != (isAirplane && st.AirplaneOffBTO) {
		return "do_radio_off_bt mismatch"
	}
	if d.DoRadioOffData != (isAirplane && st.AirplaneOffData) {
		return "do_radio_off_data mismatch"
	}
	wantRestore := !isAirplane && st.APState
	if d.DoRestore != wantRestore {
		return "do_restore mismatch"
	}
	if d.DoRestoreDisabled != (wantRestore && !st.AirplaneRestore) {
		return "do_restore_disabled mismatch"
	}
	restoreOn := wantRestore && st.AirplaneRestore
	if d.DoRadioOnWifi != (restoreOn && st.APWifi) {
		return "do_radio_on_wifi mismatch"
	}
	if d.DoRadioOnBTO != (restoreOn && st.APBTO) {
		return "do_radio_on_bt mismatch"
	}
	if d.DoRadioOnData != (restoreOn && st.APData) {
		return "do_radio_on_data mismatch"
	}
	manualRestore := restoreOn && st.APOwner == daphaseOwnerManual && st.AirplaneRestoreHotspot
	if d.DoRestoreHotspot != (manualRestore && !st.HotspotOn) {
		return "do_restore_hotspot mismatch"
	}
	if d.DoRestoreHotspotAlready != (manualRestore && st.HotspotOn) {
		return "do_restore_hotspot_already mismatch"
	}

	// 互斥 / 组合不变量。
	if d.DoDisableHotspot && d.DoAirManual {
		return "disable_hotspot and air_manual both set"
	}
	if d.DoRestoreHotspot && d.DoRestoreHotspotAlready {
		return "restore_hotspot and restore_hotspot_already both set"
	}
	if d.DoRestoreDisabled && (d.DoRadioOnWifi || d.DoRadioOnBTO || d.DoRadioOnData ||
		d.DoRestoreHotspot || d.DoRestoreHotspotAlready) {
		return "restore_disabled with restore radio/hotspot action"
	}
	if d.Phase != daphasePhaseAirplane && (d.DoSnapshot || d.DoAirManual || d.DoRadioOffWifi || d.DoRadioOffBTO || d.DoRadioOffData) {
		return "airplane-only flag set outside airplane"
	}
	if d.Phase != daphasePhaseSuspendHold && d.DoDisableHotspot && !isAirplane {
		return "disable_hotspot outside airplane/suspend_hold"
	}
	if (d.DoRadioOnWifi || d.DoRadioOnBTO || d.DoRadioOnData || d.DoRestoreHotspot || d.DoRestoreHotspotAlready) && isAirplane {
		return "restore action set during airplane takeover"
	}
	return ""
}

func TestDaphaseInvariants(t *testing.T) {
	const masks = 1 << 16
	checked, bad := 0, 0
	for mask := 0; mask < masks; mask++ {
		for oi := range daphaseTestOwners {
			for bi := range daphaseTestBatteries {
				st := daphaseStateFromMask(mask, oi, bi)
				d := decideDaphase(st)
				checked++
				if msg := daphaseInvariantErr(st, d); msg != "" {
					bad++
					if bad <= 10 {
						t.Errorf("invariant violated: %s\n st=%+v\n d=%+v", msg, st, d)
					}
				}
			}
		}
	}
	if checked != masks*len(daphaseTestOwners)*len(daphaseTestBatteries) {
		t.Fatalf("invariant checked = %d", checked)
	}
	if bad != 0 {
		t.Fatalf("daphase invariants: %d checked, %d violations", checked, bad)
	}
	t.Logf("daphase invariants: %d checked, 0 violations", checked)
}

// ---------------- KV 格式 ----------------

func TestFormatDaphaseResult(t *testing.T) {
	// 全 1 决策：逐位核对 16 行 key 顺序与 bool→0|1 映射（不是由 decide 生成，防格式化错位）。
	d := daphaseDecision{
		Phase:                   daphasePhaseSuspendHold,
		DoClearAir:              true,
		DoClearSuspend:          true,
		DoSnapshot:              true,
		DoDisableHotspot:        true,
		DoAirManual:             true,
		DoRadioOffWifi:          true,
		DoRadioOffBTO:           true,
		DoRadioOffData:          true,
		DoRestore:               true,
		DoRestoreDisabled:       true,
		DoRadioOnWifi:           true,
		DoRadioOnBTO:            true,
		DoRadioOnData:           true,
		DoRestoreHotspot:        true,
		DoRestoreHotspotAlready: true,
	}
	want := "phase=suspend_hold\n" +
		"do_clear_air=1\n" +
		"do_clear_suspend=1\n" +
		"do_snapshot=1\n" +
		"do_disable_hotspot=1\n" +
		"do_air_manual=1\n" +
		"do_radio_off_wifi=1\n" +
		"do_radio_off_bt=1\n" +
		"do_radio_off_data=1\n" +
		"do_restore=1\n" +
		"do_restore_disabled=1\n" +
		"do_radio_on_wifi=1\n" +
		"do_radio_on_bt=1\n" +
		"do_radio_on_data=1\n" +
		"do_restore_hotspot=1\n" +
		"do_restore_hotspot_already=1\n"
	if got := formatDaphaseResult(d); got != want {
		t.Errorf("all-true format:\n got  %q\n want %q", got, want)
	}

	// 全 0（除 phase）：16 行，顺序固定，trailing newline 恰好 1 个。
	zero := formatDaphaseResult(daphaseDecision{Phase: daphasePhaseNormal})
	if !strings.HasSuffix(zero, "\n") || strings.HasSuffix(zero, "\n\n") {
		t.Errorf("zero output must end with exactly one newline: %q", zero)
	}
	lines := strings.Split(strings.TrimSuffix(zero, "\n"), "\n")
	if len(lines) != 16 {
		t.Fatalf("zero output lines = %d, want 16: %q", len(lines), zero)
	}
	for i, key := range daphaseWantKVKeys {
		wantLine := key + "=0"
		if key == "phase" {
			wantLine = "phase=normal"
		}
		if lines[i] != wantLine {
			t.Errorf("line %d = %q, want %q", i, lines[i], wantLine)
		}
	}

	// 每个字段单独置 true：只对应那一行变 1（查错位/串行）。
	fields := []struct {
		key string
		set func(*daphaseDecision)
	}{
		{"do_clear_air", func(d *daphaseDecision) { d.DoClearAir = true }},
		{"do_clear_suspend", func(d *daphaseDecision) { d.DoClearSuspend = true }},
		{"do_snapshot", func(d *daphaseDecision) { d.DoSnapshot = true }},
		{"do_disable_hotspot", func(d *daphaseDecision) { d.DoDisableHotspot = true }},
		{"do_air_manual", func(d *daphaseDecision) { d.DoAirManual = true }},
		{"do_radio_off_wifi", func(d *daphaseDecision) { d.DoRadioOffWifi = true }},
		{"do_radio_off_bt", func(d *daphaseDecision) { d.DoRadioOffBTO = true }},
		{"do_radio_off_data", func(d *daphaseDecision) { d.DoRadioOffData = true }},
		{"do_restore", func(d *daphaseDecision) { d.DoRestore = true }},
		{"do_restore_disabled", func(d *daphaseDecision) { d.DoRestoreDisabled = true }},
		{"do_radio_on_wifi", func(d *daphaseDecision) { d.DoRadioOnWifi = true }},
		{"do_radio_on_bt", func(d *daphaseDecision) { d.DoRadioOnBTO = true }},
		{"do_radio_on_data", func(d *daphaseDecision) { d.DoRadioOnData = true }},
		{"do_restore_hotspot", func(d *daphaseDecision) { d.DoRestoreHotspot = true }},
		{"do_restore_hotspot_already", func(d *daphaseDecision) { d.DoRestoreHotspotAlready = true }},
	}
	if len(fields) != len(daphaseWantKVKeys)-1 {
		t.Fatalf("field table = %d, want %d", len(fields), len(daphaseWantKVKeys)-1)
	}
	for _, f := range fields {
		one := daphaseDecision{Phase: daphasePhaseNormal}
		f.set(&one)
		out := formatDaphaseResult(one)
		ls := strings.Split(strings.TrimSuffix(out, "\n"), "\n")
		if len(ls) != 16 {
			t.Errorf("%s: lines = %d, want 16", f.key, len(ls))
			continue
		}
		ones := 0
		for i, line := range ls {
			if line == daphaseWantKVKeys[i]+"=1" {
				ones++
				if daphaseWantKVKeys[i] != f.key {
					t.Errorf("%s single-true: set line %q, want only %q", f.key, line, f.key)
				}
			} else if i > 0 && line != daphaseWantKVKeys[i]+"=0" {
				t.Errorf("%s single-true: unexpected line %d %q", f.key, i, line)
			}
		}
		if ones != 1 {
			t.Errorf("%s single-true: %d lines are 1, want 1", f.key, ones)
		}
	}

	// 每个 phase 字面量原样输出。
	for _, p := range []string{daphasePhaseAirplane, daphasePhaseForce, daphasePhaseSuspendHold, daphasePhaseNormal} {
		if got := formatDaphaseResult(daphaseDecision{Phase: p}); !strings.HasPrefix(got, "phase="+p+"\n") {
			t.Errorf("phase %q: output prefix = %q", p, strings.SplitN(got, "\n", 2)[0])
		}
	}
}

// ---------------- 枚举覆盖 ----------------

func TestDaphaseEnumCovered(t *testing.T) {
	const masks = 1 << 16
	seenPhase := map[string]bool{}
	seenFlag := map[string]bool{}
	for mask := 0; mask < masks; mask++ {
		for oi := range daphaseTestOwners {
			for bi := range daphaseTestBatteries {
				d := decideDaphase(daphaseStateFromMask(mask, oi, bi))
				seenPhase[d.Phase] = true
				for k, on := range daphaseDecisionFlags(d) {
					if on {
						seenFlag[k] = true
					}
				}
			}
		}
	}
	for _, p := range []string{daphasePhaseAirplane, daphasePhaseForce, daphasePhaseSuspendHold, daphasePhaseNormal} {
		if !seenPhase[p] {
			t.Errorf("phase %q never produced by decision matrix", p)
		}
	}
	if len(seenPhase) != 4 {
		t.Errorf("seen phases = %d, want 4: %v", len(seenPhase), seenPhase)
	}
	flags := daphaseDecisionFlags(daphaseDecision{})
	if len(flags) != 15 {
		t.Fatalf("do_* flag count = %d, want 15", len(flags))
	}
	for _, key := range daphaseWantKVKeys[1:] {
		if _, ok := flags[key]; !ok {
			t.Errorf("missing do flag %q in daphaseDecisionFlags", key)
		}
		if !seenFlag[key] {
			t.Errorf("do flag %q never true in decision matrix", key)
		}
	}
	for k := range seenFlag {
		if _, ok := flags[k]; !ok {
			t.Errorf("unexpected flag %q observed", k)
		}
	}
}

// ---------------- CLI 输出 / 退出码 ----------------

func TestRunDaphaseCLI(t *testing.T) {
	const rawDefault = "phase=normal\n" +
		"do_clear_air=1\n" +
		"do_clear_suspend=0\n" +
		"do_snapshot=0\n" +
		"do_disable_hotspot=0\n" +
		"do_air_manual=0\n" +
		"do_radio_off_wifi=0\n" +
		"do_radio_off_bt=0\n" +
		"do_radio_off_data=0\n" +
		"do_restore=0\n" +
		"do_restore_disabled=0\n" +
		"do_radio_on_wifi=0\n" +
		"do_radio_on_bt=0\n" +
		"do_radio_on_data=0\n" +
		"do_restore_hotspot=0\n" +
		"do_restore_hotspot_already=0\n"
	const rawAirplane = "phase=airplane\n" +
		"do_clear_air=0\n" +
		"do_clear_suspend=0\n" +
		"do_snapshot=1\n" +
		"do_disable_hotspot=1\n" +
		"do_air_manual=0\n" +
		"do_radio_off_wifi=1\n" +
		"do_radio_off_bt=1\n" +
		"do_radio_off_data=1\n" +
		"do_restore=0\n" +
		"do_restore_disabled=0\n" +
		"do_radio_on_wifi=0\n" +
		"do_radio_on_bt=0\n" +
		"do_radio_on_data=0\n" +
		"do_restore_hotspot=0\n" +
		"do_restore_hotspot_already=0\n"

	cases := []struct {
		name    string
		args    []string
		want    daphaseDecision
		rawWant string
	}{
		{
			name:    "无参数 → 默认 flags：normal + clear_air",
			args:    nil,
			want:    daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true},
			rawWant: rawDefault,
		},
		{
			name: "airplane 接管：--airplane-on 1 --hotspot-on 1（默认 off_* 全 1）",
			args: []string{"--airplane-on", "1", "--hotspot-on", "1"},
			want: daphaseDecision{Phase: daphasePhaseAirplane, DoSnapshot: true, DoDisableHotspot: true,
				DoRadioOffWifi: true, DoRadioOffBTO: true, DoRadioOffData: true},
			rawWant: rawAirplane,
		},
		{
			name: "airplane 手开保留：inline flags + OFF_HOTSPOT=0",
			args: []string{"--airplane-on=1", "--airplane-off-hotspot=0", "--hotspot-on=1"},
			want: daphaseDecision{Phase: daphasePhaseAirplane, DoSnapshot: true, DoAirManual: true,
				DoRadioOffWifi: true, DoRadioOffBTO: true, DoRadioOffData: true},
		},
		{
			name: "airplane 射频旗标混合：只关 BT",
			args: []string{"--airplane-on", "1", "--airplane-off-wifi", "0", "--airplane-off-bt", "1",
				"--airplane-off-data", "0", "--hotspot-on", "0"},
			want: daphaseDecision{Phase: daphasePhaseAirplane, DoSnapshot: true, DoRadioOffBTO: true},
		},
		{
			name: "force 优先于 suspend（charging）",
			args: []string{"--force", "1", "--suspend", "1", "--battery-status", "charging",
				"--hotspot-on", "1", "--owned", "1"},
			want: daphaseDecision{Phase: daphasePhaseForce, DoClearAir: true},
		},
		{
			name: "force 优先于 suspend（discharging 也不清 suspend）",
			args: []string{"--force", "1", "--suspend", "1", "--battery-status", "discharging"},
			want: daphaseDecision{Phase: daphasePhaseForce, DoClearAir: true},
		},
		{
			name: "suspend discharging → clear_suspend + normal（不 disable）",
			args: []string{"--suspend", "1", "--battery-status", "discharging", "--hotspot-on", "1", "--owned", "1"},
			want: daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true, DoClearSuspend: true},
		},
		{
			name: "suspend hold + owned 热点 → disable",
			args: []string{"--suspend", "1", "--battery-status", "charging", "--hotspot-on", "1", "--owned", "1"},
			want: daphaseDecision{Phase: daphasePhaseSuspendHold, DoClearAir: true, DoDisableHotspot: true},
		},
		{
			name: "suspend hold + manual 热点 → 不 disable",
			args: []string{"--suspend", "1", "--battery-status", "full", "--hotspot-on", "1"},
			want: daphaseDecision{Phase: daphasePhaseSuspendHold, DoClearAir: true},
		},
		{
			name: "suspend hold + 热点关 owned → 不 disable",
			args: []string{"--suspend", "1", "--battery-status", "not-charging", "--owned", "1"},
			want: daphaseDecision{Phase: daphasePhaseSuspendHold, DoClearAir: true},
		},
		{
			name: "suspend 默认 battery=unknown → hold",
			args: []string{"--suspend", "1", "--hotspot-on", "1", "--owned", "1"},
			want: daphaseDecision{Phase: daphasePhaseSuspendHold, DoClearAir: true, DoDisableHotspot: true},
		},
		{
			name: "airplane restore：manual + 三射频快照 + 热点关 → 恢复 + 重开",
			args: []string{"--ap-state", "1", "--ap-owner", "manual", "--ap-wifi", "1", "--ap-bt", "1", "--ap-data", "1"},
			want: daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true, DoRestore: true,
				DoRadioOnWifi: true, DoRadioOnBTO: true, DoRadioOnData: true, DoRestoreHotspot: true},
		},
		{
			name: "airplane restore：manual + 热点已开 → already",
			args: []string{"--ap-state", "1", "--ap-owner", "manual", "--ap-wifi", "1", "--ap-bt", "1",
				"--ap-data", "1", "--hotspot-on", "1"},
			want: daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true, DoRestore: true,
				DoRadioOnWifi: true, DoRadioOnBTO: true, DoRadioOnData: true, DoRestoreHotspotAlready: true},
		},
		{
			name: "airplane restore 关闭：--airplane-restore 0 → restore_disabled",
			args: []string{"--ap-state", "1", "--airplane-restore", "0", "--ap-owner", "manual",
				"--ap-wifi", "1", "--hotspot-on", "1"},
			want: daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true, DoRestore: true, DoRestoreDisabled: true},
		},
		{
			name: "airplane restore + force：restore 标志 + phase=force",
			args: []string{"--ap-state", "1", "--ap-owner", "manual", "--ap-wifi", "1", "--force", "1"},
			want: daphaseDecision{Phase: daphasePhaseForce, DoClearAir: true, DoRestore: true,
				DoRadioOnWifi: true, DoRestoreHotspot: true},
		},
		{
			name: "guard=0+airplane_on=1 → 非 airplane：normal + clear_air",
			args: []string{"--airplane-on", "1", "--airplane-guard", "0"},
			want: daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true},
		},
		{
			name: "restore_hotspot=0 → 只恢复射频，不重开手动热点",
			args: []string{"--ap-state", "1", "--ap-owner", "manual", "--ap-wifi", "1",
				"--airplane-restore-hotspot", "0"},
			want: daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true, DoRestore: true, DoRadioOnWifi: true},
		},
		{
			name: "owner=ours → 不恢复手动热点",
			args: []string{"--ap-state", "1", "--ap-owner", "ours", "--ap-bt", "1"},
			want: daphaseDecision{Phase: daphasePhaseNormal, DoClearAir: true, DoRestore: true, DoRadioOnBTO: true},
		},
		{
			name: "inline 全量：guard=0 + force + suspend + discharging → force",
			args: []string{"--airplane-on=0", "--force=1", "--suspend=1", "--battery-status=discharging",
				"--owned=1", "--hotspot-on=1"},
			want: daphaseDecision{Phase: daphasePhaseForce, DoClearAir: true},
		},
	}
	for _, c := range cases {
		c := c
		t.Run(c.name, func(t *testing.T) {
			var rc int
			out := captureProbeStdout(t, func() { rc = runDaphaseCLI(c.args) })
			if rc != 0 {
				t.Errorf("rc = %d, want 0; out=%q", rc, out)
			}
			want := c.rawWant
			if want == "" {
				want = formatDaphaseResult(c.want)
			}
			if out != want {
				t.Errorf("stdout:\n got  %q\n want %q", out, want)
			}
			// 结构契约：恰好 16 行、trailing newline、key 顺序固定、值 0|1（phase 为 4 枚举）。
			if !strings.HasSuffix(out, "\n") || strings.HasSuffix(out, "\n\n") {
				t.Errorf("stdout must end with exactly one newline: %q", out)
			}
			lines := strings.Split(strings.TrimSuffix(out, "\n"), "\n")
			if len(lines) != 16 {
				t.Fatalf("stdout lines = %d, want 16", len(lines))
			}
			for i, key := range daphaseWantKVKeys {
				prefix := key + "="
				if !strings.HasPrefix(lines[i], prefix) {
					t.Errorf("line %d = %q, want prefix %q", i, lines[i], prefix)
					continue
				}
				v := strings.TrimPrefix(lines[i], prefix)
				if key == "phase" {
					switch v {
					case daphasePhaseAirplane, daphasePhaseForce, daphasePhaseSuspendHold, daphasePhaseNormal:
					default:
						t.Errorf("bad phase value %q", v)
					}
				} else if v != "0" && v != "1" {
					t.Errorf("bad bool value %q for %s", v, key)
				}
			}
		})
	}

	// 参数/枚举非法 → exit 2 且无 stdout（daemon.sh 据此回落旧 shell 分支）。
	bad := [][]string{
		{"--airplane-on"},
		{"--airplane-on", "2"},
		{"--airplane-on", "yes"},
		{"--airplane-on", ""},
		{"--airplane-on=2"},
		{"--airplane-guard", "2"},
		{"--airplane-off-hotspot", "2"},
		{"--airplane-off-wifi", "2"},
		{"--airplane-off-bt", "2"},
		{"--airplane-off-data", "2"},
		{"--airplane-restore", "2"},
		{"--airplane-restore-hotspot", "2"},
		{"--ap-state", "2"},
		{"--ap-owner", "root"},
		{"--ap-owner", "MANUAL"},
		{"--ap-owner"},
		{"--ap-wifi", "2"},
		{"--ap-bt", "2"},
		{"--ap-data", "2"},
		{"--force", "2"},
		{"--force", "true"},
		{"--suspend", "-1"},
		{"--battery-status", "Discharging"},
		{"--battery-status", "charging0"},
		{"--battery-status"},
		{"--owned", "2"},
		{"--hotspot-on", "2"},
		{"--bogus"},
		{"--bogus=1"},
		{"extra"},
		{"--force", "1", "extra"},
	}
	for _, args := range bad {
		var rc int
		out := captureProbeStdout(t, func() { rc = runDaphaseCLI(args) })
		if rc != 2 || out != "" {
			t.Errorf("bad args %q: rc = %d, stdout = %q; want rc=2, stdout empty", strings.Join(args, " "), rc, out)
		}
	}
}

// TestDaphaseMainDispatch 验证 main.go 的 `daphase` 子命令派发（realMain 返回而非 os.Exit）。
func TestDaphaseMainDispatch(t *testing.T) {
	var rc int
	out := captureProbeStdout(t, func() { rc = realMain([]string{"daphase", "--force", "1"}) })
	if rc != 0 {
		t.Errorf("realMain daphase --force 1: rc = %d, want 0", rc)
	}
	want := formatDaphaseResult(daphaseDecision{Phase: daphasePhaseForce, DoClearAir: true})
	if out != want {
		t.Errorf("realMain daphase --force 1: stdout %q, want %q", out, want)
	}

	rc = 0
	out = captureProbeStdout(t, func() { rc = realMain([]string{"daphase", "--ap-owner", "root"}) })
	if rc != 2 || out != "" {
		t.Errorf("realMain daphase bad args: rc = %d, stdout = %q; want rc=2, empty", rc, out)
	}

	// --help 列出 daphase（并保留 hotpolicy 等旧子命令）。
	help := captureProbeStdout(t, func() { rc = realMain([]string{"--help"}) })
	if rc != 0 {
		t.Errorf("realMain --help: rc = %d, want 0", rc)
	}
	for _, sub := range []string{"daphase", "hotpolicy", "dnsstate", "vpnstate", "wakewait"} {
		if !strings.Contains(help, sub) {
			t.Errorf("--help missing subcommand %q", sub)
		}
	}
	if !strings.Contains(help, "daphase    pre-loop priority decision (airplane>force>suspend>normal)") {
		t.Errorf("--help missing daphase description line; help=%q", help)
	}
}
