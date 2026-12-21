package com.kiokunominamo.autohotspot;

import android.content.Context;
import android.content.Intent;
import android.content.pm.ShortcutInfo;
import android.content.pm.ShortcutManager;
import android.graphics.drawable.Icon;

/** 桌面快捷方式的公共逻辑（两个入口共用） */
final class PinHelper {

    static final String ID = "auto_hotspot_webui";

    private PinHelper() {}

    /** 桌面上是不是已经有这个快捷方式了 */
    static boolean alreadyPinned(Context c) {
        try {
            Object svc = c.getSystemService(Context.SHORTCUT_SERVICE);
            if (!(svc instanceof ShortcutManager)) return true;
            for (ShortcutInfo si : ((ShortcutManager) svc).getPinnedShortcuts()) {
                if (ID.equals(si.getId())) return true;
            }
        } catch (Throwable ignored) {
        }
        return false;
    }

    static boolean asked(Context c) {
        return c.getSharedPreferences("state", Context.MODE_PRIVATE).getBoolean("pin_asked", false);
    }

    static void markAsked(Context c) {
        c.getSharedPreferences("state", Context.MODE_PRIVATE).edit()
                .putBoolean("pin_asked", true).apply();
    }

    /** 请求钉到桌面；返回 true 表示系统已弹出确认框 */
    static boolean requestPin(Context c) {
        try {
            Object svc = c.getSystemService(Context.SHORTCUT_SERVICE);
            if (!(svc instanceof ShortcutManager)) return false;
            ShortcutManager sm = (ShortcutManager) svc;
            if (!sm.isRequestPinShortcutSupported()) return false;

            ShortcutInfo info = new ShortcutInfo.Builder(c, ID)
                    .setShortLabel(c.getString(R.string.shortcut_short))
                    .setLongLabel(c.getString(R.string.shortcut_long))
                    .setIcon(Icon.createWithResource(c, c.getApplicationInfo().icon))
                    .setIntent(new Intent(c, OpenUiActivity.class).setAction(Intent.ACTION_VIEW))
                    .build();
            sm.requestPinShortcut(info, null);
            markAsked(c);
            return true;
        } catch (Throwable t) {
            return false;
        }
    }
}
