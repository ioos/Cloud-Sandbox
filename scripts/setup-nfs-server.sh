#!/usr/bin/env bash
# Run on the Rocky Linux GCP head after Terraform attaches nfs-data.
set -euo pipefail

disk_device=/dev/disk/by-id/google-nfs-data
filesystem_label=ioos-nfs
export_root=/srv/nfs-data
client_mount=/mnt/nfs/fs1
staging_directory=/mnt/nfs-stage
shared_directories=(save com ptmp)

fail() {
  echo "NFS setup: $*" >&2
  exit 1
}

validate_client_subnet() {
  # ipaddress checks both the IPv4 prefix length and the network boundary.
  python3 - "$1" <<'PYTHON'
import ipaddress
import sys

try:
    network = ipaddress.IPv4Network(sys.argv[1])
except ValueError as error:
    sys.exit(f"Invalid client subnet: {error}")

if not network.is_private or network.is_loopback or network.is_link_local or network.is_reserved:
    sys.exit("Expected the private cluster subnet in CIDR notation.")

print(network)
PYTHON
}

require_empty_directory() {
  local directory=$1
  local first_entry

  if [[ ! -d "$directory" ]]; then
    fail "$directory exists but is not a directory"
  fi

  # Include hidden files. Looking for one entry avoids scanning a large tree.
  first_entry=$(find "$directory" -mindepth 1 -maxdepth 1 -print -quit)
  if [[ -n "$first_entry" ]]; then
    fail "$directory contains data. Follow the migration steps in GCP_DEPLOYMENT.md first."
  fi
}

check_disk_and_mount_target() {
  local device_type device_tree disk_number resolved_target
  local mounts mounted_number mounted_path

  if [[ ! -b "$disk_device" ]]; then
    fail "Terraform disk $disk_device is missing"
  fi

  device_type=$(lsblk --nodeps --noheadings --output TYPE "$disk_device")
  if [[ "$device_type" != disk ]]; then
    fail "expected a whole disk at $disk_device, found $device_type"
  fi

  # Without --nodeps, lsblk prints an extra line for each partition or dependent device.
  device_tree=$(lsblk --raw --noheadings --output TYPE "$disk_device")
  if [[ "$device_tree" != disk ]]; then
    fail "$disk_device has partitions or dependent devices"
  fi

  resolved_target=$(realpath -m "$mount_target")
  if [[ "$resolved_target" != "$mount_target" ]]; then
    fail "$mount_target resolves to $resolved_target; expected a direct mount path"
  fi

  # The Google device link and the mounted device may have different names.
  # Their kernel major:minor numbers identify the same device across both listings.
  disk_number=$(lsblk --nodeps --raw --noheadings --output MAJ:MIN "$disk_device")
  if ! mounts=$(findmnt --raw --noheadings --output MAJ:MIN,TARGET); then
    fail "could not read the mount table while checking $disk_device"
  fi
  while read -r mounted_number mounted_path; do
    if [[ "$mounted_path" == "$mount_target" && "$mounted_number" != "$disk_number" ]]; then
      fail "$mount_target already holds another device ($mounted_number)"
    fi
    if [[ "$mounted_number" == "$disk_number" && "$mounted_path" != "$mount_target" ]]; then
      fail "$disk_device is already mounted at $mounted_path"
    fi
  done <<< "$mounts"

  if [[ -e "$mount_target" ]] && ! mountpoint -q "$mount_target"; then
    require_empty_directory "$mount_target"
  fi
}

check_shared_paths() {
  local name path link_target
  for name in "${shared_directories[@]}"; do
    path="/$name"
    if [[ -L "$path" ]]; then
      link_target=$(realpath -m "$path")
      if [[ "$link_target" != "$client_mount/$name" ]]; then
        fail "$path points to $link_target; expected $client_mount/$name"
      fi
    elif [[ -e "$path" ]]; then
      if mountpoint -q "$path"; then
        fail "$path is already a mount point"
      fi
      require_empty_directory "$path"
    fi
  done
}

