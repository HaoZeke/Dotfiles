// SPDX-License-Identifier: GPL-2.0
//
// rg-wifi-fence: keep ordinary users away from everything that names a
// nearby access point or the gateway's hardware address.
//
// A list of access points, or the address of the one in use, is a street
// address to anyone with a Wi-Fi positioning database. The kernel hands
// both to any local user through four doors. Each hook closes one, for
// every uid at or above cfg.min_uid:
//
//   netlink_send        nl80211 commands outside a short allowlist, and
//                       neighbour table reads over rtnetlink
//   socket_setsockopt,  generic netlink multicast groups (nl80211 delivers
//   socket_bind         scan and association events there)
//   file_ioctl(_compat) the wireless extensions ioctl range
//   file_open           /proc/net/arp
//
// cfg.enforce = 0 counts what would be refused and refuses nothing.
// cfg.nl80211_id = 0 means the family id is unknown; every generic netlink
// message except the controller's is then refused, so there is no window.

#include <linux/types.h>
#include <linux/bpf.h>
#include <bpf/bpf_helpers.h>
#include <bpf/bpf_tracing.h>
#include <bpf/bpf_core_read.h>

#define EPERM 1
#define AF_NETLINK 16
#define NETLINK_ROUTE 0
#define NETLINK_GENERIC 16
#define GENL_ID_CTRL 0x10
#define SOL_NETLINK 270
#define NETLINK_ADD_MEMBERSHIP 1
#define RTM_GETNEIGH 30
#define SIOCIWFIRST 0x8B00
#define SIOCIWLAST 0x8BFF
#define PROC_SUPER_MAGIC 0x9fa0
#define NLMSG_HDRLEN 16
#define MAX_MSGS 8

// nl80211 commands that carry no access point or network name.
#define NL80211_CMD_GET_WIPHY 1
#define NL80211_CMD_GET_REG 31
#define NL80211_CMD_GET_POWER_SAVE 62
#define NL80211_CMD_GET_PROTOCOL_FEATURES 95

struct sock_common {
	unsigned short skc_family;
} __attribute__((preserve_access_index));

struct sock {
	struct sock_common __sk_common;
	__u16 sk_protocol;
} __attribute__((preserve_access_index));

struct socket {
	struct sock *sk;
} __attribute__((preserve_access_index));

struct sk_buff {
	unsigned int len;
	unsigned char *data;
} __attribute__((preserve_access_index));

struct super_block {
	unsigned long s_magic;
} __attribute__((preserve_access_index));

struct qstr {
	const unsigned char *name;
} __attribute__((preserve_access_index));

struct dentry {
	struct qstr d_name;
	struct dentry *d_parent;
	struct super_block *d_sb;
} __attribute__((preserve_access_index));

struct path {
	struct dentry *dentry;
} __attribute__((preserve_access_index));

struct file {
	struct path f_path;
} __attribute__((preserve_access_index));

struct nl_hdr {
	__u32 len;
	__u16 type;
	__u16 flags;
	__u32 seq;
	__u32 pid;
};

struct nl_addr {
	__u16 family;
	__u16 pad;
	__u32 pid;
	__u32 groups;
};

struct fence_cfg {
	__u32 enforce;
	__u32 nl80211_id;
	__u32 min_uid;
};

enum reason {
	R_NL80211 = 0,
	R_GENL_UNKNOWN,
	R_GENL_MCAST,
	R_NEIGH,
	R_WEXT,
	R_PROC_ARP,
	R_BATCH,
	R_MAX,
};

struct hit_key {
	__u32 reason;
	char comm[16];
};

struct {
	__uint(type, BPF_MAP_TYPE_ARRAY);
	__uint(max_entries, 1);
	__type(key, __u32);
	__type(value, struct fence_cfg);
} cfg SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_LRU_HASH);
	__uint(max_entries, 512);
	__type(key, struct hit_key);
	__type(value, __u64);
} hits SEC(".maps");

static __always_inline struct fence_cfg *subject(void)
{
	__u32 zero = 0;
	struct fence_cfg *c = bpf_map_lookup_elem(&cfg, &zero);
	__u32 uid = (__u32)bpf_get_current_uid_gid();

	if (!c || uid < c->min_uid)
		return 0;
	return c;
}

static __always_inline int refuse(struct fence_cfg *c, __u32 reason)
{
	struct hit_key key = { .reason = reason };
	__u64 one = 1, *n;

	bpf_get_current_comm(key.comm, sizeof(key.comm));
	n = bpf_map_lookup_elem(&hits, &key);
	if (n)
		__sync_fetch_and_add(n, 1);
	else
		bpf_map_update_elem(&hits, &key, &one, BPF_ANY);
	return c->enforce ? -EPERM : 0;
}

static __always_inline int nl80211_allowed(__u8 cmd)
{
	return cmd == NL80211_CMD_GET_WIPHY || cmd == NL80211_CMD_GET_REG ||
	       cmd == NL80211_CMD_GET_POWER_SAVE ||
	       cmd == NL80211_CMD_GET_PROTOCOL_FEATURES;
}

