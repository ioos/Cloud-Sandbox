locals {
  worker_tag      = "${local.nameprefix}-worker"
  worker_prefix   = "projects/${var.project_id}/zones/${var.availability_zone}/instances/${local.worker_tag}-"
  worker_role_id  = replace(local.worker_tag, "-", "_")
  worker_operator = "serviceAccount:${google_service_account.head_node.email}"
}

# GCPCluster uses this tag for private SSH and MPI and as the start of every VM name.
output "worker_tag" {
  value = local.worker_tag
}

resource "google_compute_firewall" "worker_ssh" {
  project       = var.project_id
  name          = "${local.worker_tag}-ssh"
  network       = google_compute_network.sandbox.id
  direction     = "INGRESS"
  source_ranges = [google_compute_subnetwork.sandbox.ip_cidr_range]
  target_tags   = [local.worker_tag]

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}

# Keep these ranges in sync with cloudflow/workflows/mpi_fabric.sh.
# Hydra proxies on the workers connect back to mpirun on the head.
resource "google_compute_firewall" "head_mpi" {
  project                 = var.project_id
  name                    = "${local.nameprefix}-head-mpi"
  network                 = google_compute_network.sandbox.id
  direction               = "INGRESS"
  source_ranges           = [google_compute_subnetwork.sandbox.ip_cidr_range]
  target_service_accounts = [google_service_account.head_node.email]

  allow {
    protocol = "tcp"
    ports    = ["20000-20999"]
  }
}

# Workers also exchange rank data over the libfabric TCP provider.
resource "google_compute_firewall" "worker_mpi" {
  project       = var.project_id
  name          = "${local.worker_tag}-mpi"
  network       = google_compute_network.sandbox.id
  direction     = "INGRESS"
  source_ranges = [google_compute_subnetwork.sandbox.ip_cidr_range]
  target_tags   = [local.worker_tag]

  allow {
    protocol = "tcp"
    ports    = ["20000-20999", "21000-21999"]
  }
}

resource "google_project_iam_custom_role" "worker_launch" {
  project = var.project_id
  role_id = "${local.worker_role_id}_launch"
  title   = "${local.nameprefix} launch workers"
  permissions = [
    "compute.disks.create",
    "compute.images.useReadOnly",
    "compute.instances.create",
    "compute.instances.setLabels",
    "compute.instances.setMetadata",
    "compute.instances.setTags",
    "compute.zoneOperations.get",
  ]

  depends_on = [google_project_service.required]
}

resource "google_project_iam_member" "worker_launch" {
  project = var.project_id
  role    = google_project_iam_custom_role.worker_launch.name
  member  = local.worker_operator

  # Creation checks the project. Restrict operations on existing instances
  # to workers, and use only the -node images produced by create_image.py.
  condition {
    title      = "${local.worker_tag}-launch"
    expression = <<-CEL
      (resource.type != "compute.googleapis.com/Instance" || resource.name.startsWith("${local.worker_prefix}")) &&
      (resource.type != "compute.googleapis.com/Image" || resource.name.endsWith("-node"))
    CEL
  }
}

resource "google_project_iam_custom_role" "worker_manage" {
  project = var.project_id
  role_id = "${local.worker_role_id}_manage"
  title   = "${local.nameprefix} inspect and delete workers"
  permissions = [
    "compute.instances.get",
    "compute.instances.delete",
  ]

  depends_on = [google_project_service.required]
}

resource "google_project_iam_member" "worker_manage" {
  project = var.project_id
  role    = google_project_iam_custom_role.worker_manage.name
  member  = local.worker_operator

  condition {
    title      = "${local.worker_tag}-manage"
    expression = "resource.name.startsWith(\"${local.worker_prefix}\")"
  }
}

resource "google_project_iam_custom_role" "worker_network" {
  project     = var.project_id
  role_id     = "${local.worker_role_id}_network"
  title       = "${local.nameprefix} use worker subnet"
  permissions = ["compute.subnetworks.use"]

  depends_on = [google_project_service.required]
}

resource "google_compute_subnetwork_iam_member" "worker_network" {
  project    = var.project_id
  region     = var.preferred_region
  subnetwork = google_compute_subnetwork.sandbox.name
  role       = google_project_iam_custom_role.worker_network.name
  member     = local.worker_operator
}
