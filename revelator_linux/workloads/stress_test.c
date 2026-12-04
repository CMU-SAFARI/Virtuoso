/*
 * stress_test.c - Anonymous page-fault heavy stress test for Revelator kernel.
 * Allocates 512MB of anonymous memory in mmap() and touches one byte per page
 * in multiple passes, exercising the Revelator hash-based page placement path.
 *
 * Compile:  gcc -static -O2 -o stress_test stress_test.c
 * Expected: exits 0 with "STRESS OK" printed to stdout.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <errno.h>

#define MAP_SIZE (512UL * 1024 * 1024) /* 512MB */
#define PAGE_SIZE 4096
#define PASSES 3

int main(void)
{
    long nrpages = MAP_SIZE / PAGE_SIZE;
    int pass;
    char *p;

    printf("stress_test: mmap %lu MB anonymous memory...\n",
           MAP_SIZE / (1024 * 1024));
    fflush(stdout);

    p = mmap(NULL, MAP_SIZE, PROT_READ | PROT_WRITE,
             MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (p == MAP_FAILED)
    {
        fprintf(stderr, "stress_test: mmap failed: %d\n", errno);
        return 1;
    }

    printf("stress_test: touching %ld pages x %d passes...\n",
           nrpages, PASSES);
    fflush(stdout);

    for (pass = 0; pass < PASSES; pass++)
    {
        long i;
        for (i = 0; i < nrpages; i++)
        {
            /* Write then read back to force page fault on first touch
             * and verify data integrity on subsequent passes. */
            p[i * PAGE_SIZE] = (char)(i & 0xff);
        }
        for (i = 0; i < nrpages; i++)
        {
            if (p[i * PAGE_SIZE] != (char)(i & 0xff))
            {
                fprintf(stderr,
                        "stress_test: data error at page %ld (pass %d)\n",
                        i, pass);
                munmap(p, MAP_SIZE);
                return 1;
            }
        }
        printf("  pass %d/%d done\n", pass + 1, PASSES);
        fflush(stdout);
    }

    munmap(p, MAP_SIZE);

    printf("STRESS OK\n");
    fflush(stdout);
    return 0;
}
