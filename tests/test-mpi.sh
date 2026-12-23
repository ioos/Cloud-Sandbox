#!/usr/bin/env bash

  set -e
  export CLOUD_PROVIDER=gcp
  source cloudflow/workflows/mpi_fabric.sh
  configure_mpi_fabric
  module use -a /save/environments/modulefiles
  module load intel/mpi/2021.13
  configure_mpi_fabric
  export I_MPI_DEBUG=1
  command -v mpirun
  command -v IMB-MPI1
  python3 - <<'PY'
import os
import shutil
import subprocess
from cloudflow.cluster.ClusterFactory import ClusterFactory
from cloudflow.cluster.test_gcp import check_workers

cluster = ClusterFactory().cluster(os.path.expanduser('~/test.gcp'))
if cluster.platform != 'GCP' or cluster.nodeCount != 2 or cluster.PPN != 1:
    raise SystemExit('Use two GCP workers with PPN set to 1')
try:
    cluster.start()
    check_workers(cluster)
    subprocess.run(['mpirun', '-launcher', 'ssh', '-hosts', cluster.getHostsCSV(),
                    '-np', '2', '-ppn', '1', shutil.which('IMB-MPI1'),
                    '-msglog', '3:10', 'PingPong'],
                   check=True, timeout=120)
finally:
    print('Cleanup:', cluster.terminate())
PY
