/*
 * rwriter DIR JOBS FILE_MIB SECONDS: JOBS processes, each doing 4 KiB
 * buffered pwrite()s at random 4 KiB-aligned offsets of DIR/wN (FILE_MIB
 * MiB), for SECONDS seconds (like fio --rw=randwrite --bs=4k
 * --ioengine=psync).  Prints the MiB written and the longest write.
 */
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static double
now(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (ts.tv_sec + ts.tv_nsec / 1e9);
}

int
main(int argc, char **argv)
{
	if (argc != 5) {
		fprintf(stderr, "usage: rwriter DIR JOBS FILE_MIB SECONDS\n");
		return (2);
	}
	int jobs = atoi(argv[2]);
	long long blocks = atoll(argv[3]) * 256;
	double secs = atof(argv[4]);
	int pfd[2];
	if (pipe(pfd) != 0)
		return (2);
	for (int j = 0; j < jobs; j++) {
		if (fork() != 0)
			continue;
		char path[4096], buf[4096];
		snprintf(path, sizeof (path), "%s/w%d", argv[1], j);
		int fd = open(path, O_WRONLY | O_CREAT, 0644);
		if (fd < 0) {
			perror(path);
			_exit(1);
		}
		unsigned int seed = getpid();
		for (int i = 0; i < 4096; i++)
			buf[i] = rand_r(&seed);
		double t0 = now(), end = t0 + secs, maxlat = 0;
		long long n = 0;
		while (now() < end) {
			off_t off = (off_t)(rand_r(&seed) % blocks) * 4096;
			memcpy(buf, &n, sizeof (n));	/* never the same bytes */
			double a = now();
			if (pwrite(fd, buf, 4096, off) != 4096) {
				perror("pwrite");
				_exit(1);
			}
			double l = now() - a;
			if (l > maxlat)
				maxlat = l;
			n++;
		}
		close(fd);
		double r[2] = { n * 4096.0, maxlat };
		if (write(pfd[1], r, sizeof (r)) != sizeof (r))
			_exit(1);
		_exit(0);
	}
	close(pfd[1]);
	double bytes = 0, maxlat = 0, r[2];
	while (read(pfd[0], r, sizeof (r)) == sizeof (r)) {
		bytes += r[0];
		if (r[1] > maxlat)
			maxlat = r[1];
	}
	int st, rc = 0;
	while (wait(&st) > 0)
		if (!WIFEXITED(st) || WEXITSTATUS(st) != 0)
			rc = 1;
	printf("writers: %d jobs, %.0f MiB in %.0f s (%.0f KiB/s), longest write %.2f s\n",
	    jobs, bytes / 1048576, secs, bytes / 1024 / secs, maxlat);
	return (rc);
}
