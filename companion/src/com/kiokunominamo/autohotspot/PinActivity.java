package com.kiokunominamo.autohotspot;

import android.app.Activity;
import android.content.pm.PackageManager;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.widget.Toast;

/**
 * 只做一件事：请求把「Kioku Hotspot」的图标钉到桌面。
 * 由模块安装脚本 customize.sh 以 root 拉起（exported=false，root 可起）。
 */
public class PinActivity extends Activity {

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        // 通知权限兜底（正常由 customize.sh 用 appops 预授权，不会弹窗）
        if (checkSelfPermission("android.permission.POST_NOTIFICATIONS") != PackageManager.PERMISSION_GRANTED) {
            try {
                requestPermissions(new String[]{"android.permission.POST_NOTIFICATIONS"}, 1);
            } catch (Throwable ignored) {
            }
        }

        String msg;
        if (PinHelper.alreadyPinned(this)) {
            msg = "桌面图标已经在桌面上了";
        } else if (PinHelper.requestPin(this)) {
            msg = "点一下「添加」，桌面就会出现直开 WebUI 的图标";
        } else {
            msg = "当前桌面不支持自动添加，请把「Kioku Hotspot」从应用抽屉拖到桌面";
        }
        Toast.makeText(this, msg, Toast.LENGTH_LONG).show();

        // 留几秒让系统弹窗显示完整
        new Handler(Looper.getMainLooper()).postDelayed(new Runnable() {
            @Override
            public void run() {
                finish();
            }
        }, 6000);
    }
}
