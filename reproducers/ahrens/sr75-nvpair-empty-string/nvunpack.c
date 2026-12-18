/*
 * nvunpack LIBNVPAIR: the checks of openzfs/zfs#20324's
 * libzfs_nvlist_unterminated, against the libnvpair of this image's build.
 *
 * Each case native-packs an nvlist, damages it, and unpacks it with
 * nvlist_xunpack() in a child process, with an allocator that ends every
 * buffer right where an unmapped page begins.  A decoder that reads past the
 * end of a buffer dies with SIGSEGV; the expected result is EFAULT (14).
 *
 *   1. a string value with its NUL replaced (the value fills the pair)
 *   2. the last string of a string array with its NUL replaced
 *   3. a string pair cut off right after its name (no value bytes)
 *
 * libnvpair is loaded with dlopen() (the demo disk is built once for both
 * builds), so the few declarations needed are spelled out here.
 */
#include <dlfcn.h>
#include <errno.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/types.h>
#include <sys/wait.h>

typedef struct nvlist nvlist_t;
typedef struct nv_alloc nv_alloc_t;
typedef struct nv_alloc_ops {
	int (*nv_ao_init)(nv_alloc_t *, va_list);
	void (*nv_ao_fini)(nv_alloc_t *);
	void *(*nv_ao_alloc)(nv_alloc_t *, size_t);
	void (*nv_ao_free)(nv_alloc_t *, void *, size_t);
	void (*nv_ao_reset)(nv_alloc_t *);
} nv_alloc_ops_t;
struct nv_alloc {
	const nv_alloc_ops_t *nva_ops;
	void *nva_arg;
};
#define	NV_UNIQUE_NAME		0x1
#define	NV_ENCODE_NATIVE	0

static int (*p_alloc)(nvlist_t **, unsigned, int);
static int (*p_add_string)(nvlist_t *, const char *, const char *);
static int (*p_add_string_array)(nvlist_t *, const char *,
    const char *const *, unsigned);
static int (*p_pack)(nvlist_t *, char **, size_t *, int, int);
static int (*p_xunpack)(char *, size_t, nvlist_t **, nv_alloc_t *);

#define	RUP(x, a)	(((x) + (a) - 1) / (a) * (a))

static void *
guard_alloc(nv_alloc_t *nva, size_t size)
{
	size_t pg = sysconf(_SC_PAGESIZE);
	size_t asize = RUP(size, 8), npg = RUP(asize, pg) / pg;
	char *base;

	(void) nva;
	base = mmap(NULL, (npg + 1) * pg, PROT_READ | PROT_WRITE,
	    MAP_PRIVATE | MAP_ANON, -1, 0);
	if (base == MAP_FAILED)
		return (NULL);
	(void) mprotect(base + npg * pg, pg, PROT_NONE);
	(void) memset(base, 'X', npg * pg);	/* no NUL in the slack */
	return (base + npg * pg - asize);
}

static void
guard_free(nv_alloc_t *nva, void *buf, size_t size)
{
	(void) nva; (void) buf; (void) size;
}

static const nv_alloc_ops_t guard_ops = {
	.nv_ao_alloc = guard_alloc,
	.nv_ao_free = guard_free,
};
static nv_alloc_t guard_nva = { &guard_ops, NULL };

static int bad;

/* returns 0 when the unpack gave want */
static int
check(const char *what, char *buf, size_t size, int want)
{
	nvlist_t *nvl = NULL;
	int status;
	pid_t pid;

	fflush(stdout);
	if ((pid = fork()) == 0)
		_exit(p_xunpack(buf, size, &nvl, &guard_nva));
	(void) waitpid(pid, &status, 0);
	if (WIFSIGNALED(status)) {
		printf("  %-46s unpack DIED with signal %d (%s): read past "
		    "the end of the pair into the unmapped page\n", what,
		    WTERMSIG(status), strsignal(WTERMSIG(status)));
		bad++;
		return (1);
	}
	printf("  %-46s unpack returned %d (%s)%s\n", what,
	    WEXITSTATUS(status), WEXITSTATUS(status) ?
	    strerror(WEXITSTATUS(status)) : "ok",
	    WEXITSTATUS(status) == want ? "" : "  <-- UNEXPECTED");
	if (WEXITSTATUS(status) != want) {
		bad++;
		return (1);
	}
	return (0);
}

