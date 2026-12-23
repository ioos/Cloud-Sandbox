# Deploying a Google Cloud Head Node - DRAFT/In-Progress

This guide provisions a small Rocky Linux 10 Compute Engine VM for manually
adapting the Cloud Sandbox installation scripts. The existing
[AWS deployment](DEPLOYMENT.md) and its Terraform state are separate.

The VM installs Git, Python 3, pip, wget, and CA certificates. It does **not** run
`setup-instance.sh`, install Spack or AWS drivers, start Prefect, build images, or
provision worker nodes. Once the head is configured, use `GCPCluster` through
`ClusterFactory` to launch temporary workers from the prepared image.

## Architecture and AWS differences

| AWS deployment | Initial GCP deployment | Important difference |
| --- | --- | --- |
| EC2 head node, latest RHEL 10 AMI | Compute Engine `e2-micro`, `rocky-linux-10` image family | Rocky has no RHEL license fee; CPU and memory characteristics differ. |
| Regional VPC and zonal subnet, optionally reused | New global custom VPC and regional subnet | GCP VPCs have no VPC-wide CIDR; this first version creates its own network. |
| Internet gateway and subnet route-table association | Default internet gateway route and external IPv4 on the VM | The route alone does not provide internet connectivity to a private-only VM. |
| Separate ENI and optional Elastic IP | VM NIC with ephemeral external IPv4 | The address is released on stop and can change on restart. |
| Security groups | Targeted VPC firewall rules | IAP reaches SSH on the head. The cluster subnet reaches NFS on the head, SSH on workers and MPI on both. |
| EC2 key pair | OS Login plus IAP SSH tunnel | Google identity and IAM authorize access; AWS key variables are not used. |
| Instance role/profile with broad managed policies | Dedicated head account for image creation and worker management | The head can snapshot its boot disk and manage worker VMs. Workers have no attached service account. |
| Encrypted 28 GiB gp3 boot volume | Google-encrypted 30 GB standard persistent boot disk | Disk performance and pricing differ; the disk is deleted with the VM. |
| Single-zone, unencrypted EFS and mount target | Separate 100 GiB balanced persistent disk exported by the head | Storage survives head replacement. Client access requires a running NFS server. |
| EFA and cluster placement group | Intel MPI over private TCP | Standard VM networking with shared memory inside each VM. No placement policy required. |
| User data installs the stack and creates an AMI | Minimal startup script with a success marker | Guest bootstrap runs on boot. The separate setup script creates the worker image. |
| Local deployment-info file and SCP provisioner | Terraform outputs and guest logs | No local-exec, automatic SSH, or known-host changes during Terraform operations. |
| S3 backend and optional remote-state bootstrap | Independent local state in `terraform/gcp/` | No AWS state migration, S3 access, or GCS backend creation is needed. |

The AWS root grants permissions for S3, FSx, and DynamoDB but does not create those
application resources. This GCP deployment does not substitute Cloud Storage,
Filestore, or a database for them. Existing Cloudflow workflows still call AWS
APIs; a GCP head node does not make those workflows portable automatically.

## Prerequisites on your workstation

Use an existing Google Cloud project linked to your trial or paid billing
account. Record its **Project ID**, not its display name or project number.
The example project in this repository is `gcp-ioos-sandbox`; change it for your
own deployment.

Install Terraform **1.5.7** to follow the existing repository convention. This
configuration accepts Terraform `>= 1.5.7, < 2.0.0` and uses `hashicorp/google`
`~> 7.0`. The dependency lock file records the tested provider version. Terraform
downloads the provider; it is not a separate GCP CLI component.

On macOS with Homebrew, install the Google Cloud CLI if needed:

```bash
brew install --cask gcloud-cli
gcloud version
terraform version
```

### Select your account and project

```bash
gcloud init
gcloud config set project gcp-ioos-sandbox
gcloud config set compute/region us-east1
gcloud config set compute/zone us-east1-b
gcloud auth list
gcloud config list
```

CLI authentication and Terraform authentication are separate. Configure local
Application Default Credentials (ADC), signing in with the intended account:

```bash
gcloud auth application-default login
gcloud auth application-default set-quota-project gcp-ioos-sandbox
```

The provider discovers ADC automatically. Keep the credential file in the local
gcloud configuration directory; do not copy it into Terraform, a VM, or Git.
No service-account key download or API key is needed. An existing
`GOOGLE_APPLICATION_CREDENTIALS` environment variable takes precedence over the
normal local ADC file; check it if Terraform uses an unexpected identity.

Confirm project access and billing with read-only commands:

```bash
gcloud projects describe gcp-ioos-sandbox
gcloud billing projects describe gcp-ioos-sandbox
gcloud services list --enabled --project=gcp-ioos-sandbox
```

