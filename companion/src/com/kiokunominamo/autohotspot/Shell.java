package com.kiokunominamo.autohotspot;

import java.io.BufferedReader;
import java.io.InputStreamReader;

/** 以 root 跑命令的小工具 */
final class Shell {

    /** 模块 id（= /data/adb/modules/<id>） */
    static final String MODULE_ID = "auto_hotspot";
    /** 模块名，只用于任务标题；与 module.prop 的 name 不同也无妨 */
    static final String MODULE_NAME = "Kioku Hotspot";

    /**
     * 打开 WebUI 的完整命令。
     *
     * KernelSU Next 的 WebUIActivity 不解析 kernelsu:// 深链，onCreate 里只读：
     *   getStringExtra("id")   -> 为空就 finishAndRemoveTask()
     *   getStringExtra("name") -> 为空也 finishAndRemoveTask()
     * 少一个就是"点开一闪就没了"。
     */
    static final String CMD_OPEN =
            "am start -n com.rifsxd.ksunext/.ui.webui.WebUIActivity"
                    + " --es id " + MODULE_ID
                    + " --es name \"" + MODULE_NAME + "\"";

    private Shell() {}

    static void openWebUi() {
        run(CMD_OPEN);
    }

    /** 后台执行，不要结果 */
    static void run(final String cmd) {
        new Thread(new Runnable() {
            @Override
            public void run() {
                try {
                    Process p = Runtime.getRuntime().exec(new String[]{"su", "-c", cmd});
                    BufferedReader r = new BufferedReader(new InputStreamReader(p.getErrorStream()));
                    while (r.readLine() != null) { /* 丢掉 */ }
                    p.waitFor();
                } catch (Exception ignored) {
                }
            }
        }).start();
    }

    /** 同步执行并返回 stderr / 退出码（给前台 Activity 用，好提示用户） */
    static Result runForResult(String cmd) {
        Result res = new Result();
        try {
            Process p = Runtime.getRuntime().exec(new String[]{"su", "-c", cmd});
            StringBuilder sb = new StringBuilder();
            BufferedReader r = new BufferedReader(new InputStreamReader(p.getErrorStream()));
            String line;
            while ((line = r.readLine()) != null) {
                if (sb.length() < 400) sb.append(line).append('\n');
            }
            res.err = sb.toString().trim();
            res.code = p.waitFor();
        } catch (Exception e) {
            res.code = -1;
            res.err = e.getClass().getSimpleName();
        }
        return res;
    }

    static final class Result {
        int code;
        String err = "";
    }
}
