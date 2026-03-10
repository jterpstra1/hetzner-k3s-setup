# RWX storage on K3s at Hetzner with NFS

Hetzner Cloud volumes via the CSI driver are for `ReadWriteOnce` style block storage, so the usual pattern for `ReadWriteMany` on K3s is to keep Hetzner volumes for RWO workloads and add a separate NFS-backed RWX storage class for shared workloads. The Kubernetes SIG `nfs-subdir-external-provisioner` dynamically provisions PVC-backed directories from an existing NFS server. citeturn0search2turn0search3

## Recommended design

- Keep the Hetzner CSI storage class for databases and other single-writer stateful workloads.
- Deploy one small dedicated NFS VM in Hetzner Cloud.
- Attach one or more Hetzner Cloud volumes to that VM.
- Export the mounted filesystem via NFSv4.
- Install `nfs-subdir-external-provisioner` in K3s and point it at the NFS export.
- Use a dedicated `rwx-nfs` storage class for shared application data. The Helm chart for `nfs-subdir-external-provisioner` is maintained in the upstream repository. citeturn0search2turn0search5

---

## Suggested sizing

For a typical small K3s cluster on Hetzner:

- VM type: `cx22` or `cpx11`
- Image: `ubuntu-24.04`
- Location: same location as your cluster nodes
- Volume: start with `100Gi` and grow later if needed
- Filesystem: `xfs` or `ext4`
- Export path: `/srv/nfs/k8s`
- NFS version: v4

Use private networking if your K3s nodes already sit on a Hetzner private network, and restrict NFS access to the cluster node subnet only.

---

## Provisioning script with Hetzner Cloud API

The scripts integrate with an existing hetzner-k3s cluster by discovering its firewall and private network instead of creating new ones.

### Discovery: `scripts/discover-cluster-resources.sh`

Run this first to inspect what hetzner-k3s has already provisioned:

```bash
export HCLOUD_TOKEN="your-token"
export CLUSTER_NAME="vdgt-k3s"          # must match your cluster-new.yaml
./scripts/discover-cluster-resources.sh
```

The script looks up the cluster's firewall, private network, subnet, SSH keys, and existing node IPs. Output is printed as sourceable `KEY=VALUE` lines (diagnostic messages go to stderr).

### Create: `scripts/create-nfs-server.sh`

This script:

- discovers the existing cluster firewall and network via `discover-cluster-resources.sh`
- adds NFS ingress rules (tcp/2049, tcp+udp/111) to the cluster firewall if not already present
- creates a server attached to the cluster's private network and firewall
- creates and attaches a volume

### File: `scripts/create-nfs-server.sh`

---

## Ansible playbook for the NFS server

This playbook:

- installs NFS packages
- formats and mounts the attached volume
- creates the export path
- configures `/etc/exports`
- enables the NFS services
- optionally installs a small node exporter

### Inventory example

```ini
[nfs]
YOUR_SERVER_IP ansible_user=root
```

### File: `playbooks/nfs-server.yml`

### Collections and install commands

```bash
ansible-galaxy collection install ansible.posix
```

The Hetzner Ansible collection also exists if you later want to create the VM directly with Ansible instead of raw API calls. The current Ansible docs list the `hetzner.hcloud.server` module for creating and managing cloud servers and the broader `hetzner.hcloud` collection for Hetzner resources. citeturn0search1turn0search7

---

## Kubernetes NFS provisioner install

After the NFS server is ready, install the upstream Helm chart.

### File: `k8s/nfs-provisioner-values.yaml`


### Helm install

The upstream project states that it dynamically provisions subdirectories from an already configured NFS server, and the Helm chart README documents the chart-based install path. citeturn0search2turn0search5

---

## Example RWX PVC

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: shared-data
spec:
  accessModes:
    - ReadWriteMany
  storageClassName: rwx-nfs
  resources:
    requests:
      storage: 20Gi
```

---

## Operational notes

- Use Hetzner private networking for NFS traffic whenever possible.
- Restrict firewall rules to the K3s node subnet instead of opening NFS publicly.
- Keep NFS only for shared application data, not for latency-sensitive databases.
- Back up the attached Hetzner volume with snapshots or external backups.
- Consider a second NFS server and rsync/restic if you want a simple warm standby approach.

## Optional next improvements

- Replace raw curl provisioning with Terraform or the `hetzner.hcloud` Ansible collection.
- Add Prometheus node exporter and filesystem alerting.
- Add restic backups to object storage.
- Add a private DNS record for the NFS VM.
- Pin the Helm chart version explicitly before production rollout.
