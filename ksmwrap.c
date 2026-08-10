/* ksmwrap - opt a process tree into KSM, then exec the real command.
 *
 * KSM is opt-in per process. The only mechanism is
 * prctl(PR_SET_MEMORY_MERGE) (Linux 6.4+), which acts only on the calling
 * process and cannot be applied to one already running. The flag marks all
 * current and future anonymous mappings VM_MERGEABLE and survives fork() and
 * execve(), so setting it here and exec'ing wine covers eqgame.exe and every
 * child wine spawns.
 *
 * Failure is non-fatal: the client still launches, just without dedup.
 * eqmem.sh flags any client showing [KSM OFF].
 *
 * build: gcc -O2 -o ksmwrap ksmwrap.c        (eqsetup.sh does this)
 * usage: ./ksmwrap wine eqgame.exe ...
 *        ./ksmwrap sh -c 'grep ksm_merge_any /proc/self/ksm_stat'   # self-test
 */
#include <stdio.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <sys/prctl.h>

#ifndef PR_SET_MEMORY_MERGE
#define PR_SET_MEMORY_MERGE 67
#endif

int main(int argc, char **argv)
{
    if (argc < 2) {
        fprintf(stderr, "usage: %s <command> [args...]\n", argv[0]);
        return 2;
    }

    if (prctl(PR_SET_MEMORY_MERGE, 1, 0, 0, 0) != 0) {
        /* Not fatal - launch the game anyway, just without dedup. */
        fprintf(stderr, "ksmwrap: PR_SET_MEMORY_MERGE failed: %s\n",
                strerror(errno));
        if (errno == EINVAL)
            fprintf(stderr, "ksmwrap: kernel lacks CONFIG_KSM or the prctl.\n");
    }

    execvp(argv[1], &argv[1]);
    fprintf(stderr, "ksmwrap: exec %s: %s\n", argv[1], strerror(errno));
    return 127;
}
