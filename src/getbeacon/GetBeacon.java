import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothManager;
import android.bluetooth.le.BluetoothLeScanner;
import android.bluetooth.le.ScanCallback;
import android.bluetooth.le.ScanRecord;
import android.bluetooth.le.ScanResult;
import android.bluetooth.le.ScanSettings;
import android.content.Context;
import android.os.Looper;
import java.util.ArrayList;
import java.util.List;

/**
 * BLE 信标探针：扫 <seconds> 秒，只报与给定 MAC 匹配的广播。
 *
 *   getbeacon.sh <seconds> [AA:BB:CC:DD:EE:FF,11:22:33:44:55:66]
 *
 * 输出（stdout，一行一条）：
 *   HIT <mac> <rssi> <name 或 ->
 *   DONE <命中条数>
 *
 * 以 uid 1000 的 app_process 运行（su 1000 -c），权限来自 package android：
 * BLUETOOTH_SCAN / BLUETOOTH_CONNECT 在该 uid 上已 granted。
 *
 * 关键坑：app_process 没有走 SystemServiceRegistry 的初始化，所以
 * BluetoothFrameworkInitializer.sBluetoothServiceManager 是 null ——
 * BluetoothManager.getAdapter() / BluetoothAdapter.getDefaultAdapter() 都返回 null。
 * 必须自己补：new android.os.BluetoothServiceManager() →
 * BluetoothFrameworkInitializer.setBluetoothServiceManager(...)，并且要新建一个
 * BluetoothManager 实例（之前缓存的实例里 mAdapter 已经是 null 了）。
 */
public class GetBeacon {
    static final List<String> TARGETS = new ArrayList<>();
    static final List<String[]> MFR = new ArrayList<>();   // {companyId hex, payloadHex 前缀}
    static volatile int hits = 0;

