# Deploying a Google Cloud Head Node - DRAFT/In-Progress

This guide provisions a small Rocky Linux 10 Compute Engine VM for manually
adapting the Cloud Sandbox installation scripts. The existing
[AWS deployment](DEPLOYMENT.md) and its Terraform state are separate.

The VM installs Git, Python 3, pip, wget, and CA certificates. It does **not** run
`setup-instance.sh`, install Spack or AWS drivers, start Prefect, build images, or
provision worker nodes. GCP cluster support is a later phase: add a
`GCPCluster(Cluster)` implementation and integrate it with
`cloudflow/cluster/ClusterFactory.py` after the head node setup is ready.

## Architecture and AWS differences

| AWS deployment | Initial GCP deployment | Important difference |
| --- | --- | --- |
| EC2 head node, latest RHEL 10 AMI | Compute Engine `e2-micro`, `rocky-linux-10` image family | Rocky has no RHEL license fee; CPU and memory characteristics differ. |
| Regional VPC and zonal subnet, optionally reused | New global custom VPC and regional subnet | GCP VPCs have no VPC-wide CIDR; this first version creates its own network. |
| Internet gateway and subnet route-table association | Default internet gateway route and external IPv4 on the VM | The route alone does not provide internet connectivity to a private-only VM. |
| Separate ENI and optional Elastic IP | VM NIC with ephemeral external IPv4 | The address is released on stop and can change on restart. |
| Security groups | Targeted VPC firewall rule | Only IAP-to-VM TCP 22 ingress is added; implied ingress deny and egress allow remain. |
| EC2 key pair | OS Login plus IAP SSH tunnel | Google identity and IAM authorize access; AWS key variables are not used. |
| Instance role/profile with broad managed policies | Dedicated service account with no application roles | The VM cannot provision workers or access private buckets by default. Deployer and human login permissions are separate. |
| Encrypted 28 GiB gp3 boot volume | Google-encrypted 30 GB standard persistent boot disk | Disk performance and pricing differ; the disk is deleted with the VM. |
| Single-zone, unencrypted EFS and mount target | Local `/save` on the boot disk | This is not shared NFS and is not retained when the VM is deleted. Filestore is deferred. |
| EFA and cluster placement group | No HPC networking or placement policy | These have no direct small-VM substitution. |
| User data installs the stack and creates an AMI | Minimal startup script with a success marker | GCP runs startup scripts on boot; repeats must be safe. Images are deferred. |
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
terraform -chdir=terraform/gcp init
terraform -chdir=terraform/gcp fmt -check
terraform -chdir=terraform/gcp validate
terraform -chdir=terraform/gcp plan -var-file=my.tfvars -out=head-node.tfplan
terraform -chdir=terraform/gcp show head-node.tfplan
```

Plan and validation do not provision resources. The initial plan should contain
four API enablement resources, one VPC, one subnet, one service account, one SSH
firewall rule, and one VM: **9 resources**. Review every planned action; stop if
there are unexpected existing resources, public SSH ingress, or broad IAM grants.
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
terraform -chdir=terraform/gcp apply head-node.tfplan
terraform -chdir=terraform/gcp output
terraform -chdir=terraform/gcp output -raw login_command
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

`/save` is initially root-owned. If useful, create a private working directory
there on the VM:

```bash
sudo install -d -m 0750 -o "$(id -un)" -g "$(id -gn)" "/save/$(id -un)"
```

Rework `scripts/setup-instance.sh` and its helper scripts manually before running
them: the AWS version installs AWS-specific drivers, uses AWS metadata and
repositories, changes SELinux, and creates an AMI. Those steps are not portable
as written. There is no automatic Spack or model installation in this phase.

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
**deleting or replacing the VM deletes all guest files, including `/save` and
unpublished script changes**. Commit/push or otherwise back up work deliberately
before cleanup. No automatic commits or pushes are performed by this deployment.

## Cleanup

After backing up work and approving deletion, review a destroy plan:

```bash
terraform -chdir=terraform/gcp plan -destroy -var-file=my.tfvars -out=destroy.tfplan
terraform -chdir=terraform/gcp show destroy.tfplan
```

Only when approved, execute that saved destroy plan:

```bash
terraform -chdir=terraform/gcp apply destroy.tfplan
```

This removes this root's VM, boot disk, firewall, subnet, VPC, and service account.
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
