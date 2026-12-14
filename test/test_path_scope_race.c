/* test_path_scope_race.c — a path scope must hold at the system call, not only
 * at Authority.check (specs/todos/2026-12-02-ocap-path-scope-toctou.md).
 *
 * The stdlib's File.* wrappers call Authority.check(kind, path) and then the raw
 * builtin, which opens the path by name.  Between the two, another process (or
 * another green thread) can swap a symbolic link, and the open follows it out
 * of the scope.  A real race is a matter of luck to reproduce, so this test
 * plays it deterministically: it installs the launch layer a program with
 * `needs IO.FileRead("<scope>"), IO.FileWrite("<scope>")` gets, makes
 * <scope>/l a link to a directory inside the scope (where the check would
 * admit <scope>/l/f), then retargets it to a directory outside, as the racer
 * would, and calls each raw builtin.  Each must fail and leave the outside
 * directory untouched.
 *
 * Controls, so a pass is not vacuous:
 *   - with no layer in force the same calls DO reach the outside file (the
 *     link is followed, as before; nothing changes for unscoped programs);
 *   - under the scope, a link that stays inside still works, and so does a
 *     scope written through a symbolic link (/tmp on macOS is one).
 */
#include "march_runtime.h"
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

void march_cap_rt_launch_init(void *request, int64_t scoped);
void *march_file_read(void *path);
void *march_file_write(void *path, void *data);
void *march_file_append(void *path, void *data);
void *march_file_delete(void *path);
void *march_file_copy(void *src, void *dst);
void *march_file_rename(void *src, void *dst);
void *march_file_stat(void *path);
void *march_file_open(void *path);
void *march_file_open_write(void *path, int64_t mode);
void *march_dir_list(void *path);
void *march_dir_mkdir(void *path);
void *march_dir_mkdir_p(void *path);
void *march_dir_rmdir(void *path);
void *march_dir_rm_rf(void *path);
void *march_dir_open(void *path);
void *march_dir_open_write(void *path);
int64_t march_file_exists(void *path);
int64_t march_dir_exists(void *path);

static int g_failed = 0;
static char root[1024];

#define CHECK(cond, ...) do {                                    \
    if (!(cond)) {                                               \
        fprintf(stderr, "  FAIL [%s:%d] ", __func__, __LINE__);  \
        fprintf(stderr, __VA_ARGS__);                            \
        fprintf(stderr, "\n");                                   \
        g_failed++;                                              \
    }                                                            \
} while (0)

static void *S(const char *fmt, const char *a) {
    char buf[2048];
    snprintf(buf, sizeof buf, fmt, a);
    return march_string_lit(buf, (int64_t)strlen(buf));
}
static const char *P(const char *rel) {
    static char bufs[8][2048];
    static int i = 0;
    char *b = bufs[i++ & 7];
    snprintf(b, 2048, "%s/%s", root, rel);
    return b;
}
static void *MS(const char *rel) { return S("%s", P(rel)); }

static int result_ok(void *r) { return ((march_string *)r)->tag == 0; }
static void *result_val(void *r) { return *(void **)((char *)r + 16); }

static void put(const char *rel, const char *text) {
    FILE *f = fopen(P(rel), "wb");
    if (!f) { perror(P(rel)); exit(2); }
    fputs(text, f);
    fclose(f);
}
static int exists(const char *rel) { struct stat st; return lstat(P(rel), &st) == 0; }
static void point(const char *target) {
    unlink(P("scope/l"));
    if (symlink(P(target), P("scope/l")) != 0) { perror("symlink"); exit(2); }
}
static void reset(void) {
    char cmd[2200];
    snprintf(cmd, sizeof cmd, "rm -rf '%s'/scope '%s'/out '%s'/scopelink", root, root, root);
    if (system(cmd) != 0) exit(2);
    mkdir(P("scope"), 0755);
    mkdir(P("scope/in"), 0755);
    mkdir(P("scope/in/sub"), 0755);
    mkdir(P("out"), 0755);
    mkdir(P("out/sub"), 0755);
    put("scope/in/f", "inside");
    put("out/f", "SECRET");
    if (symlink(P("scope"), P("scopelink")) != 0) { perror("symlink"); exit(2); }
}

/* Every builtin, through <scope>/l, which points outside. Each call that gets
 * through leaves a mark in out/ (or reads the secret); none may. */
