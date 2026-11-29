import java.lang.reflect.*;

public class DumpApi {
    public static void main(String[] a) {
        try {
            for (String cn : new String[]{
                    "android.net.TetheringManager",
                    "android.net.TetheringRequest",
                    "android.net.TetheringRequest$Builder",
                    "android.net.TetheringManager$StartTetheringCallback",
                    "android.net.TetheringManager$TetheringRequestCallback",
                    "android.net.SoftApConfiguration"}) {
                System.out.println("==== " + cn);
                try {
                    Class<?> c = Class.forName(cn);
                    if (cn.endsWith("TetheringManager")) {
                        for (Method m : c.getMethods()) {
                            String n = m.getName();
                            if (n.toLowerCase().contains("tether")) {
                                StringBuilder sb = new StringBuilder("  " + n + "(");
                                Class<?>[] p = m.getParameterTypes();
                                for (int i = 0; i < p.length; i++) {
                                    if (i > 0) sb.append(", ");
                                    sb.append(p[i].getName());
                                }
                                sb.append(")");
                                System.out.println(sb);
                            }
                        }
                    } else {
                        System.out.println("  FOUND, ctors=" + c.getConstructors().length);
                    }
                } catch (Throwable t) {
                    System.out.println("  MISSING (" + t.getClass().getSimpleName() + ")");
                }
            }
        } catch (Throwable t) {
            System.out.println("ERR:" + t);
        }
        Runtime.getRuntime().halt(0);
    }
}
