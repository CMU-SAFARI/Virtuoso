/*
 * frag_daemon.c — Memory fragmentation daemon for Revelator benchmarking.
 *
 * Creates realistic memory fragmentation before the stress test runs:
 *   1) Allocates many 4KB-page-aligned mmap regions (256 MB total)
 *   2) Touches every page to force physical allocation
 *   3) Frees every other region (checkerboard pattern)
 *   4) Stays resident (keeping the un-freed regions pinned) so that
 *      the buddy allocator must work around the holes.
 *
 * The result: physical memory is ~50% occupied in a fragmented pattern,
 * making buddy coalescing harder and exercising allocator robustness.
 *
 * Compile: gcc -static -O2 -o frag_daemon frag_daemon.c
 * Usage:   frag_daemon &          (backgrounded; stays resident)
 *          frag_daemon --exit      (fragments then exits — for testing)
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <signal.h>

/* ---------- tunables ---------- */
#define FRAG_TOTAL_MB 256      /* total memory to allocate initially    */
#define CHUNK_SIZE (64 * 1024) /* 64 KB per chunk (16 pages)            */
#define PAGE_SZ 4096

/* derived */
#define FRAG_TOTAL_BYTES ((unsigned long)FRAG_TOTAL_MB * 1024 * 1024)
#define NUM_CHUNKS (FRAG_TOTAL_BYTES / CHUNK_SIZE)

static volatile int keep_running = 1;

static void sig_handler(int sig)
{
    (void)sig;
    keep_running = 0;
}

int main(int argc, char **argv)
{
    int exit_after = 0;
    void **chunks;
    unsigned long i;
    unsigned long kept = 0, freed = 0;

    if (argc > 1 && strcmp(argv[1], "--exit") == 0)
        exit_after = 1;

    signal(SIGTERM, sig_handler);
    signal(SIGINT, sig_handler);

    printf("frag_daemon: allocating %d MB in %lu x %d-KB chunks...\n",
           FRAG_TOTAL_MB, (unsigned long)NUM_CHUNKS, CHUNK_SIZE / 1024);
    fflush(stdout);

    chunks = calloc(NUM_CHUNKS, sizeof(void *));
    if (!chunks)
    {
        fprintf(stderr, "frag_daemon: calloc for chunk array failed\n");
        return 1;
    }

    /* Phase 1: allocate and touch all chunks */
    for (i = 0; i < NUM_CHUNKS; i++)
    {
        chunks[i] = mmap(NULL, CHUNK_SIZE, PROT_READ | PROT_WRITE,
                         MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (chunks[i] == MAP_FAILED)
        {
            fprintf(stderr, "frag_daemon: mmap failed at chunk %lu/%lu\n",
                    i, (unsigned long)NUM_CHUNKS);
            chunks[i] = NULL;
            break;
        }
        /* Touch every page in this chunk to force physical allocation */
        volatile char *p = (volatile char *)chunks[i];
        unsigned long pg;
        for (pg = 0; pg < CHUNK_SIZE; pg += PAGE_SZ)
            p[pg] = (char)(i & 0xff);
    }
    unsigned long allocated = i;

    printf("frag_daemon: allocated %lu chunks (%lu MB)\n",
           allocated, (allocated * CHUNK_SIZE) / (1024 * 1024));
    fflush(stdout);

    /* Phase 2: free every other chunk → checkerboard fragmentation */
    for (i = 0; i < allocated; i++)
    {
        if ((i & 1) == 1)
        { /* free odd-indexed chunks */
            munmap(chunks[i], CHUNK_SIZE);
            chunks[i] = NULL;
            freed++;
        }
        else
        {
            kept++;
        }
    }

    printf("frag_daemon: fragmented — kept %lu chunks (%lu MB), "
           "freed %lu chunks (%lu MB)\n",
           kept, (kept * CHUNK_SIZE) / (1024 * 1024),
           freed, (freed * CHUNK_SIZE) / (1024 * 1024));
    printf("frag_daemon: memory is now ~50%% fragmented\n");
    fflush(stdout);

    if (exit_after)
    {
        printf("frag_daemon: --exit mode, cleaning up and exiting\n");
        fflush(stdout);
        goto cleanup;
    }

    /* Phase 3: stay resident to keep fragmentation pinned */
    printf("frag_daemon: staying resident (PID %d) — "
           "send SIGTERM to release\n",
           getpid());
    fflush(stdout);

    while (keep_running)
        sleep(60);

    printf("frag_daemon: received signal, cleaning up...\n");
    fflush(stdout);

cleanup:
    for (i = 0; i < allocated; i++)
    {
        if (chunks[i])
            munmap(chunks[i], CHUNK_SIZE);
    }
    free(chunks);

    printf("frag_daemon: done\n");
    fflush(stdout);
    return 0;
}