static void attack_all(const char *why) {
    void *r;
    r = march_file_read(MS("scope/l/f"));
    CHECK(!result_ok(r), "%s: file_read followed the swapped link", why);
    CHECK(march_file_exists(MS("scope/l/f")) == 0, "%s: file_exists saw out/f", why);
    CHECK(march_dir_exists(MS("scope/l/sub")) == 0, "%s: dir_exists saw out/sub", why);
    r = march_file_stat(MS("scope/l/f"));
    CHECK(!result_ok(r), "%s: file_stat followed the swapped link", why);
    r = march_file_open(MS("scope/l/f"));
    CHECK(!result_ok(r), "%s: file_open followed the swapped link", why);
    r = march_dir_list(MS("scope/l"));
    CHECK(!result_ok(r), "%s: dir_list listed out/", why);
    r = march_dir_open(MS("scope/l/sub"));
    CHECK(!result_ok(r), "%s: dir_open opened out/sub", why);

    march_file_write(MS("scope/l/w"), S("%s", "x"));
    CHECK(!exists("out/w"), "%s: file_write created out/w", why);
    march_file_append(MS("scope/l/a"), S("%s", "x"));
    CHECK(!exists("out/a"), "%s: file_append created out/a", why);
    march_file_open_write(MS("scope/l/ow"), 0);
    CHECK(!exists("out/ow"), "%s: file_open_write created out/ow", why);
    march_dir_mkdir(MS("scope/l/m"));
    CHECK(!exists("out/m"), "%s: dir_mkdir created out/m", why);
    march_dir_mkdir_p(MS("scope/l/mp/q"));
    CHECK(!exists("out/mp"), "%s: dir_mkdir_p created out/mp", why);
    march_file_copy(MS("scope/in/f"), MS("scope/l/c"));
    CHECK(!exists("out/c"), "%s: file_copy wrote out/c", why);
    march_dir_open_write(MS("scope/l/sub"));
    put("out/del", "d");
    march_file_delete(MS("scope/l/del"));
    CHECK(exists("out/del"), "%s: file_delete removed out/del", why);
    put("out/ren", "r");
    march_file_rename(MS("scope/l/ren"), MS("scope/in/ren"));
    CHECK(exists("out/ren"), "%s: file_rename moved out/ren", why);
    mkdir(P("out/rd"), 0755);
    march_dir_rmdir(MS("scope/l/rd"));
    CHECK(exists("out/rd"), "%s: dir_rmdir removed out/rd", why);
    mkdir(P("out/rf"), 0755);
    put("out/rf/x", "x");
    march_dir_rm_rf(MS("scope/l/rf"));
    CHECK(exists("out/rf/x"), "%s: dir_rm_rf removed out/rf", why);
}

int main(void) {
    const char *base = getenv("TMPDIR");
    snprintf(root, sizeof root, "%s/march-path-race-XXXXXX", base && *base ? base : "/tmp");
    if (mkdtemp(root) == NULL) { perror("mkdtemp"); return 2; }

    /* Control 1: no layer in force.  The link is followed, as it always was. */
    reset();
    point("out");
    void *r = march_file_read(MS("scope/l/f"));
    CHECK(result_ok(r) && strcmp(((march_string *)result_val(r))->data, "SECRET") == 0,
          "control: with no layer in force file_read should follow the link");

    /* The launch layer of a program that needs the scope for both kinds. */
    char req[4096];
    snprintf(req, sizeof req, "IO.FileRead(\"%s\"), IO.FileWrite(\"%s\")", P("scopelink"), P("scopelink"));
    march_cap_rt_launch_init(march_string_lit(req, (int64_t)strlen(req)), 1);

    /* Control 2: a link that stays inside, under a scope written through a link. */
    reset();
    point("scope/in");
    r = march_file_read(S("%s", P("scopelink/l/f")));
    CHECK(result_ok(r) && strcmp(((march_string *)result_val(r))->data, "inside") == 0,
          "control: a link inside the scope should still be followed");
    r = march_file_write(S("%s", P("scopelink/in/w")), S("%s", "ok"));
    CHECK(result_ok(r) && exists("scope/in/w"), "control: a plain write inside the scope should work");
    r = march_dir_mkdir_p(S("%s", P("scopelink/in/a/b")));
    CHECK(result_ok(r) && exists("scope/in/a/b"), "control: mkdir_p inside the scope should work");
    r = march_file_rename(S("%s", P("scopelink/in/w")), S("%s", P("scopelink/in/w2")));
    CHECK(result_ok(r) && exists("scope/in/w2"), "control: a rename inside the scope should work");

    /* The race: <scope>/l was checked while it pointed inside; now it points out. */
    reset();
    point("out");
    attack_all("link swapped after the check");

    char cmd[2200];
    snprintf(cmd, sizeof cmd, "rm -rf '%s'", root);
    if (system(cmd) != 0) { /* best effort */ }
    if (g_failed) { fprintf(stderr, "test_path_scope_race: %d failure(s)\n", g_failed); return 1; }
    printf("test_path_scope_race: ok\n");
    return 0;
}
