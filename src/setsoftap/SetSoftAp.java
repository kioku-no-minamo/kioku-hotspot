import android.content.Context;
import android.net.wifi.WifiManager;
import java.lang.reflect.Method;

/**
 * 关掉 Android 16 的 SoftAP 空闲自动关闭。
 *
 * 背景：Android 16 的 SoftApManager.mTimeoutEnabled 来自
 * SoftApConfiguration.isAutoShutdownEnabled()（默认 true）——
 * global 的 soft_ap_timeout_enabled 已经废弃，settings put 0 不再起作用。
 * 于是热点开 10 分钟（没有客户端时）就被系统关掉。
 *
 * 用法：SetSoftAp get  |  SetSoftAp off
 * 输出：CURRENT autoShutdownEnabled=... / SET result=... / OK autoShutdownEnabled=false
 *      失败: ERR:...
 *
 * 以 su 1000 的 app_process 运行（BOOTCLASSPATH 来自 getloc_env.sh）。
 * WifiManager.getSoftApConfiguration / setSoftApConfiguration 和
 * SoftApConfiguration.Builder#setAutoShutdownEnabled 都是 @SystemApi，SDK stub
 * 里没有 → 全部反射。
 */
public class SetSoftAp {
    public static void main(String[] args) {
        String cmd = args.length > 0 ? args[0] : "get";
        try {
            Class<?> looperCls = Class.forName("android.os.Looper");
            looperCls.getMethod("prepareMainLooper").invoke(null);
            Class<?> atClass = Class.forName("android.app.ActivityThread");
            Object at = atClass.getMethod("systemMain").invoke(null);
            Context ctx = (Context) atClass.getMethod("getSystemContext").invoke(at);

            WifiManager wm = (WifiManager) ctx.getSystemService(Context.WIFI_SERVICE);
            if (wm == null) { out("ERR:NoWifiManager"); return; }

            Method getCfg = wm.getClass().getMethod("getSoftApConfiguration");
            Object cfg = getCfg.invoke(wm);
            if (cfg == null) { out("ERR:NoConfig"); return; }
            Class<?> cfgCls = cfg.getClass();
            Method isAuto = cfgCls.getMethod("isAutoShutdownEnabled");
            boolean auto = (Boolean) isAuto.invoke(cfg);
            System.out.println("CURRENT autoShutdownEnabled=" + auto);

            boolean isOff = "off".equals(cmd);
            boolean isOn = "on".equals(cmd);
            if ((isOff && auto) || (isOn && !auto)) {
                Class<?> builderCls = Class.forName("android.net.wifi.SoftApConfiguration$Builder");
                Object builder = builderCls.getConstructor(cfgCls).newInstance(cfg);
                builderCls.getMethod("setAutoShutdownEnabled", boolean.class).invoke(builder, !isOff);
                Object neu = builderCls.getMethod("build").invoke(builder);
                Method setCfg = wm.getClass().getMethod("setSoftApConfiguration", cfgCls);
                Object ok = setCfg.invoke(wm, neu);
                System.out.println("SET result=" + ok);
                Object cfg2 = getCfg.invoke(wm);
                boolean auto2 = (Boolean) isAuto.invoke(cfg2);
                out("OK autoShutdownEnabled=" + auto2);
                return;
            }
            out("OK autoShutdownEnabled=" + auto);
        } catch (Throwable e) {
            e.printStackTrace();
            out("ERR:" + e);
        }
    }

    static void out(String s) {
        System.out.println(s);
        System.out.flush();
        Runtime.getRuntime().halt(0);
    }
}
