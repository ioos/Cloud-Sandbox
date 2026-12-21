#!/usr/bin/env bash
# Capture a worker boot image from the head. Usage: create_image.sh [name] [project_tag]
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
image_script="$script_dir/create_image.py"

if (( $# > 2 )); then
  echo "Usage: $0 [name] [project_tag]" >&2
  exit 1
fi

# Manual runs may not have sourced the setup environment yet.
if [[ -z ${CLOUD_PROVIDER:-} ]]; then
  source "$script_dir/environment-vars.sh"
fi

timestamp=$(date -u +%Y%m%d_%H-%M)
project_tag=${2:-IOOS-Cloud-Sandbox}

gcp_metadata() {
  curl --fail --silent --show-error --noproxy '*' --max-time 10 \
    -H 'Metadata-Flavor: Google' "http://metadata.google.internal/computeMetadata/v1/$1"
}

services=(prefect-server)
case "$CLOUD_PROVIDER" in
  aws)
    name=${1:-IOOS-Cloud-Sandbox-$timestamp}
    token=$(curl -fsS -X PUT http://169.254.169.254/latest/api/token \
      -H "X-aws-ec2-metadata-token-ttl-seconds: 21600")
    AWS_DEFAULT_REGION=$(curl -fsS -H "X-aws-ec2-metadata-token: $token" \
      http://169.254.169.254/latest/meta-data/placement/region)
    export AWS_DEFAULT_REGION
    instance_id=$(curl -fsS -H "X-aws-ec2-metadata-token: $token" \
      http://169.254.169.254/latest/meta-data/instance-id)

    echo "Creating AMI $name-Node from $instance_id in $AWS_DEFAULT_REGION"
    if ! python3 -c 'import boto3' 2>/dev/null; then
      python3 -m pip install boto3
    fi
    image_args=("$instance_id" "$name-Node" "$project_tag")
    ;;
  gcp)
    name=${1:-ioos-cloud-sandbox-$timestamp}
    project=$(gcp_metadata project/project-id)
    zone=$(gcp_metadata instance/zone)
    # The metadata service returns projects/NUMBER/zones/ZONE.
    zone=${zone##*/}
    instance=$(gcp_metadata instance/name)

    if ! python3 -c 'from google.cloud import compute_v1' 2>/dev/null; then
      python3 -m pip install google-cloud-compute
    fi
    image_args=("$instance" "$name" "$project_tag" --project "$project" --zone "$zone")
    services+=(nfs-server)
    ;;
  *)
    echo "Unsupported CLOUD_PROVIDER: $CLOUD_PROVIDER" >&2
    exit 1
    ;;
esac

restore_head_services() {
  sudo systemctl enable "${services[@]}"
}

# Restore boot settings on the head even if image creation fails or is interrupted.
trap restore_head_services EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Disable startup in the worker image while keeping the head services running.
sudo systemctl disable "${services[@]}"
sync
result=$(python3 "$image_script" "${image_args[@]}")

restore_head_services
trap - EXIT HUP INT TERM

image_id=$(awk '/^image_id:/ {print $2}' <<< "$result")
if [[ -z $image_id || ( $CLOUD_PROVIDER == "aws" && $image_id != ami-* ) ]]; then
  echo "Invalid image ID returned for $CLOUD_PROVIDER" >&2
  exit 1
fi
echo "Image ID: $image_id"
printf '%s\n' "$image_id" > "$HOME/image-id-$timestamp"
