# IOOS Cloud Sandbox - Repository Instructions

## Project Overview

The IOOS Cloud Sandbox supports reproducible HPC experiments and scientific
model workflows. It combines cloud infrastructure, Linux setup, scientific
software, shared storage, and Python/Prefect orchestration through CloudFlow.
Preserve AWS and local HPC support while extending GCP support.

## Development Environment and Workflow

- Edit the local workstation checkout. The user manages Git synchronization
  with the separate checkout on the deployed head node.
- Run Terraform from the workstation. Installation, image creation, worker
  provisioning, and scientific workflows normally run on the head node.
- Label commands by machine and working directory when giving instructions.
  Distinguish workstation credentials from the head node's runtime identity.
- Check which OS, tools, Python environment, filesystem paths, and credentials
  are available on the machine where a command will run.
- Review the working tree first. Preserve staged, unstaged, and untracked user
  work. Keep temporary diagnostics and backups outside the repository.
- Follow the explicit approval rules below for Git, cloud, and live system
  operations.

## Coding and Incremental Development

- Prefer simple, linear execution and conventional multiline control flow.
  Write for an experienced developer who is new to this part of the code.
- Read the implementation and its callers first. Reuse working code, public
  interfaces, names, and configuration formats. Preserve backward compatibility.
- Make the smallest complete change that addresses the cause. Preserve existing
  formatting and avoid unrelated refactoring or dependency upgrades.
- Use meaningful names. Explain unusual syntax, platform constraints, and the
  reasons for non-obvious decisions in short comments.
- Avoid wrappers around single operations, speculative configuration options,
  and defensive checks for hypothetical situations. Handle real failure modes
  explicitly, especially when resources or persistent data are involved.
- Validate one functional component at a time. Identify downstream integration
  needs and leave later phases for a separate request.
- When troubleshooting, reproduce the immediate failure and check the relevant
  assumptions before proposing broader changes.
- Plan complex or cross-component changes. Clarify material ambiguities about
  scope, cost, security, architecture, or scientific results.

## Repository Architecture

| Directory | Responsibility |
| --- | --- |
| `terraform/` | AWS infrastructure and remote state setup |
| `terraform/gcp/` | Independent GCP deployment and local state |
| `scripts/` | Linux setup, Spack, storage, and image preparation |
| `cluster.configs/` | Compute provider and cluster configuration |
| `job.configs/` | Model, job, and experiment configuration |
| `cloudflow/cluster/` | Cluster interface, factory, and compute lifecycle |
| `cloudflow/job/` | Job interface, factory, and model-specific jobs |
| `cloudflow/services/` | Storage and scratch filesystem implementations |
| `cloudflow/workflows/` | Prefect flows, tasks, and experiment orchestration |
| `cloudflow/plotting/` | Scientific visualization |
| `cloudflow/utils/` | Focused, shared utilities |
| `cloudflow/docs/` | Architecture diagrams and UML |
| `docs/source/` | Sphinx documentation and API reference sources |
| `models/` | Model integrations, configurations, and documentation |

### Design principles

- Apply SOLID and Clean Architecture pragmatically within the existing
  object-oriented design. Favor clarity and small, cohesive responsibilities.
- Keep high-level orchestration and scientific logic independent of cloud SDKs.
  Isolate provider calls, credentials, resource identifiers, and errors in
  concrete implementations.
- Extend `Cluster`, `Job`, `StorageService`, and `ScratchDisk` through their
  existing contracts. Check both base classes and actual callers for expected
  inputs, results, state transitions, side effects, and errors.
- Select implementations in existing factories or construction points. Keep
  provider-specific methods out of shared interfaces unless callers need a
  common capability. Report unsupported operations explicitly.
- Prefer ordinary functions for stateless operations. Use composition to
  share behavior and explicit parameters when they simplify testing.
- Keep pure logic testable without cloud credentials, a cluster, or Prefect.
  Avoid circular imports, parallel plugin systems, and extra framework layers.
- Review affected interfaces, callers, UML, and API documentation before
  changing class relationships. Treat current source as authoritative when
  generated documentation differs.

## Multi-Cloud Implementation

- Keep workflows and model jobs provider-independent. Separate provider
  settings from experiment parameters and avoid repeated provider checks.
- Preserve common behavior, arguments, naming, and execution order across
  providers where practical. Document differences in resource ownership,
  lifecycle, performance, access control, and cost.
- Use a shared installation sequence for AWS and GCP. Reuse `CLOUD_PROVIDER`
  from `scripts/environment-vars.sh` for cloud-specific operations such as
  metadata discovery and AWS driver installation.
- Use `OS_ID`, `OS_VERSION`, and `OS_VER_MAJOR` for distribution-specific
  repositories, package names, and Spack environments. Check the actual OS
  independently of the cloud provider.
- Keep provider support in the same codebase. Avoid separate branches or
  duplicate setup scripts for each provider.