prepare_and_mount_disk() {
  local signatures label

  dnf -y install xfsprogs nfs-utils

  # With no erase options, wipefs only lists signatures, including partition tables.
  # xargs trims and joins the signature names for the case comparison.
  signatures=$(wipefs --noheadings --output TYPE "$disk_device" | xargs)
  case "$signatures" in
    "")
      echo "Creating XFS on $disk_device with label $filesystem_label"
      mkfs.xfs -L "$filesystem_label" "$disk_device"
      ;;
    xfs)
      if ! label=$(blkid -s LABEL -o value "$disk_device"); then
        fail "could not read the XFS label on $disk_device"
      fi
      if [[ "$label" != "$filesystem_label" ]]; then
        fail "$disk_device has XFS label '$label'; expected '$filesystem_label'"
      fi
      echo "Reusing XFS filesystem $filesystem_label on $disk_device"
      ;;
    *)
      fail "unexpected disk signatures on $disk_device: $signatures"
      ;;
  esac

  mkdir -p "$mount_target"
  if mountpoint -q "$mount_target"; then
    echo "$disk_device is already mounted at $mount_target"
  else
    echo "Mounting $disk_device at $mount_target"
    mount -t xfs "$disk_device" "$mount_target"
  fi
}

check_client_mount() {
  local resolved_path mounted_filesystems path filesystem source

  resolved_path=$(realpath -m "$client_mount")
  if [[ "$resolved_path" != "$client_mount" ]]; then
    fail "$client_mount resolves to $resolved_path"
  fi

  # systemd's autofs trigger and the active NFS mount can appear at the same path.
  mounted_filesystems=$(findmnt --raw --noheadings --output TARGET,FSTYPE,SOURCE)
  while read -r path filesystem source; do
    if [[ "$path" != "$client_mount" ]]; then
      continue
    fi
    if [[ "$filesystem" == autofs && "$source" == systemd-1 ]]; then
      continue
    fi
    if [[ "$filesystem" != nfs4 || "$source" != "$nfs_source" ]]; then
      fail "$client_mount already holds $source ($filesystem). See the manual cutover in GCP_DEPLOYMENT.md."
    fi
  done <<< "$mounted_filesystems"

  if [[ -e "$client_mount" ]] && ! mountpoint -q "$client_mount"; then
    require_empty_directory "$client_mount"
  fi
}

ensure_fstab_entry() {
  local path=$1 desired_entry=$2 existing_entries
  echo "Checking /etc/fstab for $path"
  # The second fstab column is the mount path. Collect all matching lines so
  # duplicate or conflicting entries are visible instead of appending another.
  existing_entries=$(awk -v path="$path" '$2 == path { print }' /etc/fstab)
  if [[ -z "$existing_entries" ]]; then
    printf '\n%s\n' "$desired_entry" >> /etc/fstab
  elif [[ "$existing_entries" != "$desired_entry" ]]; then
    fail "review conflicting $path entries in /etc/fstab: $existing_entries"
  fi
}

link_shared_directories() {
  local name directory public_path
  for name in "${shared_directories[@]}"; do
    directory="$export_root/$name"
    public_path="/$name"
    if [[ -L "$directory" ]]; then
      fail "unexpected symlink on the NFS disk: $directory"
    fi
    if [[ ! -d "$directory" ]]; then
      if [[ "$name" == save ]]; then
        install -d -m 0755 "$directory"
      else
        # Sticky bit: users can create files, but cannot remove other users' files.
        install -d -m 1777 "$directory"
      fi
    fi

    if [[ ! -L "$public_path" ]]; then
      if [[ -d "$public_path" ]]; then
        rmdir "$public_path"
      fi
      ln -s "$client_mount/$name" "$public_path"
    fi
  done
}

configure_nfs_export() {
  echo "Configuring NFSv4 export of $export_root to $client_subnet"
  install -d /etc/nfs.conf.d /etc/exports.d /etc/systemd/system/nfs-server.service.d
  cat > /etc/nfs.conf.d/cloud-sandbox.conf <<'CONF'
[nfsd]
vers3=n
vers4=y
udp=n
tcp=y
CONF

  # The head may boot without this disk, but NFS must wait for the mount.
  cat > /etc/systemd/system/nfs-server.service.d/cloud-sandbox.conf <<CONF
[Unit]
RequiresMountsFor=$export_root
CONF

  # fsid=0 makes this the NFSv4 root (head:/). mountpoint prevents exporting
  # the underlying boot-disk directory. root_squash maps client root to an unprivileged user.
  cat > /etc/exports.d/cloud-sandbox.exports <<CONF
$export_root $client_subnet(rw,sync,root_squash,no_subtree_check,fsid=0,mountpoint)
CONF
}

