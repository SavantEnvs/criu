/*
 * Per-input scratch directory for the criu-swrk / criu-config wrappers.
 *
 * criu chdir()s into the images/work dir an input names and writes its log
 * file (and anything else a mode produces) there.  The wrappers therefore run
 * every input from a fresh mkdtemp() directory under $TMPDIR (default /tmp),
 * so relative paths ("." in the seeds) land in it, and remove that directory
 * recursively when the process exits.  An input that names an absolute
 * directory is not confined by this.
 */
#ifndef MAYHEM_SCRATCH_H
#define MAYHEM_SCRATCH_H

#define _GNU_SOURCE
#include <ftw.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

static char scratch_dir[PATH_MAX];
static pid_t scratch_owner;

static int scratch_rm(const char *path, const struct stat *st, int flag, struct FTW *ftw)
{
	(void)st;
	(void)flag;
	(void)ftw;
	remove(path);
	return 0;
}

static void scratch_cleanup(void)
{
	/* criu forks; only the process that made the directory removes it. */
	if (scratch_dir[0] && getpid() == scratch_owner)
		nftw(scratch_dir, scratch_rm, 16, FTW_DEPTH | FTW_PHYS);
}

/* Make the scratch directory, register its removal and chdir into it; -1 on error. */
static int scratch_enter(void)
{
	const char *tmp = getenv("TMPDIR");
	int n;

	if (!tmp || !*tmp)
		tmp = "/tmp";
	n = snprintf(scratch_dir, sizeof(scratch_dir), "%s/criu-input.XXXXXX", tmp);
	if (n < 0 || n >= (int)sizeof(scratch_dir) || !mkdtemp(scratch_dir)) {
		perror("mkdtemp");
		scratch_dir[0] = '\0';
		return -1;
	}
	scratch_owner = getpid();
	atexit(scratch_cleanup);
	if (chdir(scratch_dir)) {
		perror("chdir");
		return -1;
	}
	return 0;
}

#endif
