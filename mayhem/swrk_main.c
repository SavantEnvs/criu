/*
 * criu-swrk: feeds one file as a CriuReq RPC message to `criu swrk <fd>`,
 * the service-worker entry libcriu uses (criu/crtools.c -> cr_service_work).
 *
 * criu's own main() is linked in renamed to criu_main (objcopy in build.sh),
 * so the whole request handling (criu_req__unpack, setup_opts_from_req,
 * dispatch) runs in this instrumented process.  The input is sent as one
 * SOCK_SEQPACKET message, the write end is closed, and criu reads it exactly
 * as it would read a request from libcriu.
 *
 * Allow-list: requests that would seize/dump/kill processes or start a page
 * server (DUMP, PRE_DUMP, SINGLE_PRE_DUMP, PAGE_SERVER*, NOTIFY, CPUINFO_DUMP,
 * ...) act on the host, not on the input, so only the request types below are
 * forwarded.  Undecodable messages are forwarded untouched: criu's own unpack
 * rejects them.
 *
 * Each input runs from a fresh scratch directory (scratch.h), removed at exit,
 * so the log file and anything else criu writes under a relative images_dir /
 * work_dir does not outlive the input.
 */
#include "scratch.h"

#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <sys/socket.h>

#include "images/rpc.pb-c.h"

int criu_main(int argc, char *argv[], char *envp[]);
/* criu/util.c, built under ASan: upstream's own switch for its __lsan_is_turned_off hook. */
void lsan_skip_leak_check(void) __attribute__((weak));

static int allowed(CriuReqType t)
{
	switch (t) {
	case CRIU_REQ_TYPE__RESTORE:
	case CRIU_REQ_TYPE__CHECK:
	case CRIU_REQ_TYPE__FEATURE_CHECK:
	case CRIU_REQ_TYPE__VERSION:
	case CRIU_REQ_TYPE__WAIT_PID:
	case CRIU_REQ_TYPE__CPUINFO_CHECK:
		return 1;
	default:
		return 0;
	}
}

int main(int argc, char *argv[], char *envp[])
{
	static unsigned char buf[1 << 20];
	/*
	 * criu's main hands argv to libbsd's setproctitle, which rewrites the
	 * argument strings in place: they must be writable and contiguous, as a
	 * real argv is.
	 */
	static char args[64];
	char *av[4];
	int n;
	CriuReq *req;
	size_t len;
	FILE *f;
	int sv[2];

	if (argc != 2) {
		fprintf(stderr, "usage: %s <request-file>\n", argv[0]);
		return 2;
	}
	f = fopen(argv[1], "rb");
	if (!f)
		return 2;
	len = fread(buf, 1, sizeof(buf), f);
	fclose(f);

	req = criu_req__unpack(NULL, len, buf);
	if (req) {
		int ok = allowed(req->type);
		criu_req__free_unpacked(req, NULL);
		if (!ok)
			return 0;
	}

	if (socketpair(AF_UNIX, SOCK_SEQPACKET, 0, sv))
		return 2;
	if (send(sv[0], buf, len, 0) != (ssize_t)len)
		return 2;
	shutdown(sv[0], SHUT_WR);

	if (scratch_enter())
		return 2;

	if (lsan_skip_leak_check)
		lsan_skip_leak_check();
	n = snprintf(args, sizeof(args), "criu%cswrk%c%d", 0, 0, sv[1]);
	if (n < 0 || n >= (int)sizeof(args))
		return 2;
	av[0] = args;
	av[1] = args + 5;
	av[2] = args + 10;
	av[3] = NULL;
	return criu_main(3, av, envp);
}
