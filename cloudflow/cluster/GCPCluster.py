"""On-demand Compute Engine workers for a Cloudflow head node."""

import getpass
import logging
import re
import subprocess
import time
import uuid
from concurrent.futures import ThreadPoolExecutor

from google.api_core.exceptions import GoogleAPICallError, NotFound
from google.cloud import compute_v1 as compute

from cloudflow.cluster.Cluster import Cluster

log = logging.getLogger('workflow')

# Disable agent authentication so a workstation key cannot mask a missing MPI key.
MPI_SSH = [
    'ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=5',
    '-o', 'IdentitiesOnly=yes', '-o', 'IdentityAgent=none', '-i', '~/.ssh/id_rsa',
]


def _capacity_error(error):
    # Insert failures can carry REST error dictionaries. Zonal operations
    # return Compute Engine error objects with the same reason in "code".
    for detail in error.errors:
        if isinstance(detail, dict):
            reason = detail.get('reason', '')
        else:
            reason = detail.code
        if reason.startswith('ZONE_RESOURCE_POOL_EXHAUSTED'):
            return True
    message = str(error)
    return 'ZONE_RESOURCE_POOL_EXHAUSTED' in message or 'does not have enough resources' in message


class GCPCluster(Cluster):
    """Launch private workers from a prepared head-node image."""

    def __init__(self, configfile):
        super().__init__()
        self.configfile = str(configfile)
        self.state = 'none'
        self.instances = []
        self.username = getpass.getuser()
        self.start_time = None
        self.parseConfig(self.readConfig(configfile))

    def parseConfig(self, cfDict):
        self.platform = cfDict['platform']
        self.project_id = cfDict['project_id']
        self.region = cfDict['region']
        self.zone = cfDict['zone']
        self.subnet_id = cfDict['subnet_id']
        self.worker_tag = cfDict['worker_tag']
        self.image_id = cfDict['image_id']
        self.nodeType = cfDict['nodeType']
        self.nodeCount = cfDict['nodeCount']
        self.PPN = cfDict['PPN']
        self.tags = cfDict.get('tags', [])
        self.minutes_max = cfDict.get('minutes_max', 60)
        self.vm_retry_delay = cfDict.get('vm_retry_delay', 30)
        self.vm_max_retries = cfDict.get('vm_max_retries', 3)

        if self.platform != 'GCP' or not self.zone.startswith(self.region + '-'):
            raise ValueError('Expected a GCP configuration with a zone in the selected region')
        for field in ('nodeCount', 'PPN', 'minutes_max', 'vm_retry_delay', 'vm_max_retries'):
            value = getattr(self, field)
            minimum = 0 if field in ('vm_retry_delay', 'vm_max_retries') else 1
            if type(value) is not int or value < minimum:
                raise ValueError(f'{field} must be an integer of at least {minimum}')
        if self.minutes_max > 120 * 24 * 60:
            raise ValueError('Compute Engine limits worker runtime to 120 days')

        self.NPROCS = self.nodeCount * self.PPN

    def getState(self):
        return self.state

    def setState(self, state):
        self.state = state
        return state

    def getCoresPN(self):
        return self.PPN

    def getHosts(self):
        return [node['host'] for node in self.instances if node.get('host')]

    def getHostsCSV(self):
        return ','.join(self.getHosts())

    def dict(self):
        # Dask process handles belong to the head process.
        return {key: value for key, value in vars(self).items()
                if key not in ('daskscheduler', 'daskworker', 'worker_procs')}

    def _worker_spec(self, name):
        # Convert the same Key/Value tags used by AWS configs to GCE labels.
        labels = {}
        for tag in self.tags:
            key = re.sub('[^a-z0-9_-]', '-', tag['Key'].lower())[:63]
            labels[key] = re.sub('[^a-z0-9_-]', '-', tag['Value'].lower())[:63]
        labels['cloudflow_run'] = self.run_id

        # H4D requires Hyperdisk Balanced and a gVNIC for standard networking.
        is_h4d = self.nodeType.startswith('h4d-')
        disk_type = 'hyperdisk-balanced' if is_h4d else 'pd-balanced'
        boot_disk = compute.AttachedDisk(
            boot=True,
            auto_delete=True,
            initialize_params=compute.AttachedDiskInitializeParams(
                source_image=self.image_id,
                disk_type=f'zones/{self.zone}/diskTypes/{disk_type}',
            ),
        )
        # An interface without an access config receives only an internal IP.
        interface = compute.NetworkInterface(subnetwork=self.subnet_id)
        if is_h4d:
            interface.nic_type = 'GVNIC'
        scheduling = compute.Scheduling(
            provisioning_model='STANDARD',
            max_run_duration=compute.Duration(seconds=self.minutes_max * 60),
            instance_termination_action='DELETE',
        )
        if is_h4d:
            # H4D cannot live-migrate during host maintenance.
            scheduling.on_host_maintenance = 'TERMINATE'
        return compute.Instance(
            name=name,
            machine_type=f'zones/{self.zone}/machineTypes/{self.nodeType}',
            disks=[boot_disk],
            network_interfaces=[interface],
            tags=compute.Tags(items=[self.worker_tag]),
            labels=labels,
            metadata=compute.Metadata(items=[compute.Items(key='enable-oslogin', value='TRUE')]),
            scheduling=scheduling,
        )

    def _create_worker(self, client, node):
        name = node['name']
        spec = self._worker_spec(name)
        for attempt in range(self.vm_max_retries + 1):
            try:
                operation = client.insert(project=self.project_id, zone=self.zone, instance_resource=spec)
                operation.result(timeout=300)
                break
            except GoogleAPICallError as error:
                if attempt == self.vm_max_retries or not _capacity_error(error):
                    raise
                log.warning('Insufficient capacity for %s, retrying in %s seconds', name, self.vm_retry_delay)
                time.sleep(self.vm_retry_delay)

        deadline = time.monotonic() + 300
        while True:
            vm = client.get(project=self.project_id, zone=self.zone, instance=name)
            if vm.status == 'RUNNING':
                break
            if vm.status not in ('PROVISIONING', 'STAGING') or time.monotonic() >= deadline:
                raise RuntimeError(f'{name} is {vm.status} after creation')
            time.sleep(5)
        interface = vm.network_interfaces[0]
        if not interface.network_i_p or interface.access_configs or interface.ipv6_access_configs:
            raise RuntimeError(f'Expected a private-only network interface on {name}')

        node.update(instance_id=str(vm.id), host=interface.network_i_p, state='running')
        log.info('Worker %s is running at %s', name, node['host'])

    def create_instances(self):
        """Track each name before submitting requests so partial launches can be cleaned up."""
        if self.instances:
            raise RuntimeError('Terminate the existing workers before starting another cluster')

        image_path = f'projects/{self.project_id}/global/images/'
        if not self.image_id.startswith(image_path) or not self.image_id.endswith('-node'):
            raise ValueError('Set image_id to the worker image reference printed by create_image.sh')

        client = compute.InstancesClient()
        self.start_time = time.time()
        self.run_id = uuid.uuid4().hex[:12]
        cluster_name = next((tag['Value'] for tag in self.tags if tag['Key'] == 'Name'), 'cluster')
        slug = re.sub('[^a-z0-9-]', '-', cluster_name.lower()).strip('-') or 'cluster'
        for index in range(1, self.nodeCount + 1):
            suffix = f'-{self.run_id}-{index}'
            prefix = f'{self.worker_tag}-{slug}'[:63 - len(suffix)]
            self.instances.append({
                'name': prefix + suffix,
                'instance_type': self.nodeType,
                'state': 'starting',
                'tags': self.tags,
                'user': self.username,
                'start_time': self.start_time,
            })

        # Keep SDK clients and operation objects out of the serialized cluster.
        with ThreadPoolExecutor(max_workers=min(self.nodeCount, 16)) as pool:
            futures = [pool.submit(self._create_worker, client, node) for node in self.instances]
            for future in futures:
                future.result()
        return self.instances

    def _wait_for_ssh(self, host):
        command = MPI_SSH + [host, 'true']
        reason = 'SSH timed out'
        deadline = time.monotonic() + 300
        while time.monotonic() < deadline:
            try:
                result = subprocess.run(command, capture_output=True, text=True, timeout=10)
                if result.returncode == 0:
                    return
                reason = result.stderr.strip()
            except subprocess.TimeoutExpired:
                reason = 'SSH timed out'
            time.sleep(5)
        raise RuntimeError(f'Cannot SSH to {host} with ~/.ssh/id_rsa. Check worker OS Login access. {reason}')

    def start(self):
        if self.instances:
            raise RuntimeError('Cluster already has workers')
        self.setState('starting')
        try:
            self.create_instances()
            with ThreadPoolExecutor(max_workers=min(self.nodeCount, 16)) as pool:
                list(pool.map(self._wait_for_ssh, self.getHosts()))
            self.setState('running')
        except BaseException:
            log.exception('Cluster startup failed, cleaning up workers')
            try:
                self.terminate()
            except Exception:
                log.exception('Check remaining workers in %s', self.zone)
            self.setState('error')
            raise

    def terminate(self):
        """Delete this run's workers, keeping any failed deletions for a retry."""
        self.terminateDaskWorker()
        self.terminateDaskScheduler()
        responses = []
        if self.instances:
            client = compute.InstancesClient()
            for node in self.instances.copy():
                name = node['name']
                try:
                    vm = client.get(project=self.project_id, zone=self.zone, instance=name)
                    if vm.labels.get('cloudflow_run') != self.run_id:
                        raise RuntimeError(f'{name} belongs to a different run')
                    operation = client.delete(project=self.project_id, zone=self.zone, instance=name)
                    operation.result(timeout=300)
                except NotFound:
                    # The runtime limit may already have deleted the worker.
                    pass
                except Exception:
                    log.exception('Could not delete %s', name)
                    continue
                self.instances.remove(node)
                responses.append({'name': name, 'state': 'terminated'})

            if self.instances:
                self.setState('error')
                remaining = [node['name'] for node in self.instances]
                raise RuntimeError(f'Check remaining GCP workers in {self.zone}: {remaining}')

            minutes = (time.time() - self.start_time) / 60
            log.info('GCP run %s: %.1f minutes, %d x %s', self.run_id, minutes, self.nodeCount, self.nodeType)

        self.setState('terminated')
        return responses