- Verify head setup, worker provisioning, storage, and scientific workflows
  independently. Each stage has its own acceptance criteria.

## Terraform

- Keep AWS and GCP roots, configurations, backends, and state separate.
  Verify the working directory, state, project or account, region, zone,
  and variable file before interpreting a plan.
- Preserve Terraform 1.5.7 compatibility, provider constraints, resource
  addresses, and existing naming and variable conventions.
- Prefer declarative resources, typed variables, and implicit dependencies.
  Introduce modules only for meaningful reuse or a clear ownership boundary.
- Preserve storage deletion protections. Call out any plan that replaces a
  head node, deletes a boot disk, changes a persistent volume, or introduces
  downtime. Account for manual work present only on the head.
- Review IAM scope, network exposure, and cost alongside resource counts.
  After a partial apply, review a fresh plan against the same state.

## System Setup and Machine Images

- Review `scripts/setup-instance.sh`, `scripts/funcs-setup-instance.sh`, and
  their environment settings before modifying installation behavior.
- Preserve initialization order. Keep Bash sequential, quote variables,
  and handle meaningful failures explicitly. Comment unfamiliar commands
  and flags for a reader who knows Bash.
- Distinguish model-user operations from privileged operations. Account for
  differences between interactive shells, startup scripts, and systemd.
- Make setup safely repeatable where practical. Reuse compatible Spack
  environments, modules, and caches to avoid expensive rebuilds.
- Preserve compiler, MPI ABI, Python, CPU architecture, and instruction-set
  compatibility between build and compute hosts. Avoid changes to system Python.
- Keep Bash image creation wrappers thin. Put cloud SDK operations in Python.
  Support both automatic capture during setup and manual image refreshes.
- Preserve image naming and tracking conventions. Keep head services running
  during capture, disable their startup in worker images, and restore head
  boot settings on success, failure, and interruption.
- Explain which changes require a new worker image and which are available
  immediately through shared storage. Check the actual location of files,
  including symlink targets, when making that distinction.

## Python and CloudFlow

- Preserve public names, configuration keys, defaults, and logging conventions.
  Add type annotations and docstrings where they clarify the contract.
- Validate configuration at the point of use before provisioning. Keep
  constructors and imports free of unexpected external operations.
- Prefer specific exceptions, preserve their context, and report failures
  clearly. Keep the original failure visible if cleanup also fails.

### Clusters

- Review `Cluster`, `ClusterFactory`, `AWSCluster`, `GCPCluster`, and
  `LocalCluster` when extending compute behavior. Preserve factory selection
  and lazy loading of provider dependencies.
- Keep provisioning, discovery, readiness, connectivity, and termination in
  the cluster implementation and its collaborators.
- Keep SDK clients, pending operations, and other non-serializable objects
  out of state passed between Prefect tasks. Store the necessary identifiers,
  addresses, ownership information, and runtime data.
- Preserve private worker networking, noninteractive MPI SSH, and authorized
  debugging access. Verify head-to-worker and worker-to-worker connectivity.
- Track resources by run. Clean up only resources owned by that run, including
  partial launches. Bound waits and retries, make termination safe to repeat,
  and report any resources still requiring cleanup.
- Preserve provider-specific safeguards against abandoned workers, configured
  runtime limits, retention settings, and diagnostic logs.

### Jobs and Prefect workflows

- Review `Job`, `JobFactory`, and comparable model jobs. Reuse the appropriate
  forecast, hindcast, reanalysis, experiment, or regression-test pattern.
- Keep scientific settings, paths, and model execution requirements in jobs.
  Validate resource requirements before starting workers.
- Keep flow order explicit. Reuse existing tasks and services for lifecycle
  and I/O. Keep reusable computation callable outside Prefect.
- Preserve compatibility with the installed Prefect version. Use tasks where
  retries, observability, or concurrency provide a concrete benefit.
- Retry only transient failures. Avoid duplicate compute, storage, and model
  runs when tasks retry. Propagate failures to Prefect.
- Account for cancellation and process interruption. Preserve diagnostics
  and document recovery for orphaned resources.

### Storage and filesystems

- Review `StorageService`, `ScratchDisk`, and the relevant implementations
  (`S3Storage`, `FSxScratchDisk`, `NFSScratchDisk`). Check for provider-specific
  paths and mount detection before reusing a service.
- Keep object storage, shared POSIX filesystems, and temporary scratch distinct.
  Preserve upload, download, existence, mount, and cleanup behavior. Distinguish
  missing data from authorization or connectivity failures.
- Treat head nodes as long-lived development systems and on-demand workers as
  disposable. Distinguish boot disks, persistent shared volumes, and scratch
  resources owned by an experiment.
- Preserve `/save`, `/com`, and `/ptmp` across nodes. On GCP, the head exports
  the backing disk at `/srv/nfs-data`. Both head and workers access the NFS
  client mount at `/mnt/nfs/fs1`.
