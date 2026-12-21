package com.kiokunominamo.autohotspot;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

/** 通知按钮 / 点击通知：全部在 App 内部收，不经过 Termux */
public class ActionReceiver extends BroadcastReceiver {

    public static final String OPEN = "open";
    public static final String FORCE_ON = "force_on";
    public static final String FORCE_OFF = "force_off";

    @Override
    public void onReceive(Context context, Intent intent) {
        final String act = intent.getAction();
        if (act == null) return;
        switch (act) {
            case OPEN:
                Shell.openWebUi();
                break;
            case FORCE_ON:
                Shell.run("sh /data/adb/modules/auto_hotspot/tools/forceap.sh on");
                break;
            case FORCE_OFF:
                Shell.run("sh /data/adb/modules/auto_hotspot/tools/forceap.sh off");
                break;
        }
    }
}
