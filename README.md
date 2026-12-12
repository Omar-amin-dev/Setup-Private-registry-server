# Private Container Registry Setup on a Dedicated VM (containerd + nerdctl)

![Vagrant](https://img.shields.io/badge/Vagrant-1868F2?logo=vagrant&logoColor=white)
![VirtualBox](https://img.shields.io/badge/VirtualBox-21416B?logo=virtualbox&logoColor=white)
![containerd](https://img.shields.io/badge/containerd-575757?logo=containerd&logoColor=white)
![Registry](https://img.shields.io/badge/registry-2-2496ED?logo=docker&logoColor=white)

A private container registry built on its own Vagrant VM, using **containerd + nerdctl** instead of Docker. Image data lives on a dedicated 20 GB disk with nightly backups, and the whole setup is scripted so it can be re-run safely.

## Table of Contents
1. [Project Overview & Screenshots](#1-project-overview--screenshots)
2. [Tech Stack](#2-tech-stack)
3. [Project Workflow](#3-project-workflow)
4. [Deployment Steps](#4-deployment-steps)
5. [Troubleshooting](#5-troubleshooting)
6. [Authors](#6-authors)

---

## 1. Project Overview & Screenshots

### Why this project
Pulling every image from Docker Hub, or building images locally without storing them anywhere central, does not hold up for long:
- **Rate limits:** Docker Hub throttles pulls, which hurts when images are pulled repeatedly during testing.
- **Speed:** a registry on the same `/24` network is faster and more predictable than the public internet.
- **Privacy and control:** custom-built images do not need to be public.
- **Production realism:** real environments pull from a private registry (self-hosted, Harbor, ECR, GCR and so on). Building one by hand also means meeting the failures documented in [Troubleshooting](#5-troubleshooting).

### Objectives
- Run the registry as **independent infrastructure** with its own VM and lifecycle.
- Use **containerd** as the runtime, with **nerdctl** as the Docker-compatible CLI.
- Keep image data on a **dedicated disk** with **nightly backups**.
- Make every setup step **idempotent**, so re-running provisioning does no harm.

### Component map

| Component | Detail |
|-----------|--------|
| Registry VM | `192.168.56.11`, Ubuntu 22.04, standalone Vagrant VM |
| Registry container | `registry:2`, run with nerdctl, port `5000` (plain HTTP) |
| Data disk | Dedicated 20 GB VirtualBox disk mounted at `/opt/registry-data` |
| Backups | Nightly cron job, tarball in `/home/vagrant/registry-backups` |

### Design decisions
- **Standalone VM:** the registry has its own lifecycle, so it can be rebuilt, backed up or restored without touching anything else. This is also how many organizations run their registry.
- **containerd + nerdctl, not Docker:** the registry only has to serve the Docker Registry HTTP API v2, so any container engine can run it. nerdctl gives Docker-style commands (`run`, `ps`, `pull`, `push`) but talks to containerd directly, with no `dockerd` daemon.

### Screenshot

**Registry catalog:** the registry at `192.168.56.11:5000` answering a catalog request from another machine on the network and listing the pushed test image.

![Registry catalog](images/registry-catalog.jpg)

---

## 2. Tech Stack

| Category | Tools |
|----------|-------|
| Provisioning | Vagrant, VirtualBox (host-only network `192.168.56.0/24`), plugins `vagrant-hostmanager` and `vagrant-vbguest` |
| Operating system | Ubuntu 22.04 (`ubuntu/jammy64`) |
| Container runtime | containerd (Ubuntu package), CNI plugins v1.5.1, nerdctl 1.7.7 |
| Registry | Docker Distribution `registry:2` |
| Storage | Dedicated 20 GB virtual disk, GPT + ext4, found by size |
| Backups | cron + tar |

---

## 3. Project Workflow

```mermaid
flowchart LR
    C["Client machine<br/>192.168.56.0/24"] -->|"push / pull<br/>HTTP :5000"| REG

    subgraph REGVM["Registry VM - 192.168.56.11 (Vagrant + VirtualBox)"]
        REG["registry container<br/>registry:2<br/>containerd + nerdctl"] --> DISK[("Data disk 20 GB<br/>/opt/registry-data")]
        DISK -. "nightly 02:00" .-> BK["Backups<br/>/home/vagrant/registry-backups"]
    end
```

**Build flow:** Vagrant creates the VM with a second disk. The provisioning script finds the data disk by size, partitions and formats it only if needed, installs containerd, the CNI plugins and nerdctl, starts the registry container and schedules the backup.

**Image flow:** a client pushes an image to port 5000 on the registry VM. The registry stores it on the data disk, and any client on the network can pull it back.

---

## 4. Deployment Steps

### Prerequisites
- Windows host with VirtualBox and Vagrant (the Vagrantfile installs the two plugins automatically)

### Step 1: Vagrantfile
Keep this in its own project folder.
```ruby
required_plugins = %w(vagrant-hostmanager vagrant-vbguest)
plugins_to_install = required_plugins.select { |plugin| !Vagrant.has_plugin?(plugin) }
if !plugins_to_install.empty?
  puts "Installing plugins: #{plugins_to_install.join(', ')}"
  if system "vagrant plugin install #{plugins_to_install.join(' ')}"
    exec "vagrant #{ARGV.join(' ')}"
  else
    abort "Installation of one or more plugins has failed. Aborting."
  end
end

Vagrant.configure("2") do |config|
  config.hostmanager.enabled = true
  config.hostmanager.manage_host = true

  config.vm.define "registry" do |registry|
    registry.vm.box = "ubuntu/jammy64"
    registry.vm.hostname = "registry"
    registry.vm.network "private_network", ip: "192.168.56.11"

    registry.vm.provider "virtualbox" do |vb|
      vb.name = "registry"
      vb.memory = 2048
      vb.cpus = 2
      unless File.exist?("./registry-data.vdi")
        vb.customize ["createhd", "--filename", "./registry-data.vdi", "--size", 20480]
      end
      vb.customize ["storageattach", :id, "--storagectl", "SCSI", "--port", 2,
                    "--device", 0, "--type", "hdd", "--medium", "./registry-data.vdi"]
    end

    registry.vbguest.auto_update = false
    registry.vm.provision "shell", path: "provision-registry.sh"
  end
end
```

| Element | Why it is there |
|---------|-----------------|
| `required_plugins` block | Installs the two plugins if missing and re-runs the same `vagrant` command, so nobody has to remember `vagrant plugin install` |
| `hostmanager` | Writes `/etc/hosts` entries on the guest and the Windows host, so `registry` resolves by name |
| `private_network 192.168.56.11` | Puts the VM on the host-only lab network, so other machines on `192.168.56.0/24` can reach it without routing |
| Second disk `registry-data.vdi` | A dedicated 20 GB disk on SCSI port 2, separate from the OS disk, so it can be backed up and survives an OS-disk rebuild |
| `unless File.exist?` | Creates the `.vdi` only once, so re-running `vagrant up` does not try to recreate it (see problem 4 in Troubleshooting for what this does not cover) |
| `vbguest.auto_update = false` | Stops Guest Additions from updating on every boot and causing version mismatches |

### Step 2: Provisioning script `provision-registry.sh`
This is the final version, with every safeguard added after the failures in [Troubleshooting](#5-troubleshooting). It is safe to run more than once.

<details>
<summary>Show the full script</summary>

```bash
#!/bin/bash
set -e

echo "=== Identifying registry data disk ==="
# Device letters (sdb/sdc) can shift depending on boot-time SCSI enumeration
# order. Instead of hardcoding a letter, find the disk that is >= 15GB.
# This excludes both the ~40GB OS disk (already partitioned as sda)
# and the ~10MB cloud-init config drive.
DATA_DISK=""
for dev in /dev/sd[b-z]; do
  [ -b "$dev" ] || continue
  SIZE_BYTES=$(blockdev --getsize64 "$dev" 2>/dev/null || echo 0)
  SIZE_GB=$(( SIZE_BYTES / 1024 / 1024 / 1024 ))
  if [ "$SIZE_GB" -ge 15 ]; then
    DATA_DISK="$dev"
    break
  fi
done

if [ -z "$DATA_DISK" ]; then
  echo "ERROR: Could not identify a ~20GB data disk among /dev/sd[b-z]. Aborting."
  lsblk
  exit 1
fi
echo "Data disk identified as: $DATA_DISK"
DATA_PART="${DATA_DISK}1"

echo "=== Formatting and mounting registry data disk ==="
if [ ! -b "$DATA_PART" ]; then
  parted "$DATA_DISK" --script mklabel gpt mkpart primary ext4 0% 100%
  partprobe "$DATA_DISK"
  udevadm settle
  sleep 2
  if [ ! -b "$DATA_PART" ]; then
    echo "ERROR: $DATA_PART still not present after partprobe/udevadm settle. Aborting."
    exit 1
  fi
fi

# Check the filesystem TYPE (not just "does blkid return anything") to avoid
# false positives from partial signatures left by an interrupted earlier run.
FSTYPE=$(blkid -o value -s TYPE "$DATA_PART" 2>/dev/null || true)
if [ "$FSTYPE" != "ext4" ]; then
  mkfs.ext4 -F "$DATA_PART"
fi

mkdir -p /opt/registry-data
grep -q "/opt/registry-data" /etc/fstab || echo "$DATA_PART /opt/registry-data ext4 defaults 0 2" >> /etc/fstab
mount -a

echo "=== Installing containerd ==="
apt update
apt install -y containerd
systemctl enable --now containerd

echo "=== Installing CNI plugins (needed for nerdctl port mapping) ==="
CNI_VERSION="v1.5.1"
mkdir -p /opt/cni/bin
curl -sL https://github.com/containernetworking/plugins/releases/download/${CNI_VERSION}/cni-plugins-linux-amd64-${CNI_VERSION}.tgz | tar -C /opt/cni/bin -xz

echo "=== Installing nerdctl ==="
NERDCTL_VERSION="1.7.7"
curl -sL https://github.com/containerd/nerdctl/releases/download/v${NERDCTL_VERSION}/nerdctl-${NERDCTL_VERSION}-linux-amd64.tar.gz | tar -C /usr/local/bin -xz nerdctl

echo "=== Starting registry container ==="
if nerdctl ps -a --format '{{.Names}}' | grep -q '^registry$'; then
  echo "Registry container already exists, skipping creation."
else
  nerdctl run -d --name registry --restart=always \
    -p 5000:5000 \
    -v /opt/registry-data:/var/lib/registry \
    registry:2
fi

echo "=== Setting up backup cron ==="
mkdir -p /home/vagrant/registry-backups
cat <<'CRONEOF' > /etc/cron.d/registry-backup
0 2 * * * root tar czf /home/vagrant/registry-backups/registry-$(date +\%F).tar.gz -C /opt/registry-data .
CRONEOF

echo "=== Verifying registry ==="
sleep 3
curl -s http://localhost:5000/v2/_catalog && echo " -> Registry is up"
```
</details>

| Stage | Why |
|-------|-----|
| Disk identification by size | Device letters (`sdb`, `sdc`) are not stable between boots, so the script picks the disk that is 15 GB or more instead of a fixed name (problem 5) |
| `parted` + `partprobe` + `udevadm settle` | Makes the kernel create the `/dev/sdX1` node before `mkfs` runs (problem 1) |
| `blkid` TYPE check before `mkfs` | Formats only when the partition is not already ext4, so a re-run is safe (problem 2) |
| `fstab` entry + `mount -a` | Keeps the mount across reboots and mounts it immediately |
| containerd + CNI + nerdctl | containerd is the runtime. The CNI plugins are required for nerdctl's `-p 5000:5000` port mapping. nerdctl is the Docker-compatible CLI |
| Container-existence check | Avoids a "name already in use" failure on re-provision (problem 3) |
| Backup cron | Nightly tarball of the whole data directory |

### Step 3: Bring it up and verify
```bash
vagrant up
vagrant ssh

curl http://192.168.56.11:5000/v2/_catalog
sudo nerdctl ps
df -h /opt/registry-data
```

### Step 4: Push a test image
```bash
sudo nerdctl pull hello-world
sudo nerdctl tag hello-world 192.168.56.11:5000/hello-world
sudo nerdctl --insecure-registry push 192.168.56.11:5000/hello-world

curl http://192.168.56.11:5000/v2/_catalog
# {"repositories":["hello-world"]}
curl http://192.168.56.11:5000/v2/hello-world/tags/list
```
> `--insecure-registry` is a **global** nerdctl flag, so it goes **before** the subcommand (`push` or `pull`), not after it.

### Step 5: Use the registry from another machine
The registry serves plain HTTP, so every client must be told to allow that, otherwise it defaults to HTTPS and fails with a TLS error.

- **nerdctl:** add the global flag `--insecure-registry` before the subcommand (see Step 4).
- **Docker client:** add the registry to `/etc/docker/daemon.json` and restart Docker:
```bash
sudo tee /etc/docker/daemon.json <<'JSON'
{
  "insecure-registries": ["192.168.56.11:5000"]
}
JSON
sudo systemctl restart docker
docker pull 192.168.56.11:5000/hello-world
```

### Everyday commands
```bash
curl http://192.168.56.11:5000/v2/_catalog                  # list repositories
curl http://192.168.56.11:5000/v2/<repo>/tags/list          # list tags
sudo nerdctl ps                                             # container status
sudo nerdctl logs registry                                  # registry logs
df -h /opt/registry-data                                    # data disk usage
```

### Operational notes
- **If the registry VM is halted:** nothing can be pushed or pulled, but the data is safe on the separate disk and in the nightly backups.
- **After a full VM reboot:** test that the registry container comes back up by itself. `--restart=always` is a container-level policy, and unlike Docker's `dockerd` it is not guaranteed to re-attach across a full VM power cycle without an active restart mechanism.
- **Backups:** daily at 02:00 through `/etc/cron.d/registry-backup`, written to `/home/vagrant/registry-backups/registry-<date>.tar.gz` on the registry VM itself.

### Known limitations (by design, for this lab stage)
- **No TLS:** plain HTTP, so clients must be configured to allow it.
- **No authentication:** anyone on `192.168.56.0/24` can push or pull.
- **Single instance:** no replication or HA.
- **Local backups only:** the backups sit on the same VM, so losing the VM loses them. There is no retention cleanup yet either.

### Next steps
- **TLS:** use a self-signed certificate or mkcert and distribute the CA to the clients.
- **Authentication:** htpasswd basic auth on the registry.
- **Off-box backups:** copy the nightly archives to the Windows host or another VM.
- **Harbor:** a drop-in upgrade if RBAC, vulnerability scanning or replication become requirements.

---

## 5. Troubleshooting

| # | Symptom | Root cause | Fix |
|---|---------|-----------|-----|
| 1 | `mkfs.ext4`: *The file /dev/sdb1 does not exist* | Race condition: `parted` creates the partition table, but the kernel does not always create the device node before the next command runs | Added `partprobe`, `udevadm settle` and a short `sleep` between `parted` and `mkfs`, plus an explicit `-b` check that fails loudly |
| 2 | `mount`: *wrong fs type, bad option, bad superblock* on a later re-provision | An earlier interrupted run created the partition but never finished `mkfs`. The `blkid` check only tested whether anything was returned, which matched a leftover signature and skipped formatting | Check the type with `blkid -o value -s TYPE`, compare it to `ext4`, and run `mkfs.ext4 -F` if it differs |
| 3 | `nerdctl run`: *name "registry" is already used* | A previous provisioning run had already created the container | Added a container-existence check (`nerdctl ps -a \| grep`) before `nerdctl run` |
| 4 | `VBoxManage createhd`: `VERR_ALREADY_EXISTS`, even after deleting `registry-data.vdi` | VirtualBox keeps its own media registry, separate from the filesystem. Deleting the file does not deregister it | Find the UUID with `VBoxManage list hdds`, detach with `storageattach ... --medium none`, then `closemedium disk <UUID>` before recreating |
| 5 | VM boot timeout after a disk detach and reattach. `df` showed `/opt/registry-data` at only 5.4 MB | SCSI enumeration order shifted. The 20 GB data disk moved from `/dev/sdb` to `/dev/sdc`, and the 10 MB cloud-init config drive took `/dev/sdb`. The script and the old `fstab` entry kept using the wrong, tiny disk | Short term: destroyed and recreated the VM. Long term: select the disk by size (15 GB or more) instead of a fixed letter |
| 6 | `sudo cat > file`: *Permission denied* | The `>` redirect is set up by the unprivileged shell before `sudo` runs, so only `cat` is elevated, not the write | Use `sudo tee file > /dev/null <<EOF ... EOF`, since `tee` performs the write with elevated privileges |
| 7 | `nerdctl push`: *unknown flag: --insecure-registry* | In nerdctl, `--insecure-registry` is a global flag and must come before the subcommand | Use `nerdctl --insecure-registry push <image>`, not `nerdctl push <image> --insecure-registry` |
| 8 | `nerdctl push` appears to hang with no final confirmation line | Cosmetic terminal-buffering problem: the push had actually completed in the background | Verified from a second SSH session with `curl` against the `tags/list` endpoint, which confirmed the push succeeded |
| 9 | `nerdctl restart registry` hangs, the container sticks in `Created`, and containerd logs show shim and task cleanup errors | The containerd task and shim state became inconsistent, most likely from the disk detach and reattach churn at the same time | Force-removed and recreated the container (`nerdctl rm -f registry`, then `nerdctl run ...`). This is safe because all data lives on the persistent volume |

### The pattern behind these failures
Several of them come from assuming that a name or a letter is stable when it is not: device letters, and media registered in a tool's internal state instead of on the filesystem. The fix is the same each time: identify things by a distinguishing property (size, existence check, filesystem type), not by a fixed position or name.

---

## 6. Authors

| Name | Role | Contribution |
|------|------|--------------|
| **Omar Mohamed Amin Youssef** | DevOps and Application Support Engineer | Designed and built the registry VM and storage, wrote the provisioning and backup scripts, and wrote the documentation |

Contact: omarmohamedamin0793@gmail.com

**Acknowledgments:** Docker Distribution (`registry:2`), containerd, nerdctl and the CNI plugins project.
