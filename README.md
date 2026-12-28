# kinc - Kubernetes in Container

**Rootless Kubernetes cluster running in Podman containers, one per node.**

[![Build Status](https://github.com/T0MASD/kinc/actions/workflows/ci.yml/badge.svg)](https://github.com/T0MASD/kinc/actions/workflows/ci.yml)
[![Release](https://github.com/T0MASD/kinc/actions/workflows/release.yml/badge.svg)](https://github.com/T0MASD/kinc/actions/workflows/release.yml)
[![License](https://img.shields.io/badge/License-Unlicense-blue.svg)](https://raw.githubusercontent.com/T0MASD/faro/refs/heads/main/UNLICENSE)

---

## Features

- 🚀 **Fast:** Cluster ready in about 70 seconds with the image already local
- 🔒 **Rootless:** Runs as regular user, no root required
- 📦 **Self-contained:** Each node is one container (systemd, CRI-O, kubeadm, kubectl)
- 🔧 **Configurable:** Baked-in or mounted configuration
- 🌐 **Per-cluster networking:** Each cluster gets its own port and podman network
- 🧩 **Multi-node:** Control planes and workers, on one host or across several - up
  to eight nodes per cluster with the default per-cluster subnets
- 📊 **Multi-cluster:** Run multiple clusters concurrently
- 🔍 **Observability:** Optional Faro event capture for what changed, and API-server audit for what was read and deleted (both exercised in CI)
- ✅ **Production-grade:** Uses official Kubernetes tools (kubeadm, kubectl, CRI-O)

---

## Quick Start

### Prerequisites

- **Podman** (rootless; see [System Requirements](#system-requirements) for the
  version), and `openssl`, `kubectl`, `awk`, `sed`, `numfmt`, `ip` and `flock`
  on PATH
- **Lingering enabled for your user** - `sudo loginctl enable-linger $USER`.
  kinc's nodes are systemd `--user` units, and a user manager is stopped when
  your last session ends, so without this a cluster is destroyed when you log
  out: deploy reports success, the cluster is genuinely Ready, and `podman ps`
  is empty when you come back, with nothing in any log because nothing failed
- **IP forwarding enabled**
- **Sufficient inotify limits** (for multiple clusters)
- **Sufficient kernel keyring limits** (for multiple clusters)
- **User namespaces available to Podman** (AppArmor hosts)
- **`openvswitch` and `geneve` kernel modules loaded** (Antrea's datapath)
- **Shared mount propagation** on the filesystem that holds your podman storage.
  systemd hosts have it by default; `findmnt -no PROPAGATION --target ~/.local/share/containers`
  should say `shared`, and `sudo mount --make-rshared <that mount>` sets it

`deploy.sh` reports which kernel mandatory access control system is active.
Under SELinux it restores the context on the files it mounts into the nodes,
which a rootless user can do to files they own. Under AppArmor it checks that
Podman can create a user namespace, which rootless Podman needs to start a
node, and warns if it cannot.

Ubuntu 24.04 and later set `kernel.apparmor_restrict_unprivileged_userns` to 1
and ship a profile granting Podman `userns create`, so the probe passes with the
restriction in place. Where it does not pass, lifting the restriction takes root
and so belongs with the sysctls below:

```bash
# Only where deploy.sh reports Podman cannot create a user namespace
sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0
echo 'kernel.apparmor_restrict_unprivileged_userns = 0' | sudo tee /etc/sysctl.d/99-kinc-userns.conf
```

Antrea's datapath is Open vSwitch, and geneve encapsulates traffic between
nodes. A rootless nested container cannot load a kernel module itself, so the
host loads them:

```bash
sudo modprobe -a openvswitch geneve

# Make permanent
printf 'openvswitch\ngeneve\n' | sudo tee /etc/modules-load.d/kinc.conf
```

IP forwarding is required. The inotify and keyring limits are what more than
one cluster on a host needs: `deploy.sh` refuses to deploy below them while
another kinc cluster is running. They are minimums - if `sysctl <name>` already
reports more, leave that one alone, because `sysctl -w` would lower it.

```bash
sudo sysctl -w net.ipv4.ip_forward=1
sudo sysctl -w fs.inotify.max_user_watches=524288
sudo sysctl -w fs.inotify.max_user_instances=2048
sudo sysctl -w kernel.keys.maxkeys=1000
sudo sysctl -w kernel.keys.maxbytes=25000

# Make them permanent. Written whole, so running it again adds nothing.
sudo tee /etc/sysctl.d/99-kinc.conf <<'EOF'
net.ipv4.ip_forward = 1
fs.inotify.max_user_watches = 524288
fs.inotify.max_user_instances = 2048
kernel.keys.maxkeys = 1000
kernel.keys.maxbytes = 25000
EOF
```

### Deploy a Cluster

kinc is consumed as a published image. `KINC_IMAGE` names which one, and every
node of the cluster runs it. `deploy.sh` pulls it if it is not already local,
from `ghcr.io`, `docker.io` or `quay.io`; pull an image from any other registry
first:

```bash
git clone https://github.com/T0MASD/kinc.git && cd kinc

export KINC_IMAGE=ghcr.io/t0masd/kinc:v1.37.4-1
USE_BAKED_IN_CONFIG=true ./tools/deploy.sh
```

Measured on a workstation: 134s from nothing including the image pull, 73s when
the image is already local, to a cluster whose addons have converged rather than
to a command that has returned. `deploy.sh` waits up to two minutes for CoreDNS
to be available, and warns rather than fails if it is not.

Then take the kubeconfig. The port depends on the cluster - `default` is always
6443, any other name takes the next free port - and `deploy.sh` prints which
one it used, so ask the cluster rather than assuming. Write it to a file of its
own rather than over `~/.kube/config`:

```bash
mkdir -p ~/.kube
PORT=$(podman inspect kinc-default-control-plane \
       --format '{{(index .NetworkSettings.Ports "6443/tcp" 0).HostPort}}')
podman cp kinc-default-control-plane:/etc/kubernetes/admin.conf ~/.kube/kinc-default-config
sed -i "s|server: https://.*:6443|server: https://127.0.0.1:${PORT}|g" ~/.kube/kinc-default-config
export KUBECONFIG=~/.kube/kinc-default-config

kubectl get nodes
kubectl get pods -A
```

Releases are at [github.com/T0MASD/kinc/releases](https://github.com/T0MASD/kinc/releases).
`./tools/build.sh` builds the image from this tree instead, which is what you
want when changing kinc itself; see [build.sh](#buildsh).

### Deploy Multiple Nodes

```bash
# A control plane and two workers, each its own container. deploy.sh refuses a
# cluster that is already running, so remove the Quick Start's first.
CLUSTER_NAME=default ./tools/cleanup.sh
KINC_WORKERS=2 ./tools/deploy.sh
```

Each worker joins with a config that is complete before it starts: the cluster
CA is minted first, so every join states the hash it pins rather than learning
it from the control plane. A worker publishes no ports - it is reached over the
cluster's own podman network, which is also how it resolves the control plane
by name. Pod traffic between nodes travels Antrea's geneve tunnel, which is
what the `openvswitch` and `geneve` modules are required for.

`KINC_WORKERS` defaults to 0, which is a single-node cluster.

**Node addresses come from the cluster's podman network**, which is why a
cluster is one host by default: `advertiseAddress` and each node's `node-ip` are
set to an address on that network, and the network lives in a rootless namespace
that nothing outside can route to.

What does **not** open that up is exposing the subnet. netavark's chain for the
network ends with:

```
ip daddr 10.89.43.0/24 accept
ip daddr != 224.0.0.0/4 masquerade
```

Addresses are left alone within the node subnet and rewritten for anything
leaving it, so a node's address stops being its own at the boundary and replies
have nowhere to go. The problem is not reachability, and routing the subnet out
does not solve it.

The symptom is worth knowing because it points away from the cause. A node
reached that way registers and goes **Ready, and stays Ready** - its own traffic
is outbound, and outbound works. The failure appears only when the API server
dials back into the kubelet, so `kubectl logs`, `exec`, `port-forward` and
metrics fail against a node every other indicator calls healthy, and it flaps
with whichever side restarted last.

If you try it regardless: an exemption has to go at the top of netavark's own
chain, because a verdict reached in a different chain does not pre-empt it, and
it has to be re-asserted, because netavark rewrites its ruleset whenever a
container changes.

**A cluster spans hosts, over a tunnel each node owns or over routed host
networking.** Both exist because the obstacle is the same one: rootless podman
puts its network in a user namespace, every machine allocates from the same
range, and so two machines hand their containers identical addresses that
neither can reach. Bridging the hypervisors does not help - the namespace is
the boundary, not the LAN.

| | tunnel (`KINC_WG_DIR`) | routed veth (`tools/install-node-veth.sh`) |
|---|---|---|
| node identity | the tunnel address it owns | the address it already has |
| works over | anything, including NAT and the internet | one routed network |
| encrypts | yes | no |
| throughput | capped by the cipher (~1.7 Gbit/s on 2 vCPU) | line rate |
| needs on the host | UDP 51820 open where peers dial in | a route per peer, and a service |

Give a node tunnel material and its tunnel address becomes its identity: kinc
templates `advertiseAddress` and `node-ip` from the same value, so one
substitution puts both on the tunnel, and Antrea's geneve then encapsulates to
that address.

Publishing the ports between nodes the way 6443 is published does not work, and
it is worth saying why, because it is the first thing to reach for. The kubelet
validates `--node-ip` against the interfaces it can see and refuses an address
that is not on one of them; a published host port does not give the node
container such an interface. A `wg0` the container owns does, and the tunnel is
established outbound, so the node behind NAT dials the one that is reachable.

Peering is a full mesh. WireGuard does not relay between peers, so two workers
that know only the control plane have nowhere to send pod traffic to each other
- including two workers sharing a machine, which still reach each other through
the tunnel because their identity is their tunnel address.

To build one:

```bash
# 1. Generate a keypair and peer list per node from a cluster description.
#    Needs `wg` (wireguard-tools) and python3. cluster.json is
#    {"nodes": [...]}, each node with "name", "wg" (its tunnel address) and
#    "machine", plus "podman" (its address on that machine's node network,
#    which peers on the same machine dial) or "host" with "publishes": true
#    (a routable address peers on other machines dial). Each node's material
#    lands in ./wg/<name>/.
./tools/kinc-tunnel-mesh.py cluster.json ./wg

# 2. On the control plane's host, with its material copied to ~/kinc-wg. The
#    advertise file holds its tunnel address (or a name - see below).
echo 10.99.0.1 > $HOME/kinc-advertise-addr
KINC_WG_DIR=$HOME/kinc-wg \
KINC_API_BIND=0.0.0.0 \
KINC_ADVERTISE=$HOME/kinc-advertise-addr \
KINC_NODE_SUBNET=10.89.43.0/24 \
  ./tools/deploy.sh

# 3. On every other host, with each node's material in ~/kinc-wg-<name>.
#    <ca-hash> is what deploy.sh printed as "CA hash: sha256:<hex>", without
#    the "sha256:" prefix.
./tools/join-host.sh <cp-address> <ca-hash> 10.89.50.0/24 \
    w1:10.99.0.2:10.89.50.11 w2:10.99.0.3:10.89.50.12
```

Peers dial each other on UDP 51820. With `KINC_WG_DIR` set, the control plane
publishes that port on all of its host's addresses, so the host's firewall has
to let it in.

The CA is minted before any node starts, so each join config carries its hash
from the beginning and a joining node needs nothing from the control plane's
filesystem.

`KINC_NODE_SUBNET` is the one range that differs per machine - the pod and
service subnets are cluster-wide and must match everywhere. `deploy.sh` reads
it, and derives it from the published API port when it is unset;
`join-host.sh` takes the joining machine's range as its third argument.

[docs/multi-machine-on-libvirt.md](docs/multi-machine-on-libvirt.md) is a worked
case of all of this: six nodes over three machines running **both** transports at
once, with the throughput measurements that decide which to use where, how the
control planes were placed, what happens when each kind of control plane dies,
and a pod rescheduled across both a machine and a transport boundary in 12
seconds.

### Without a Tunnel

On machines that already route to each other, the addresses the nodes have can
be made reachable instead, which removes the cipher from the path. A veth is
routed into the rootless namespace and each machine carries a route to the
others' node subnets:

```bash
# On each machine, naming its own node subnet, a transit /30, and its peers:
./tools/install-node-veth.sh 10.89.21.0/24 10.99.21.0/30 \
    10.78.0.22=10.89.22.0/24 10.78.0.71=10.89.43.0/24
```

It changes the host as well as the namespace: it installs a system service
(`/usr/local/sbin/kinc-node-veth.sh`), and permanently moves the veth and the
interfaces facing the peers into firewalld's `trusted` zone. The routes to the
peers' subnets are added with `ip route`, so a reboot - or NetworkManager,
after any change to the interface - removes them; make them permanent with
`nmcli con modify <connection> +ipv4.routes "<subnet> <peer-address>"`.
Source addresses are kept across machines only inside `NODE_SUPERNETS`, which
defaults to kinc's own `10.89.0.0/16 10.99.0.0/16`; a client network that
reaches the nodes has to be added there, and setting the variable replaces
the defaults rather than adding to them.

Then join as usual and leave `~/kinc-wg-<name>/` out, giving each node its
podman address as both addresses in the node-spec. `kinc-tunnel.service` brings
up `wg0` only when it finds tunnel material, so a node without it keeps the
address it was given.

Routed, not bridged - a veth enslaved to the podman bridge makes replies leave
the interface they arrived on and they are dropped. It runs as a service rather
than once because podman's namespace dies with the last container, so replacing
a node otherwise leaves the host routing its subnet to a veth that is gone:
egress works, ingress does not, and nothing logs it.

### Naming the Control Plane

`controlPlaneEndpoint` is written into every node's kubelet.conf when it joins,
so an address makes that node's identity load-bearing: replacing it means
reusing its address, and both recorded copies of the endpoint -
`kube-system/kubeadm-config` and `kube-public/cluster-info` - have to be
repointed first. Point `KINC_ADVERTISE` at a file holding a name instead, and
kinc puts the name in `certSANs` as well as the endpoint. Replacing a control
plane is then a DNS update, plus removing the old member from etcd and its
Node object - no recorded endpoint has to be patched - and the replacement can
take any free address.

Several A records for one name also give failover with nothing in front of the
cluster: a client that cannot reach one address moves on to the next, and a
joining node comes up even when the records include addresses that are not
serving yet.

The name has to be in the certificate, so it is fixed when the cluster is
created - a running cluster cannot be renamed without regenerating the API
server's certificates.

### Reaching It By More Than One Address

The endpoint is one name. A cluster is often reached by several: a name for
clients, a load-balanced address, and one proxy address per machine. Every one
of them is a name the API server's certificate has to carry, and
`KINC_API_EXTRA_SANS` points at a file listing them, one per line, `#` for
comments:

```bash
cat > $HOME/kinc-api-sans <<'EOF'
kube.example.test     # what clients use
10.91.0.20            # the load-balanced address
10.64.40.1            # this machine's proxy
10.64.100.1           # the second machine's
EOF

KINC_ADVERTISE=$HOME/kinc-advertise-addr \
KINC_API_EXTRA_SANS=$HOME/kinc-api-sans \
  ./tools/deploy.sh
```

kubeadm uploads `certSANs` into `kube-system/kubeadm-config`, so a control plane
joining later mints its serving certificate from the same list without being
told again.

A per-machine proxy is what you reach for when the kubelets cannot share one
address. `kube-proxy` is a DaemonSet, so a Service address exists only once a
node is running the cluster's own networking: a kubelet pointed at one has to
reach the API server before the thing that implements that address is there.
A plain TCP proxy on each machine, listing the control planes as backends, is
outside that ordering, and each of its addresses goes in the list above.

`KINC_KUBECONFIG_SERVER` sets the server address in the kubeconfig commands
`deploy.sh` prints when it finishes, for a client that is not on the machine
that built the cluster. It changes only those printed commands: the address has
to be in the certificate already (`KINC_ADVERTISE` or `KINC_API_EXTRA_SANS`),
and the API server bound where the client can reach it (`KINC_API_BIND`,
which defaults to `127.0.0.1`):

```bash
KINC_KUBECONFIG_SERVER=kube.example.test:6443 ./tools/deploy.sh
```

Left unset it is loopback and the published port, which is what a client on this
machine uses.

### More Than One Control Plane

A control plane is a node role, not a separate path: the same tool joins it,
with `control-plane` as a fourth field on the node-spec.

```bash
# Once, from the machine that created the cluster. The target must not exist
# yet: scp -r into an existing ~/kinc-ca nests the copy inside it.
scp -r ~/.local/share/kinc/<cluster>/ca other-host:~/kinc-ca

# Then on that host, alongside any workers:
./tools/join-host.sh <cp-address> <ca-hash> 10.89.50.0/24 \
    cp2:10.99.0.4:10.89.50.10:control-plane \
    w1:10.99.0.2:10.89.50.11
```

On a cluster built with `KINC_AUDIT_RESOURCES`, export the same value before
`join-host.sh`: a control plane joined without it has an API server that
cannot find its audit policy, and the join stalls on something that never
mentions audit.

What it needs is the cluster's shared material - the three CAs and the service
account keypair - which `deploy.sh` mints before the first node starts, for the
same reason it mints the CA. All of it has to be identical on every control
plane: `sa.key` signs service account tokens, and the other two CAs sign the
aggregation layer and etcd's peer certificates.

kubeadm's own answer is `--upload-certs`, which puts that material in a Secret
encrypted with a certificate key. The Secret expires two hours after it is
written, so a control plane added on day two needs someone to re-upload it
first - the ordering problem the pre-minted CA removed, in a different place.
Material on disk does not expire, and no `kubeadm-certs` Secret is ever created.

Give the cluster a name rather than an address if you intend to replace control
planes - see `KINC_ADVERTISE` above. The endpoint is written into every node's
kubelet.conf when it joins, so with an address a replacement has to reuse the
dead node's one. `tools/ci-verify-crossnode.sh` asserts the datapath between two nodes, reading
Antrea's traceflow - a `tunnelDst` is what shows the packet was encapsulated
rather than delivered locally. CI runs it against a tunnel cluster whose nodes
share one runner, where it reports the tunnel address, so the same-machine case
is covered there.

`tools/ci-verify-samemachine.sh` asserts the same property for a named pair. It
is for a cluster that actually spans machines, where the scheduler may put
`crossnode`'s pods either side of a machine boundary and the same-machine pair
has to be named explicitly. It is an operator check, not part of CI, which has
one machine.

Leave all of these unset - `KINC_WG_DIR`, `KINC_API_BIND`, `KINC_ADVERTISE`,
`KINC_API_EXTRA_SANS`, `KINC_NODE_SUBNET` - and everything above renders empty:
the quadlets, the addresses and the published ports are exactly what a
single-host cluster has always had.

### Deploy Multiple Clusters

```bash
# Deploy with mounted config (supports multiple clusters)
CLUSTER_NAME=dev ./tools/deploy.sh
CLUSTER_NAME=staging ./tools/deploy.sh
CLUSTER_NAME=prod ./tools/deploy.sh

# On a host with no other kinc cluster, each takes the next free port, and its
# pod range follows from the port:
# dev:     127.0.0.1:6443, pods 10.244.0.0/21
# staging: 127.0.0.1:6444, pods 10.244.8.0/21
# prod:    127.0.0.1:6445, pods 10.244.16.0/21
```

A cluster's pod CIDR is a /21 because the controller-manager carves a /24 per
node out of it: eight nodes per cluster, and 32 clusters inside 10.244.0.0/16.
That is mounted config, the default. A baked-in cluster keeps the image's own
`10.244.0.0/16` and `10.96.0.0/16`, so it overlaps every other cluster.

`default` always takes port 6443, without looking: a `default` deployed after
another cluster has taken 6443 collides with it, so deploy `default` first or
not at all.

Each cluster has its own podman network and its own addresses, but the networks
are not a security boundary: kinc does not set podman's `isolate` option, so do
not rely on one cluster's nodes being unable to reach another's.

### Image Store

Each node has its own image store. For a node `deploy.sh` creates it is
`~/.local/share/kinc/<cluster>/stores/<node>`; a node joined with
`join-host.sh` uses a podman volume, `<node>-store`, which `cleanup.sh` does not
remove (`podman volume rm <node>-store`).

One per node, not one shared. `containers/storage` is single-writer: point two
CRI-O daemons at one directory and each garbage-collects the layers the other
still references, so the second node to start wins and the first is left
running containers whose lower layers are gone. It does not fail loudly —
lookups still resolve from cache while `readdir` returns nothing, so a
container reports an empty rootfs and a binary it shipped with becomes "no such
file or directory".

They are also separate from your podman store, for a different reason: mounting
that one made the cluster's runtime and your podman two writers of one store,
let the cluster run any image on the host without pulling, and left cluster
images where you prune for your own reasons.

The stores live under the cluster's state directory, so `cleanup.sh` removes
them with everything else. It does that through `podman unshare`, because layer
directories are owned by a mapped root and a plain `rm` stops at "Permission
denied":

```bash
# cleanup.sh does this for you; by hand it is
podman unshare rm -rf ~/.local/share/kinc/<cluster>
```

The cost is one pull per node rather than per cluster. kinc pulls the
control-plane images before `kubeadm init` rather than during it, so the pull
does not race kubeadm's deadline.

### Cleanup

```bash
# Remove a cluster: every node, its volumes - PersistentVolume data
# included - its network and its state directory
CLUSTER_NAME=default ./tools/cleanup.sh
```

---

## Architecture

### Multi-Service Initialization

kinc uses a systemd-driven multi-service architecture for reliable initialization:

```
Container Start
    ↓
┌─────────────────────────────────────┐
│ kinc-preflight.service (oneshot)    │
│ - Config validation (yq)            │
│ - CRI-O readiness check             │
│ - kubeadm.conf templating           │
│ - Control-plane images pre-pulled   │
└─────────────────────────────────────┘
    ↓
┌─────────────────────────────────────┐
│ kubeadm-init.service (oneshot)      │
│ - kubeadm init phase by phase       │
│ - Scheduler started last            │
│ - Logs to a file, not the journal   │
└─────────────────────────────────────┘
    ↓
┌─────────────────────────────────────┐
│ kinc-postinit.service (oneshot)     │
│ - CNI installation (Antrea)         │
│ - Storage provisioner               │
│ - kubectl wait for readiness        │
└─────────────────────────────────────┘
    ↓
Initialization Complete
Marker: /var/lib/kinc-initialized
```

`kinc-postinit` installs objects that belong to the **cluster**, not to a node,
and it is the only step whose work can go stale without anything saying so.
`/var` is a volume, so a cluster that is resumed onto a newer image keeps the
CNI, CoreDNS, kube-proxy's patch, the storage classes and the uploaded kubelet
ConfigMap that its *first* image installed. The marker therefore records **which**
provisioning the cluster has, not merely that it has some: it holds the hash of
the kubeadm config in effect, the manifests under `/kinc/manifests`, and
`kinc-postinit.sh` itself. A boot whose image would install exactly that exits in
milliseconds; a boot whose image would install something else re-provisions, which
is safe because a re-run creates only what is missing and patches only what
differs.

```bash
# What this image would install, and what the cluster has
podman exec kinc-default-control-plane /etc/kinc/scripts/kinc-provisioning-id.sh --print
podman exec kinc-default-control-plane cat /var/lib/kinc-initialized

# Run all of postinit regardless. KINC_POSTINIT_FORCE is read only when the
# script is run by hand: the unit does not pass it through.
podman exec kinc-default-control-plane env KINC_POSTINIT_FORCE=1 /etc/kinc/scripts/kinc-postinit.sh
```

Not a plain `kubeadm init`. kinc drives the phases itself so it can hold the
scheduler back until `system:kube-scheduler`'s ClusterRoleBindings exist —
started with everything else, the scheduler comes up before kubeadm has created
them and is denied 52 times before they appear. The phase list is asserted at
build time against `kubeadm-phases.expected`, so a kubeadm release that adds or
removes a phase fails the build rather than producing a cluster that came up
subtly wrong.

Workers take a different path: `kubeadm-init.service` is replaced by a join
drop-in, so they run `kubeadm join` against the CA minted before any node
started.

### Port and Network Allocation

In mounted-config mode, the default, each cluster takes the first free port from
6443 (`default` always takes 6443), and its subnets are derived from the port's
last two digits - so only ports 6443 to 6474 work:

| Cluster   | Host Port      | Pod Subnet     | Service Subnet |
|-----------|----------------|----------------|----------------|
| default   | 127.0.0.1:6443 | 10.244.0.0/21  | 10.43.0.0/16   |
| cluster01 | 127.0.0.1:6444 | 10.244.8.0/21  | 10.44.0.0/16   |
| cluster02 | 127.0.0.1:6445 | 10.244.16.0/21 | 10.45.0.0/16   |

Mounted-config clusters therefore never overlap. A baked-in cluster keeps the
image's `10.244.0.0/16` and `10.96.0.0/16`, whatever its port.

A pod subnet is a /21 because the controller-manager carves a /24 out of it per
node: eight nodes per cluster, and 32 clusters within 10.244.0.0/16. Each
cluster also gets its own podman network, though not an isolated one - see
[Deploy Multiple Clusters](#deploy-multiple-clusters).

---

### Container Creation and OOM Scores

CRI-O's runtime is a wrapper. `/usr/bin/crun` is a symlink to
`/usr/local/bin/crun-wrapper.sh`, and crun itself is `/usr/bin/crun.orig`. The
wrapper edits one field of the OCI spec and then execs the real crun.

The field is `process.oomScoreAdj`, and the reason is that a rootless process
cannot lower `oom_score_adj` below the floor its session inherited. The kernel
checks `CAP_SYS_RESOURCE` against the initial user namespace, so no capability a
rootless container can hold satisfies it. crun treats the refusal as fatal
rather than advisory:

```
Container creation error: write to `/proc/self/oom_score_adj`: Permission denied
```

On the current image the kubelet asks for 100 for the control plane's static
pods - etcd, kube-apiserver, kube-controller-manager, kube-scheduler - and for
kube-proxy, antrea-agent and Faro. Wherever the floor is above 100, as it is
(200) on the CI runners, the wrapper is what lets those containers start at
all; earlier images asked for -997, which is below any rootless floor.

**It removes the value only when the value cannot be set.** Lowering below the
inherited floor is what needs the capability; raising above it always succeeds,
so anything at or above the floor is passed through untouched. That distinction
is what keeps the cluster's OOM ordering, because the kubelet puts ordinary pods
at the positive end of the range deliberately, so they are chosen first: a
Burstable pod gets a value just under 1000 that falls as its memory request
grows, and a BestEffort pod gets 1000.

Measured in CI on the current image, where the inherited floor is 200 (each
node's `/var/log/crun-wrapper.log` records every value asked for and what was
done with it):

| `oom_score_adj` | Processes |
|---|---|
| 200 | The control plane's static pods, kube-proxy, antrea-agent and Faro, which asked for 100; the kubelet and CRI-O, which inherit the floor |
| 994 | antrea-controller |
| 996 | coredns |
| 998 | local-path-provisioner |
| 1000 | BestEffort pods |

So the ordering a cluster depends on holds: under memory pressure the kernel
takes ordinary pods before it takes the control plane. What differs from a
root-run cluster is the distance. The control plane sits at the floor rather
than at -999, which separates it from the pods above it but not from anything
else on the host at the same floor. `KINC_NODE_MEMORY` is what bounds a node
against the rest of the machine; see
[Node Resources](#node-resources-optional).

Every invocation is recorded in `/var/log/crun-wrapper.log` on each node: what
CRI-O asked for, and what was done to the spec. It is the only account of a step
that happens between the kubelet's intent and the container that results. It
lives on the node's volume so it survives a restart of the node container,
is rotated once at 16MiB and keeps one previous file, and
`ci-collect-diagnostics.sh` copies it into the per-node diagnostics of every CI
run. A rewrite that fails also goes to the journal under the `crun-wrapper` tag,
because the alternative is silence followed by a container that will not create.

### Container Capabilities

A container that asks for nothing more gets CRI-O's default capability set —
`CHOWN`, `DAC_OVERRIDE`, `FSETID`, `FOWNER`, `SETGID`, `SETUID`, `SETPCAP`,
`NET_BIND_SERVICE`, `KILL` — plus `NET_ADMIN`. One that needs another asks for
it:

```yaml
securityContext:
  capabilities:
    add: ["SYS_PTRACE"]
```

The node's own PID 1 holds the full set inside its user namespace (`CapBnd
000001ffffffffff`), and CRI-O applies a pod's `add` on top of the default, so
the default is a floor rather than a ceiling. `privileged: true` works too;
antrea-agent uses it.

**Holding a capability is not the same as it working.** A capability the kernel
checks against the *initial* user namespace does nothing on a rootless node,
however it is granted: `SYS_NICE`, `SYS_RESOURCE` and `SYS_MODULE` among them.
Antrea's `antrea-ovs` shows it - it asks for `SYS_NICE`, and every start logs
`nice: cannot set niceness: Permission denied`.

`NET_ADMIN` is in the default list for upgrades rather than on merit. A cluster
created before `kinc-postinit.sh` asked for it on kube-proxy's behalf has a
DaemonSet that does not request it until postinit runs again on a newer image,
which it does when the image's provisioning differs (see
[Multi-Service Initialization](#multi-service-initialization)). It can leave
this list once no cluster still runs a DaemonSet from before that patch.

kube-proxy is the one component in the cluster that this is load-bearing for.
kinc drops its `privileged` flag for rootless operation, and its nftables
backend still has to create a table, so `kinc-postinit.sh` gives it `NET_ADMIN`
in the same patch. Without it every start ends `Operation not permitted` on
`add table ip kube-proxy`, which is a CrashLoopBackOff, no ClusterIP routing,
and an antrea-agent that cannot reach the API through it.

Being rootless does not decide this list. It is tempting to read "rootless" as
"capabilities are harmless here", and the second half does not follow from the
first. Container root is a uid in a user namespace, so a capability is scoped
to that namespace and is not host root — but within it, `SYS_ADMIN` still
mounts filesystems, `NET_RAW` still forges packets on the pod network, and
`DAC_READ_SEARCH` still bypasses file permission checks. A pod that runs as
uid 0 receives every default capability in its effective set, and the pods most
likely to run as uid 0 are the ones that build or unpack things, which is also
where untrusted input arrives.

`SYS_RESOURCE` in particular buys nothing. The kernel checks it against the
initial user namespace, which is the whole reason the crun wrapper above
exists; granting it to every container changes no outcome. See
[Container Creation and OOM Scores](#container-creation-and-oom-scores).

## Configuration Modes

### Baked-In Config (Zero-Config)

Use the default configuration embedded in the image:

```bash
USE_BAKED_IN_CONFIG=true ./tools/deploy.sh
```

- No config volume mount
- The image's own cluster name and subnets (`10.244.0.0/16`, `10.96.0.0/16`),
  so a second baked-in cluster on the same host overlaps the first
- It can still have workers

### Mounted Config (Multi-Cluster)

The image's own `kubeadm.conf`, with the cluster's name and subnets
substituted, written into a per-cluster volume. Taken from the image being
deployed, it always names the kubeadm that image installs:

```bash
CLUSTER_NAME=myapp ./tools/deploy.sh
```

- Config volume mounted to `/etc/kinc/config`
- Supports multiple clusters with different names
- Per-cluster subnets, derived from the port

---

## Tools

### `build.sh`
Build the kinc container image.

```bash
./tools/build.sh

# Rebuild the package layer, to pick up new Fedora updates
CACHE_BUST=$(date +%s) ./tools/build.sh
```

### `deploy.sh`
Deploy a single kinc cluster using Quadlet (systemd integration).

```bash
# Baked-in config
USE_BAKED_IN_CONFIG=true ./tools/deploy.sh

# Mounted config with custom name
CLUSTER_NAME=myapp ./tools/deploy.sh

# Force a specific port (6443-6474 only: the subnets are derived from it)
FORCE_PORT=6450 CLUSTER_NAME=special ./tools/deploy.sh

# Bypass sysctl checks (not recommended)
KINC_SKIP_SYSCTL_CHECKS=true CLUSTER_NAME=myapp ./tools/deploy.sh
```

**Features:**
- Prerequisite checks: IP forwarding, the `openvswitch` and `geneve` modules,
  user namespaces under AppArmor (a warning), and the inotify and keyring limits
  once another kinc cluster is running
- Port allocation: `default` is 6443, any other name takes the first free port
- Subnet derivation from port (mounted config)
- Systemd-driven initialization waits
- Multi-service architecture verification

**Environment Variables:**
- `CLUSTER_NAME`: Cluster identifier (default: `default`)
- `USE_BAKED_IN_CONFIG`: `true` to use the image's own kubeadm config instead of
  mounting one (see [Configuration Modes](#configuration-modes))
- `KINC_KUBEADM_CONF`: a kubeadm config of your own to mount instead of the
  image's (see [Custom kubeadm Configuration](#custom-kubeadm-configuration))
- `FORCE_PORT`: Override port allocation (6443-6474 only)
- `KINC_IMAGE`: The image every node runs (default: `localhost/kinc/node:v1.37.4`)
- `KINC_SKIP_SYSCTL_CHECKS`: Skip the inotify/keyring limits **and the
  `openvswitch`/`geneve` module check** (default: `false`). Without those modules
  the cluster reports success with CoreDNS stuck in ContainerCreating
- `KINC_ENABLE_FARO`: Enable Faro event capture (default: `false`; CI sets it in
  the jobs that test Faro)
- `KINC_ENABLE_KUBEVIRT`: Pass `/dev/kvm`, `/dev/net/tun` and `/dev/vhost-net` into each node so it can back a KubeVirt VM (default: `false`). Requires `sudo ./tools/setup-kubevirt-host.sh` first — see [KubeVirt / Nested Virtualisation](#kubevirt--nested-virtualisation-optional)
- `KINC_AUDIT_RESOURCES`: Comma-separated `<group>/<resource>` to audit reads and deletes of (default: unset, no audit flags at all)
- `KINC_WORKERS`: Worker nodes to join (default: `0`, a single-node cluster)
- `KINC_NODE_MEMORY`, `KINC_NODE_CPUS`: what each node may use (default: unset, unlimited)
- `KINC_CONTROL_PLANE_MEMORY`, `KINC_CONTROL_PLANE_CPUS`, `KINC_WORKER_MEMORY`,
  `KINC_WORKER_CPUS`: the same per role, overriding `KINC_NODE_*` (see
  [Node Resources](#node-resources-optional))
- `KINC_CLUSTER_MEMORY`, `KINC_CLUSTER_CPUS`: what the cluster may use in total (default: unset, unlimited)
- `KINC_NODE_RESERVED_MEMORY`, `KINC_NODE_RESERVED_CPU`: what a node keeps for itself rather than offering to the scheduler (default: `2Gi`/`500m` on a control plane, `1Gi`/`200m` on a worker)
- `KINC_NODE_EVICTION_HARD`: eviction thresholds the kubelet should act on, as `signal=value` pairs, e.g. `nodefs.available=10%,imagefs.available=10%,nodefs.inodesFree=5%` (default: unset, eviction off)
- `KINC_NODE_MTU`: the node network's MTU (default: the MTU of the host's
  default-route interface)
- `KINC_EXTRA_PUBLISH`: further ports the control plane publishes, as podman
  specs separated by spaces, `[ip:]hostPort:containerPort[/tcp|udp]` (default:
  unset). For what the cluster serves from a hostPort - an ingress controller on
  80/443, a DNS server on 53 - on a single node. Give an address to publish on one
  interface only, e.g. a tunnel's:
  `KINC_EXTRA_PUBLISH="10.20.0.1:443:443/tcp 10.20.0.1:53:53/udp"`.
  Ports below 1024 need the host's `net.ipv4.ip_unprivileged_port_start` at or
  below them, because the node runs rootless
- `KINC_REGISTRIES_CONF`: an absolute path to a
  [registries.conf(5)](https://github.com/containers/image/blob/main/docs/containers-registries.conf.5.md)
  drop-in, mounted read-only into every node at
  `/etc/containers/registries.conf.d/50-kinc.conf` (default: unset). For registry
  mirrors, e.g. a pull-through cache: CRI-O tries each mirror in order and pulls
  from the image's own registry when none answers, so a cache running inside the
  cluster cannot stop it pulling the cache's own image. `deploy.sh` and
  `join-host.sh` both read it; an existing node takes it on with
  [`node-refresh.sh`](#node-refreshsh) once re-rendered.
  ```toml
  [[registry]]
  prefix = "docker.io"
  location = "docker.io"
  [[registry.mirror]]
  location = "127.0.0.1:5000/docker.io"
  insecure = true
  ```
- `KINC_ADDONS_DIR`, `KINC_ADDONS`: what the cluster needs beyond what kinc
  installs (default: unset). `KINC_ADDONS_DIR` is an absolute path to a directory
  of add-ons and `KINC_ADDONS` the names under it to apply, in order; set both or
  neither. Each name is a directory holding an executable `apply.sh`, which
  `deploy.sh` runs on the host once the cluster has converged, given `KUBECONFIG`
  (reaching the cluster from the host), `ADDON_DIR` (its own directory),
  `KINC_CLUSTER_NAME`, and the rest of the caller's environment, which is how
  credentials reach it without kinc holding them. An add-on must be idempotent:
  it runs on every deploy, a resume included. The first failure fails the
  deploy and names the add-on; a bad configuration is refused before anything
  is created. [`apply-addons.sh`](#apply-addonssh) applies them again.
  ```
  addons/
    cert-manager/apply.sh   # helm upgrade --install ...
    issuers/apply.sh        # kubectl apply -f "$ADDON_DIR/issuers.yaml"
  ```
  ```bash
  KINC_ADDONS_DIR=$PWD/addons KINC_ADDONS="cert-manager issuers" ./tools/deploy.sh
  ```
- `KINC_NODE_SUBNET`, `KINC_WG_DIR`, `KINC_API_BIND`, `KINC_ADVERTISE`,
  `KINC_API_EXTRA_SANS`, `KINC_KUBECONFIG_SERVER`: multi-host and naming; see
  [Deploy Multiple Nodes](#deploy-multiple-nodes) and the sections after it
- `KINC_NODE_IMAGE_GC_HIGH`, `KINC_NODE_IMAGE_GC_LOW`: percentages at which the kubelet starts and stops collecting unused images (default: unset, collection by threshold off — images are still collected by age, `imageMaximumGCAge: 168h`)

  These three are **off by default and should stay off unless you own the filesystem.** A node's view of the disk is the *host's*, not its own share: with several nodes and your own machine behind one filesystem, "15% free" is 15% of your laptop, and a threshold fires for reasons that have nothing to do with the cluster. They are meaningful in the topology kinc is deployed in when a cluster spans machines — one or two nodes on a dedicated VM, where the node is most of the host — and setting them is how you assert that this is your case. `KINC_NODE_EVICTION_HARD` *replaces* the eviction map rather than merging into it, so state every signal you mean to set.

### `apply-addons.sh`
Apply a running cluster's add-ons again, with the same contract and order as
`deploy.sh`: after fixing one that failed a deploy, after changing one, or after
joining a control plane, whose join can reset what an add-on patched into
kubeadm's own objects. On the cluster's host, the API's address and port come
from the control plane's quadlet. From a workstation driving a remote kinc host,
where the add-ons' helm and credentials are, set `KINC_ADDONS_KUBECONFIG` to a
kubeconfig that reaches the cluster instead.

```bash
CLUSTER_NAME=default KINC_ADDONS_DIR=$PWD/addons KINC_ADDONS="cert-manager issuers" ./tools/apply-addons.sh
```

### `cleanup.sh`
Remove a kinc cluster and clean up all resources.

```bash
CLUSTER_NAME=myapp ./tools/cleanup.sh
```

**What it does:**
- Stops every node's service and removes every node container
- Removes the cluster's volumes, **PersistentVolume data included**
- Removes the cluster's network, Quadlet files and state directory (CA, join
  configs, per-node image stores)
- Keeps your own `.container.d` drop-ins
- Reloads systemd

### `node-refresh.sh`
Say which of this host's nodes run a unit older than the current template, and
bring them up to date.

A node's unit (`~/.config/containers/systemd/<node>.container`) is written when
the node is created, and a later fix to the template does not reach it on its
own. `deploy.sh` and `join-host.sh` record what each unit was rendered from;
this renders every recorded node again from the template in this checkout and
compares:

```bash
./tools/node-refresh.sh            # report; exits 1 if any node is behind
./tools/node-refresh.sh --apply    # write the new units and reload systemd
```

It never restarts a node - a unit takes effect when its node restarts, which
bounces everything on it - and prints the commands instead. A node rendered
before kinc recorded its inputs is listed rather than guessed at: re-render it
once with the tool that made it (a `deploy.sh` resume, or
`KINC_REFRESH=true ./tools/join-host.sh` with its original arguments and
`KINC_*` settings) and it is covered from then on.

**Do not re-run `join-host.sh` on a node that exists.** Joining stops the node
and deletes its state and its volumes - etcd's data on a control plane, and
every PersistentVolume on it - so it refuses a node that already exists unless
`KINC_REJOIN=true` says to start it over. `KINC_REFRESH=true` re-renders an
existing node's unit and touches nothing else.

### Validating a cluster
CI's own checks run against any cluster you deploy, by name:

```bash
./tools/ci-verify-init.sh default       # every init service reached its milestone
./tools/ci-verify-restart.sh default    # restarts every node, asserts it returns
./tools/node-refresh.sh                 # every node's unit matches the template
```

They are what every CI job runs, so a cluster that passes them has passed what
a pull request has to. The full suite - multi-node, the tunnel, resource limits,
resumed clusters - is `.github/workflows/ci.yml`, and runs on every pull request.

---

## Advanced Usage

### Direct Podman Run (No Quadlet)

For environments without systemd or for quick testing. This is a single-node
cluster: workers need a podman network and a join config, which `deploy.sh`
renders.

The host still needs what Antrea's datapath needs - `openvswitch` and `geneve`
loaded, and the volume's mount shared. `deploy.sh` checks the modules; here
both are your responsibility.

CI does not run this command - `runtime/quadlet/kinc-node.container`, the one
template every node is rendered from, is the tested definition of a node, and
this follows it. On an SELinux host add
`--security-opt label=type:container_runtime_t`, as it does.

Give the node its own image store rather than mounting your podman store into
it — see [Image Store](#image-store) for why that matters — and a volume for
PersistentVolumes, which are otherwise tmpfs-backed and lost on restart.

```bash
# Create volumes and this node's own image store
podman volume create kinc-var-data
podman volume create kinc-etc-kubernetes
podman volume create kinc-manual-storage
mkdir -p ~/.local/share/kinc/manual/stores/kinc-cluster

# Run cluster
podman run -d --name kinc-cluster \
  --hostname kinc-control-plane \
  --cgroups=split \
  --cap-add=all \
  --pids-limit=-1 \
  --device /dev/fuse \
  --tmpfs /tmp:rw,rprivate,nosuid,nodev,tmpcopyup \
  --tmpfs /run:rw,rshared,nosuid,nodev,tmpcopyup \
  --tmpfs /run/lock:rw,rprivate,nosuid,nodev,tmpcopyup \
  --volume kinc-var-data:/var:rw,rshared \
  --volume kinc-etc-kubernetes:/etc/kubernetes:rw \
  --volume /lib/modules:/lib/modules:ro \
  --volume $HOME/.local/share/kinc/manual/stores/kinc-cluster:/root/.local/share/containers/storage:rw \
  --volume kinc-manual-storage:/tmp/kinc-storage:rw \
  --sysctl net.ipv6.conf.all.disable_ipv6=0 \
  --sysctl net.ipv6.conf.all.keep_addr_on_down=1 \
  --sysctl net.netfilter.nf_conntrack_tcp_timeout_established=86400 \
  --sysctl net.netfilter.nf_conntrack_tcp_timeout_close_wait=3600 \
  -p 127.0.0.1:6443:6443/tcp \
  --env container=podman \
  localhost/kinc/node:v1.37.4

# Wait for the cluster (about a minute)
timeout 300 bash -c 'until podman exec kinc-cluster test -f /var/lib/kinc-initialized 2>/dev/null; do sleep 2; done'

# Extract kubeconfig
mkdir -p ~/.kube
podman cp kinc-cluster:/etc/kubernetes/admin.conf ~/.kube/kinc-manual-config
sed -i 's|server: https://.*:6443|server: https://127.0.0.1:6443|g' ~/.kube/kinc-manual-config
export KUBECONFIG=~/.kube/kinc-manual-config

# Verify
kubectl get nodes
```

### Custom kubeadm Configuration

Start from the image's own config, change what you need - API server
arguments, kubelet configuration, feature gates - and point
`KINC_KUBEADM_CONF` at it:

```bash
podman run --rm --entrypoint cat "$KINC_IMAGE" /etc/kinc/kubeadm.conf > my-kubeadm.conf
# edit my-kubeadm.conf
KINC_KUBEADM_CONF=$PWD/my-kubeadm.conf CLUSTER_NAME=custom ./tools/deploy.sh
```

Two things in it are not free to change. `kubernetesVersion` has to match the
kubeadm in the image, which nothing checks for a config of your own - take a
fresh copy when you change images. And `deploy.sh` gives each cluster its own
pod and service subnets only while the file still has the defaults
(`10.244.0.0/16`, `10.96.0.0/16`); set your own and every cluster deployed from
it gets the same ranges.

### API-Server Audit Logging (Optional)

**API-server audit** records what was read and what was deleted. Off unless
asked for, like Faro, and narrow on purpose: you name the resources.

**Enable audit:**

```bash
# Record the resources you name. Off unless set.
KINC_AUDIT_RESOURCES="/pods,fleet.example.com/widgets" ./tools/deploy.sh
```

Each entry is `<group>/<resource>`; the core group is empty, so `/pods`. It
takes effect when a cluster is created: passing it to a `deploy.sh` that
resumes an existing cluster changes nothing.

To audit exactly the resources Faro watches, derive the list from Faro's
config. That needs mikefarah's yq v4 - Fedora's `yq` package; Debian and
Ubuntu's `yq` is a different program, which the script refuses by name.
Assign and export separately, so a failure stops here instead of leaving
the variable empty and the cluster unaudited:

```bash
KINC_AUDIT_RESOURCES="$(./tools/faro-audit-resources.sh)" && export KINC_AUDIT_RESOURCES
```

**Why both, and what each answers:**

Faro records what *changed* — it watches, so it sees creates, updates and
deletes as they happen. Audit answers the two questions a watch cannot:

- **Who read this?** A GET or LIST changes nothing, raises no watch event and
  is invisible to every informer. The audit log is the only place a read exists.
- **Who deleted this?** A watch says an object is gone, never who removed it,
  and the object is past tense by the time anything can ask.

Entries are `Metadata` level for `get`, `list`, `watch` and `delete` — user,
impersonated user, verb, objectRef, source IPs and timestamps, no bodies.
Everything else on the cluster is not logged, because auditing everything is a
volume problem and naming the resources is the point. That includes
`deletecollection` - what the namespace controller issues when a namespace
goes - so not every deletion is recorded.

**Access audit events:**

```bash
# On the host, in the control plane's volume (inside the node it is
# /var/log/kubernetes/audit)
AUDIT_PATH="$HOME/.local/share/containers/storage/volumes/kinc-${CLUSTER_NAME}-var-data/_data/log/kubernetes/audit"

# Who read what
jq -r 'select(.verb=="get" or .verb=="list") | "\(.user.username) \(.objectRef.resource)"' $AUDIT_PATH/audit.log | sort | uniq -c | sort -rn

# Who deleted what
jq -r 'select(.verb=="delete") | "\(.requestReceivedTimestamp) \(.user.username) \(.objectRef.resource)/\(.objectRef.name)"' $AUDIT_PATH/audit.log
```

It survives a container restart and is capped at 100MB × 10 files × 30 days.
Unset, the API server starts with no audit flags at all and nothing is written.

### Node Resources (Optional)

Unset, a node may use the whole machine and says so. That is the default and it
is usually what you want on a workstation.

It is not what you want on a small VM. A node reports capacity by reading
`/proc`, which inside a container is the host's, so **every node of a cluster
reports the whole machine and the scheduler adds them up**. Measured on an
8-CPU 31G host, a two-node cluster advertised 16 CPU and 62Gi. On a 2 CPU / 4G
VM, two nodes each claim the whole VM.

```bash
# Two nodes of 5G and 2 CPU each, the shape CI deploys
KINC_NODE_MEMORY=5G KINC_NODE_CPUS=2 \
KINC_WORKERS=1 ./tools/deploy.sh

# And a ceiling on the cluster as a whole
KINC_NODE_MEMORY=5G KINC_NODE_CPUS=2 \
KINC_CLUSTER_MEMORY=6G KINC_CLUSTER_CPUS=3 \
KINC_WORKERS=1 ./tools/deploy.sh
```

Each node's systemd unit gets `MemoryHigh` and `CPUQuota` (and `MemoryLow`,
`CPUWeight` and `IOWeight` to match), and podman nests the
container's cgroup under it, so the limit covers the kubelet, CRI-O and every
pod on that node. `MemoryMax` is set 10% above as a backstop: memory pressure
throttles and reclaims before anything is killed. Each cluster also gets a
slice, so `systemd-cgls` shows a cluster as a cluster and the whole of one can
be bounded together.

The kubelet is told the same thing: what the machine has beyond the node's
limit goes into `systemReserved`, and the node's own reserve (below) into
`kubeReserved`, so `allocatable` is the limit less that reserve while
`capacity` still reports the machine. The scheduler places against
allocatable.

**A limited node keeps some of that for itself.** Measured idle on an empty
cluster, a control plane's cgroup held 2956MiB and a worker's 1231MiB.
`KINC_NODE_RESERVED_MEMORY` and `KINC_NODE_RESERVED_CPU` default to
`2Gi`/`500m` on a control plane and `1Gi`/`200m` on a worker for that reason.
They apply only to a node with a limit; an unlimited node reserves nothing.

So a node needs to be larger than its reserve, and kinc refuses to start one
that is not.

**Kubelet settings come from the image on every boot.** A kubelet reads
`/var/lib/kubelet/config.yaml`, which kubeadm writes once — at init, and at join
from the uploaded ConfigMap — and `/var` is a volume. So on a cluster that is
*resumed* rather than rebuilt, every `KubeletConfiguration` value is frozen at
whatever the first image set, and rebuilding the node does not change it.
`kinc-kubelet-config.service` therefore renders this image's
`KubeletConfiguration` into `/etc/kubernetes/kubelet.conf.d` on every boot, where
`--config-dir` applies it over that file. `kinc-node-resources.service` writes a
higher-numbered drop-in in the same directory, so what is measured from the
machine still wins over what the image asks for.

**Processes are not limited at the node.** A node runs CRI-O, the kubelet and
every pod in one pid namespace, and podman caps a container at 2048 processes
unless told otherwise — a number a busy node reaches on its own, at which point
whatever forks next is what fails, anywhere on the node. The quadlets therefore
set `PidsLimit=-1`, and the limit is applied per pod instead, by the kubelet's
`podPidsLimit` (4096). Two pods inside their own limits already exceed 2048.

**On a 2 CPU / 4G VM, a kinc cluster is one node.** A control plane needs more
than its 2Gi reserve plus the 832Mi its static pods request - about 3G - and a
worker more than its 1Gi reserve: 2G is refused for a control plane, 1G for a
worker, and a split that passes both leaves the worker next to nothing.

```bash
./tools/ci-verify-node-resources.sh default     # asked, enforced and advertised agree
```

**A control plane needs a larger share than a worker.** It carries the cluster,
and that burden comes out of allocatable rather than out of the reserve, so
kinc's defaults do not express it: they encode the asymmetry only as 2Gi/500m
reserved on a control plane against 1Gi/200m on a worker.

Measured on an idle cluster, the control-plane-specific load is its four static
pods:

| | CPU request | Memory request |
|---|---|---|
| kube-apiserver | 250m | 512Mi |
| kube-controller-manager | 200m | 128Mi |
| etcd | 100m | 128Mi |
| kube-scheduler | 100m | 64Mi |
| **Only on a control plane** | **650m** | **832Mi** |

The memory requests are kinc's own patches (see
[Sizing the Control Plane](#sizing-the-control-plane)); kubeadm's are none,
except 100Mi for etcd.

antrea-agent, at 400m, runs on every node. The cluster's add-ons -
antrea-controller at 200m and two CoreDNS pods at 100m each - landed on the
control plane in CI as well, so before anything else was scheduled a control
plane carried about 1050m of CPU against a worker's 400m, and 832Mi more
memory.

**Reserve memory, size CPU.** The static pods' memory requests are floors, not
forecasts: what they hold beyond them is invisible to the scheduler, so the
reserve has to account for it. Their CPU requests the scheduler already sees,
so CPU needs no equivalent reserve - it needs a larger share. That is why the memory reserve
differs by 1Gi between the roles while the CPU reserve differs by only 300m.

Splitting a machine evenly therefore runs a control plane far closer to its
ceiling than the number suggests. Measured on a 4 CPU / 8G VM at 2 CPU per node:
the control plane advertised 1500m and 1450m of it was committed, so a single
pod carrying a CPU request would not have scheduled there. The same cluster
unlimited reported 36% of 4 CPU, which is the same
fact with nothing to measure it against.

Weight the split rather than dividing evenly. `KINC_NODE_*` applies to every
node; the per-role variables override it:

```bash
KINC_CONTROL_PLANE_MEMORY=5G KINC_CONTROL_PLANE_CPUS=3 \
KINC_WORKER_MEMORY=3G        KINC_WORKER_CPUS=1.5 \
KINC_WORKERS=1 ./tools/deploy.sh
```

Which gives, enforced and advertised:

```
kinc-default-control-plane   MemoryHigh=5G   CPUQuota=300%    2500m / 3Gi
kinc-default-w1              MemoryHigh=3G   CPUQuota=150%    1300m / 2Gi
```

**Changing a limit on a cluster that already exists.** The reservations are
rendered into the kubelet's config directory on every boot, so a node adopts
what it is given when it next starts. `deploy.sh` declines to re-render a
running cluster, so stop its units first and let the volumes stand:

```bash
systemctl --user stop kinc-default-control-plane.service kinc-default-w1.service
KINC_WORKERS=1 KINC_NODE_MEMORY=5G ./tools/deploy.sh   # same volumes, same PKI, same cluster
```

`deploy.sh` renders every node from the variables it is given now, so give it
everything the cluster was built with - the worker count above all: without
`KINC_WORKERS=1` the worker's unit is removed and not rendered again. CI covers
this for a single node; resuming workers this way is not tested.

The cluster resumes rather than rebuilding: `/var/lib/kubeadm-initialized` is on
a volume, so `kubeadm init` is skipped and the node comes back as the same node
with the new figure in effect.

**What the kubelet enforces, and what it does not.** On a host whose user
manager delegates only systemd's default controllers, the kubelet logs this
once per start, and a `FailedNodeAllocatableEnforcement` event goes with it:

```
Failed to update Node Allocatable Limits ["kubepods"]:
openat2 /sys/fs/cgroup/kubepods/cpuset.cpus: no such file or directory
```

The controllers delegated to a rootless user manager are `cpu memory pids`, and
`cpuset` is not among them, so the kubelet cannot write the part of its
enforcement that needs one. What it does write holds: measured with a 5G node
limit, `kubepods/memory.max` is the node's allocatable memory exactly, and
`kubepods/cpu.max` is unset. So the collective ceiling exists for memory, the
uncompressible one, and CPU is bounded by the node unit's `CPUQuota` instead.

Delegating `cpuset` is a host-side property of `user@.service`; a container
cannot grant itself a controller. This drop-in does it, and delegates `io` as
well, which the nodes' `IOWeight` needs in order to take effect. CI's runners
use it; it applies from your next login:

```bash
sudo mkdir -p /etc/systemd/system/user@.service.d
printf '[Service]\nDelegate=cpu cpuset io memory pids\n' \
  | sudo tee /etc/systemd/system/user@.service.d/10-kinc-delegate.conf
sudo systemctl daemon-reload
```


Memory eviction is deliberately not configured, because a threshold would
measure the host rather than the node. The kubelet computes `memory.available`
as the machine's capacity minus this node's working set, and inside a container
that capacity is the host's — so it accounts for neither the node's cgroup
limit nor any other node's usage.

How wrong that is depends on the host. On a workstation, a node limited to 4G
and nearly full still reported 30Gi available, so no threshold would fire. On a
small dedicated VM, where one node is most of the host, it approximates real
pressure — still over-reporting by whatever the other nodes use. The cgroup
does the bounding instead, reclaiming at `MemoryHigh` before killing at
`MemoryMax`; if you run a single node on a dedicated VM, adding a threshold is
reasonable as long as you know it tracks the VM. Set it with
`KINC_NODE_EVICTION_HARD` (e.g. `memory.available=500Mi`), which replaces the
whole eviction map.

### Sizing the Control Plane

kubeadm gives the control-plane static pods CPU requests and **no memory
request**, except 100Mi for etcd. A control plane therefore reads to the scheduler as a nearly
empty node — the components are running and holding memory, but they have
declared none of it — and work is placed against memory that is already spoken
for. kinc ships four patches in `/etc/kinc/patches` that close that gap:

| component | request | limit |
|---|---|---|
| `kube-apiserver` | 512Mi | none |
| `etcd` | 128Mi | none |
| `kube-controller-manager` | 128Mi | none |
| `kube-scheduler` | 64Mi | none |

They are **floors, not forecasts**: what each component needs to function on a
small cluster, not what it grows to. A Go process expands into whatever memory
is available, so a request sized from observed working set inflates it and
takes capacity away from the nodes that would have scheduled against it.

**None of them sets a limit, and that is deliberate.** Every one of these
footprints follows what the cluster holds — the API server's watch cache and
request concurrency, etcd's keyspace and watcher count — none of which exists
at `kubeadm init` and all of which change afterwards. A limit kinc guessed from
the size of the node would be a number indexed on the wrong variable: generous
and meaningless on a large node, and on a small one a kill threshold that fires
exactly when the cluster is busiest.

A limit is yours to set once you have measured your own cluster. Put the
numbers in your own patch directory and point `patches.directory` at it in
your own `kubeadm.conf` (`KINC_KUBEADM_CONF`) — it replaces the image's whole,
these defaults included. The directory has to be inside the node, which `deploy.sh`
does not arrange - it mounts only `kubeadm.conf` - so add a volume for it in the
node's `.container.d` drop-in. Patches apply at `kubeadm init`, so they reach
new clusters only.

Whatever you choose is checked at `kubeadm init`, by
`kinc-check-pod-resources.sh`, against the allocatable this node actually
advertises. kube-scheduler's manifest is written after the check at init, so
its numbers are checked from the next boot on. Two different faults, refused for two different reasons:

- **A memory limit above allocatable** can never be honoured. The node runs out
  of memory before the container approaches its cgroup, so the kernel OOM-kills
  the process rather than the cgroup throttling it. This presents as apiservers
  rotating through unhealthy and every client reporting its own unrelated error
  — `no route to host`, lost leases, TLS handshake timeouts — none of which
  names memory.
- **Requests that total more than allocatable** kill nothing: the kubelet
  admits a static pod whatever it asks for. It means this node is too small to
  host a control plane, and every pod the scheduler sends here afterwards lands
  on memory already committed.

A control plane sized to be exactly a control plane sits just under allocatable
and passes; only exceeding it refuses. On the every-boot path the same check
runs in `--warn` mode, because a cluster coming back up should be fixable
rather than held down.


### Surviving a Restart

A node comes back as the same node. `/etc/kubernetes` is a named volume, so the
PKI, the kubeconfigs and the static pod manifests that are the control plane
outlive the container; and each node has a fixed address, because that address
is written into the API server's serving certificate and `--advertise-address`.
Kubeconfigs name the control plane by hostname, which resolves to that address
on the cluster's network.

This matters without anyone restarting anything on purpose: `Restart=always` is
in the quadlet, so a crash of the container's PID 1 is enough.

A node also comes back bounded as it was. `MemoryHigh` and `CPUQuota` live on
the node's systemd unit, and the aggregate ones on the cluster's slice; both
outlive the container they bound.

A node also comes back at the configuration of the image it is now running,
which matters where a restart crosses an image change: the node binaries and
everything derived from them are the new image's, while the cluster's identity
and contents are the ones it was built with. Node resources, kubelet settings,
the disk backstop and Faro's kubeconfig are rendered on every boot for that
reason, and postinit re-runs when the image's provisioning differs. What
preflight decides - the audit flags, whether Faro runs - is fixed when the
cluster is created, like `kubeadm init`, the CA and etcd.

```bash
./tools/ci-verify-restart.sh default    # restarts every node, asserts it returns

# The resource gate compares against what was asked for, so give it the same
# variables the cluster was deployed with.
KINC_NODE_MEMORY=5G KINC_NODE_CPUS=2 \
  ./tools/ci-verify-node-resources.sh default
```

### KubeVirt / Nested Virtualisation (Optional)

A kinc node can back a KubeVirt VM, but not by default. Two things are needed, and the second is the one that wastes an afternoon.

```bash
sudo ./tools/setup-kubevirt-host.sh        # once per host
KINC_ENABLE_KUBEVIRT=true ./tools/deploy.sh
```

**The devices.** `KINC_ENABLE_KUBEVIRT=true` passes `/dev/kvm`, `/dev/net/tun` and `/dev/vhost-net` into the node. All three, not just `/dev/kvm`: with only KVM you get an accelerated CPU and an *emulated* network, and the VM still starts — which is a confusing thing to debug. It is opt-in because `--device` on a device that does not exist fails the unit at start rather than degrading, and not every host has `/dev/kvm`.

**The ownership, and why `0666` does not help.** The node container is rootless. Podman maps container uid 0 to the invoking user and leaves host uid 0 *outside* the mapping, so a root-owned device appears inside the container as `nobody`. The kernel refuses to chown a file whose current owner is unmapped no matter what capabilities the caller holds — the node runs with `--cap-add=all` and still cannot do it. That is exactly where KubeVirt stops, because virt-handler hands each VM's devices to the qemu identity (uid 107) and has no switch to skip it:

```
chown /dev/kvm: operation not permitted
```

**Both uid and gid must map.** Fixing only the owner is not enough — a device owned `<uid>:kvm` reads inside the container as `0:65534`, because group 36 is still outside the mapping, and the chown still fails:

```
owner-only:  /dev/kvm 0:65534      chown 107:107 -> EPERM
both:        /dev/kvm 0:0          chown 107:107 -> OK
```

`setup-kubevirt-host.sh` writes a udev rule owning the three devices as the kinc user's uid *and* primary gid, using numeric ids on purpose: udev resolves `OWNER=` through NSS at rule time and these rules fire on early-boot module loads. Owning them as `107` up front does **not** work — inside the user namespace uid 107 is one of your subuids on the host, not host 107, so a device owned by host 107 is unmapped inside.

**Modules.** `vhost_net` and `tun` must be loaded by the *host*. The device nodes are declared `static_node` by udev, so they exist from boot whether or not the module is loaded and `--device` will not fail on them — the fault surfaces much later. The container cannot load them either: autoload is a `request_module()` on behalf of the caller, needing `CAP_SYS_MODULE` against the host kernel, which a rootless user namespace never grants. The setup script loads them and persists that in `/etc/modules-load.d/`.

`deploy.sh` checks that the devices exist and are owned by your uid and gid, and that the modules are loaded, so most hosts that are not ready are named at deploy time rather than as an opaque chown error later. It does not try the chown itself; the check below does.

**arm64 caveat.** The obvious check is misleading: a host can have a working `/dev/kvm` and still be unable to nest. A Raspberry Pi 4 (Cortex-A72) is bare ARMv8.0 — nested virtualisation needs ARMv8.4-NV, and arm64 KVM exposes no `nested` module parameter at all, so there is nothing to switch on:

```
Features : fp asimd evtstrm crc32 cpuid
/sys/module/kvm/parameters/nested   # does not exist on arm64
```

**Verifying.** Inspection is not sufficient — a device can look right and still fail. The check that matters is whether the chown succeeds, which is what the setup script does and what to repeat from a privileged pod on the node:

```sh
for d in /dev/kvm /dev/net/tun /dev/vhost-net; do
  before=$(stat -c %u:%g $d)
  if chown 107:107 $d 2>/dev/null; then
    echo "$d OK (was $before)"; chown 0:0 $d
  else
    echo "$d FAIL (owner $before)"
  fi
done
```

### Faro Event Capture (Optional)

**Faro** is a Kubernetes resource monitoring library. kinc runs it as a **static
pod**, which is a bootstrap instrument: the kubelet starts it from a manifest on
disk, so it is watching within seconds of the API server answering - in CI, at
the moment the scheduler started - and its first list records everything
created before it as `ADDED`. That window is what it is for:

- Debugging initialization issues
- Performance analysis
- CI/CD validation
- Cluster behavior comparison

Being a static pod is what that costs. It authenticates with a kubeconfig staged
on the node's filesystem rather than a ServiceAccount, because no ServiceAccount
exists yet; it writes to a hostPath, because there is no storage class yet; and
it runs with `hostNetwork`, because there is no CNI yet. Those are the right
trade-offs for capturing a bootstrap and the wrong ones for anything else.

Faro is its own project, not a kinc component. kinc embeds this one manifest so
that its own bootstrap can be analysed — the captures in CI, and the release
run's event counts, come from it. Running Faro against a cluster for any other
purpose is a question for Faro, which is packaged as an operator and deploys
like any other workload; nothing here is the recommended way to do that.

**Enable Faro:**

```bash
# Single cluster with event capture
KINC_ENABLE_FARO=true CLUSTER_NAME=myapp ./tools/deploy.sh

# Multiple clusters with event capture
KINC_ENABLE_FARO=true CLUSTER_NAME=dev ./tools/deploy.sh
KINC_ENABLE_FARO=true CLUSTER_NAME=staging ./tools/deploy.sh
```

**Default Behavior:**
- **Disabled** in normal deployments (minimal overhead)
- **Enabled** explicitly in the CI jobs that test it, and in the release run

**Configuration:**

Faro configuration and deployment are embedded in the kinc image:

- **Config:** `build/kinc/etc/faro/config.yaml` - Defines what resources to monitor
- **Deployment:** `build/kinc/etc/kubernetes/manifests/faro-bootstrap.yaml` - Static pod manifest

When `KINC_ENABLE_FARO=true`, the preflight service copies the Faro manifest to `/etc/kubernetes/manifests/` during initialization, and Kubelet starts it as a static pod alongside the API server. Preflight runs when a cluster is created, so setting it for a cluster that is resumed changes nothing.

**Access Faro Events:**

Events are stored in JSON format in the cluster's data volume:

```bash
# Direct access from host (no podman exec needed)
CLUSTER_NAME=myapp
FARO_PATH="$HOME/.local/share/containers/storage/volumes/kinc-${CLUSTER_NAME}-var-data/_data/lib/kinc/faro-events/logs"

# View events
cat $FARO_PATH/*.json | jq .

# Event summary
cat $FARO_PATH/*.json | jq -r '.gvr' | sort | uniq -c | sort -rn
```

---

## Troubleshooting

### Check Initialization Status

```bash
# View multi-service status
podman exec kinc-default-control-plane systemctl status \
  kinc-preflight.service \
  kubeadm-init.service \
  kinc-postinit.service

# Check initialization marker
podman exec kinc-default-control-plane test -f /var/lib/kinc-initialized && echo "✅ Initialized" || echo "❌ Not initialized"
```

### View Logs

preflight, `kubeadm-init` and postinit write files under `/var/log/kinc/`, and
that is the place to look for them — `kubeadm-init` in particular writes only
there, so `journalctl -u kubeadm-init.service` shows two lines of systemd
bookkeeping and nothing else. On a worker, `kubeadm-init.log` holds the
`kubeadm join`, and there is no postinit log.

```bash
# What the three init scripts said, in order
podman exec kinc-default-control-plane sh -c 'cat /var/log/kinc/kinc-preflight.log'
podman exec kinc-default-control-plane sh -c 'cat /var/log/kinc/kubeadm-init.log'
podman exec kinc-default-control-plane sh -c 'cat /var/log/kinc/kinc-postinit.log'
```

preflight and postinit also go to the journal. The runtime, the kubelet and
kinc's every-boot units - node resources, kubelet settings, disk, tunnel - go
only there:

```bash
podman exec kinc-default-control-plane journalctl -u kinc-preflight.service
podman exec kinc-default-control-plane journalctl -u kinc-postinit.service
podman exec kinc-default-control-plane journalctl -u crio.service
podman exec kinc-default-control-plane journalctl -u kubelet.service
podman exec kinc-default-control-plane journalctl -u kinc-node-resources.service

# Every error or fatal line from the kubelet and the other Go components, in
# order. CRI-O and kinc's scripts log in other formats; read those above.
podman exec kinc-default-control-plane sh -c \
  'journalctl --no-pager --boot | grep -E " [EF][0-9]{4} "'
```

Pod logs are on the node's filesystem too, which is where to read them when the
API server is the thing that is broken:

```bash
podman exec kinc-default-control-plane sh -c 'ls /var/log/pods'
podman exec kinc-default-control-plane sh -c 'cat /var/log/pods/kube-system_etcd-*/etcd/*.log'
```

### How a run is verified

A run has three phases, and which one a check belongs to follows from what it
reads.

| Phase | What runs |
|---|---|
| Live | What needs a running cluster: initialization, the Antrea datapath, cross-node traffic, Faro, audit, node resources, restart. |
| Capture | `ci-collect-diagnostics.sh`, `ci-collect-faro.sh` and `ci-collect-audit.sh` write the record; `cleanup.sh` then tears the cluster down. |
| Analyse | `ci-analyse-capture.sh` runs everything that reads that record: whether every component settled, whether any denial persisted, whether anything logged a deprecation, and the run summary. |

Some live checks run after the capture on purpose: in the multi-node job, the
restart and re-provisioning checks follow it. The aarch64 and tunnel jobs have
no analysis phase.

The analysis phase reads a finished record by design. Whether something has
stopped is silence measured against the end of the log, and the end of a log
holds still only once the cluster has. The phase also reaches what the job's
console does not: a component's own log lives in the capture, so a deprecation
the kubelet printed on every node is found there.

Every check in the phase runs even when an earlier one fails, and the phase
fails at the end if any did.

```bash
./tools/ci-analyse-capture.sh default                      # the whole phase
KINC_LOG_CAPTURE=<dir> ./tools/ci-verify-deprecations.sh   # one check, any archived capture
```

### Reading a node you cannot reach

A kinc node is a container, so `podman exec` reaches it on the host that runs
it. Where that host is not yours to log into - a node inside a VM whose only
interface is the API server - the cluster itself is the way in. A pod with
`hostPID: true` shares the node container's PID namespace, and PID 1 there is
the node's systemd:

```bash
kubectl run nodeenv --image=busybox --restart=Never --rm -it \
  --overrides='{"spec":{"hostPID":true,"nodeName":"kinc-default-control-plane",
                "containers":[{"name":"n","image":"busybox","securityContext":{"privileged":true},
                "command":["sh","-c","xargs -0 -n1 < /proc/1/environ"],
                "stdin":true,"tty":true}]}}'
```

Which answers the question that matters when a node is configured by its
environment: whether the variable arrived. `KINC_NODE_MEMORY`,
`KINC_NODE_RESERVED_MEMORY` and the rest are set on the container by whatever
renders the quadlet, and a unit sees them only if it also declares
`PassEnvironment=` - so a value can be correct in the quadlet and absent from
the unit, and the node simply uses its default. Reading PID 1's environment
tells you which of the two halves to look at.

What the node then resolved is in
`/etc/kubernetes/kubelet.conf.d/20-kinc-node-resources.conf`, which is the file
the kubelet reads, and `kinc-node-resources.service` logs the arithmetic it did
to get there.

### Logs from a CI run

Every CI job uploads its diagnostics as an artifact, passing or failing, so a
red build does not need reproducing to be read. One shared step
(`.github/actions/capture`) does it for all of them, the same way; Faro's
events and the audit log come from the jobs that turn them on. From a run page, under **Artifacts**:

| Artifact | Contains |
|---|---|
| `kinc-diagnostics-<job>-<n>` | Per node: `kubelet.log`, `crio.log`, full boot `journal.txt`, `errors.log` (every klog-format error and fatal line), `kinc-scripts.log` (the `/var/log/kinc/*.log` files), `crun-wrapper.log`, `unit-status.txt`, failed units, `inspect.json`. Plus every pod's log, Antrea's `agentinfo`/`podinterface`/`ovsflows`, cluster state, and the host contract kinc was given. |
| `audit-log-<job>-<n>` | The API-server audit log, if the cluster was deployed with `KINC_AUDIT_RESOURCES`. |
| `faro-events-<job>-<n>` | Faro's captured events, if deployed with `KINC_ENABLE_FARO=true`. |
| `run-summary-<job>-<n>` | Every error class in the run: how far into its component's life it last appeared, how often, how long since, and whether it is startup noise, a one-off, stopped or still going. Plus `deprecations-<cluster>.txt`, every deprecation any component logged, and for each one whether it is a finding or a known entry on the allowlist. |

The summary is also printed into the job log and the job summary, so it needs
no download to read.

### Common Issues

**Port already in use:**
```bash
# Check what's using the port
podman ps --filter "name=kinc" --format "table {{.Names}}\t{{.Ports}}"

# Use a different cluster name or force a different port
FORCE_PORT=6450 CLUSTER_NAME=myapp ./tools/deploy.sh
```

**IP forwarding disabled:**
```bash
# Check status
cat /proc/sys/net/ipv4/ip_forward

# Enable, and see Prerequisites to keep it enabled
sudo sysctl -w net.ipv4.ip_forward=1
```

**Deployment blocked due to sysctl limits:**

The deploy script will exit if attempting multi-cluster deployment with insufficient limits:
```bash
❌ CRITICAL: Multi-cluster deployment requires proper inotify limits
   Found 1 existing cluster(s)
```
It counts running kinc node containers, so one two-node cluster reports 2.

**Fix:** raise them as in [Prerequisites](#prerequisites).

**Or bypass (not recommended).** This also skips the `openvswitch`/`geneve`
module check, and a cluster without those modules reports success with CoreDNS
stuck in ContainerCreating:
```bash
KINC_SKIP_SYSCTL_CHECKS=true CLUSTER_NAME=cluster02 ./tools/deploy.sh
```

---

## System Requirements

### Minimum
- **CPU:** 2 cores
- **RAM:** 4GB for a single-node cluster - an idle control plane holds about
  3GB - and about 1.5GB more per worker
- **Disk:** 5GB per cluster
- **Podman:** CI runs 5.7. kinc's nodes are Quadlet units, which need at least
  4.4, and use keys added after it, so an older 4.x may not render them
- **Kernel:** 5.10+ (user namespaces, cgroups v2), with the `openvswitch` and
  `geneve` modules
- Everything under [Prerequisites](#prerequisites)

### Recommended for Multiple Clusters
- **CPU:** 4+ cores
- **RAM:** about 4GB per single-node cluster
- **Inotify limits:** 524288 watches, 2048 instances
- **Kernel keyring limits:** 1000 maxkeys, 25000 maxbytes

---

## Components

- **Kubernetes:** v1.37.4
- **CRI-O:** v1.37.4
- **kubeadm:** v1.37.4
- **kubectl:** v1.37.4
- **CNI:** Antrea v2.7.0 (Open vSwitch datapath, geneve between nodes)
- **Storage:** local-path-provisioner
- **Base:** Fedora 45

---

## Development

### Build from Source

```bash
# Build image
./tools/build.sh

# Deploy for testing
USE_BAKED_IN_CONFIG=true ./tools/deploy.sh

# Check it the way CI does (see Validating a cluster)
./tools/ci-verify-init.sh default
```

### CI/CD

kinc uses GitHub Actions:
- **ci.yml:** builds, deploys and validates on every pull request and every push
  to main
- **release.yml:** on a `v*` tag, builds both architectures, deploys and soaks a
  test cluster on each, then publishes the multi-arch image and the GitHub
  release

---

## License

kinc's own work is dedicated to the public domain; see [UNLICENSE](UNLICENSE).
That cannot cover third-party work kinc includes or derives from, which stays
under its own licence — see [NOTICE](NOTICE) for what and from where.

THE SOFTWARE IS AI GENERATED AND PROVIDED “AS IS”, WITHOUT CLAIM OF COPYRIGHT OR WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

---

## Credits

- **Fedora:** The base image, and every package the node image installs —
  kubernetes, kubeadm, cri-tools and cri-o all come from Fedora's own builds
  rather than upstream binaries, which is what makes the image a normal
  `dnf install`. The control-plane components and Antrea run as their upstream
  container images
- **KIND (Kubernetes IN Docker):** `build/Containerfile` is derived from kind's
  node base image — the configuration that lets systemd run as PID 1 in a
  container came from there. Apache-2.0; see [NOTICE](NOTICE)
- **Antrea:** Cluster networking
- **kubeadm:** Cluster bootstrap
- **CRI-O:** Container runtime
- **Podman:** Rootless containers
- **systemd:** Service management
- **local-path-provisioner:** Dynamic PersistentVolumes; its manifests are vendored here. Apache-2.0

