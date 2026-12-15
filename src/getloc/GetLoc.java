import java.lang.reflect.Method;
import java.lang.reflect.Proxy;
import java.io.PrintWriter;
import java.io.StringWriter;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

/**
 * 定位输出：lat,lon,accuracy,provider,ageSec
 * 便于判断"这次坐标是哪个 provider、有多旧"。
 */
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
            // 室内/热点开启时 GPS 常只有几小时前的缓存；只要缓存不超过 12h
            // 就直接返回，避免 daemon 12s 超时后误报 location unavailable。
            final long MAX_CACHED_AGE = 12 * 3600;

            // 1) 取所有 provider 的 lastKnown，挑"最新"的那个（age 最小）
            Method getLast = lm.getClass().getMethod("getLastKnownLocation", String.class);
            Object best = null;
            long bestAge = Long.MAX_VALUE;
            for (String p : providers) {
                try {
                    Object loc = getLast.invoke(lm, p);
                    if (loc == null) continue;
                    long a = ageOf(loc);
                    if (a >= 0 && a < bestAge) { best = loc; bestAge = a; }
                    else if (best == null) { best = loc; bestAge = a; }
                } catch (Throwable ignored) {}
            }

            // 2) 有 12h 内缓存：立即返回，绝不阻塞 daemon/WebUI。
            if (best != null && (bestAge < 0 || bestAge <= MAX_CACHED_AGE)) {
                if (extract(best)) { out(result); return; }
            }

            // 3) 没有可用缓存才请求新定位。
            // 注意：这里**不能**提前 out("NONE")——out() 会 Runtime.halt(0) 直接退出，
            // 后面那段更慢的等待循环（passive 6s + fused 12s + gps 15s + network 10s）
            // 就成了死代码。1.72 加了这行之后，没有 12h 内缓存时只肯等 requestFresh
            // 的 21s；而实测冷启动 TTFF 均值 17s、标准差 35s，室内经常更久，于是
            // Locate now 反复「定位失败」。让流程继续走到下面的长等待循环。
            Object fresh = requestFresh(lm, providers);
            if (fresh != null) {
                long a = ageOf(fresh);
                if (a >= 0 && a <= MAX_CACHED_AGE && extract(fresh)) { out(result); return; }
            }

            Class<?> llClass = Class.forName("android.location.LocationListener");
            final CountDownLatch latch = new CountDownLatch(1);
            Object listener = Proxy.newProxyInstance(
                    GetLoc.class.getClassLoader(),
                    new Class<?>[]{llClass},
                    (proxy, method, margs) -> {
                        String n = method.getName();
                        if ("onLocationChanged".equals(n)) {
                            if (margs != null && margs.length > 0 && margs[0] != null) {
                                if (extract(margs[0])) latch.countDown();
                            }
                            return null;
                        }
                        if ("hashCode".equals(n)) return System.identityHashCode(proxy);
                        if ("equals".equals(n))
                            return margs != null && margs.length == 1 && proxy == margs[0];
                        if ("toString".equals(n)) return "GetLocListener";
                        return null;
                    });

            Method req;
            try {
                req = lm.getClass().getMethod("requestLocationUpdates",
                        String.class, long.class, float.class, llClass, looperCls);
            } catch (NoSuchMethodException e) {
                out("ERR:NoRequestAPI"); return;
            }

            long[] waits = {6, 12, 15, 10};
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

    static long ageOf(Object loc) {
        try {
            Object t = loc.getClass().getMethod("getTime").invoke(loc);
            if (t instanceof Long) return (System.currentTimeMillis() - ((Long) t)) / 1000;
        } catch (Throwable ignored) {}
        return -1;
    }

    static Object requestFresh(Object lm, String[] providers) {
        try {
            Class<?> llClass = Class.forName("android.location.LocationListener");
            Class<?> looperCls = Class.forName("android.os.Looper");
            Object mainLooper = looperCls.getMethod("getMainLooper").invoke(null);

            final Object[] got = new Object[1];
            final CountDownLatch latch = new CountDownLatch(1);
            Object listener = Proxy.newProxyInstance(
                    GetLoc.class.getClassLoader(),
                    new Class<?>[]{llClass},
                    (proxy, method, margs) -> {
                        String n = method.getName();
                        if ("onLocationChanged".equals(n)) {
                            if (margs != null && margs.length > 0 && margs[0] != null) {
                                got[0] = margs[0];
                                latch.countDown();
                            }
                            return null;
                        }
                        if ("hashCode".equals(n)) return System.identityHashCode(proxy);
                        if ("equals".equals(n))
                            return margs != null && margs.length == 1 && proxy == margs[0];
                        if ("toString".equals(n)) return "FreshListener";
                        return null;
                    });

            Method req = lm.getClass().getMethod("requestLocationUpdates",
                    String.class, long.class, float.class, llClass, looperCls);
            for (String p : new String[]{"gps", "fused", "network"}) {
                if (latch.getCount() == 0) break;
                try {
                    req.invoke(lm, p, 0L, 0f, listener, mainLooper);
                    latch.await(7, TimeUnit.SECONDS);
                } catch (Throwable ignored) {}
            }
            return got[0];
        } catch (Throwable t) {
            return null;
        }
    }

    static boolean extract(Object loc) {
        try {
            Object lat = loc.getClass().getMethod("getLatitude").invoke(loc);
            Object lon = loc.getClass().getMethod("getLongitude").invoke(loc);
            Object acc = null, prov = null, t = null;
            try { acc = loc.getClass().getMethod("getAccuracy").invoke(loc); } catch (Throwable ignored) {}
            try { prov = loc.getClass().getMethod("getProvider").invoke(loc); } catch (Throwable ignored) {}
            try { t = loc.getClass().getMethod("getTime").invoke(loc); } catch (Throwable ignored) {}
            long now = System.currentTimeMillis();
            long age = (t instanceof Long) ? (now - ((Long) t)) / 1000 : -1;
            result = lat + "," + lon + "," + acc + "," + prov + "," + age;
            return true;
        } catch (Throwable e) {
            return false;
        }
    }

    static void out(String s) {
        System.out.println(s);
        System.out.flush();
        Runtime.getRuntime().halt(0);
    }
}
