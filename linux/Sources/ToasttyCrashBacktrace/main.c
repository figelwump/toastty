// toastty-crash-backtrace: starts swift-backtrace for a crashed Toastty
// (SWIFT_BACKTRACE swift-backtrace=<this file>, set by LinuxCrashBacktrace).
//
// The Swift runtime (6.4.1, CrashHandlerLinux.cpp) serves the crashed
// process's memory to swift-backtrace from a "memserver" thread over a
// socketpair. It spawns swift-backtrace with that socket on fd 4 but leaves
// the memserver's own end open in the child too, along with every other
// descriptor of the app (close-fds defaults to off). The runtime cannot pause
// threads that block all signals, such as GLib's gmain, so the process can
// die while the backtrace runs. The memserver then goes with it, but
// swift-backtrace still holds the other end itself: its read on fd 4 never
// sees end-of-file, and it waits forever and writes nothing (2026-12-09).
//
// This runs in place of swift-backtrace:
//   1. It closes every descriptor except 0-2 and fd 4, so a dead process
//      ends the read with end-of-file.
//   2. It starts a watchdog that stops swift-backtrace after
//      TIMEOUT_SECONDS. While swift-backtrace runs, the crashed app waits
//      for it with its window frozen.
//   3. It replaces itself with the real swift-backtrace from the same
//      directory, so the crashed process stays its parent (swift-backtrace
//      reads the process that started it).
#define _GNU_SOURCE
#include <errno.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

// Tests build with a shorter limit (-DTOASTTY_CRASH_BACKTRACE_TIMEOUT=2).
#ifndef TOASTTY_CRASH_BACKTRACE_TIMEOUT
#define TOASTTY_CRASH_BACKTRACE_TIMEOUT 120
#endif
enum { MEMSERVER_FD = 4, TIMEOUT_SECONDS = TOASTTY_CRASH_BACKTRACE_TIMEOUT };

static void close_range_or_loop(unsigned first, unsigned last) {
#ifdef SYS_close_range
    if (syscall(SYS_close_range, first, last, 0) == 0) {
        return;
    }
#endif
    long max = sysconf(_SC_OPEN_MAX);
    if (max < 0 || max > 1 << 20) {
        max = 1 << 20;
    }
    for (long fd = first; fd <= (long)last && fd < max; fd++) {
        close((int)fd);
    }
}

static void sleep_ms(long ms) {
    struct timespec ts = { ms / 1000, (ms % 1000) * 1000000L };
    while (nanosleep(&ts, &ts) != 0 && errno == EINTR) {
    }
}

// Runs in a child of swift-backtrace: when swift-backtrace exits, this
// process is reparented and returns.
static void watchdog(pid_t backtracer) {
    close(MEMSERVER_FD);
    for (long waited = 0; waited < TIMEOUT_SECONDS * 1000L; waited += 200) {
        if (getppid() != backtracer) {
            _exit(0);
        }
        sleep_ms(200);
    }
    if (getppid() == backtracer) {
        dprintf(STDERR_FILENO,
                "toastty-crash-backtrace: swift-backtrace ran for %d s; stopping it\n",
                TIMEOUT_SECONDS);
        kill(backtracer, SIGKILL);
    }
    _exit(0);
}

int main(int argc, char **argv) {
    (void)argc;
    close_range_or_loop(3, MEMSERVER_FD - 1);
    close_range_or_loop(MEMSERVER_FD + 1, ~0U);

    char self[PATH_MAX];
    ssize_t len = readlink("/proc/self/exe", self, sizeof(self) - 1);
    if (len <= 0) {
        dprintf(STDERR_FILENO, "toastty-crash-backtrace: cannot read /proc/self/exe\n");
        return 1;
    }
    self[len] = 0;
    char *slash = strrchr(self, '/');
    if (slash == NULL) {
        return 1;
    }
    char real[PATH_MAX];
    if (snprintf(real, sizeof(real), "%.*s/swift-backtrace", (int)(slash - self), self)
        >= (int)sizeof(real)) {
        return 1;
    }

    pid_t backtracer = getpid();
    pid_t child = fork();
    if (child == 0) {
        watchdog(backtracer);
    }

    argv[0] = real;
    execv(real, argv);
    dprintf(STDERR_FILENO, "toastty-crash-backtrace: cannot run %s: %s\n", real, strerror(errno));
    if (child > 0) {
        kill(child, SIGKILL);
    }
    return 1;
}