    public static void main(String[] args) {
        int secs = 4;
        if (args.length > 0) {
            try { secs = Integer.parseInt(args[0]); } catch (Throwable ignored) {}
        }
        if (secs < 1) secs = 1;
        if (secs > 30) secs = 30;
        if (args.length > 1) {
            for (String a : args[1].split(",")) {
                String m = a.trim().toUpperCase();
                if (!m.isEmpty()) TARGETS.add(m);
            }
        }
        if (args.length > 2) {
            for (String a : args[2].split(",")) {
                String spec = a.trim().toLowerCase();
                if (spec.isEmpty()) continue;
                String[] parts = spec.split(":", 2);
                MFR.add(new String[]{parts[0], parts.length > 1 ? parts[1] : ""});
            }
        }
        final int secsFinal = secs;
        try {
            Class<?> looperCls = Class.forName("android.os.Looper");
            looperCls.getMethod("prepareMainLooper").invoke(null);
            Class<?> atClass = Class.forName("android.app.ActivityThread");
            Object at = atClass.getMethod("systemMain").invoke(null);
            Context ctx = (Context) atClass.getMethod("getSystemContext").invoke(at);
            System.out.println("TARGETS " + TARGETS.size());

            BluetoothAdapter ad0 = null;
            String why = "";
            try {
                ensureBluetoothServiceManager();
                // 必须新建 BluetoothManager：getSystemService 的缓存实例在我们补初始化之前
                // 就构造好了，它里面的 mAdapter 已经是 null。
                BluetoothManager bm = (BluetoothManager) Class.forName("android.bluetooth.BluetoothManager")
                        .getConstructor(Context.class).newInstance(ctx);
                ad0 = bm.getAdapter();
                if (ad0 == null) why = "BluetoothManager.getAdapter()=null";
            } catch (Throwable e) {
                why = "init: " + e;
            }
            if (ad0 == null) {
                // 老 Android（没有 BluetoothFrameworkInitializer / 没有 mainline 蓝牙模块）：
                // 旧 API BluetoothAdapter.getDefaultAdapter() 才是可用的那条路。
                try {
                    ad0 = (BluetoothAdapter) Class.forName("android.bluetooth.BluetoothAdapter")
                            .getMethod("getDefaultAdapter").invoke(null);
                } catch (Throwable e) {
                    why += "; getDefaultAdapter: " + e;
                }
            }
            if (ad0 == null) { out("ERR:NoAdapter (" + why + ")"); return; }
            final BluetoothAdapter ad = ad0;
            System.out.println("ADAPTER enabled=" + ad.isEnabled());
            final BluetoothLeScanner sc = ad.getBluetoothLeScanner();
            if (sc == null) { out("ERR:NoScanner"); return; }

            final ScanCallback cb = new ScanCallback() {
                @Override public void onScanResult(int callbackType, ScanResult r) { report(r); }
                @Override public void onBatchScanResults(List<ScanResult> results) {
                    if (results != null) for (ScanResult r : results) report(r);
                }
                @Override public void onScanFailed(int errorCode) {
                    System.out.println("SCAN_FAILED " + errorCode);
                }
            };

            ScanSettings settings = new ScanSettings.Builder()
                    .setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY)
                    .build();
            sc.startScan(null, settings, cb);

            Thread t = new Thread(new Runnable() {
                public void run() {
                    try { Thread.sleep(secsFinal * 1000L); } catch (Throwable ignored) {}
                    try { sc.stopScan(cb); } catch (Throwable ignored) {}
                    out("DONE " + hits);
                }
            });
            t.setDaemon(true);
            t.start();
            Looper.loop();
        } catch (Throwable e) {
            e.printStackTrace();
            out("ERR:" + e);
        }
    }

    static void ensureBluetoothServiceManager() throws Exception {
        Class<?> bfi = Class.forName("android.bluetooth.BluetoothFrameworkInitializer");
        Object mgr = bfi.getMethod("getBluetoothServiceManager").invoke(null);
        if (mgr != null) return;
        Class<?> bsmCls = Class.forName("android.os.BluetoothServiceManager");
        java.lang.reflect.Constructor<?> ctor = bsmCls.getDeclaredConstructor();
        ctor.setAccessible(true);
        Object inst = ctor.newInstance();
        bfi.getMethod("setBluetoothServiceManager", bsmCls).invoke(null, inst);
    }

    static void report(ScanResult r) {
        try {
            BluetoothDevice d = r.getDevice();
            if (d == null) return;
            String addr = d.getAddress();
            if (addr == null) return;
            String up = addr.toUpperCase();
            String name = null;
            try { name = d.getName(); } catch (Throwable ignored) {}
            int mfr = -1;
            String payload = "";
            android.util.SparseArray<byte[]> sa = null;
            try {
                ScanRecord rec = r.getScanRecord();
                if (rec != null) {
                    sa = rec.getManufacturerSpecificData();
                    if (sa != null && sa.size() > 0) {
                        mfr = sa.keyAt(0);
                        payload = hex(sa.valueAt(0));
                    }
                }
            } catch (Throwable ignored) {}

            // 匹配规则：一次给定了 MAC 列表或厂商数据规格，任一命中就算；
            // 两个都没给（探针模式）就把所有广播都报出来。
            boolean anyCfg = !TARGETS.isEmpty() || !MFR.isEmpty();
            boolean keep = !anyCfg;
            if (!keep && TARGETS.contains(up)) keep = true;
            if (!keep && sa != null) {
                for (int i = 0; i < sa.size() && !keep; i++) {
                    String idHex = Integer.toHexString(sa.keyAt(i));
                    String h = hex(sa.valueAt(i));
                    for (String[] spec : MFR) {
                        if (!idHex.equals(spec[0])) continue;
                        if (spec[1].isEmpty() || h.startsWith(spec[1])) { keep = true; break; }
                    }
                }
            }
            if (!keep) return;
            hits++;
            System.out.println("HIT " + addr + " " + r.getRssi() + " " + (name == null ? "-" : name)
                    + " mfr=0x" + Integer.toHexString(mfr) + " data=" + payload);
            System.out.flush();
        } catch (Throwable e) {
            System.out.println("REPORT_ERR " + e);
        }
    }

    static String hex(byte[] b) {
        if (b == null) return "";
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < b.length; i++) sb.append(String.format("%02x", b[i] & 0xff));
        return sb.toString();
    }

    static void out(String s) {
        System.out.println(s);
        System.out.flush();
        Runtime.getRuntime().halt(0);
    }
}
