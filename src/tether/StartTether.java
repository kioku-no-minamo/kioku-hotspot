import java.lang.reflect.Method;
import java.lang.reflect.Proxy;
import java.lang.reflect.InvocationTargetException;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.Executor;
import java.util.concurrent.TimeUnit;

/**
 * 通过 TetheringManager 启停 Wi-Fi 热点（与系统设置同一条路径）。
 * 关键点：用 startTethering(int, Executor, Callback) 且不传 SoftApConfiguration，
 * 这样会沿用系统「设置 → 便携式热点」里保存的配置，并由完整 tethering 流程
 * 建立 DHCP/NAT（ColorOS 的 rkstack 热点栈才会正常工作）。
 *
 * 用法: StartTether [start|stop]
 * 输出: OK / STOPPED / ERR:xxx
 */
public class StartTether {
    static final int TETHERING_WIFI = 0;
    static volatile String result = null;

    public static void main(String[] args) {
        String action = (args != null && args.length > 0) ? args[0] : "start";
        try {
            Class<?> looperCls = Class.forName("android.os.Looper");
            looperCls.getMethod("prepareMainLooper").invoke(null);

            Class<?> atClass = Class.forName("android.app.ActivityThread");
            Object at = atClass.getMethod("systemMain").invoke(null);
            Object ctx = atClass.getMethod("getSystemContext").invoke(at);

            Object tm = ctx.getClass().getMethod("getSystemService", String.class)
                    .invoke(ctx, "tethering");
            if (tm == null) { out("ERR:NoTetheringManager"); return; }

            Class<?> tmClass = Class.forName("android.net.TetheringManager");

            if ("stop".equals(action)) {
                Method stop = null;
                try {
                    stop = tmClass.getMethod("stopTethering", int.class);
                } catch (NoSuchMethodException e) { /* fallthrough */ }
                if (stop == null) { out("ERR:NoStopApi"); return; }
                stop.invoke(tm, TETHERING_WIFI);
                out("STOPPED");
                return;
            }

            // 找 startTethering(int, Executor, StartTetheringCallback)
            Method start = null;
            for (Method m : tmClass.getMethods()) {
                Class<?>[] p = m.getParameterTypes();
                if ("startTethering".equals(m.getName()) && p.length == 3
                        && p[0] == int.class && p[1].getName().equals("java.util.concurrent.Executor")) {
                    start = m;
                    break;
                }
            }
            if (start == null) { out("ERR:NoStartTetheringApi"); return; }

            Class<?> cbCls = start.getParameterTypes()[2];
            final CountDownLatch latch = new CountDownLatch(1);
            Object cb = Proxy.newProxyInstance(
                    StartTether.class.getClassLoader(),
                    new Class<?>[]{cbCls},
                    (proxy, method, margs) -> {
                        String n = method.getName();
                        if ("onTetheringStarted".equals(n)) {
                            result = "OK";
                            latch.countDown();
                        } else if ("onTetheringFailed".equals(n)) {
                            String code = (margs != null && margs.length > 0) ? String.valueOf(margs[0]) : "?";
                            result = "ERR:onTetheringFailed(" + code + ")";
                            latch.countDown();
                        } else if ("hashCode".equals(n)) {
                            return System.identityHashCode(proxy);
                        } else if ("equals".equals(n)) {
                            return margs != null && margs.length == 1 && proxy == margs[0];
                        } else if ("toString".equals(n)) {
                            return "StartTetherCb";
                        }
                        return null;
                    });

            Executor exec = Runnable::run;
            start.invoke(tm, TETHERING_WIFI, exec, cb);

            if (!latch.await(25, TimeUnit.SECONDS)) {
                out("ERR:timeout");
                return;
            }
            out(result);

        } catch (InvocationTargetException ite) {
            Throwable c = ite.getCause();
            out("ERR:" + (c == null ? "null" : c.getClass().getSimpleName() + ":" + c.getMessage()));
        } catch (Throwable t) {
            out("ERR:" + t.getClass().getSimpleName() + ":" + t.getMessage());
        }
    }

    static void out(String s) {
        System.out.println(s);
        System.out.flush();
        Runtime.getRuntime().halt(0);
    }
}