SEC("lsm/netlink_send")
int BPF_PROG(fence_netlink_send, struct sock *sk, struct sk_buff *skb, int ret)
{
	struct fence_cfg *c;
	unsigned char *data;
	unsigned int len, off = 0;
	__u16 proto;
	int i;

	if (ret)
		return ret;
	c = subject();
	if (!c)
		return 0;
	proto = BPF_CORE_READ(sk, sk_protocol);
	if (proto != NETLINK_ROUTE && proto != NETLINK_GENERIC)
		return 0;
	data = BPF_CORE_READ(skb, data);
	len = BPF_CORE_READ(skb, len);

	for (i = 0; i < MAX_MSGS; i++) {
		struct nl_hdr h = {};
		__u8 cmd = 0; // first byte of the generic netlink header

		if (off + NLMSG_HDRLEN > len)
			return 0;
		if (bpf_probe_read_kernel(&h, sizeof(h), data + off))
			return refuse(c, R_BATCH);
		if (h.len < NLMSG_HDRLEN)
			return 0;
		if (proto == NETLINK_ROUTE) {
			if (h.type == RTM_GETNEIGH)
				return refuse(c, R_NEIGH);
		} else if (h.type != GENL_ID_CTRL) {
			if (!c->nl80211_id)
				return refuse(c, R_GENL_UNKNOWN);
			if (h.type == c->nl80211_id) {
				if (off + NLMSG_HDRLEN + 1 > len ||
				    bpf_probe_read_kernel(&cmd, 1, data + off + NLMSG_HDRLEN) ||
				    !nl80211_allowed(cmd))
					return refuse(c, R_NL80211);
			}
		}
		off += (h.len + 3) & ~3U;
		if (off > 0x100000)
			return refuse(c, R_BATCH);
	}
	// More messages than the walk covers: what follows is unseen.
	if (off + NLMSG_HDRLEN <= len)
		return refuse(c, R_BATCH);
	return 0;
}

static __always_inline int is_genl(struct socket *sock)
{
	struct sock *sk = BPF_CORE_READ(sock, sk);

	if (!sk)
		return 0;
	return BPF_CORE_READ(sk, __sk_common.skc_family) == AF_NETLINK &&
	       BPF_CORE_READ(sk, sk_protocol) == NETLINK_GENERIC;
}

SEC("lsm/socket_setsockopt")
int BPF_PROG(fence_setsockopt, struct socket *sock, int level, int optname,
	     int ret)
{
	struct fence_cfg *c;

	if (ret)
		return ret;
	if (level != SOL_NETLINK || optname != NETLINK_ADD_MEMBERSHIP)
		return 0;
	c = subject();
	if (!c || !is_genl(sock))
		return 0;
	return refuse(c, R_GENL_MCAST);
}

SEC("lsm/socket_bind")
int BPF_PROG(fence_bind, struct socket *sock, void *address, int addrlen,
	     int ret)
{
	struct fence_cfg *c;
	struct nl_addr a = {};

	if (ret)
		return ret;
	if (addrlen < (int)sizeof(a))
		return 0;
	c = subject();
	if (!c || !is_genl(sock))
		return 0;
	if (bpf_probe_read_kernel(&a, sizeof(a), address))
		return refuse(c, R_GENL_MCAST);
	if (a.groups)
		return refuse(c, R_GENL_MCAST);
	return 0;
}

static __always_inline int wext(unsigned int cmd)
{
	struct fence_cfg *c;

	if (cmd < SIOCIWFIRST || cmd > SIOCIWLAST)
		return 0;
	c = subject();
	if (!c)
		return 0;
	return refuse(c, R_WEXT);
}

SEC("lsm/file_ioctl")
int BPF_PROG(fence_ioctl, struct file *file, unsigned int cmd,
	     unsigned long arg, int ret)
{
	return ret ? ret : wext(cmd);
}

SEC("lsm/file_ioctl_compat")
int BPF_PROG(fence_ioctl_compat, struct file *file, unsigned int cmd,
	     unsigned long arg, int ret)
{
	return ret ? ret : wext(cmd);
}

SEC("lsm/file_open")
int BPF_PROG(fence_file_open, struct file *file, int ret)
{
	struct fence_cfg *c;
	struct dentry *d, *parent;
	char name[5] = {}, pname[5] = {};

	if (ret)
		return ret;
	d = BPF_CORE_READ(file, f_path.dentry);
	if (!d || BPF_CORE_READ(d, d_sb, s_magic) != PROC_SUPER_MAGIC)
		return 0;
	if (bpf_probe_read_kernel_str(name, sizeof(name),
				      BPF_CORE_READ(d, d_name.name)) != 4)
		return 0;
	if (name[0] != 'a' || name[1] != 'r' || name[2] != 'p')
		return 0;
	parent = BPF_CORE_READ(d, d_parent);
	if (!parent ||
	    bpf_probe_read_kernel_str(pname, sizeof(pname),
				      BPF_CORE_READ(parent, d_name.name)) != 4)
		return 0;
	if (pname[0] != 'n' || pname[1] != 'e' || pname[2] != 't')
		return 0;
	c = subject();
	if (!c)
		return 0;
	return refuse(c, R_PROC_ARP);
}

char LICENSE[] SEC("license") = "GPL";