static nvlist_t *
newlist(void)
{
	nvlist_t *nvl = NULL;

	if (p_alloc(&nvl, NV_UNIQUE_NAME, 0) != 0) {
		printf("RESULT ERROR: nvlist_alloc\n");
		exit(2);
	}
	return (nvl);
}

static void
unterminated(const char *what, nvlist_t *nvl, const char *term)
{
	size_t tlen = strlen(term) + 1, size = 0;
	char *packed = NULL, *off, name[80];

	if (p_pack(nvl, &packed, &size, NV_ENCODE_NATIVE, 0) != 0) {
		printf("RESULT ERROR: nvlist_pack\n");
		exit(2);
	}
	(void) snprintf(name, sizeof (name), "%s, intact", what);
	(void) check(name, packed, size, 0);
	if ((off = memmem(packed, size, term, tlen)) == NULL) {
		printf("RESULT ERROR: \"%s\" not in the packed list\n", term);
		exit(2);
	}
	off[tlen - 1] = 'Z';
	(void) snprintf(name, sizeof (name), "%s, NUL replaced", what);
	(void) check(name, packed, size, EFAULT);
}

int
main(int argc, char **argv)
{
	const char *strs[] = { "abc", "def" };
	nvlist_t *nvl;
	char *packed = NULL;
	size_t size = 0;
	int32_t psz;
	int before3;
	void *h;

	if (argc != 2 || (h = dlopen(argv[1], RTLD_NOW)) == NULL) {
		printf("RESULT ERROR: can't load libnvpair (%s)\n",
		    argc == 2 ? dlerror() : "usage: nvunpack LIB");
		return (2);
	}
	p_alloc = dlsym(h, "nvlist_alloc");
	p_add_string = dlsym(h, "nvlist_add_string");
	p_add_string_array = dlsym(h, "nvlist_add_string_array");
	p_pack = dlsym(h, "nvlist_pack");
	p_xunpack = dlsym(h, "nvlist_xunpack");
	if (!p_alloc || !p_add_string || !p_add_string_array || !p_pack ||
	    !p_xunpack) {
		printf("RESULT ERROR: libnvpair symbols missing\n");
		return (2);
	}

	printf("1. { \"s\": \"abcdefg\" }, the value fills its 8 bytes\n");
	nvl = newlist();
	(void) p_add_string(nvl, "s", "abcdefg");
	unterminated("string", nvl, "abcdefg");

	printf("2. { \"sa\": [\"abc\", \"def\"] }\n");
	nvl = newlist();
	(void) p_add_string_array(nvl, "sa", strs, 2);
	unterminated("string array", nvl, "def");

	before3 = bad;
	printf("3. { \"a\": \"x\" }, then the pair cut off after its name\n");
	nvl = newlist();
	(void) p_add_string(nvl, "a", "x");
	(void) p_pack(nvl, &packed, &size, NV_ENCODE_NATIVE, 0);
	(void) check("string pair, intact", packed, size, 0);
	memcpy(&psz, packed + 12, sizeof (psz));
	if (psz != 32 || size != 12 + 32 + 4) {
		printf("RESULT ERROR: unexpected packed layout (pair %d, "
		    "list %zu)\n", psz, size);
		return (2);
	}
	printf("  nvp_size %d -> 24: the pair ends right after its name, "
	    "no value bytes\n", psz);
	psz = 24;
	memcpy(packed + 12, &psz, sizeof (psz));
	memmove(packed + 12 + 24, packed + 12 + 32, 4);
	(void) check("string pair with no value bytes", packed, size - 8,
	    EFAULT);

	/* 1: only case 3 went wrong; 3: case 1 or 2 did */
	return (before3 != 0 ? 3 : bad != 0 ? 1 : 0);
}
