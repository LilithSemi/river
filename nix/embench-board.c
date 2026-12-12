/* Board support of Embench for a Linux process: the time between the two
   triggers, in milliseconds, goes to the standard output. */
#include <stdio.h>
#include <time.h>
#include <support.h>

static struct timespec start;

void
initialise_board (void)
{
}

void __attribute__ ((noinline))
start_trigger (void)
{
  clock_gettime (CLOCK_MONOTONIC, &start);
}

void __attribute__ ((noinline))
stop_trigger (void)
{
  struct timespec stop;
  clock_gettime (CLOCK_MONOTONIC, &stop);
  long ms = (stop.tv_sec - start.tv_sec) * 1000
    + (stop.tv_nsec - start.tv_nsec) / 1000000;
  printf ("%s %ld\n", EMBENCH_NAME, ms);
  fflush (stdout);
}
