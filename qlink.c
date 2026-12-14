/*
 * qlink - minimal rtnetlink / ctnetlink helper for Tiny Core userland.
 *
 * Tiny Core's busybox has no 'ip link add/del' or 'conntrack -F'.
 *   qlink add NAME KIND [MTU]   e.g. qlink add wg0 wireguard 1420
 *   qlink del NAME              e.g. qlink del wg0
 *   qlink flush-ct              flush nf_conntrack table across tunnel switches
 *
 * Build: gcc -O2 -static -Wall -Wextra -Werror -o qlink qlink.c
 */
#include <errno.h>
#include <linux/if_link.h>
#include <linux/netfilter/nfnetlink.h>
#include <linux/netfilter/nfnetlink_conntrack.h>
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static struct rtattr *put_attr(struct nlmsghdr *n, size_t max, int type, const void *data, size_t len)
{
	struct rtattr *rta = (struct rtattr *)((char *)n + NLMSG_ALIGN(n->nlmsg_len));

	if (NLMSG_ALIGN(n->nlmsg_len) + RTA_SPACE(len) > max) {
		fprintf(stderr, "qlink: message too large\n");
		exit(1);
	}
	rta->rta_type = (unsigned short)type;
	rta->rta_len = (unsigned short)RTA_LENGTH(len);
	if (len)
		memcpy(RTA_DATA(rta), data, len);
	n->nlmsg_len = NLMSG_ALIGN(n->nlmsg_len) + RTA_ALIGN(rta->rta_len);
	return rta;
}

static int nl_talk(int proto, const struct nlmsghdr *req, const char *ctx1, const char *ctx2)
{
	struct sockaddr_nl sa = { .nl_family = AF_NETLINK };
	char rbuf[1024];
	struct nlmsghdr *h;
	ssize_t r;
	unsigned int rem;
	int s;

	s = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, proto);
	if (s < 0) {
		perror("qlink: socket");
		return 1;
	}
	if (sendto(s, req, req->nlmsg_len, 0, (struct sockaddr *)&sa, sizeof(sa)) < 0) {
		perror("qlink: send");
		close(s);
		return 1;
	}
	r = recv(s, rbuf, sizeof(rbuf), 0);
	close(s);
	if (r < 0) {
		perror("qlink: recv");
		return 1;
	}
	rem = (unsigned int)r;
	for (h = (struct nlmsghdr *)rbuf; NLMSG_OK(h, rem); h = NLMSG_NEXT(h, rem)) {
		if (h->nlmsg_type == NLMSG_ERROR) {
			struct nlmsgerr *e = NLMSG_DATA(h);

			if (e->error == 0)
				return 0;
			if (ctx2)
				fprintf(stderr, "qlink: %s (%s): %s\n", ctx1, ctx2, strerror(-e->error));
			else
				fprintf(stderr, "qlink: %s: %s\n", ctx1, strerror(-e->error));
			return 1;
		}
	}
	fprintf(stderr, "qlink: no reply\n");
	return 1;
}

static void usage(void)
{
	fprintf(stderr, "usage: qlink add NAME KIND [MTU] | qlink del NAME | qlink flush-ct\n");
}

int main(int argc, char **argv)
{
	if (argc < 2) {
		usage();
		return 2;
	}

	if (strcmp(argv[1], "flush-ct") == 0) {
		struct {
			struct nlmsghdr n;
			struct nfgenmsg g;
		} req;

		if (argc != 2) {
			usage();
			return 2;
		}
		memset(&req, 0, sizeof(req));
		req.n.nlmsg_len = NLMSG_LENGTH(sizeof(struct nfgenmsg));
		req.n.nlmsg_type = (NFNL_SUBSYS_CTNETLINK << 8) | IPCTNL_MSG_CT_DELETE;
		req.n.nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK;
		req.n.nlmsg_seq = 1;
		req.g.nfgen_family = AF_UNSPEC;
		req.g.version = NFNETLINK_V0;
		return nl_talk(NETLINK_NETFILTER, &req.n, "flush-ct", NULL);
	}

	if (strcmp(argv[1], "del") == 0) {
		struct {
			struct nlmsghdr n;
			struct ifinfomsg i;
			char buf[128];
		} req;

		if (argc != 3 || argv[2][0] == 0 || strlen(argv[2]) >= 16) {
			usage();
			return 2;
		}
		memset(&req, 0, sizeof(req));
		req.n.nlmsg_len = NLMSG_LENGTH(sizeof(struct ifinfomsg));
		req.n.nlmsg_type = RTM_DELLINK;
		req.n.nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK;
		req.n.nlmsg_seq = 1;
		req.i.ifi_family = AF_UNSPEC;
		put_attr(&req.n, sizeof(req), IFLA_IFNAME, argv[2], strlen(argv[2]) + 1);
		return nl_talk(NETLINK_ROUTE, &req.n, argv[2], "del");
	}

	if (strcmp(argv[1], "add") == 0) {
		struct {
			struct nlmsghdr n;
			struct ifinfomsg i;
			char buf[512];
		} req;
		struct rtattr *linkinfo;

		if ((argc != 4 && argc != 5) || argv[2][0] == 0 || strlen(argv[2]) >= 16 ||
		    argv[3][0] == 0 || strlen(argv[3]) >= 32) {
			usage();
			return 2;
		}
		memset(&req, 0, sizeof(req));
		req.n.nlmsg_len = NLMSG_LENGTH(sizeof(struct ifinfomsg));
		req.n.nlmsg_type = RTM_NEWLINK;
		req.n.nlmsg_flags = NLM_F_REQUEST | NLM_F_CREATE | NLM_F_EXCL | NLM_F_ACK;
		req.n.nlmsg_seq = 1;
		req.i.ifi_family = AF_UNSPEC;

		put_attr(&req.n, sizeof(req), IFLA_IFNAME, argv[2], strlen(argv[2]) + 1);
		if (argc == 5) {
			char *end = NULL;
			unsigned long v;
			unsigned int mtu;

			errno = 0;
			v = strtoul(argv[4], &end, 10);
			if (errno != 0 || argv[4][0] == 0 || !end || *end != 0 ||
			    v < 68UL || v > 65535UL) {
				fprintf(stderr, "qlink: bad MTU '%s'\n", argv[4]);
				return 2;
			}
			mtu = (unsigned int)v;
			put_attr(&req.n, sizeof(req), IFLA_MTU, &mtu, sizeof(mtu));
		}
		linkinfo = put_attr(&req.n, sizeof(req), IFLA_LINKINFO | NLA_F_NESTED, NULL, 0);
		put_attr(&req.n, sizeof(req), IFLA_INFO_KIND, argv[3], strlen(argv[3]) + 1);
		linkinfo->rta_len = (unsigned short)((char *)&req + NLMSG_ALIGN(req.n.nlmsg_len) - (char *)linkinfo);
		return nl_talk(NETLINK_ROUTE, &req.n, argv[2], argv[3]);
	}

	usage();
	return 2;
}
