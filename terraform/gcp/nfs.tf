variable "nfs_disk_size_gb" {
  description = "Provisioned capacity of the zonal pd-balanced NFS disk in GiB. Increase to grow."
  type        = number
  default     = 100
  nullable    = false

  validation {
    condition     = var.nfs_disk_size_gb >= 10 && var.nfs_disk_size_gb <= 65536 && floor(var.nfs_disk_size_gb) == var.nfs_disk_size_gb
    error_message = "Use a whole number from 10 to 65536 GiB."
  }
}

resource "google_compute_disk" "nfs" {
  project = var.project_id
  name    = "${local.nameprefix}-nfs"
  zone    = var.availability_zone
  type    = "pd-balanced"
  size    = var.nfs_disk_size_gb
  labels  = local.labels

  lifecycle {
    prevent_destroy = true
  }

  depends_on = [google_project_service.required]
}

resource "google_compute_attached_disk" "nfs" {
  project     = var.project_id
  zone        = var.availability_zone
  instance    = google_compute_instance.head_node.id
  disk        = google_compute_disk.nfs.id
  device_name = "nfs-data"
  mode        = "READ_WRITE"
}

resource "google_compute_firewall" "nfs" {
  project                 = var.project_id
  name                    = "${local.nameprefix}-nfs"
  network                 = google_compute_network.sandbox.id
  direction               = "INGRESS"
  source_ranges           = [google_compute_subnetwork.sandbox.ip_cidr_range]
  target_service_accounts = [google_service_account.head_node.email]

  allow {
    protocol = "tcp"
    ports    = ["2049"]
  }
}

output "nfs_disk_name" {
  value = google_compute_disk.nfs.name
}

output "nfs_endpoint" {
  description = "Private NFSv4 root after running setup-nfs-server.sh."
  value       = "${google_compute_instance.head_node.network_interface[0].network_ip}:/"
}

output "nfs_client_cidr" {
  value = google_compute_subnetwork.sandbox.ip_cidr_range
}