The project must already have Service Usage API access and billing enabled.
Terraform manages enablement of Compute Engine, IAM, IAP, and OS Login APIs.
It leaves those APIs enabled on destroy, including APIs that were enabled before
this deployment. API enablement happens only during an approved apply.

### Deployer and login permissions

The identity running Terraform needs permissions to enable services, manage
Compute Engine instances/disks, networks/subnets/firewalls, create/delete service
accounts, and attach the VM service account (`iam.serviceAccounts.actAs`).
An administrator can assemble scoped custom roles or appropriate predefined
roles: Service Usage Admin, Compute Instance Admin (v1), Compute Network Admin,
Compute Security Admin, Service Account Admin, and Service Account User. Scope
`actAs` to the deployment's service account where practical; because Terraform
creates that account, a restricted first deployment may need an administrator's
separate approval/staging to grant that permission before VM creation. Do not
give these deployer roles to the VM itself.

The Terraform identity also needs permission to manage project custom roles
and update the IAM policies on the project, head instance, boot disk, and subnet.

Authentication alone does not grant SSH access. An administrator must ensure
your user has the following access before the first login:

| Access | Role and scope |
| --- | --- |
| Linux login and sudo for manual installation | `roles/compute.osAdminLogin` on this VM |
| IAP tunnel | `roles/iap.tunnelResourceAccessor` on this VM's IAP TCP resource, preferably conditioned on `destination.port == 22` |
| Use the VM's attached identity | `roles/iam.serviceAccountUser` on this VM's service account |
| CLI discovery | Project-level `compute.projects.get`, plus `compute.instances.get` and `compute.instances.list`; a custom read role can keep this narrow |

An administrator can grant these through IAM and the instance's IAP permissions.
For example, after resources exist, using your actual user email:

```bash
gcloud compute instances add-iam-policy-binding rocky10-sandbox-head \
  --project=gcp-ioos-sandbox --zone=us-east1-b \
  --member='user:YOUR_EMAIL' --role=roles/compute.osAdminLogin

gcloud iam service-accounts add-iam-policy-binding \
  rocky10-sandbox-vm@gcp-ioos-sandbox.iam.gserviceaccount.com \
  --project=gcp-ioos-sandbox \
  --member='user:YOUR_EMAIL' --role=roles/iam.serviceAccountUser
```

Those example commands **change IAM** and must be run deliberately by an
authorized administrator. Terraform does not manage human IAM grants. Additional
organization-level OS Login External User access may be required for an identity
outside the project's organization. Corporate policy or inherited firewall
policies can also restrict access; this module does not override them.

## Configure the deployment

From the repository root:

```bash
cp terraform/gcp/example.tfvars terraform/gcp/my.tfvars
```

Edit `terraform/gcp/my.tfvars`. This filename is ignored by Git.

| Variable | Default / example | Meaning |
| --- | --- | --- |
| `project_id` | Required; example `gcp-ioos-sandbox` | Existing billed GCP project |
| `preferred_region` | `us-east1` | South Carolina; eligible for the e2-micro Free Tier |
| `availability_zone` | `us-east1-b` | Must belong to the selected region |
| `instance_type` | `e2-micro` | Small shared-core setup VM; 1 GB RAM is not suitable for large dependency builds |
| `nameprefix` | `ioos_cloud_sandbox`; example `rocky10-sandbox` | Unique prefix, normalized to lowercase and hyphens, 3-24 normalized characters |
| `name_tag` / `project_tag` | `IOOS-Cloud-Sandbox` | Normalized GCP label values; `project_tag` is not the project ID |
| `subnet_cidr` | `10.0.0.0/24` | IPv4 subnet range; no VPC-wide CIDR or subnet quartiles |
| `boot_disk_size_gb` | `30` | Standard persistent boot disk; minimum 20 GB |
| `nfs_disk_size_gb` | `100` | Zonal balanced persistent data disk in GiB |
| `boot_image` | `projects/rocky-linux-cloud/global/images/family/rocky-linux-10` | Standard Rocky Linux 10 x86 image family, or a pinned image path |

The CLI's default project does not override `project_id` in this file. Keep them
consistent to avoid inspecting one project while planning resources in another.

Do not use AWS `terraform/mysettings.tfvars` or `terraform/gcp-my.tfvars` for this
root. The latter is a pre-existing AWS-shaped draft and is intentionally left
unchanged. AWS region/subnet IDs, key pairs, security groups, `use_efa`, and
`managed_policies` are not GCP inputs. `sandbox_version` is also unnecessary for
Terraform here because checkout is manual; select `gcp-extension` when cloning.

## Initialize, validate, and review a plan

Run all GCP Terraform commands with the explicit directory below. Do not run them
against the parent `terraform/` directory, which is the AWS root.

```bash
cd terraform/gcp
terraform init
terraform fmt -check
terraform validate
terraform plan -var-file=my.tfvars -out=head-node.tfplan

```
Other useful commands:
```
terraform show head-node.tfplan
```

