package com.kiokunominamo.autohotspot;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;

/** 原生常驻通知：自己建渠道、自己发，不依赖 Termux:API */
final class Notify {

    static final int ID = 40001;
    private static final String CH = "hotspot_status";

    private Notify() {}

    static void ensureChannel(Context c) {
        NotificationManager nm = c.getSystemService(NotificationManager.class);
        if (nm == null) return;
        if (nm.getNotificationChannel(CH) != null) return;
        NotificationChannel ch = new NotificationChannel(CH, "热点状态", NotificationManager.IMPORTANCE_LOW);
        ch.setShowBadge(false);
        ch.enableVibration(false);
        ch.setSound(null, null);
        nm.createNotificationChannel(ch);
    }

    private static PendingIntent pi(Context c, String action, int req) {
        Intent i = new Intent(c, ActionReceiver.class).setAction(action);
        return PendingIntent.getBroadcast(c, req, i,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
    }

    static Notification build(Context c, String title, String text, String big,
                              String b1, String b1a, String b2, String b2a) {
        ensureChannel(c);
        if (title == null || title.isEmpty()) title = "热点待命";
        Notification.Builder b = new Notification.Builder(c, CH)
                .setSmallIcon(R.drawable.ic_stat)
                .setContentTitle(title)
                .setContentText(text == null ? "" : text)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setShowWhen(false)
                .setCategory(Notification.CATEGORY_STATUS)
                .setVisibility(Notification.VISIBILITY_PUBLIC)
                .setContentIntent(pi(c, ActionReceiver.OPEN, 1));

        if (big != null && !big.isEmpty()) {
            b.setStyle(new Notification.BigTextStyle().bigText(big));
        }
        if (b1 != null && !b1.isEmpty()) {
            b.addAction(new Notification.Action.Builder(null, b1, pi(c, b1a, 2)).build());
        }
        if (b2 != null && !b2.isEmpty()) {
            b.addAction(new Notification.Action.Builder(null, b2, pi(c, b2a, 3)).build());
        }
        return b.build();
    }

    static void post(Context c, String title, String text, String big,
                     String b1, String b1a, String b2, String b2a) {
        NotificationManager nm = c.getSystemService(NotificationManager.class);
        if (nm == null) return;
        nm.notify(ID, build(c, title, text, big, b1, b1a, b2, b2a));
    }

    static void cancel(Context c) {
        NotificationManager nm = c.getSystemService(NotificationManager.class);
        if (nm != null) nm.cancel(ID);
    }
}