- Verify the expected export, symlink targets, permissions, and numeric UID/GID
  before workloads. Trigger automounts before checking them. An `autofs` entry
  and the active NFS filesystem can appear at the same path.
- Respect shared locks and ownership. Check concurrent users, partial failures,
  retries, and cleanup before changing scratch lifecycle logic. Preserve shared
  data when workers terminate.

## HPC and Scientific Computing

- Preserve MPI launch commands, scheduler interfaces, fabric selection, and
  process placement unless the task explicitly covers those changes.
- Check processes per node, threads, physical cores versus vCPUs, affinity,
  NUMA, memory, and network capabilities. Avoid unintended oversubscription.
- Consider concurrent I/O and avoid unnecessary copies of large datasets.
  Detect stalled processes and bound waits.
- Preserve algorithms, model inputs, namelists, resolution, time steps,
  forecast periods, numerical precision, and output conventions unless the
  user explicitly requests a scientific change.
- Maintain UTC time handling and data provenance. Protect previous results.
  Use scientifically appropriate tolerances and require bitwise equality
  only where the experiment specifies it.

## Security and Operational Safety

- Use least-privilege IAM and existing cloud-native authentication. Separate
  deployment credentials from runtime identities. Preserve network restrictions
  and diagnose access failures before changing security controls.
- Keep credentials, private keys, tokens, and sensitive state out of source
  code, logs, Git, and shared diagnostics. Exclude cloud credentials and
  personal authentication material from worker images.
- The current private worker image design intentionally includes the MPI SSH
  keypair. This exception is limited to that keypair. Treat images, snapshots,
  and cloned disks containing it as sensitive. Revisit the design before
  expanding access to additional users.
- Discuss the implications of changes to SSH authentication, key management,
  or OS Login with the user before making them.

### Actions requiring explicit user approval

- Commit, push, create branches, or perform destructive Git operations.
- Reorganize the repository or make substantial architectural changes.
- Access authenticated cloud environments or remote Terraform backends,
  including authenticated plans and live API checks.
- Apply or destroy infrastructure, change IAM, migrate state, change backends
  or resource ownership, or remove deletion protections.
- Create, modify, terminate, or delete deployed resources. Create, publish,
  or delete cloud images and snapshots.
- Run live installation scripts, change services or shared software, launch
  billable tests or HPC workloads, or terminate running workflows.
- Format disks, unmount shared filesystems, migrate data, or delete model
  data. Verify path identity and ownership before destructive operations.

## Testing and Validation

Inspect tests before running them. Use local checks, mocks, and temporary
directories by default. Some test and validation entry points have live effects.

| Entry point | Behavior when run |
| --- | --- |
| `cloudflow/cluster/test_gcp.py` | Launches and deletes billable GCP workers |
| `cloudflow/cluster/test_ddb.py` | Writes records to DynamoDB |
| `cloudflow/services/testscratch.py` | Contains live AWS and filesystem operations |
| `terraform/gcp/gcp-plan-check.py` | Runs a Terraform plan check and contacts Google APIs using ADC |

- **Terraform** — Run `terraform fmt -check` and `terraform validate` in the
  affected root. Use `terraform init -backend=false` when needed and permitted.
- **Shell** — Run `bash -n` and ShellCheck when available. Review initialization
  order, privilege requirements, and repeatability without running installation.
- **Python** — Run relevant unit tests and syntax/import checks. Verify factory
  selection, configuration, serialization, and affected AWS, GCP, and local
  contracts. Mock cloud APIs, subprocesses, and destructive operations.
- **Integration** — Exercise retries, partial failures, concurrency, cancellation,
  and cleanup. Verify connectivity and shared storage before model execution.
- **Scientific runs** — Check resource calculations, launch arguments, expected
  outputs, and scientific validity independently of successful compilation or
  process completion.

## Documentation and Communication

- Consult the documents relevant to the change. Start with `README.md`,
  `DEPLOYMENT.md`, `GCP_DEPLOYMENT.md`, `CLOUDFLOW.md`, or `PREFECTv3.md`.
- For model integration and recovery, see
  `CLOUD_SANDBOX_MODEL_INTEGRATION_TEMPLATE.md`, model-specific documentation,
  and `cloudflow/ZOMBIE_JOB_CHECKLIST.md`.
- For architecture and public interfaces, see
  `cloudflow/docs/UML_ModelWorkflows.png` and `docs/source/`.
- Update affected documentation when interfaces, dependencies, deployment,
  workflow behavior, or operational requirements change. Preserve copyright
  and license notices.
- Summarize changes, significant decisions, assumptions, and remaining risks.
  Distinguish local checks, mocked tests, live deployment, and scientific
  validation. Report skipped tests, unavailable tools, and unresolved failures.