Plan and validation do not provision resources. The initial plan should contain
four API enablement resources, one VPC, one subnet, one service account, five
firewall rules, one VM, one data disk, one attachment, five custom roles, and
six IAM grants (**26 resources**). Upgrading a deployment that already has
worker SSH and permissions should add only `head_mpi` and `worker_mpi`.
Investigate any VM or disk changes before applying.
Terraform can manage an already-enabled API without creating a second API.

Local state is stored in `terraform/gcp/terraform.tfstate`, independently of AWS.
Keep this state and its backups secure and backed up outside Git. Do not have
multiple operators use separate local states to manage this deployment. Do not
run an AWS backend initialization or migrate state into this directory. A future
GCS backend is a separate, explicitly reviewed change.

### Apply only after explicit approval

The following command provisions billable resources. Run it only after reviewing
and approving the saved plan:

```bash
terraform apply head-node.tfplan
terraform output
terraform output -raw login_command
```

Grant the human login permissions above if they are not already effective. An
apply completing means the VM exists; it does not mean guest bootstrap finished.
Wait a few minutes, then use the output login command.

## Log in and inspect initialization

With the example settings:

```bash
gcloud compute ssh rocky10-sandbox-head \
  --project=gcp-ioos-sandbox --zone=us-east1-b --tunnel-through-iap
```

Always specify `--tunnel-through-iap`, since this VM has an external IPv4 but
rejects direct public SSH. Your Linux username comes from OS Login, not
`ec2-user`. gcloud manages your OS Login SSH key locally; Terraform stores no
private key.

On the VM:

```bash
cat /etc/os-release
sudo -v
sudo tail -n 100 /var/log/cloud-sandbox-bootstrap.log
sudo journalctl -u google-startup-scripts.service --no-pager -n 100
sudo cat /var/lib/cloud-sandbox/bootstrap.sha256
git --version
python3 --version
python3 -m pip --version
getenforce
```

The hash file is the bootstrap success marker. On subsequent boots, an unchanged
script skips package installation. Failure leaves the current script incomplete
so it can be retried. After fixing an error, rerun with:

```bash
sudo google_metadata_script_runner startup
```

Startup-script edits are stored as instance metadata and do not force VM
replacement. They run on the next boot or explicit startup-script invocation;
Terraform does not automatically execute an updated script on a running guest.
Bootstrap never overwrites a repository checkout or runs sandbox setup.

### Create your development checkout

Use your OS Login user's home directory so you own the checkout:

```bash
git clone --branch gcp-extension https://github.com/ioos/Cloud-Sandbox.git
cd Cloud-Sandbox
git status
```

That branch must exist on the remote. Local, uncommitted workstation changes do
not appear on the VM. If you work from a fork, use its URL instead. Deliberately
publish the branch or transfer local changes only when you are ready; deployment
does not commit, push, or upload your working tree.

To transfer an individual file without publishing it, run from the workstation:

```bash
gcloud compute scp scripts/setup-instance.sh \
  rocky10-sandbox-head:~/setup-instance.work.sh \
  --project=gcp-ioos-sandbox --zone=us-east1-b --tunnel-through-iap
```

After configuring the NFS server below, `/save` on a fresh disk is root-owned. If useful, create a private working directory
there on the VM:

```bash
sudo install -d -m 0750 -o "$(id -un)" -g "$(id -gn)" "/srv/nfs-data/save/$(id -un)"
```

Configure NFS and review the image permissions below before running
`scripts/setup-instance.sh`. Its final step creates a worker image automatically.

## Configure the head as an NFS server

Terraform attaches the data disk. Run the guest setup manually from the repository
on the head. The CIDR argument is the value of `terraform output -raw nfs_client_cidr`
on the workstation. Examples below use the default subnet. The head exports the
XFS disk at `/srv/nfs-data` over NFSv4/TCP to that subnet. Both the head
and workers access the export at `/mnt/nfs/fs1`. Its directories are visible as
`/save`, `/com`, and `/ptmp`. Clients require the head to be running.

### Fresh head or reattachment

After the reviewed deployment, check the device and run:

```bash
lsblk -f /dev/disk/by-id/google-nfs-data
sudo bash scripts/setup-nfs-server.sh 10.0.0.0/24
ls /save/
findmnt -T /srv/nfs-data/save
findmnt -T /save/
sudo exportfs -v
```

The script initializes a blank disk with XFS and mounts it by UUID at
`/srv/nfs-data`. It recognizes its own filesystem label on subsequent runs.
A replacement head in the same zone can use the existing disk and the same setup
command. Run it before the model installation. On a populated head, follow
the migration below first.

