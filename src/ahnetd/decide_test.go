package main

import (
	"strings"
	"testing"
)

func decideFromStrings(t *testing.T, args ...string) decideResult {
	t.Helper()
	in, err := parseDecideArgs(args)
	if err != nil {
		t.Fatalf("parseDecideArgs(%v): %v", args, err)
	}
	return decide(in)
}

func triple(r decideResult) [3]int { return [3]int{r.failOpen, r.dnsFailover, r.latch} }

// 与 tests/test_decide.sh 的矩阵逐条一致（shell 留作兜底/对照，两边必须同结果）。
func TestDecideMatrix(t *testing.T) {
	cases := []struct {
		name string
		want [3]int
		args []string
	}{
		{"健康 up", [3]int{0, 0, 0}, []string{"vpn=up", "ts_ok=1", "sb_ok=1", "dns_up=1", "dns_hint=0", "path_fails=0", "latch=0", "down_for=0"}},
		{"down 5s<10s 迟滞", [3]int{0, 1, 0}, []string{"vpn=down", "down_for=5", "delay=10", "ts_ok=1", "sb_ok=1", "dns_up=1", "path_fails=0", "latch=0"}},
		{"down 10s>=10s fail-open", [3]int{1, 1, 1}, []string{"vpn=down", "down_for=10", "delay=10", "ts_ok=1", "sb_ok=1", "dns_up=1", "path_fails=0", "latch=0"}},
		{"absent", [3]int{1, 1, 1}, []string{"vpn=absent", "ts_ok=1", "sb_ok=1", "dns_up=1", "path_fails=0", "latch=0"}},
		{"unknown", [3]int{1, 1, 1}, []string{"vpn=unknown", "ts_ok=1", "sb_ok=1", "dns_up=1", "path_fails=0", "latch=0"}},
		{"tunshare 死", [3]int{1, 1, 1}, []string{"vpn=up", "ts_ok=0", "sb_ok=1", "dns_up=1", "path_fails=0", "latch=0"}},
		{"sing-box 死", [3]int{1, 1, 1}, []string{"vpn=up", "ts_ok=1", "sb_ok=0", "dns_up=1", "path_fails=0", "latch=0"}},
		{"dns_hint", [3]int{0, 1, 0}, []string{"vpn=up", "ts_ok=1", "sb_ok=1", "dns_up=1", "dns_hint=1", "path_fails=0", "latch=0"}},
		{"5353 不活", [3]int{0, 1, 0}, []string{"vpn=up", "ts_ok=1", "sb_ok=1", "dns_up=0", "dns_hint=0", "path_fails=0", "latch=0"}},
		{"path 失败 1 次", [3]int{0, 0, 0}, []string{"vpn=up", "ts_ok=1", "sb_ok=1", "dns_up=1", "path_fails=1", "latch=0"}},
		{"path 失败 2 次", [3]int{1, 1, 1}, []string{"vpn=up", "ts_ok=1", "sb_ok=1", "dns_up=1", "path_fails=2", "latch=0"}},
		{"latch + up 全好恢复", [3]int{0, 0, 0}, []string{"vpn=up", "ts_ok=1", "sb_ok=1", "dns_up=1", "path_fails=0", "latch=1"}},
		{"latch + down 3s 保持", [3]int{1, 1, 1}, []string{"vpn=down", "down_for=3", "delay=10", "ts_ok=1", "sb_ok=1", "dns_up=1", "path_fails=0", "latch=1"}},
		{"latch + path 失败", [3]int{1, 1, 1}, []string{"vpn=up", "ts_ok=1", "sb_ok=1", "dns_up=1", "path_fails=1", "latch=1"}},
		{"latch + dns_hint", [3]int{0, 1, 0}, []string{"vpn=up", "ts_ok=1", "sb_ok=1", "dns_up=1", "dns_hint=1", "path_fails=0", "latch=1"}},
		{"非法 down_for 清洗", [3]int{0, 1, 0}, []string{"vpn=down", "down_for=abc", "delay=10", "ts_ok=1", "sb_ok=1", "dns_up=1", "path_fails=0", "latch=0"}},
	}
	for _, c := range cases {
		r := decideFromStrings(t, c.args...)
		if got := triple(r); got != c.want {
			t.Errorf("%s: got %v want %v (note=%q)", c.name, got, c.want, r.note)
		}
	}
}

