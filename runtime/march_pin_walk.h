/* march_pin_walk.h — reach a path scope's real path without following a
 * symbolic link (specs/progress/2026-12-13-ocap-path-scope-toctou-compiled.md).
 *
 * Under a path scope a path builtin acts on the real path the scope admitted
 * (march_authority.c, pin_path): absolute, normalised, with no symbolic link
 * in it.  It reaches it by the walk below, from "/", with O_NOFOLLOW on every
 * component, so a link swapped in after the check fails the operation (ELOOP)
 * instead of leading out of the scope.  Every platform, every kernel: the
 * real path has no link in it, so refusing all of them refuses nothing that
 * was admitted.
 *
 * Static functions in a header, so including it adds no link dependency
 * (march_runtime.c is linked on its own by many C test harnesses).  Plain C
 * over file descriptors that builds no March value. */
#ifndef MARCH_PIN_WALK_H
#define MARCH_PIN_WALK_H

#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>
#include <sys/types.h>

#ifndef O_CLOEXEC
#define O_CLOEXEC 0
#endif

/* openat refused [comp] with O_NOFOLLOW (and maybe O_DIRECTORY): a symlink is
 * ELOOP whatever the platform said (macOS and Linux disagree on
 * O_DIRECTORY | O_NOFOLLOW over a symlink), as in march_file_beneath.c. */
static int pin_nofollow_errno(int cur, const char *comp, int err) {
    if (err == ELOOP || err == ENOTDIR) {
        struct stat st;
        if (fstatat(cur, comp, &st, AT_SYMLINK_NOFOLLOW) == 0 && S_ISLNK(st.st_mode))
            return ELOOP;
    }
    return err;
}

/* Copy the component [p, p+n) into [buf] (256 bytes). -ENAMETOOLONG if it
 * does not fit. */
static int pin_comp(char *buf, const char *p, size_t n) {
    if (n >= 256) return -ENAMETOOLONG;
    memcpy(buf, p, n);
    buf[n] = '\0';
    return 0;
}

/* Open the directory holding [real]'s last component.  The fd, or -errno
 * (-ELOOP for a link on the way).  *leaf is that component, pointing into
 * [real] ("." when [real] is "/"). */
static int march_pin_parent(const char *real, const char **leaf) {
    const char *last = strrchr(real, '/');
    if (real[0] != '/' || last == NULL) return -EINVAL;
    int cur = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (cur < 0) return -errno;
    const char *p = real + 1;
    while (p < last) {
        const char *slash = strchr(p, '/');
        size_t n = (size_t)(slash - p);
        if (n > 0) {
            char comp[256];
            int e = pin_comp(comp, p, n);
            if (e < 0) { close(cur); return e; }
            int nfd = openat(cur, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            int err = nfd < 0 ? pin_nofollow_errno(cur, comp, errno) : 0;
            close(cur);
            if (nfd < 0) return -err;
            cur = nfd;
        }
        p = slash + 1;
    }
    *leaf = last[1] ? last + 1 : ".";
    return cur;
}

/* mkdir -p of [real], every component reached (or made) without following
 * a link.  0 or -errno. */
static int march_pin_mkdir_p(const char *real, int mode) {
    if (real[0] != '/') return -EINVAL;
    int cur = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (cur < 0) return -errno;
    const char *p = real + 1;
    while (*p) {
        const char *slash = strchr(p, '/');
        size_t n = slash ? (size_t)(slash - p) : strlen(p);
        if (n > 0) {
            char comp[256];
            int e = pin_comp(comp, p, n);
            if (e < 0) { close(cur); return e; }
            int nfd = openat(cur, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            if (nfd < 0 && errno == ENOENT) {
                if (mkdirat(cur, comp, (mode_t)mode) != 0 && errno != EEXIST) {
                    int err = errno;
                    close(cur);
                    return -err;
                }
                nfd = openat(cur, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            }
            int err = nfd < 0 ? pin_nofollow_errno(cur, comp, errno) : 0;
            close(cur);
            if (nfd < 0) return -err;
            cur = nfd;
        }
        if (!slash) break;
        p = slash + 1;
    }
    close(cur);
    return 0;
}

#endif /* MARCH_PIN_WALK_H */