The script reads the head's private IPv4 address from Compute Engine metadata
and writes it into the client mount entry. A cloned worker uses the same fstab.
Its NFS server should be disabled, and `nofail` allows boot without the head's
XFS disk. Access to `/save` triggers the NFS mount. A replacement head with a
different private IP requires updating the client endpoint on existing nodes
and in any worker image. On the head, use `/srv/nfs-data` for privileged file
administration because the NFS export uses `root_squash`.

### Manual cutover for a head already exporting XFS at `/mnt/nfs/fs1`

This procedure reuses the attached disk and its contents. Before the cutover,
record `findmnt --mountpoint /mnt/nfs/fs1` and `sudo blkid /dev/disk/by-id/google-nfs-data`.
Confirm they identify the existing XFS data disk. Record the private endpoint and
client CIDR from the Terraform outputs. Back up `/etc/fstab`,
`/etc/exports.d/cloud-sandbox.exports`, and
`/etc/systemd/system/nfs-server.service.d/cloud-sandbox.conf`.

1. Pause jobs, stop services using the share, and unmount it on any clients.
   Work from your home directory. Stop the server with
   `sudo systemctl stop nfs-server`, then run `sudo umount /mnt/nfs/fs1`.
   If the mount is busy, identify the processes with `sudo fuser -vm /mnt/nfs/fs1`
   before continuing. Inspect the now-visible directory for boot-disk files
   and preserve any you find before covering it again.
2. Create an empty `/srv/nfs-data` directory. In `/etc/fstab`, change only the
   mount path of the existing XFS entry and add the NFS entry below. Substitute
   the actual UUID and private IP. Keep exactly one entry per mount point.

   ```fstab
   UUID=DATA_DISK_UUID /srv/nfs-data xfs defaults,nofail 0 0
   HEAD_PRIVATE_IP:/ /mnt/nfs/fs1 nfs4 vers=4.2,proto=tcp,_netdev,nofail,x-systemd.automount 0 0
   ```

3. In the exports file, change the exported path to `/srv/nfs-data`, preserving
   the subnet and export options. In the service drop-in, change the dependency
   to `RequiresMountsFor=/srv/nfs-data`. Keep the existing symlinks from
   `/save`, `/com`, and `/ptmp` into `/mnt/nfs/fs1`.
4. Reload systemd, mount the backing disk, then verify its source, filesystem
   type, and existing files before starting the server.

   ```bash
   sudo systemctl daemon-reload
   sudo mount /srv/nfs-data
   findmnt --mountpoint /srv/nfs-data
   sudo ls /srv/nfs-data/save
   ```

5. Start the server before accessing the client path.

   ```bash
   sudo systemctl start nfs-server
   sudo exportfs -rav
   sudo systemctl start mnt-nfs-fs1.automount
   ls /save/
   findmnt -T /save/
   ```

   Expect `nfs4` from `HEAD_PRIVATE_IP:/` at `/mnt/nfs/fs1`. Verify access
   as the model user before restarting jobs. For rollback, stop consumers,
   stop the client mount and automount together, stop NFS, and unmount
   `/srv/nfs-data`. Restore the three backed-up files, reload systemd, mount
   the original XFS entry and restart NFS.

### Migrate an installation that still uses boot-disk directories

Inspect the actual paths before mounting anything over them:

```bash
ls -ld /save /com /ptmp /mnt/nfs/fs1
findmnt -T /save/
df -h /save /mnt/nfs/fs1
sudo du -sh /save/ /mnt/nfs/fs1/
```

The example below assumes the bootstrap layout: `/save` is a local directory
and `/com` and `/ptmp` point into the local `/mnt/nfs/fs1`. If any paths are
already separate mounts, or point elsewhere, identify their real source trees
and copy those explicitly. Check for sufficient space on the new disk.

Stop builds, model runs, Prefect if active, and other writers. Keep them stopped
until verification. Work from the checkout in your home directory. Open a root
shell for the following block. The stage option mounts the new disk away from
all live paths. These checks assume the existing layout described above:

```bash
sudo bash
set -e
bash scripts/setup-nfs-server.sh 10.0.0.0/24 --stage
dnf -y install rsync
dest=/mnt/nfs-stage
test -d /save && test ! -L /save || exit 1
test "$(readlink -f /com)" = /mnt/nfs/fs1/com || exit 1
test "$(readlink -f /ptmp)" = /mnt/nfs/fs1/ptmp || exit 1
test ! -e /mnt/nfs/fs1/save || exit 1
findmnt --mountpoint /mnt/nfs/fs1 && exit 1
findmnt --mountpoint /save && exit 1
mkdir -p "$dest/save"
rsync -aHAXS --numeric-ids /mnt/nfs/fs1/ "$dest/"
rsync -aHAXS --numeric-ids /save/ "$dest/save/"
rsync -aHAXSnci --numeric-ids /mnt/nfs/fs1/ "$dest/"
rsync -aHAXSnci --numeric-ids /save/ "$dest/save/"
```

