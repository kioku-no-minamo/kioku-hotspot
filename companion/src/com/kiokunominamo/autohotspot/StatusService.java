package com.kiokunominamo.autohotspot;

import android.app.Notification;
import android.app.Service;
import android.content.Intent;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;

/**
 * 常驻通知的持有者。用前台服务是必须的：
 * ColorOS 会把后台 App 冻住，普通广播到不了（实测 numEnqueued 6 / numPosted 1），
 * 前台服务进程不会被冻，通知才刷得动。
 *
 * 守护进程每轮：
 *   am start-foreground-service -n com.kiokunominamo.autohotspot/.StatusService --es title .. --es text ..
 */
public class StatusService extends Service {

    /** 超过这么久没收到新状态就自杀，避免模块停用后留下一条过期通知 */
    private static final long STALE_MS = 10 * 60 * 1000L;

    private long lastUpdate;
    // 2.08：待机通知只发一次、之后不再刷新；此时不能按 STALE_MS 自杀，否则待机通知 10 分钟后会消失。
    private boolean standby;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private final Runnable watchdog = new Runnable() {
        @Override
        public void run() {
            if (standby) return;
            if (System.currentTimeMillis() - lastUpdate > STALE_MS) {
                stopSelf();
                return;
            }
            handler.postDelayed(this, 60 * 1000L);
        }
    };

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        String title = null, text = null, big = null;
        String b1 = null, b1a = null, b2 = null, b2a = null;
        standby = intent == null || "1".equals(intent.getStringExtra("standby"));
        if (intent != null) {
            title = intent.getStringExtra("title");
            text = intent.getStringExtra("text");
            big = intent.getStringExtra("big");
            b1 = intent.getStringExtra("b1");
            b1a = intent.getStringExtra("b1a");
            b2 = intent.getStringExtra("b2");
            b2a = intent.getStringExtra("b2a");
        }
        lastUpdate = System.currentTimeMillis();
        Notification n = Notify.build(this, title, text, big, b1, b1a, b2, b2a);
        startForeground(Notify.ID, n);
        handler.removeCallbacks(watchdog);
        if (!standby) handler.postDelayed(watchdog, 60 * 1000L);
        return START_STICKY;
    }

    @Override
    public void onDestroy() {
        handler.removeCallbacks(watchdog);
        Notify.cancel(this);
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }
}
