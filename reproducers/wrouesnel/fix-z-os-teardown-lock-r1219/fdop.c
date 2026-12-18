/*
 * fdop OP SRC DST GO OUT: open SRC and DST read-write, write "ready" to
 * OUT.ready, wait until the file GO exists, then run OP on the open
 * descriptors and write "ok" or the error name to OUT.  OP is fsync (of
 * DST), clone (FICLONE SRC onto DST), copy (copy_file_range of 128 KiB) or
 * dedupe (FIDEDUPERANGE of 128 KiB).  The descriptors are opened first, so
 * the operation itself needs no lookup or open.  The same helper as the
 * branch's ZTS kshlib (zfs_rollback_suspended.kshlib suspended_fd_op), in C.
 */
#define	_GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/fs.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

#define	N	131072

static void
put(const char *path, const char *s)
{
	FILE *f = fopen(path, "w");

	if (f != NULL) {
		fprintf(f, "%s\n", s);
		fclose(f);
	}
}

int
main(int argc, char **argv)
{
	char ready[4096], res[64];
	int s, d, err = 0;

	if (argc != 6) {
		fprintf(stderr, "usage: fdop OP SRC DST GO OUT\n");
		return (2);
	}
	if ((s = open(argv[2], O_RDWR)) < 0 || (d = open(argv[3], O_RDWR)) < 0) {
		perror("open");
		return (2);
	}
	snprintf(ready, sizeof (ready), "%s.ready", argv[5]);
	put(ready, "ready");
	while (access(argv[4], F_OK) != 0)
		usleep(50000);

	if (strcmp(argv[1], "fsync") == 0) {
		if (fsync(d) != 0)
			err = errno;
	} else if (strcmp(argv[1], "clone") == 0) {
		if (ioctl(d, FICLONE, s) != 0)
			err = errno;
	} else if (strcmp(argv[1], "copy") == 0) {
		loff_t i = 0, o = 0;
		ssize_t n = copy_file_range(s, &i, d, &o, N, 0);
		if (n < 0)
			err = errno;
		else if (n != N)
			err = EIO;
	} else if (strcmp(argv[1], "dedupe") == 0) {
		struct file_dedupe_range *r = calloc(1, sizeof (*r) +
		    sizeof (struct file_dedupe_range_info));
		r->src_offset = 0;
		r->src_length = N;
		r->dest_count = 1;
		r->info[0].dest_fd = d;
		r->info[0].dest_offset = 0;
		if (ioctl(s, FIDEDUPERANGE, r) != 0)
			err = errno;
		else if (r->info[0].status != 0 ||
		    r->info[0].bytes_deduped != N)
			err = EIO;
	} else {
		fprintf(stderr, "fdop: unknown op %s\n", argv[1]);
		return (2);
	}
	if (err == 0)
		snprintf(res, sizeof (res), "ok");
	else
		snprintf(res, sizeof (res), "%s", strerrorname_np(err) ?
		    strerrorname_np(err) : strerror(err));
	put(argv[5], res);
	return (err == 0 ? 0 : 1);
}