The last two commands compare file content and metadata. Investigate any listed
differences before continuing. In the same root shell, preserve both source
trees and switch mounts:

```bash
test ! -e /save.before-nfs && test ! -e /mnt/nfs/fs1.before-nfs || exit 1
umount "$dest"
mv -T /mnt/nfs/fs1 /mnt/nfs/fs1.before-nfs
mv -T /save /save.before-nfs
bash scripts/setup-nfs-server.sh 10.0.0.0/24
findmnt -T /save/environments
exportfs -v
exit
```

As the model user, activate the existing Spack environment and test a model
executable before resuming jobs. Keep the original directories until verified.
For rollback before resuming writes, stop the client mount and automount, then
stop NFS, remove the cloud-sandbox export and both new fstab entries, reload
systemd and unmount the backing disk. Remove the new `/save`
link and empty mount directory, and rename the preserved directories back.
If jobs have written to the new disk, reconcile those files first.

### Verify access and grow the disk

On a cloned worker, access `/save/` to trigger its fstab mount and verify with
`findmnt -T /save/`. On a separate private client without that fstab entry,
install `nfs-utils` and mount the value of
`terraform output -raw nfs_endpoint` at `/mnt/nfs/fs1`. For example:

```bash
sudo mkdir -p /mnt/nfs/fs1
sudo mount -t nfs -o vers=4.2,proto=tcp HEAD_PRIVATE_IP:/ /mnt/nfs/fs1
ls /mnt/nfs/fs1/save/environments
```

Use matching numeric user and group IDs on head and clients. Test writing in a
model-user-owned directory as that user. Root access from clients is squashed.
After a planned head reboot, verify the XFS mount, active NFS export, and client
access again. A stopped head retains the disk and interrupts client access.

