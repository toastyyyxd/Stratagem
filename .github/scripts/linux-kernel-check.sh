#!/usr/bin/env bash
# Boot a Debian 13 cloud VM on one kernel and run the io checks inside it.
#
# Usage: linux-kernel-check.sh <5.15|5.19|6.6|6.9|6.10|6.12>
#
# Expects zig-out/bin/io_check and zig-out/bin/io_check_epoll built with a glibc
# old enough for Debian 13. The base image, kernel packages and SHA-256 values
# match the local VM harness under ~/vms on the development host.
set -euo pipefail

version=${1:?usage: linux-kernel-check.sh VERSION}
case "$version" in
  5.15)
    release=5.15.0-3-cloud-amd64
    kernel_file=linux-image-5.15.0-3-cloud-amd64_5.15.15-2_amd64.deb
    kernel_sha=73de525e515913cdd03f435465c30f3f79a16c7924d7035b2d975520a0ef7826
    kernel_url=https://snapshot.debian.org/archive/debian/20220201T025006Z/pool/main/l/linux-signed-amd64/linux-image-5.15.0-3-cloud-amd64_5.15.15-2_amd64.deb
    ;;
  5.19)
    release=5.19.0-2-cloud-amd64
    kernel_file=linux-image-5.19.0-2-cloud-amd64_5.19.11-1_amd64.deb
    kernel_sha=06a562f348e4050988fc31d2a2982e5e3484fa0fc8cdae5a84dde48bdf63483b
    kernel_url=https://snapshot.debian.org/archive/debian/20220926T032335Z/pool/main/l/linux-signed-amd64/linux-image-5.19.0-2-cloud-amd64_5.19.11-1_amd64.deb
    ;;
  6.6)
    release=6.6.15-cloud-amd64
    kernel_file=linux-image-6.6.15-cloud-amd64_6.6.15-2_amd64.deb
    kernel_sha=0422fcd48fb87a0bb7865d9a95d7d088fd9291e94df3a4ddaf7bebd8579ddd3a
    kernel_url=https://snapshot.debian.org/archive/debian/20240214T085951Z/pool/main/l/linux-signed-amd64/linux-image-6.6.15-cloud-amd64_6.6.15-2_amd64.deb
    ;;
  6.9)
    release=6.9.10-cloud-amd64
    kernel_file=linux-image-6.9.10-cloud-amd64_6.9.10-1_amd64.deb
    kernel_sha=f08eb5c7809c15a310553e84d644f392ae1bcd1e1166774b4ac7bda3170405c3
    kernel_url=https://snapshot.debian.org/archive/debian/20240720T144054Z/pool/main/l/linux-signed-amd64/linux-image-6.9.10-cloud-amd64_6.9.10-1_amd64.deb
    ;;
  6.10)
    release=6.10.11-cloud-amd64
    kernel_file=linux-image-6.10.11-cloud-amd64_6.10.11-1_amd64.deb
    kernel_sha=dddd5117fb2182347dbf48f1d2cbbe5dc0b0dfe1c950800d88ba104a3f60d672
    kernel_url=https://snapshot.debian.org/archive/debian/20240923T084025Z/pool/main/l/linux-signed-amd64/linux-image-6.10.11-cloud-amd64_6.10.11-1_amd64.deb
    ;;
  6.12)
    # The base image already contains this kernel.
    release=6.12.121+deb13-cloud-amd64
    kernel_file=
    ;;
  *)
    echo "unsupported kernel version: $version" >&2
    exit 2
    ;;
esac

base_name=debian-13-genericcloud-amd64-20261209-2687.qcow2
base_sha=003af4aaabaa9d85652a235b56ee2a15c8cfc2eb8f2c933d4d4223358e7e0bf0
base_url=https://cloud.debian.org/images/cloud/trixie/20261209-2687/$base_name

cache_dir=${LINUX_VM_CACHE:-${RUNNER_TEMP:-/tmp}/linux-vm-cache}
io_check_dir=${IO_CHECK_DIR:-zig-out/bin}
qemu_bin=${QEMU:-qemu-system-x86_64}
qemu_img=${QEMU_IMG:-qemu-img}
xorrisofs=${XORRISOFS:-xorrisofs}
ssh_port=${VM_SSH_PORT:-2222}
memory=${VM_MEMORY:-1024}
cpus=${VM_CPUS:-2}

