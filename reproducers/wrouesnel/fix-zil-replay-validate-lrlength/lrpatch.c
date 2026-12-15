/*
 * lrpatch DEV FOID OFFSET LENGTH: a C port of the inline helper in the
 * branch's ZTS test slog/slog_replay_write_length.  In the log blocks on
 * DEV (a slog), find the newest TX_WRITE record for object FOID at OFFSET,
 * set its lr_length to LENGTH, and update the log block's embedded fletcher4
 * checksum by the change alone (fletcher4 is linear in the block's 32-bit
 * words), so the block still verifies: a tampered (or corrupt) but
 * checksum-valid log record.
 */
#include <fcntl.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define	TX_WRITE	9
#define	LR_LENGTH	48		/* lr_length in lr_write_t */
#define	ZEC_MAGIC	0x210da7ab10c7a11ULL
#define	OBJ_MASK	((1ULL << 48) - 1)

static uint64_t
g64(const unsigned char *p)
{
	uint64_t v;

	memcpy(&v, p, 8);
	return (v);
}

static uint32_t
g32(const unsigned char *p)
{
	uint32_t v;

	memcpy(&v, p, 4);
	return (v);
}

int
main(int argc, char **argv)
{
	unsigned char *d, magic[8];
	uint64_t foid, offset, value, m = ZEC_MAGIC, best_seq = 0;
	long long best_blk = -1, best_rec = 0, best_nused = 0;
	struct stat st;
	size_t len, pos;
	int fd;

	if (argc != 5) {
		fprintf(stderr, "usage: lrpatch DEV FOID OFFSET LENGTH\n");
		return (2);
	}
	foid = strtoull(argv[2], NULL, 0);
	offset = strtoull(argv[3], NULL, 0);
	value = strtoull(argv[4], NULL, 0);
	if ((fd = open(argv[1], O_RDWR)) < 0 || fstat(fd, &st) != 0) {
		perror(argv[1]);
		return (2);
	}
	len = st.st_size;
	if ((d = malloc(len)) == NULL || pread(fd, d, len, 0) != (ssize_t)len) {
		perror("read");
		return (2);
	}
	memcpy(magic, &m, 8);
	for (pos = 0; pos + 8 <= len; pos++) {
		long long blk, rec;
		uint64_t nused;

		if (memcmp(d + pos, magic, 8) != 0)
			continue;
		/* zil_chain_t: zec_magic at 144, the records at 184 */
		blk = (long long)pos - 144;
		if (blk < 0 || blk % 512 != 0)
			continue;
		nused = g64(d + blk + 136);
		rec = blk + 184;
		while (nused <= len - blk && rec + 56 <= blk + (long long)nused) {
			uint64_t t = g64(d + rec), reclen = g64(d + rec + 8);
			uint64_t f, o;

			if (reclen < 32 || rec + reclen > blk + nused)
				break;
			f = g64(d + rec + 32);
			o = g64(d + rec + 40);
			if ((t & 0xff) == TX_WRITE && (f & OBJ_MASK) == foid &&
			    o == offset) {
				uint64_t seq = g64(d + rec + 24);
				if (best_blk < 0 || seq > best_seq) {
					best_seq = seq;
					best_blk = blk;
					best_rec = rec;
					best_nused = nused;
				}
			}
			rec += reclen;
		}
	}
	if (best_blk < 0) {
		fprintf(stderr, "no TX_WRITE for object %" PRIu64 " at %"
		    PRIu64 "\n", foid, offset);
		return (1);
	}

	long long at = best_rec + LR_LENGTH;
	uint64_t old = g64(d + at), ck[4];
	/* checksummed: the block rounded up to ZIL_MIN_BLKSZ */
	uint64_t size = (best_nused + 4095) / 4096 * 4096;
	uint64_t words = size / 4;
	uint32_t oldw[2], neww[2];
	int k, i;

	for (i = 0; i < 4; i++)
		ck[i] = g64(d + best_blk + 152 + 8 * i);
	oldw[0] = g32(d + at);
	oldw[1] = g32(d + at + 4);
	memcpy(d + at, &value, 8);
	neww[0] = g32(d + at);
	neww[1] = g32(d + at + 4);
	for (k = 0; k < 2; k++) {
		uint64_t mm = words - (at - best_blk) / 4 - k;
		uint64_t dd = (uint64_t)neww[k] - (uint64_t)oldw[k];
		uint64_t mult[4] = { 1, mm, mm * (mm + 1) / 2,
		    mm * (mm + 1) * (mm + 2) / 6 };
		for (i = 0; i < 4; i++)
			ck[i] += dd * mult[i];
	}
	for (i = 0; i < 4; i++)
		memcpy(d + best_blk + 152 + 8 * i, &ck[i], 8);
	if (pwrite(fd, d + best_blk, size, best_blk) != (ssize_t)size ||
	    fsync(fd) != 0) {
		perror("write");
		return (2);
	}
	close(fd);
	printf("TX_WRITE object %" PRIu64 " at %" PRIu64 ", seq %" PRIu64
	    " (log block at byte %lld): lr_length %" PRIu64 " -> %" PRIu64
	    ", block checksum updated\n", foid, offset, best_seq, best_blk,
	    old, value);
	return (0);
}
