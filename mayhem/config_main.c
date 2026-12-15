/*
 * criu-config: criu's own CLI (main renamed to criu_main by build.sh), run as
 * `criu-config --config <file> check`.  Two additions:
 *  - upstream's own LeakSanitizer switch (criu/util.c lsan_skip_leak_check):
 *    criu exits on a bad option without freeing its parsed config, which is
 *    not the bug class this target looks for;
 *  - a fresh scratch directory per input (scratch.h), removed at exit: the
 *    config's log-file / work-dir / images-dir keys make criu write there.
 *    The --config path is made absolute first, since the cwd changes.
 */
#include "scratch.h"

#include <string.h>

int criu_main(int argc, char *argv[], char *envp[]);
void lsan_skip_leak_check(void) __attribute__((weak));

int main(int argc, char *argv[], char *envp[])
{
	int i;

	for (i = 1; i + 1 < argc; i++) {
		if (!strcmp(argv[i], "--config")) {
			char *abs = realpath(argv[i + 1], NULL);

			if (!abs) {
				perror(argv[i + 1]);
				return 2;
			}
			argv[i + 1] = abs;
		}
	}
	if (scratch_enter())
		return 2;
	if (lsan_skip_leak_check)
		lsan_skip_leak_check();
	return criu_main(argc, argv, envp);
}