for cmd in "$qemu_bin" "$qemu_img" "$xorrisofs" ssh scp ssh-keygen curl sha256sum timeout; do
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "missing required command: $cmd" >&2
    exit 1
  }
done
for check in io_check io_check_epoll; do
  [[ -x $io_check_dir/$check ]] || {
    echo "missing $io_check_dir/$check; run: zig build build-io-checks -Dtarget=x86_64-linux-gnu.2.36" >&2
    exit 1
  }
done

mkdir -p "$cache_dir/kernels"
cache_dir=$(cd "$cache_dir" && pwd)
io_check_dir=$(cd "$io_check_dir" && pwd)

fetch() {
  local url=$1 dest=$2 sha=$3
  if [[ ! -f $dest ]]; then
    echo "download: $dest"
    mkdir -p "$(dirname "$dest")"
    curl -fL --retry 4 --retry-delay 2 --connect-timeout 20 -o "$dest.part" "$url"
    mv "$dest.part" "$dest"
  fi
  printf '%s  %s\n' "$sha" "$dest" | sha256sum -c - >/dev/null
}

base_image=$cache_dir/$base_name
fetch "$base_url" "$base_image" "$base_sha"

kernel_deb=
if [[ -n $kernel_file ]]; then
  kernel_deb=$cache_dir/kernels/$kernel_file
  fetch "$kernel_url" "$kernel_deb" "$kernel_sha"
fi

work=$(mktemp -d "${RUNNER_TEMP:-/tmp}/linux-kernel-$version.XXXXXX")
qemu_pid=
cleanup() {
  local rc=$?
  set +e
  if [[ -n $qemu_pid ]] && kill -0 "$qemu_pid" 2>/dev/null; then
    kill "$qemu_pid" 2>/dev/null
    wait "$qemu_pid" 2>/dev/null
  fi
  if ((rc != 0)) && [[ -f $work/console.log ]]; then
    echo "--- $version console tail ---" >&2
    tail -n 80 "$work/console.log" >&2
  fi
  rm -rf "$work"
  trap - EXIT
  exit "$rc"
}
trap cleanup EXIT

ssh_key=$work/id_vm
ssh-keygen -t ed25519 -N '' -C "linux-$version ci key" -f "$ssh_key" -q
public_key=$(cat "$ssh_key.pub")
hostname=linux-$(printf '%s' "$version" | tr . -)

cat >"$work/user-data" <<EOF
#cloud-config
hostname: $hostname
manage_etc_hosts: true
ssh_pwauth: false
disable_root: false
package_update: false
package_upgrade: false
users:
  - name: root
    lock_passwd: true
    ssh_authorized_keys:
      - $public_key
  - name: debian
    gecos: Debian
    groups: [sudo, adm]
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    lock_passwd: true
    ssh_authorized_keys:
      - $public_key
runcmd:
  - systemctl enable --now ssh || systemctl enable --now sshd
EOF
cat >"$work/meta-data" <<EOF
instance-id: ci-linux-$version-001
local-hostname: $hostname
EOF
cat >"$work/network-config" <<'EOF'
version: 2
ethernets:
  en:
    match:
      name: "en*"
    dhcp4: true
  eth:
    match:
      name: "eth*"
    dhcp4: true
EOF
"$xorrisofs" -output "$work/seed.iso" -volid CIDATA -joliet -rock \
  "$work/user-data" "$work/meta-data" "$work/network-config" >/dev/null

"$qemu_img" create -f qcow2 -F qcow2 -b "$base_image" "$work/disk.qcow2" >/dev/null
"$qemu_img" resize "$work/disk.qcow2" 16G >/dev/null

ssh_opts=(-p "$ssh_port" -i "$ssh_key" -o BatchMode=yes -o IdentitiesOnly=yes -o IdentityAgent=none
  -o PreferredAuthentications=publickey -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5)
scp_opts=(-P "$ssh_port" -i "$ssh_key" -o BatchMode=yes -o IdentitiesOnly=yes -o IdentityAgent=none
  -o PreferredAuthentications=publickey -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5)
