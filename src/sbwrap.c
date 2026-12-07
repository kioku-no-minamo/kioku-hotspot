/* sbwrap —— 以指定 uid 运行 sing-box，同时保留 CAP_NET_ADMIN 以便创建 tun 接口
 *
 * 用法: sbwrap <uid> <cmd> [args...]
 *
 * 背景：/dev/tun 是 crw-rw---- system:vpn，只要进程带上 vpn 组就能 open()；
 *      但真正的 TUNSETIFF 需要 CAP_NET_ADMIN（实测非 root 直接 EPERM）。
 *      这里先 PR_SET_KEEPCAPS 保住 permitted，setuid 之后再 capset 只留
 *      CAP_NET_ADMIN，并用 ambient 能力把它带过 exec。
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <string.h>
#include <grp.h>
#include <sys/stat.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <linux/capability.h>

#ifndef PR_CAP_AMBIENT
#define PR_CAP_AMBIENT 47
#define PR_CAP_AMBIENT_RAISE 2
#endif

static int keep_net_admin(void)
{
    struct __user_cap_header_struct hdr = { _LINUX_CAPABILITY_VERSION_3, 0 };
    struct __user_cap_data_struct   data[2] = { {0, 0, 0}, {0, 0, 0} };
    const unsigned bit = CAP_NET_ADMIN;

    data[0].effective = data[0].permitted = data[0].inheritable = (1u << bit);
    if (syscall(SYS_capset, &hdr, data) != 0) { perror("capset"); return -1; }
    if (prctl(PR_CAP_AMBIENT, PR_CAP_AMBIENT_RAISE, (unsigned long)CAP_NET_ADMIN, 0, 0) != 0) {
        perror("PR_CAP_AMBIENT_RAISE"); return -1;
    }
    return 0;
}

int main(int argc, char **argv)
{
    if (argc < 3) {
        fprintf(stderr, "usage: sbwrap <uid> <cmd> [args...]\n");
        return 2;
    }
    uid_t uid = (uid_t)strtoul(argv[1], NULL, 10);
    gid_t gid = 1016;                       /* vpn 组 */
    struct stat st;
    if (stat("/dev/tun", &st) == 0 && st.st_gid != 0) gid = st.st_gid;

    if (prctl(PR_SET_KEEPCAPS, 1, 0, 0, 0) != 0) { perror("PR_SET_KEEPCAPS"); return 1; }
    if (setgroups(1, &gid) != 0) { perror("setgroups"); return 1; }
    if (setgid(gid) != 0)      { perror("setgid");  return 1; }
    if (setuid(uid) != 0)      { perror("setuid");  return 1; }
    if (keep_net_admin() != 0) return 1;
    if (getuid() != uid || geteuid() != uid) {
        fprintf(stderr, "sbwrap: 降权失败 (uid=%d)\n", (int)getuid());
        return 1;
    }

    execvp(argv[2], &argv[2]);
    perror("execvp");
    return 127;
}
