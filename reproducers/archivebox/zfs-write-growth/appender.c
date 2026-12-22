/*
 * appender FILE COUNT SIZE: COUNT O_APPEND writes of SIZE random bytes to
 * FILE; after each, fstat() gives the file's block size (st_blksize, the
 * ZFS data block size).  Prints every change of the block size and a
 * summary: how many times the block was regrown.
 */
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>

int
main(int argc, char **argv)
{
	if (argc != 4)
		return (2);
	int count = atoi(argv[2]), size = atoi(argv[3]);
	char *buf = malloc(size);
	int ur = open("/dev/urandom", O_RDONLY);
	long last = -1;
	int changes = 0;
	static long seq[100000];
	static int at[100000];
	int nseq = 0;
	long long copied = 0;	/* old block sizes at each regrowth */
	struct stat st;
	for (int i = 1; i <= count; i++) {
		if (read(ur, buf, size) != size)
			return (1);
		int fd = open(argv[1], O_WRONLY | O_CREAT | O_APPEND, 0644);
		if (fd < 0 || write(fd, buf, size) != size) {
			perror(argv[1]);
			return (1);
		}
		fstat(fd, &st);
		close(fd);
		if ((long)st.st_blksize != last) {
			if (last >= 0) {
				changes++;
				copied += last;
			}
			seq[nseq++] = st.st_blksize;
			at[nseq - 1] = i;
			last = st.st_blksize;
		}
	}
	printf("    block size after each regrowth (append number: new block size):\n");
	for (int k = 0; k < nseq; k++)
		printf("%s%4d:%-6ld%s", k % 8 == 0 ? "      " : " ", at[k], seq[k],
		    k % 8 == 7 || k == nseq - 1 ? "\n" : "");
	printf("    final: size %lld, block size %ld\n", (long long)st.st_size,
	    (long)st.st_blksize);
	printf("    regrown %d times; the old blocks add up to %lld bytes (what the regrowths copy)\n",
	    changes, copied);
	printf("APPENDS=%d REGROWN=%d BLKSZ=%ld COPIED=%lld\n", count, changes,
	    (long)st.st_blksize, copied);
	return (0);
}
