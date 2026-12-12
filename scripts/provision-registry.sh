#!/bin/bash
set -e

echo "=== Formatting and mounting registry data disk ==="

# Create the partition only if it doesn't exist yet
if [ ! -b /dev/sdb1 ]; then
  parted /dev/sdb --script mklabel gpt mkpart primary ext4 0% 100%
  partprobe /dev/sdb
  udevadm settle
  sleep 2

  if [ ! -b /dev/sdb1 ]; then
    echo "ERROR: /dev/sdb1 still not present after partprobe/udevadm settle. Aborting."
    exit 1
  fi
fi

# Format only if the partition isn't already a valid ext4 filesystem
# (specific TYPE check avoids false positives from leftover/partial signatures)
FSTYPE=$(blkid -o value -s TYPE /dev/sdb1 2>/dev/null || true)
if [ "$FSTYPE" != "ext4" ]; then
  mkfs.ext4 -F /dev/sdb1
fi
mkdir -p /opt/registry-data
grep -q "/opt/registry-data" /etc/fstab || echo "/dev/sdb1 /opt/registry-data ext4 defaults 0 2" >> /etc/fstab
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
nerdctl run -d --name registry --restart=always \
  -p 5000:5000 \
  -v /opt/registry-data:/var/lib/registry \
  registry:2

echo "=== Setting up backup cron ==="
mkdir -p /home/vagrant/registry-backups
cat <<'EOF' > /etc/cron.d/registry-backup
0 2 * * * root tar czf /home/vagrant/registry-backups/registry-$(date +\%F).tar.gz -C /opt/registry-data .
EOF

echo "=== Verifying registry ==="
sleep 3
curl -s http://localhost:5000/v2/_catalog && echo " -> Registry is up"