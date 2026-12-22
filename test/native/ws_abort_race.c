/* WebSocket.abort against the server's own teardown of the same socket
 * (runtime/march_http.c, march_ws_abort and march_ws_sock_done), each case
 * held in its window by march_ws_abort_test_hook.  Run by
 * ws_abort_race.march, which links the whole runtime. */
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

extern void   *march_ws_sock_new(int64_t v, void **box_out);
extern void    march_ws_sock_done(void *box);
extern int64_t march_ws_abort(void *box, int64_t code, void *reason);
extern void   *march_string_lit(const char *s, int64_t len);
extern void    march_incrc(void *p);
extern void    march_decrc(void *p);
extern void  (*march_ws_abort_test_hook)(int stage);

static void ms(int n) {
    struct timespec ts = { n / 1000, (long)(n % 1000) * 1000000 };
    nanosleep(&ts, NULL);
}

static void *g_box;
static int g_server_fd;
static _Atomic int g_go;        /* the abort reached the window */
static _Atomic int g_started;   /* the teardown thread is about to call in */
static _Atomic int g_torn;      /* the teardown returned and closed the fd */
static int g_stage, g_until_torn, g_reused_fd;

/* In the window: let the teardown run, for long enough that it reaches the
 * socket if nothing holds it back, or until it is over. */
static void hold(int stage) {
    if (stage != g_stage) return;
    atomic_store(&g_go, 1);
    while (!atomic_load(&g_started)) ms(1);
    if (g_until_torn) { while (!atomic_load(&g_torn)) ms(1); }
    else ms(300);
}

/* The handler returned: what every upgrade path does next. */
static void *teardown(void *arg) {
    (void)arg;
    while (!atomic_load(&g_go)) ms(1);
    atomic_store(&g_started, 1);
    march_ws_sock_done(g_box);
    close(g_server_fd);
    if (g_until_torn) {
        /* Another connection gets the number at once. */
        int sv[2];
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0) {
            g_reused_fd = sv[0] == g_server_fd ? sv[1] : sv[1] == g_server_fd ? sv[0] : -1;
        }
    }
    atomic_store(&g_torn, 1);
    return NULL;
}

static void *aborter(void *arg) {
    *(int64_t *)arg = march_ws_abort(g_box, 4000, march_string_lit("app", 3));
    return NULL;
}

/* What the peer reads until the stream ends. */
static int peer_reads(int fd, unsigned char *buf, int cap) {
    int n = 0;
    for (;;) {
        struct pollfd p = { fd, POLLIN, 0 };
        if (poll(&p, 1, 5000) <= 0) return -1;
        ssize_t r = recv(fd, buf + n, (size_t)(cap - n), 0);
        if (r <= 0) return n;
        n += (int)r;
    }
}

/* One abort held at [stage] while the server tears the socket down.  Returns
 * (abort's answer) + 10 * (the peer got Close(4000, "app") and nothing else)
 * + 100 * (the peer got nothing) + 1000 * (a connection that reused the
 * descriptor number still works). */
int64_t ws_race(int64_t stage, int64_t until_torn) {
    int sv[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv)) return -1;
    g_stage = (int)stage; g_until_torn = (int)until_torn;
    g_reused_fd = -1;
    atomic_store(&g_go, 0); atomic_store(&g_started, 0); atomic_store(&g_torn, 0);
    g_server_fd = sv[0];
    void *sock = march_ws_sock_new(sv[0], &g_box);
    march_incrc(g_box);              /* the aborting task's reference */
    march_ws_abort_test_hook = hold;
    int64_t won = -1;
    pthread_t a, t;
    pthread_create(&t, NULL, teardown, NULL);
    pthread_create(&a, NULL, aborter, &won);
    pthread_join(a, NULL);
    pthread_join(t, NULL);
    march_ws_abort_test_hook = NULL;
    static const unsigned char want[] = { 0x88, 5, 0x0F, 0xA0, 'a', 'p', 'p' };
    unsigned char got[64];
    int n = peer_reads(sv[1], got, sizeof got);
    int64_t r = won;
    if (n == (int)sizeof want && memcmp(got, want, sizeof want) == 0) r += 10;
    if (n == 0) r += 100;
    if (g_reused_fd >= 0) {
        char c = 0;
        if (send(g_server_fd, "x", 1, 0) == 1 && recv(g_reused_fd, &c, 1, 0) == 1 && c == 'x'
            && send(g_reused_fd, "y", 1, 0) == 1 && recv(g_server_fd, &c, 1, 0) == 1 && c == 'y')
            r += 1000;
        close(g_reused_fd); close(g_server_fd);
    }
    close(sv[1]);
    march_decrc(g_box);
    march_decrc(sock);
    return r;
}

/* [rounds] sockets, each aborted by 8 threads at once while the server tears
 * it down, no window held open.  Counts the rounds that broke a rule: at most
 * one abort wins; if one did the peer got the whole Close frame, if none did
 * it got nothing. */
int64_t ws_storm(int64_t rounds) {
    int64_t bad = 0;
    for (int64_t i = 0; i < rounds; i++) {
        int sv[2];
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv)) return -1;
        g_server_fd = sv[0]; g_until_torn = 0;
        atomic_store(&g_go, 0);
        void *sock = march_ws_sock_new(sv[0], &g_box);
        march_incrc(g_box);
        int64_t won[8];
        pthread_t a[8], t;
        pthread_create(&t, NULL, teardown, NULL);
        for (int k = 0; k < 8; k++) {
            if (k == (int)(i % 8)) atomic_store(&g_go, 1);
            pthread_create(&a[k], NULL, aborter, &won[k]);
        }
        int64_t wins = 0;
        for (int k = 0; k < 8; k++) { pthread_join(a[k], NULL); wins += won[k]; }
        pthread_join(t, NULL);
        unsigned char got[64];
        int n = peer_reads(sv[1], got, sizeof got);
        if (wins > 1 || n != (wins ? 7 : 0)) bad++;
        close(sv[1]);
        march_decrc(g_box);
        march_decrc(sock);
    }
    return bad;
}
