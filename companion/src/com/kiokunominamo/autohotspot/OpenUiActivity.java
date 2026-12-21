package com.kiokunominamo.autohotspot;

import android.app.Activity;
import android.content.Intent;
import android.os.Bundle;
import android.widget.Toast;

import java.io.File;
import java.io.InputStreamReader;

/**
 * 桌面图标 / 应用抽屉点开时：以 root 拉起管理器的 WebUI。
 *
 * 为什么要 root：
 *   KernelSU Next 的 WebUIActivity 是 exported=false，普通应用和 shell 都起不来，
 *   只有 uid 0 可以（实测：root 成功，uid 2000 被 "not exported" 拒）。
 * 为什么第一次要手动授权：
 *   KernelSU Next 对未授权应用直接隐藏 /system/bin/su，连 exec 都失败，
 *   所以拿不到权限时这里会引导去管理器打开开关，之后每次都是秒开。
 */
public class OpenUiActivity extends Activity {

    private static final String MANAGER_PKG = "com.rifsxd.ksunext";

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        new Thread(new Runnable() {
            @Override
            public void run() {
                final String err = tryOpen();
                runOnUiThread(new Runnable() {
                    @Override
                    public void run() {
                        if (NEED_ROOT.equals(err)) {
                            Toast.makeText(OpenUiActivity.this,
                                    "需要 root：请在 KernelSU 里给「kioku hotspot」打开开关",
                                    Toast.LENGTH_LONG).show();
                            openManager();
                        } else if (err != null) {
                            Toast.makeText(OpenUiActivity.this, err, Toast.LENGTH_LONG).show();
                        }
                        finish();
                    }
                });
            }
        }).start();
    }

    private void openManager() {
        try {
            Intent i = getPackageManager().getLaunchIntentForPackage(MANAGER_PKG);
            if (i != null) {
                i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                startActivity(i);
                Toast.makeText(this, "请在「超级用户」里给「kioku hotspot」打开开关，之后图标就能直接开 WebUI",
                        Toast.LENGTH_LONG).show();
            }
        } catch (Exception ignored) {
        }
    }

    /** 特殊标记：没有 root，需要引导用户去管理器授权 */
    private static final String NEED_ROOT = "\u0000need-root";

    /** @return null 表示已拉起，否则返回给用户看的提示 */
    private String tryOpen() {
        if (!new File("/system/bin/su").exists()) return NEED_ROOT;

        Shell.Result r = Shell.runForResult(Shell.CMD_OPEN);
        if (r.code == 0) return null;

        String msg = r.err == null ? "" : r.err;
        if (msg.contains("SecurityException") || msg.contains("not exported")) {
            return "打开失败：管理器拒绝了这个调用";
        }
        if (msg.isEmpty()) return NEED_ROOT;
        return msg.length() > 160 ? msg.substring(0, 160) : msg;
    }
}
