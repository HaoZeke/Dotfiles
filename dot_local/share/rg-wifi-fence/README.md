# rg-wifi-fence

BPF LSM programs that keep every uid at or above 1000 away from what names a
nearby access point or the gateway's hardware address: nl80211 outside a short
allowlist, generic netlink multicast groups, the wireless extensions ioctls,
neighbour table reads over rtnetlink, and `/proc/net/arp`. Root is exempt, so
`sudo iw ...` and `sudo iwctl ...` still work.

`rg-wifi-fence.bpf.o` is built from `rg-wifi-fence.bpf.c`. It is CO-RE, so one
object serves every kernel with BTF and `bpf` in the LSM list:

    clang -O2 -g -Wall -Werror -target bpf -D__TARGET_ARCH_x86 \
        -c rg-wifi-fence.bpf.c -o rg-wifi-fence.bpf.o
    llvm-strip -g rg-wifi-fence.bpf.o

Rebuild after editing the source and commit both files together; the
provisioning script installs the object as it is.

`rg-wifi-fence status` prints the mode. `sudo rg-wifi-fence mode audit` counts
what would be refused and refuses nothing; `sudo rg-wifi-fence hits` lists it
per program name; `sudo rg-wifi-fence mode enforce` turns refusal back on.
