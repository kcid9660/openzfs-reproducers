/*
 * truncate_ext ftruncate|truncate SIZE FILE
 *
 * Extend FILE to SIZE with ftruncate(2) or truncate(2), and print the
 * result.  Exits 0 on success, 1 if it failed with EDQUOT or ENOSPC, and
 * 2 on any other error.
 */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int
main(int argc, char *argv[])
{
	off_t size;
	int fd, rc, err;

	if (argc != 4) {
		fprintf(stderr, "usage: truncate_ext ftruncate|truncate SIZE FILE\n");
		return (2);
	}
	size = strtoll(argv[2], NULL, 0);
	if (strcmp(argv[1], "ftruncate") == 0) {
		if ((fd = open(argv[3], O_WRONLY)) < 0) {
			perror("open");
			return (2);
		}
		rc = ftruncate(fd, size);
		err = errno;
		(void) close(fd);
	} else {
		rc = truncate(argv[3], size);
		err = errno;
	}
	if (rc == 0) {
		printf("%s(%lld): succeeded\n", argv[1], (long long)size);
		return (0);
	}
	printf("%s(%lld): %s\n", argv[1], (long long)size, strerror(err));
	return ((err == EDQUOT || err == ENOSPC) ? 1 : 2);
}