func TestDecideNotesAndSanitize(t *testing.T) {
	// note 文案与 shell 一致（日志/drill 可能匹配）。
	cases := []struct {
		args []string
		note string
	}{
		{[]string{"vpn=up", "ts_ok=1", "sb_ok=1", "dns_up=1", "path_fails=0", "latch=0"}, "ok"},
		{[]string{"vpn=up", "ts_ok=1", "sb_ok=1", "dns_up=1", "path_fails=0", "latch=0", "down_for=0"}, "ok"},
		{[]string{"vpn=down", "down_for=4", "delay=10", "ts_ok=1", "sb_ok=1", "dns_up=1", "path_fails=0", "latch=0"}, "hold:vpn_down(4/10s)"},
		{[]string{"vpn=absent", "ts_ok=1", "sb_ok=1", "dns_up=1", "path_fails=0", "latch=0"}, "fail_open:vpn=absent"},
		{[]string{"vpn=weird", "ts_ok=1", "sb_ok=1", "dns_up=1", "path_fails=0", "latch=0"}, "fail_open:vpn=weird(invalid)"},
		{[]string{"vpn=up", "ts_ok=0", "sb_ok=1", "dns_up=1", "path_fails=0", "latch=0"}, "fail_open:tunshare_dead"},
		{[]string{"vpn=up", "ts_ok=1", "sb_ok=0", "dns_up=1", "path_fails=0", "latch=0"}, "fail_open:singbox_dead"},
		{[]string{"vpn=up", "ts_ok=1", "sb_ok=1", "dns_up=1", "path_fails=2", "latch=0"}, "fail_open:client_path_wrong(2)"},
		{[]string{"vpn=down", "down_for=10", "delay=10", "ts_ok=1", "sb_ok=1", "dns_up=1", "path_fails=0", "latch=0"}, "fail_open:vpn_down>=10s"},
		{[]string{"vpn=down", "down_for=3", "delay=10", "ts_ok=1", "sb_ok=1", "dns_up=1", "path_fails=0", "latch=1"}, "fail_open:latch(vpn=down path_fails=0)"},
		{[]string{"vpn=up", "ts_ok=1", "sb_ok=1", "dns_up=1", "path_fails=0", "latch=1"}, "recovered"},
	}
	for _, c := range cases {
		r := decideFromStrings(t, c.args...)
		if r.note != c.note {
			t.Errorf("args %v: note=%q want %q", c.args, r.note, c.note)
		}
	}
	// 缺失/非法参数按保守默认：vpn 缺省 unknown → hard fail-open；bit 非 0/1 → 0。
	r := decideFromStrings(t)
	if triple(r) != [3]int{1, 1, 1} || r.note != "fail_open:vpn=unknown" {
		t.Errorf("empty args = %+v", r)
	}
	r = decideFromStrings(t, "vpn=up", "ts_ok=yes", "sb_ok=1", "dns_up=1", "path_fails=0", "latch=0")
	if triple(r) != [3]int{1, 1, 1} || r.note != "fail_open:tunshare_dead" {
		t.Errorf("bad bit = %+v", r)
	}
	// 未知参数：parse 报错（CLI exit 2；decide_run 回落 shell）。
	if _, err := parseDecideArgs([]string{"bogus=1"}); err == nil {
		t.Error("unknown key should error")
	}
	if _, err := parseDecideArgs([]string{"vpn"}); err == nil {
		t.Error("arg without '=' should error")
	}
	// 输出格式固定 4 行。
	out := formatDecide(decideFromStrings(t, "vpn=up", "ts_ok=1", "sb_ok=1", "dns_up=1", "path_fails=0", "latch=0"))
	if out != "fail_open=0\ndns_failover=0\nlatch=0\nnote=ok\n" {
		t.Errorf("formatDecide = %q", out)
	}
	if len(strings.Split(strings.TrimSuffix(out, "\n"), "\n")) != 4 {
		t.Errorf("formatDecide line count wrong: %q", out)
	}
}
