/*
 * mmapdirty -- bug #439 demo helper.
 *   mmapdirty dirty FILE BYTE    store BYTE into every byte of FILE through a
 *                                shared mapping, unmap and exit without
 *                                msync(2)/fsync(2): the pages stay dirty in
 *                                the page cache for writeback to deal with
 *   mmapdirty fill FILE SIZE BYTE  write a file of SIZE bytes of BYTE (the
 *                                expected contents)
 * BYTE is a number (0xa5); exit status 0 on success.
 */
#define _GNU_SOURCE
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

int
main(int argc, char **argv)
{
	int fd;

	if (argc == 4 && strcmp(argv[1], "dirty") == 0) {
		struct stat st;
		int b = (int)strtol(argv[3], NULL, 0);
		char *m;

		if ((fd = open(argv[2], O_RDWR)) < 0 || fstat(fd, &st) != 0) {
			perror(argv[2]);
			return (1);
		}
		m = mmap(NULL, st.st_size, PROT_READ | PROT_WRITE, MAP_SHARED,
		    fd, 0);
		if (m == MAP_FAILED) {
			perror("mmap");
			return (1);
		}
		memset(m, b, st.st_size);
		munmap(m, st.st_size);
		close(fd);
		printf("stored 0x%02x into all %lld bytes of %s through a "
		    "shared mapping (no msync, no fsync)\n", b,
		    (long long)st.st_size, argv[2]);
		return (0);
	}
	if (argc == 5 && strcmp(argv[1], "fill") == 0) {
		long long n = strtoll(argv[3], NULL, 0);
		int b = (int)strtol(argv[4], NULL, 0);
		char buf[65536];
		FILE *f = fopen(argv[2], "w");

		if (f == NULL) {
			perror(argv[2]);
			return (1);
		}
		memset(buf, b, sizeof (buf));
		while (n > 0) {
			size_t c = n > (long long)sizeof (buf) ? sizeof (buf) : n;
			if (fwrite(buf, 1, c, f) != c) {
				perror("fwrite");
				return (1);
			}
			n -= c;
		}
		return (fclose(f) == 0 ? 0 : 1);
	}
	fprintf(stderr, "usage: mmapdirty dirty FILE BYTE | "
	    "mmapdirty fill FILE SIZE BYTE\n");
	return (2);
}
