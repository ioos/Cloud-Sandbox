#!/usr/bin/env bash

# Use the head node's environment, or detect its cloud provider from the VM vendor.
if [[ -z ${CLOUD_PROVIDER:-} ]]; then
    source "$(dirname "${BASH_SOURCE[0]}")/../utils/cloud_provider.sh" || return 1
    CLOUD_PROVIDER=$(detect_cloud_provider)
    export CLOUD_PROVIDER
fi

# Keep the model and compiler paths when the login environment includes AWS EFA.
without_efa_paths() {
    local entry result=""
    local -a entries
    IFS=: read -r -a entries <<< "$1"
    for entry in "${entries[@]}"; do
        if [[ $entry != /opt/amazon/efa/* ]]; then
            result="${result:+$result:}$entry"
        fi
    done
    printf '%s' "$result"
}

# Select libfabric before Intel MPI loads. Modules can reset these settings,
# so call this again after loading the model's modules.
configure_mpi_fabric() {
    case "$CLOUD_PROVIDER" in
        aws)
            export I_MPI_OFI_LIBRARY_INTERNAL=0
            export FI_PROVIDER=efa
            export I_MPI_OFI_PROVIDER=efa
            export I_MPI_FABRICS=${1:-ofi}

            # The simple launcher uses shm:ofi and its module's library paths.
            if [[ $I_MPI_FABRICS == ofi ]]; then
                if [[ "${LD_LIBRARY_PATH:-}:" != /opt/amazon/efa/lib64:* ]]; then
                    export LD_LIBRARY_PATH="/opt/amazon/efa/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
                fi
                export FI_PROVIDER_PATH=/opt/amazon/efa/lib64/libfabric
            fi
            ;;
        gcp)
            export I_MPI_OFI_LIBRARY_INTERNAL=1
            export I_MPI_FABRICS=shm:ofi
            export I_MPI_OFI_PROVIDER=tcp
            export FI_PROVIDER=tcp

            if [[ ${LD_LIBRARY_PATH:-} == */opt/amazon/efa/* ]]; then
                LD_LIBRARY_PATH=$(without_efa_paths "$LD_LIBRARY_PATH")
                export LD_LIBRARY_PATH
            fi
            if [[ ${FI_PROVIDER_PATH:-} == */opt/amazon/efa/* ]]; then
                FI_PROVIDER_PATH=$(without_efa_paths "$FI_PROVIDER_PATH")
                if [[ -z $FI_PROVIDER_PATH ]]; then
                    unset FI_PROVIDER_PATH
                else
                    export FI_PROVIDER_PATH
                fi
            fi

            # Match the private Hydra and libfabric TCP rules in terraform/gcp/workers.tf.
            export I_MPI_PORT_RANGE=20000:20999
            export FI_TCP_PORT_LOW_RANGE=21000
            export FI_TCP_PORT_HIGH_RANGE=21999
            ;;
    esac
}