To expand, take a snapshot, increase `nfs_disk_size_gb`, and review a plan that
grows the existing disk in place. After applying the approved resize, run
`sudo xfs_growfs /srv/nfs-data` and `df -h /srv/nfs-data` on the head. The disk
can grow online. Moving to a smaller disk requires a separate data migration.
[Compute Engine disk resizing](https://docs.cloud.google.com/compute/docs/disks/resize-persistent-disk)

## Create a GCP compute-node image

Run image creation on the configured head once the NFS cutover is complete.
The script captures the running head's **boot disk only**. Finish package
updates and other boot-disk writes first. The snapshot includes local home
directories and any SSH keys stored there. Keep image and snapshot access
restricted to trusted principals. Data under `/save`, `/com` and `/ptmp` stays
on the shared disk.

### Authentication and prerequisites

The head uses the Compute Engine metadata service to discover its project,
zone and instance. The Google Python SDK uses Application Default Credentials
(ADC). On a standard head, this uses the attached service account. Find that
account on your workstation with `terraform -chdir=terraform/gcp output -raw service_account_email`.
Terraform supplies the cloud-platform OAuth scope and grants the attached service
account the permissions below. The instance lookup is scoped to the head, and
the disk snapshot permission is scoped to its boot disk. The snapshot, image,
and global operation permissions are granted at project scope.

| Purpose | Permissions |
| --- | --- |
| Identify the head's boot disk | `compute.instances.get` |
| Snapshot that disk | `compute.disks.createSnapshot` |
| Create and inspect labeled snapshots | `compute.snapshots.create`, `compute.snapshots.setLabels`, `compute.snapshots.get` |
| Use a snapshot as the image source | `compute.snapshots.useReadOnly` |
| Create and verify labeled images | `compute.images.create`, `compute.images.setLabels`, `compute.images.get` |
| Wait for global operations | `compute.globalOperations.get` |

If image creation fails with a missing `compute.instances.get` permission on an
existing head, plan the IAM update from the same Terraform working directory
and state used to deploy it:

```bash
terraform -chdir=terraform/gcp plan -var-file=my.tfvars -out=image-iam.tfplan
terraform -chdir=terraform/gcp show image-iam.tfplan
```

On the first apply, Google may reject a binding with `Role ... does not exist
in the resource's hierarchy` while the new custom role is propagating. If the
role was created, give it a few minutes, then generate and review a fresh plan.
Terraform retains successful changes from the partial apply, so the new plan
should show only the remaining grants.

After applying the reviewed IAM changes, allow time for the grants to propagate
and rerun `scripts/create_image.sh` on the head. IAM changes take effect on the
attached service account without a VM restart.

The shell script installs `google-cloud-compute` with the active Python 3
interpreter if the import fails. To prepare it in advance, run
`python3 -m pip install google-cloud-compute`. The caller needs sudo access
to manage service enablement.

### Automatic and manual captures

From the repository's `scripts` directory, `./setup-instance.sh` runs the full
installation and invokes `create_image.sh` at the end. For later boot-disk
changes run just one of these commands on the head:

```bash
./create_image.sh
# Or supply a unique name prefix and a project label.
./create_image.sh rocky10-models-v2 IOOS-Cloud-Sandbox
```

Manual capture defaults to a UTC timestamp in the name. Custom names become
lowercase, use hyphens for unsupported characters, and receive a `-node` suffix.
The snapshot and image use the same name in their respective collections.
The script prints the image reference and saves it to `~/image-id-<timestamp>`
once the image is ready. For example, the second command produces
`projects/gcp-ioos-sandbox/global/images/rocky10-models-v2-node` in the example project.

The script assumes both services are normally enabled and running. It temporarily
disables boot enablement for `prefect-server` and `nfs-server` while both keep
running. After `sync`, the wrapper calls `create_image.py` once to identify the
boot disk, take a snapshot, and build the image. When the image is ready, the
wrapper re-enables both services on the head. An exit trap handles ordinary
failures and interruptions.
After an abrupt shutdown or a failed restore, check the head with
`systemctl is-enabled nfs-server prefect-server` and restore boot enablement
with `sudo systemctl enable nfs-server prefect-server`.

### Verify the image and manage snapshots

From an authorized workstation, substitute the name printed by your run:

```bash
gcloud compute images describe rocky10-models-v2-node --project=gcp-ioos-sandbox \
  --format='yaml(status,sourceSnapshot,guestOsFeatures)'
gcloud compute snapshots describe rocky10-models-v2-node --project=gcp-ioos-sandbox \
  --format='yaml(status,sourceDisk)'
```

Check for `READY` and verify the snapshot source is the head's boot disk.
On a test worker confirm `systemctl is-enabled nfs-server prefect-server`
reports both disabled. The inherited XFS entry has `nofail`. Run
`ls /save/environments` to trigger the client automount, then verify
`findmnt -T /save/environments` reports NFSv4 from the head's private IP.

Both artifacts incur storage charges and are managed outside Terraform.
If image registration fails, check for a retained snapshot before retrying
with a fresh name. After verifying the image and deciding the snapshot can
be retired, an operator with `compute.snapshots.delete` can remove it with
`gcloud compute snapshots delete rocky10-models-v2-node --project=gcp-ioos-sandbox`.
The image has its own lifecycle.
[Compute Engine custom images](https://docs.cloud.google.com/compute/docs/images/create-custom)

## Test two private Compute Engine workers

### Prepare the deployment on the workstation

From the repository root, review the worker permissions and firewall rules.

```bash
terraform -chdir=terraform/gcp plan -var-file=my.tfvars -out=workers.tfplan
terraform -chdir=terraform/gcp show workers.tfplan
python3 terraform/gcp/gcp-plan-check.py workers.tfplan
```

Once approved, run `terraform -chdir=terraform/gcp apply workers.tfplan`.
Use `terraform -chdir=terraform/gcp output` to get the project, zone,
`subnet_id`, and `worker_tag` for your deployment. The tag also sets the
worker name prefix used by the IAM conditions. The head can create VMs and
disks, use the sandbox subnet and images ending in `-node`, and inspect
and delete workers with that prefix in the configured zone.

### Private MPI connectivity

The head runs `mpirun` and the model ranks run on workers. SSH starts the
remote processes. Intel MPI then needs additional TCP connections. Both
rules accept traffic only from the sandbox subnet.

| Target | TCP ports | Purpose |
| --- | --- | --- |
| Head service account | 20000–20999 | Hydra connections back to the launcher |
| Worker network tag | 20000–20999 and 21000–21999 | Hydra process management and libfabric rank traffic |

Keep the rules aligned with `I_MPI_PORT_RANGE` and
`FI_TCP_PORT_LOW_RANGE` / `FI_TCP_PORT_HIGH_RANGE` in
[`mpi_fabric.sh`](cloudflow/workflows/mpi_fabric.sh). The VPC rules do
not require a new image or a head restart.

On the head and workers, check `systemctl is-active firewalld`. If active,
inspect the NIC's zone with `sudo firewall-cmd --get-active-zones` and its
rules with `sudo firewall-cmd --zone=ZONE --list-all`. Allow only the TCP
ranges above for each role, using the source CIDR from the workstation's
`terraform -chdir=terraform/gcp output -raw nfs_client_cidr`. Use source-scoped
rich rules for both runtime and permanent configuration. If the worker
image needs guest firewall changes, refresh it before launching new workers.
Keep the additional data ports closed on the head.

### Register your MPI SSH public key with OS Login

Complete this step before either worker test or an MPI workflow. An
administrator must grant your account OS Login access covering the workers
(`roles/compute.osLogin` is sufficient for ordinary SSH access). You register
the key yourself using the Google account you use to log in to the head.

On your **workstation**, start at the repository root. Confirm the active
account before running the [registration script](terraform/gcp/mpi_pubkey_get_register.sh).
Run it from `terraform/gcp` so it reads the deployed head's Terraform outputs.

```bash
cd terraform/gcp
gcloud auth list --filter=status:ACTIVE
bash -e mpi_pubkey_get_register.sh
```

The script copies `~/.ssh/id_rsa.pub` from the head through IAP, prints its
fingerprint, registers it for **24 hours**, and lists your OS Login keys.
The `-e` option stops the script if the copy fails, preventing registration
of a stale file in `/tmp`. Check the expiration in the final output.

Before an unattended run, check that the registration covers all planned SSH
connections, including later worker launches. Rerun the script when it expires.
If you regenerate the MPI key pair, rerun the script and refresh the worker
image so workers use the matching key pair.

#### Manual registration with fingerprint comparison

The script registers the key immediately. To compare fingerprints before
registration, use the manual steps below instead.

On the **head node**, from any directory, check the fingerprint of the MPI
public key created during setup.

```bash
ssh-keygen -lf ~/.ssh/id_rsa.pub
```

On your **workstation**, from the repository root, confirm the active account
and copy only the public key from the head through IAP. Keep the private key
`~/.ssh/id_rsa` on the cluster.

```bash
gcloud auth list --filter=status:ACTIVE
head_node=$(terraform -chdir=terraform/gcp output -raw instance_name)
project_id=$(terraform -chdir=terraform/gcp output -raw project_id)
zone=$(terraform -chdir=terraform/gcp output -raw availability_zone)

gcloud compute scp "${head_node}:~/.ssh/id_rsa.pub" /tmp/mpi_id_rsa.pub \
    --project="$project_id" --zone="$zone" --tunnel-through-iap
ssh-keygen -lf /tmp/mpi_id_rsa.pub
```

Confirm the fingerprints match. Then run these commands on your
**workstation** to register the key for 24 hours and check its expiration.

```bash
gcloud compute os-login ssh-keys add \
    --key-file=/tmp/mpi_id_rsa.pub \
    --ttl=24h

gcloud compute os-login ssh-keys list
```

[OS Login SSH keys](https://docs.cloud.google.com/sdk/gcloud/reference/compute/os-login/ssh-keys/add)

### Run the standalone test on the head

Use the same Linux account that prepared the worker image. From the updated
checkout, copy the sample config and edit your local copy.

```bash
cp cluster.configs/IOOS/test.gcp ~/test.gcp
ls -t ~/image-id-*
```

Set `image_id` in `~/test.gcp` to the full image reference inside the desired
image ID file. Match the Terraform outputs for `project_id`, `zone`
(`availability_zone`), `subnet_id`, and `worker_tag`. Set `region` to the
subnet's region. The example requests two `e2-standard-2` VMs with one
process per node (`PPN`). The default `minutes_max` is 60 per worker,
including startup time. Compute Engine deletes each VM at its time limit.

The test launches **billable workers**. Run it with the Python environment
used for image creation, which includes `google-cloud-compute`.

```bash
python3 -m cloudflow.cluster.test_gcp ~/test.gcp
```

The test waits for noninteractive SSH with `~/.ssh/id_rsa`, compares the
numeric UID, GID, and NFS export at `/save` against the head, and checks SSH
between workers in both directions. It deletes the workers on exit. Each
worker's boot disk has automatic deletion enabled.

Workers accept SSH from the private cluster subnet on TCP 22. For debugging,
connect to the head over IAP and use the worker's logged private address.
OS Login must authorize your user on the workers. A grant scoped to the head
alone covers only the head. OS Login ignores project metadata keys, and the
cloned `authorized_keys` file alone may not authorize an OS Login user.
If you see `Permission denied (publickey,...)`, check the
[MPI key registration and expiration](#register-your-mpi-ssh-public-key-with-os-login)
and your worker IAM access before retrying.
[OS Login authentication](https://docs.cloud.google.com/compute/docs/oslogin)

### Verify Intel MPI on the head

The standalone SSH test deletes its workers. To check actual MPI data
exchange, the following alternative runs the same checks and a two-rank
[Intel MPI Benchmarks PingPong test](https://www.intel.com/content/www/us/en/docs/mpi-library/user-guide-benchmarks/2021-8/command-line-control.html)
on one pair of **billable workers**.
Run from the updated repository root on the head with the same Python
environment and `~/test.gcp` as above. Use the Intel MPI module installed
on your system. The example assumes `IMB-MPI1` is available at the same
path on the head and workers.

```bash
(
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
)
```

Confirm two different worker addresses, the TCP provider in Intel MPI's
startup output, PingPong results, and successful deletion of both workers.
If SSH works but MPI hangs, check both the VPC and guest firewall rules
and any module overrides before starting a model. For external scripts
and model-specific prerequisites see [CloudFlow](CLOUDFLOW.md#intel-mpi-on-cloud-workers).

## Testing after an approved deployment

Verify IAP login and sudo, Rocky Linux 10, bootstrap success, Git/Python tools,
outbound repository access, and ownership of your checkout. Check that no AWS
setup, Prefect service, or image creation was started by bootstrap. For a reboot
test, save work first, deliberately run `sudo reboot`, reconnect through IAP, and
confirm the log reports that bootstrap is already complete and your files remain.
Do not treat successful `terraform validate` or `plan` as a guest runtime test.

If login fails, check the IAP tunnel grant, OS Login role, service-account-use
permission, project discovery permissions, firewall and organization policies.
Do not open SSH to `0.0.0.0/0` as a workaround. If packages fail to download,
inspect the startup logs, external address, and route/egress policies.

## Costs, resizing, and stopping

The starting region is chosen for Free Tier eligibility, not AWS region parity.
`us-east1-b` is a default zone; `us-east1-c` and `us-east1-d` also support E2.
The recurring Free Tier currently covers eligible usage equivalent to one
non-preemptible e2-micro in `us-east1`, `us-central1`, or `us-west1`, plus 30
GB-months of standard persistent disk. Allowances are shared across eligible
account usage; extra VMs/disks can exceed them. Rocky Linux has no OS license fee.

An external IPv4 on a standard VM currently costs **$0.005/hour**, approximately
**$3.65 per 730-hour month**, less the tiny applicable free allowance. Inbound
downloads have no network transfer charge. Outbound data beyond free allowances,
larger VMs/disks, snapshots, and other services cost extra. The $300 trial credit
expires 90 days after signup; a paid billing upgrade does not extend that date.
Check current prices and your billing reports rather than treating Free Tier
eligibility as a guarantee of a zero bill. Billing budget alerts notify you;
they are not spending caps.

When builds need more RAM, change `instance_type`, for example to
`e2-standard-2`, then generate and review a new saved plan. This incurs additional
compute cost. `allow_stopping_for_update = true` permits Terraform to stop/start
the VM for machine-type changes; expect downtime and a possible new public IP.
The boot disk normally remains during this resize. Increasing disk capacity is
billable beyond allowances; disks cannot be shrunk in place. Changes to names,
zones, or boot images may replace resources: inspect the plan before proceeding.
Family-based images can resolve to newer image releases; use a pinned image path
when image reproducibility matters.

To stop/start the example VM deliberately without deleting its disk:

```bash
gcloud compute instances stop rocky10-sandbox-head --project=gcp-ioos-sandbox --zone=us-east1-b
gcloud compute instances start rocky10-sandbox-head --project=gcp-ioos-sandbox --zone=us-east1-b
```

Stopping releases the ephemeral IPv4 and its charge, but provisioned disk charges
outside Free Tier allowances continue. Stopping preserves guest files;
**deleting or replacing the VM deletes files on its boot disk**, including
unpublished changes there. The separately attached NFS disk retains its data
and incurs pd-balanced storage charges even while the head is stopped. Commit/push or otherwise back up work deliberately
before cleanup. No automatic commits or pushes are performed by this deployment.

## Cleanup

The NFS disk has Terraform `prevent_destroy`. A full destroy plan will fail
while that protection is configured. To retire the deployment including its
data, first back up the share and explicitly review removal of that protection
as a separate change. Then review a destroy plan:

```bash
terraform -chdir=terraform/gcp plan -destroy -var-file=my.tfvars -out=destroy.tfplan
terraform -chdir=terraform/gcp show destroy.tfplan
```

Only when approved, execute that saved destroy plan:

```bash
terraform -chdir=terraform/gcp apply destroy.tfplan
```

This removes this root's VM, boot disk, NFS data disk, attachment, firewalls,
subnet, VPC, service account, custom roles, and IAM grants.
Project APIs remain enabled. Human IAM bindings managed separately may need
separate administrator cleanup. The GCP project and billing account are retained;
AWS resources/state are unaffected. Retain local state until cleanup is verified.

## References

- [Google Cloud CLI installation](https://docs.cloud.google.com/sdk/docs/install-sdk)
- [Terraform ADC authentication](https://docs.cloud.google.com/docs/terraform/authentication)
- [Compute Engine images and Rocky Linux support](https://docs.cloud.google.com/compute/docs/images/os-details)
- [OS Login setup and roles](https://docs.cloud.google.com/compute/docs/oslogin/set-up-oslogin)
- [IAP TCP forwarding and permissions](https://docs.cloud.google.com/iap/docs/using-tcp-forwarding)
- [Free Tier and trial terms](https://docs.cloud.google.com/free/docs/free-cloud-features)
- [IPv4 and network pricing](https://cloud.google.com/vpc/network-pricing)
- [Google Terraform provider](https://registry.terraform.io/providers/hashicorp/google/latest/docs)
