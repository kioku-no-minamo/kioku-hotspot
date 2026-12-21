package com.kiokunominamo.autohotspot;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

/**
 * 守护进程（root）每轮把状态广播过来，这里负责画通知。
 *
 *   am broadcast -a com.kiokunominamo.autohotspot.STATUS -p com.kiokunominamo.autohotspot -f 0x20 \
 *      --es title .. --es text .. --es big .. --es b1 .. --es b1a .. --es b2 .. --es b2a ..
 *   am broadcast -a com.kiokunominamo.autohotspot.CANCEL -p com.kiokunominamo.autohotspot -f 0x20
 */
public class StatusReceiver extends BroadcastReceiver {

    public static final String ACTION_STATUS = "com.kiokunominamo.autohotspot.STATUS";
    public static final String ACTION_CANCEL = "com.kiokunominamo.autohotspot.CANCEL";

    @Override
    public void onReceive(Context context, Intent intent) {
        String a = intent.getAction();
        if (ACTION_CANCEL.equals(a)) {
            Notify.cancel(context);
            return;
        }
        if (!ACTION_STATUS.equals(a)) return;
        Notify.post(context,
                intent.getStringExtra("title"),
                intent.getStringExtra("text"),
                intent.getStringExtra("big"),
                intent.getStringExtra("b1"),
                intent.getStringExtra("b1a"),
                intent.getStringExtra("b2"),
                intent.getStringExtra("b2a"));
    }
}
