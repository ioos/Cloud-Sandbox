"""Live two-worker smoke test. Run on the head with python3 -m cloudflow.cluster.test_gcp CONFIG."""

import argparse
import logging
import os
import subprocess

from cloudflow.cluster.ClusterFactory import ClusterFactory


def check_workers(cluster):
    from cloudflow.cluster.GCPCluster import MPI_SSH

    first, second = cluster.getHosts()
    print(f'Worker addresses: {cluster.getHostsCSV()}', flush=True)

    # Accessing /save triggers the NFS automount inherited from the head.
    os.stat('/save/')
    # systemd can list its autofs trigger alongside the active NFS export.
    find_nfs = 'findmnt -rn -t nfs,nfs4 -o SOURCE -T /save/'
    try:
        mount = subprocess.check_output(find_nfs.split(), text=True).strip()
    except subprocess.CalledProcessError as error:
        raise RuntimeError('Could not find an active NFS mount at /save on the head') from error

    for host, peer in [(first, second), (second, first)]:
        # Match numeric identities as well as the export used by the head.
        command = f'set -e; id -u; id -g; stat /save/ >/dev/null; {find_nfs}'
        try:
            output = subprocess.check_output(MPI_SSH + [host, command], timeout=45, text=True)
        except subprocess.CalledProcessError as error:
            raise RuntimeError(f'Could not verify the user and NFS mount at /save on {host}') from error
        if output.strip().splitlines() != [str(os.getuid()), str(os.getgid()), mount]:
            raise RuntimeError(f'Unexpected UID, GID or NFS mount on {host}: {output}')
        print(f'{host} uses the head user and {mount}', flush=True)

        # The second ssh runs on the worker using its copy of the MPI key.
        subprocess.run(MPI_SSH + [host] + MPI_SSH + [peer, 'true'], timeout=20, check=True)
        print(f'SSH from {host} to {peer} succeeded', flush=True)


def main():
    parser = argparse.ArgumentParser(description='Launch and delete two billable GCP test workers')
    parser.add_argument('config')
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO)
    cluster = ClusterFactory().cluster(args.config)
    if cluster.platform != 'GCP' or cluster.nodeCount != 2:
        parser.error('Use a GCP config with nodeCount set to 2')

    try:
        cluster.start()
        check_workers(cluster)
    finally:
        print('Cleanup:', cluster.terminate())


if __name__ == '__main__':
    main()
