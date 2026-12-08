/* runtime/march_preempt.h — guard blocking syscalls against preemption signals.
 *
 * The scheduler preempts green threads by delivering SIGUSR1 (or the signal
 * configured by $MARCH_PREEMPT_SIGNAL; "SIGUSR1" below means that signal) to every scheduler
 * thread roughly every MARCH_QUANTUM_US (1ms); see runtime/march_scheduler.c.
 * That signal must NOT interrupt a blocking libc call, for three distinct
 * reasons:
 *
 *   - getaddrinfo() runs through libdispatch/libsystem_info on macOS and is not
 *     async-signal-safe.  A SIGUSR1 landing inside it (very likely, since
 *     resolving "localhost" takes several ms while preemption fires every 1ms)
 *     corrupts the dispatch state and aborts the whole process with SIGILL.
 *
 *   - recv()/send()/connect() would return EINTR, which most callers do not
 *     retry, surfacing as spurious "connection closed" errors or wedged reads.
 *
 *   - MOST SUBTLY, AND THE REASON READ DEADLINES NEED THIS: SIGUSR1 is installed
 *     with SA_RESTART (march_scheduler.c), so the kernel RESTARTS an interrupted
 *     recv() rather than failing it — and a restarted recv() restarts its
 *     SO_RCVTIMEO timer from zero.  With preemption firing every ~1ms and a
 *     deadline measured in hundreds of ms, the timer can never accumulate: the
 *     socket option is correctly set, reports correctly on getsockopt, and is
 *     silently defeated, leaving the read blocked forever.  Any read that must
 *     honour a deadline — plain recv() or an SSL_read() sitting on top of one —
 *     has to mask SIGUSR1 for its duration.
 *
 * Blocking SIGUSR1 for the duration of the call leaves the signal pending; the
 * kernel delivers it the instant the mask is lifted, so preemption is merely
 * deferred past the syscall, never lost.  A thread parked in a blocking syscall
 * is not burning its scheduling quantum anyway, so deferral is harmless.
 *
 * EXEMPT: calls that cannot block.  A recv()/send()/sendmsg() that passes
 * MSG_DONTWAIT (or runs on an O_NONBLOCK fd) and gets its deadline from a
 * readiness wait (march_sched_wait_fd / march_wait_readable) rather than from
 * SO_RCVTIMEO during the call needs no mask, because none of the three reasons
 * above applies: it is not getaddrinfo; it returns at once (data, EAGAIN, or
 * an error), so the window for EINTR is the copy itself and every caller
 * still retries EINTR; and there is no in-call SO_RCVTIMEO timer for an
 * SA_RESTART restart to reset.  The preempt handler itself
 * (march_preempt_signal_handler) only sets flags and saves/restores errno, so
 * it is harmless if it lands mid-call.  Dropping the mask there saves two
 * sigprocmask syscalls per read or write on the socket fast path (it was
 * ~half the syscalls of a Depot reply read).  KEEP the mask on: socket() and
 * connect() in tcp_connect; SSL reads/writes on blocking sockets; any recv()
 * without MSG_DONTWAIT on a blocking fd; anything near getaddrinfo.
 *
 * NOTE the scope limit called out in PR #320: pthread_sigmask is per-OS-thread
 * while green threads multiplex over those threads.  That is sound here because
 * the mask is taken and released around a single syscall on the thread actually
 * making it, with no yield point in between — do not hold it across anything
 * that can reschedule.
 */
#pragma once
#include <pthread.h>
#include <signal.h>

/* The preemption signal actually in use (SIGUSR1 unless configured); defined
 * in march_scheduler.c, see march_scheduler.h. */
int march_preempt_signal(void);

static inline void march_block_preempt(sigset_t *saved) {
    sigset_t blk;
    sigemptyset(&blk);
    sigaddset(&blk, march_preempt_signal());
    pthread_sigmask(SIG_BLOCK, &blk, saved);
}

static inline void march_unblock_preempt(const sigset_t *saved) {
    pthread_sigmask(SIG_SETMASK, saved, NULL);
}
