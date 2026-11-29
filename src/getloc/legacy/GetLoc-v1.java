import java.lang.reflect.Method;
import java.lang.reflect.Proxy;
import java.io.PrintWriter;
import java.io.StringWriter;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

public class GetLoc {
    static volatile String result = null;

    public static void main(String[] args) {
        try {
            Class<?> looperCls = Class.forName("android.os.Looper");
            looperCls.getMethod("prepareMainLooper").invoke(null);
            Object mainLooper = looperCls.getMethod("getMainLooper").invoke(null);

            Class<?> atClass = Class.forName("android.app.ActivityThread");
            Object at = atClass.getMethod("systemMain").invoke(null);
            Object ctx = atClass.getMethod("getSystemContext").invoke(at);

            Object lm = ctx.getClass().getMethod("getSystemService", String.class)
                    .invoke(ctx, "location");
            if (lm == null) { out("ERR:NoLM"); return; }

            String[] providers = {"passive", "fused", "gps", "network"};

            // 1) 先查缓存
            Method getLast = lm.getClass().getMethod("getLastKnownLocation", String.class);
            for (String p : providers) {
                try {
                    Object loc = getLast.invoke(lm, p);
                    if (loc != null && extract(loc)) { out(result); return; }
                } catch (Throwable ignored) {}
            }

            // 2) 主动注册监听
            Class<?> llClass = Class.forName("android.location.LocationListener");
            final CountDownLatch latch = new CountDownLatch(1);
            Object listener = Proxy.newProxyInstance(
                    GetLoc.class.getClassLoader(),
                    new Class<?>[]{llClass},
                    (proxy, method, margs) -> {
                        String name = method.getName();
                        if ("onLocationChanged".equals(name)) {
                            if (margs != null && margs.length > 0 && margs[0] != null) {
                                if (extract(margs[0])) latch.countDown();
                            }
                            return null;
                        }
                        if ("hashCode".equals(name)) return System.identityHashCode(proxy);
                        if ("equals".equals(name))
                            return margs != null && margs.length == 1 && proxy == margs[0];
                        if ("toString".equals(name)) return "GetLocListener";
                        return null;
                    });

            Method req;
            try {
                req = lm.getClass().getMethod("requestLocationUpdates",
                        String.class, long.class, float.class, llClass, looperCls);
            } catch (NoSuchMethodException e) {
                out("ERR:NoRequestAPI"); return;
            }

            long[] waits = {8, 10, 10, 10};
            for (int i = 0; i < providers.length; i++) {
                if (latch.getCount() == 0) break;
                try {
                    req.invoke(lm, providers[i], 0L, 0f, listener, mainLooper);
                    latch.await(waits[i], TimeUnit.SECONDS);
                } catch (Throwable t) {
                    Throwable c = (t instanceof java.lang.reflect.InvocationTargetException)
                            ? t.getCause() : t;
                    System.err.println("INFO:fail " + providers[i] + " <- " + c);
                }
            }

            out(result == null ? "NONE" : result);

        } catch (Throwable t) {
            StringWriter sw = new StringWriter();
            t.printStackTrace(new PrintWriter(sw));
            System.err.println(sw);
            out("ERR:" + t.getClass().getName() + ":" + t.getMessage());
        }
    }

    static boolean extract(Object loc) {
        try {
            Object lat = loc.getClass().getMethod("getLatitude").invoke(loc);
            Object lon = loc.getClass().getMethod("getLongitude").invoke(loc);
            Object acc = null;
            try { acc = loc.getClass().getMethod("getAccuracy").invoke(loc); } catch (Throwable ignored) {}
            result = lat + "," + lon + (acc != null ? "," + acc : "");
            return true;
        } catch (Throwable t) {
            return false;
        }
    }

    static void out(String s) {
        System.out.println(s);
        System.out.flush();
        Runtime.getRuntime().halt(0);
    }
}
