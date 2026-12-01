#!/usr/bin/env bash
# Minimal GCP head node setup. Never call the AWS sandbox installation here.
set -Eeuo pipefail
umask 022

exec > >(tee -a /var/log/cloud-sandbox-bootstrap.log) 2>&1
trap 'echo "Bootstrap failed at line ${LINENO}; completion marker was not updated." >&2' ERR

# The GCE guest environment runs startup scripts as root on each boot. Serialize
# invocations and skip successfully completed versions of this script.
exec 9>/run/cloud-sandbox-bootstrap.lock
flock 9

state_dir=/var/lib/cloud-sandbox
marker="${state_dir}/bootstrap.sha256"
script_hash=$(sha256sum "$0" | cut -d ' ' -f 1)
install -d -m 0755 "$state_dir"

if [[ -f "$marker" ]] && [[ $(cat "$marker") == "$script_hash" ]]; then
  echo "$(date -Is) Head node bootstrap already complete."
  exit 0
fi

echo "$(date -Is) Installing basic tools; sandbox and Spack installation are manual."
dnf -y --setopt=install_weak_deps=False install git python3 python3-pip wget ca-certificates

# Root-owned; each OS Login user can create an owned subdirectory using sudo.
# This is on the disposable boot disk, NOT shared or separately retained storage.
install -d -m 0755 /save

printf '%s\n' "$script_hash" > "${marker}.tmp"
mv "${marker}.tmp" "$marker"
echo "$(date -Is) Head node bootstrap complete. Repository checkout is manual."
