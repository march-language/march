/* test_scheduler_exit_kill.c: a worker that is about to exit is not signalled
 * after it has gone.
 *
 * The preemption daemon looks at a scheduler's `running` and `busy`, then
 * calls pthread_kill on its thread.  march_sched_run joins the workers before
 * it stops the daemon, so a worker could finish, exit and be joined between
 * the two, and pthread_kill then read a freed thread descriptor: a SIGSEGV
 * after a program's last line of output.
 *
 * The runtime is compiled here with MARCH_TEST_PREEMPT_KILL_DELAY_US, which
 * makes the daemon sleep between the look and the kill.  Each round runs
 * processes that are busy for a few quanta and then all finish.  glibc keeps
 * up to 40 MB of the stacks of finished threads mapped, and only a descriptor
 * in an unmapped stack faults, so main raises the thread stack size: without
 * it the call is just as wrong and nothing shows. */
#ifndef _GNU_SOURCE
#  define _GNU_SOURCE
#endif
#include "../runtime/march_scheduler.h"
#include <stdio.h>
#include <stdint.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

#define ROUNDS 40

static int64_t now_us(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (int64_t)t.tv_sec * 1000000 + t.tv_nsec / 1000;
}

static void busy(void *arg) {
    int64_t until = now_us() + (int64_t)(intptr_t)arg;
    while (now_us() < until) { }
}

int main(int argc, char **argv) {
    (void)argc;
    struct rlimit rl;
    const rlim_t want = 64u * 1024 * 1024;
    /* glibc reads the default thread stack size at startup, so exec once. */
    if (getrlimit(RLIMIT_STACK, &rl) == 0 && rl.rlim_cur != want
            && (rl.rlim_max == RLIM_INFINITY || rl.rlim_max >= want)) {
        rl.rlim_cur = want;
        if (setrlimit(RLIMIT_STACK, &rl) == 0) execv(argv[0], argv);
    }
    for (int r = 0; r < ROUNDS; r++) {
        march_sched_init();
        for (int i = 0; i < 8; i++)
            march_sched_spawn(busy, (void *)(intptr_t)(3000 + 700 * i));
        march_sched_request_shutdown();
        march_sched_run();
    }
    printf("PASS: %d rounds, no signal to a worker that had exited\n", ROUNDS);
    return 0;
}