ssh_target=root@127.0.0.1

start_vm() {
  local seed=$1
  rm -f "$work/monitor.sock"
  local args=(
    -name "$hostname" -machine 'q35,accel=kvm' -cpu host -smp "$cpus" -m "$memory"
    -drive "file=$work/disk.qcow2,if=virtio,format=qcow2"
    -nic "user,hostfwd=tcp:127.0.0.1:$ssh_port-:22,model=virtio-net-pci"
    -display none -serial "file:$work/console.log"
    -monitor "unix:$work/monitor.sock,server=on,wait=off"
    -daemonize -pidfile "$work/qemu.pid"
  )
  if [[ -n $seed ]]; then
    args+=(-drive "file=$seed,media=cdrom,readonly=on")
  fi
  "$qemu_bin" "${args[@]}"
  qemu_pid=$(cat "$work/qemu.pid")
}

wait_ssh() {
  for _ in $(seq 1 120); do
    if ssh "${ssh_opts[@]}" "$ssh_target" true 2>/dev/null; then
      return 0
    fi
    sleep 2
  done
  return 1
}

wait_stopped() {
  for _ in $(seq 1 80); do
    if ! kill -0 "$qemu_pid" 2>/dev/null; then
      qemu_pid=
      return 0
    fi
    sleep 0.5
  done
  return 1
}

stop_vm() {
  [[ -n $qemu_pid ]] || return 0
  ssh "${ssh_opts[@]}" "$ssh_target" poweroff >/dev/null 2>&1 || true
  if ! wait_stopped; then
    kill "$qemu_pid" 2>/dev/null || true
    wait "$qemu_pid" 2>/dev/null || true
    qemu_pid=
  fi
}

echo "[$version] booting provisioning VM"
start_vm "$work/seed.iso"
if ! wait_ssh; then
  echo "[$version] SSH did not come up during provisioning" >&2
  exit 1
fi

if [[ -n $kernel_file ]]; then
  echo "[$version] installing $kernel_file"
  scp "${scp_opts[@]}" "$kernel_deb" "$ssh_target:/tmp/kernel.deb" >/dev/null
  ssh "${ssh_opts[@]}" "$ssh_target" \
    'DEBIAN_FRONTEND=noninteractive dpkg -i /tmp/kernel.deb >/tmp/dpkg.log 2>&1 || { cat /tmp/dpkg.log; exit 1; }'
  # shellcheck disable=SC2029 # $release is intentionally expanded locally.
  ssh "${ssh_opts[@]}" "$ssh_target" "rm -f /tmp/kernel.deb /etc/default/grub.d/99-target.cfg
cat >/etc/default/grub.d/99-target.cfg <<'EOF'
GRUB_DEFAULT=\"Advanced options for Debian GNU/Linux>Debian GNU/Linux, with Linux $release\"
EOF
update-grub >/tmp/update-grub.log 2>&1
grep -E '^[[:space:]]*set default=' /boot/grub/grub.cfg"
fi

ssh "${ssh_opts[@]}" "$ssh_target" \
  'touch /etc/cloud/cloud-init.disabled
systemctl disable cloud-init-local.service cloud-init.service cloud-init-network.service cloud-config.service cloud-final.service >/dev/null 2>&1 || true
sync'
stop_vm

echo "[$version] booting sealed VM"
start_vm ''
if ! wait_ssh; then
  echo "[$version] SSH did not come up after sealing" >&2
  exit 1
fi

found=$(ssh "${ssh_opts[@]}" "$ssh_target" 'uname -r')
echo "[$version] uname -r = $found"
if [[ $found != "$release" ]]; then
  echo "[$version] wrong kernel: expected $release, got $found" >&2
  exit 1
fi

scp "${scp_opts[@]}" "$io_check_dir/io_check" "$io_check_dir/io_check_epoll" "$ssh_target:/tmp/" >/dev/null
for check in io_check io_check_epoll; do
  echo "=== linux $version: $check ==="
  # shellcheck disable=SC2029 # $check is intentionally expanded locally.
  ssh "${ssh_opts[@]}" "$ssh_target" "chmod +x /tmp/$check && /tmp/$check"
done

stop_vm
echo "[$version] io checks passed"
