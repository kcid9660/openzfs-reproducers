/*
 * rdeof: getdents64() at the end of a directory.
 *   rdeof list DIR N          read DIR/d0 .. DIR/d<N-1> to EOF (getdents64
 *                             until it returns 0); prints the call counts
 *   rdeof eof DIR REPS        read DIR to EOF, note the EOF cookie E
 *                             (lseek(fd, 0, SEEK_CUR)), then REPS times:
 *                             lseek(fd, E) + getdents64 (must return 0)
 *   rdeof rollback DIR DS     DIR holds two subdirectories; the one that
 *                             comes last in readdir order is removed, DIR is
 *                             read to EOF (cookie E), DS is rolled back to
 *                             DS@rdeof (taken before the removal), and a
 *                             getdents64 from E must return the name again
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

struct d64 {
	unsigned long long ino;
	long long off;
	unsigned short reclen;
	unsigned char type;
	char name[];
};
static char buf[65536];

static long
gd(int fd)
{
	return (syscall(SYS_getdents64, fd, buf, sizeof (buf)));
}

/* names in buf (skipping . and ..), appended to out; returns the count */
static int
names(long n, char out[][256], int max, int have)
{
	for (long o = 0; o < n; ) {
		struct d64 *d = (struct d64 *)(buf + o);
		if (strcmp(d->name, ".") && strcmp(d->name, "..") && have < max)
			snprintf(out[have++], 256, "%s", d->name);
		o += d->reclen;
	}
	return (have);
}

static double
now(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return (t.tv_sec + t.tv_nsec / 1e9);
}

int
main(int argc, char **argv)
{
	if (argc < 4)
		return (2);
	char path[4096];
	if (strcmp(argv[1], "list") == 0) {
		int n = atoi(argv[3]);
		long calls = 0, eofcalls = 0;
		for (int i = 0; i < n; i++) {
			snprintf(path, sizeof (path), "%s/d%d", argv[2], i);
			int fd = open(path, O_RDONLY | O_DIRECTORY);
			if (fd < 0) { perror(path); return (1); }
			long r;
			while ((r = gd(fd)) > 0)
				calls++;
			if (r < 0) { perror("getdents64"); return (1); }
			calls++; eofcalls++;
			close(fd);
		}
		printf("listed %d directories: %ld getdents64 calls, %ld of them at EOF (returned 0)\n",
		    n, calls, eofcalls);
		return (0);
	}
	if (strcmp(argv[1], "eof") == 0) {
		int reps = atoi(argv[3]);
		int fd = open(argv[2], O_RDONLY | O_DIRECTORY);
		if (fd < 0) { perror(argv[2]); return (1); }
		while (gd(fd) > 0)
			;
		off_t e = lseek(fd, 0, SEEK_CUR);
		double t0 = now();
		for (int i = 0; i < reps; i++) {
			lseek(fd, e, SEEK_SET);
			long r = gd(fd);
			if (r != 0) {
				printf("getdents64 at the EOF cookie returned %ld\n", r);
				return (1);
			}
		}
		double t = now() - t0;
		printf("%d getdents64 calls at the EOF cookie %lld: all returned 0, %.2f us per call\n",
		    reps, (long long)e, t * 1e6 / reps);
		return (0);
	}
	if (strcmp(argv[1], "rollback") == 0) {
		static char nm[16][256], after[16][256];
		char cmd[8192];
		int fd = open(argv[2], O_RDONLY | O_DIRECTORY);
		if (fd < 0) { perror(argv[2]); return (1); }
		int k = 0;
		long r;
		while ((r = gd(fd)) > 0)
			k = names(r, nm, 16, k);
		if (k != 2) { printf("expected 2 entries, found %d\n", k); return (1); }
		printf("  readdir order: %s, %s  (the last one, %s, is removed)\n", nm[0], nm[1], nm[1]);
		snprintf(cmd, sizeof (cmd), "zfs snapshot %s@rdeof", argv[3]);
		printf("  # %s\n", cmd);
		if (system(cmd) != 0) return (1);
		snprintf(path, sizeof (path), "%s/%s", argv[2], nm[1]);
		printf("  # rmdir %s\n", path);
		if (rmdir(path) != 0) { perror(path); return (1); }
		lseek(fd, 0, SEEK_SET);
		k = 0;
		while ((r = gd(fd)) > 0)
			k = names(r, after, 16, k);
		off_t e = lseek(fd, 0, SEEK_CUR);
		printf("  read to EOF: %d entr%s (%s), EOF cookie E = %lld; one more read at E: %ld bytes\n",
		    k, k == 1 ? "y" : "ies", k ? after[0] : "-", (long long)e, gd(fd));
		snprintf(cmd, sizeof (cmd), "zfs rollback %s@rdeof", argv[3]);
		printf("  # %s   (the directory stays open)\n", cmd);
		if (system(cmd) != 0) return (1);
		lseek(fd, e, SEEK_SET);
		r = gd(fd);
		k = r > 0 ? names(r, after, 16, 0) : 0;
		printf("  getdents64 from E after the rollback: %ld bytes%s%s\n", r,
		    k ? ", name " : "", k ? after[0] : "");
		if (k == 1 && strcmp(after[0], nm[1]) == 0) {
			printf("ROLLBACK OK: %s came back at E\n", nm[1]);
			return (0);
		}
		printf("ROLLBACK MISSED: %s is back in the directory but not returned from E\n", nm[1]);
		return (3);
	}
	return (2);
}
