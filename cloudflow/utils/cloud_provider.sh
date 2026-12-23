#!/usr/bin/env bash

detect_cloud_provider() {
    local vendor
    vendor=$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || true)

    case "${vendor}" in
        *Google*)     echo "gcp" ;;
        *Amazon*)     echo "aws" ;;
        *Microsoft*)  echo "azure" ;;
        *)            echo "unknown" ;;
    esac
}
