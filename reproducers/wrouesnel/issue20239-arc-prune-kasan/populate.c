/*
 * populate ROOT NFILES NSNAP: a backup-style tree for the openzfs/zfs#20239
 * workload (as zfs-bug-hunt repros/i20239/repro.sh makes it with Python).
 * ROOT/snap.0 holds NFILES files of 0..9000 bytes in 400x40 directories;
 * every 7th has a user xattr, every 5th an in-directory hardlink (.l1),
 * every 11th a cross-directory hardlink.  snap.1 .. snap.NSNAP-1 are
 * hardlinked copies of snap.0 (cp -al) in which the files ending in "S3"
 * (S = the snapshot number) are new inodes, like an incremental backup.
 */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>

static unsigned long long rs = 20239;
static unsigned rnd(void) { rs = rs * 6364136223846793005ULL + 1442695040888963407ULL; return rs >> 33; }

static void mkdirs(char *p)
{
	for (char *s = p + 1; *s; s++)
		if (*s == '/') { *s = 0; mkdir(p, 0755); *s = '/'; }
	mkdir(p, 0755);
}

static void wfile(const char *p, size_t n)
{
	static char buf[9000];
	int fd = open(p, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (fd < 0) { perror(p); exit(2); }
	for (size_t i = 0; i < n; i++) buf[i] = rnd();
	if (n && write(fd, buf, n) != (ssize_t)n) { perror(p); exit(2); }
	close(fd);
}

static void lnk(const char *a, const char *b)
{
	if (link(a, b) && errno != EEXIST) { perror(b); exit(2); }
}

int main(int argc, char **argv)
{
	static const size_t sizes[] = { 0, 100, 700, 3000, 9000 };
	char d[2048], p[4096], q[4096];
	if (argc != 4) { fprintf(stderr, "usage: populate ROOT NFILES NSNAP\n"); return 2; }
	const char *root = argv[1];
	int n = atoi(argv[2]), ns = atoi(argv[3]);
	for (int i = 0; i < n; i++) {
		snprintf(d, sizeof d, "%s/snap.0/d%03d/e%02d", root, i % 400, (i / 400) % 40);
		mkdirs(d);
		snprintf(p, sizeof p, "%s/f%06d", d, i);
		wfile(p, sizes[rnd() % 5]);
		if (i % 7 == 0 && setxattr(p, "user.i20239", "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", 40, 0))
			perror("setxattr");
		if (i % 5 == 0) { snprintf(q, sizeof q, "%s.l1", p); lnk(p, q); }
		if (i % 11 == 0) {
			snprintf(q, sizeof q, "%s/snap.0/d%03d", root, (i * 7) % 400);
			mkdirs(q);
			snprintf(q + strlen(q), sizeof q - strlen(q), "/x%06d", i);
			lnk(p, q);
		}
	}
	for (int s = 1; s < ns; s++) {
		for (int i = 0; i < n; i++) {
			const char *names[3] = { "f%06d", "f%06d.l1", NULL };
			snprintf(d, sizeof d, "%s/snap.%d/d%03d/e%02d", root, s, i % 400, (i / 400) % 40);
			mkdirs(d);
			for (int k = 0; names[k]; k++) {
				char nm[64];
				snprintf(nm, sizeof nm, names[k], i);
				snprintf(p, sizeof p, "%s/snap.0/d%03d/e%02d/%s", root, i % 400, (i / 400) % 40, nm);
				snprintf(q, sizeof q, "%s/%s", d, nm);
				if (access(p, F_OK)) continue;
				if (k == 0 && i % 10 == 3 && (i / 10) % 10 == s) wfile(q, 500); /* a new inode */
				else lnk(p, q);
			}
			if (i % 11 == 0) {
				snprintf(p, sizeof p, "%s/snap.0/d%03d/x%06d", root, (i * 7) % 400, i);
				snprintf(q, sizeof q, "%s/snap.%d/d%03d", root, s, (i * 7) % 400);
				mkdirs(q);
				snprintf(q + strlen(q), sizeof q - strlen(q), "/x%06d", i);
				lnk(p, q);
			}
		}
	}
	return 0;
}