configure_firewall() {
  local interface zone rule

  if ! systemctl is-active --quiet firewalld; then
    echo "firewalld is inactive; skipping host firewall configuration"
    return
  fi

  # In an ip route listing the interface name follows the word "dev".
  interface=$(ip -4 route show default | awk '
    NR == 1 {
      for (i = 1; i < NF; i++) {
        if ($i == "dev") print $(i + 1)
      }
    }')
  if ! zone=$(firewall-cmd --get-zone-of-interface="$interface"); then
    zone=$(firewall-cmd --get-default-zone)
  fi

  echo "Allowing NFS from $client_subnet in firewalld zone $zone"
  rule="rule family=ipv4 source address=$client_subnet port port=2049 protocol=tcp accept"
  # Save the rule for reboot and activate it now without reloading other rules.
  firewall-cmd --permanent --zone="$zone" --add-rich-rule="$rule"
  firewall-cmd --zone="$zone" --add-rich-rule="$rule"
}

main() {
  local usage="usage: $0 CLIENT_SUBNET_CIDR [--stage]"
  if (( EUID != 0 )); then
    fail "run as root"
  fi
  if (( $# < 1 || $# > 2 )); then
    fail "$usage"
  fi

  client_subnet=$(validate_client_subnet "$1")
  mount_target=$export_root
  if (( $# == 2 )); then
    if [[ "$2" != --stage ]]; then
      fail "$usage"
    fi
    mount_target=$staging_directory
  fi

  # Keep descriptor 9 open until exit so concurrent runs cannot both initialize the disk.
  exec 9>/run/cloud-sandbox-nfs.lock
  if ! flock -n 9; then
    fail "another setup is running"
  fi

  echo "Checking $disk_device for use at $mount_target"
  check_disk_and_mount_target
  if [[ "$mount_target" == "$export_root" ]]; then
    # Use the head's internal NIC address so a cloned worker reaches this same export.
    local head_ip
    head_ip=$(curl --fail --silent --show-error --noproxy '*' --max-time 5 \
      -H 'Metadata-Flavor: Google' \
      http://metadata.google.internal/computeMetadata/v1/instance/network-interfaces/0/ip)
    python3 -c 'import ipaddress, sys
if ipaddress.IPv4Address(sys.argv[1]) not in ipaddress.IPv4Network(sys.argv[2]):
    sys.exit("The head private IP must be within the exported client subnet.")' "$head_ip" "$client_subnet"
    nfs_source="$head_ip:/"
    check_client_mount
    check_shared_paths
  fi
  prepare_and_mount_disk

  if [[ "$mount_target" == "$staging_directory" ]]; then
    echo "Staged at $mount_target for migration. Unmount it before final setup."
    return
  fi

  local uuid
  uuid=$(blkid -s UUID -o value "$disk_device")
  mkdir -p "$client_mount"
  ensure_fstab_entry "$client_mount" "$nfs_source $client_mount nfs4 vers=4.2,proto=tcp,_netdev,nofail,x-systemd.automount 0 0"
  ensure_fstab_entry "$export_root" "UUID=$uuid $export_root xfs defaults,nofail 0 0"
  link_shared_directories
  configure_nfs_export
  configure_firewall

  echo "Starting NFS and refreshing exports"
  systemctl daemon-reload
  systemctl enable --now nfs-server
  exportfs -ra
  exportfs -v

  # Start the generated automount now on a fresh installation. An existing NFS
  # mount can stay active until the next boot activates the fstab configuration.
  if ! mountpoint -q "$client_mount"; then
    systemctl start mnt-nfs-fs1.automount
  fi
  stat "$client_mount/save" > /dev/null
  local active_source
  # Exclude the systemd autofs trigger when checking the active export.
  if ! active_source=$(findmnt -rn -t nfs,nfs4 -o SOURCE -T "$client_mount/save"); then
    fail "could not find an active NFS mount at $client_mount/save"
  fi
  if [[ "$active_source" != "$nfs_source" ]]; then
    fail "expected $nfs_source at $client_mount, found $active_source"
  fi
}

main "$@"
