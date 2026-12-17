locals {
  nameprefix    = trim(replace(lower(var.nameprefix), "/[^a-z0-9-]/", "-"), "-")
  instance_name = "${local.nameprefix}-head"
  labels = {
    name       = substr(replace(lower(var.name_tag), "/[^a-z0-9_-]/", "-"), 0, 63)
    project    = substr(replace(lower(var.project_tag), "/[^a-z0-9_-]/", "-"), 0, 63)
    managed_by = "terraform"
  }
  required_services = toset([
    "compute.googleapis.com",
    "iam.googleapis.com",
    "iap.googleapis.com",
    "oslogin.googleapis.com",
  ])
}

resource "google_project_service" "required" {
  for_each = local.required_services

  project            = var.project_id
  service            = each.value
  disable_on_destroy = false
}

resource "google_compute_network" "sandbox" {
  project                 = var.project_id
  name                    = "${local.nameprefix}-vpc"
  auto_create_subnetworks = false
  routing_mode            = "REGIONAL"
  description             = "Isolated head node network; SSH ingress is restricted to IAP."
  # Keep Google's default internet route. The VM's ephemeral external IPv4
  # provides outbound connectivity without a Cloud NAT gateway.
  delete_default_routes_on_create = false

  depends_on = [google_project_service.required]
}

resource "google_compute_subnetwork" "sandbox" {
  project                  = var.project_id
  name                     = "${local.nameprefix}-subnet"
  region                   = var.preferred_region
  network                  = google_compute_network.sandbox.id
  ip_cidr_range            = var.subnet_cidr
  private_ip_google_access = true
}

resource "google_service_account" "head_node" {
  project      = var.project_id
  account_id   = "${local.nameprefix}-vm"
  display_name = "Sandbox head node identity"
  description  = "No project roles: this setup VM does not provision workers or access private application data."

  depends_on = [google_project_service.required]
}

resource "google_compute_firewall" "iap_ssh" {
  project     = var.project_id
  name        = "${local.nameprefix}-iap-ssh"
  network     = google_compute_network.sandbox.id
  description = "Allow SSH only from IAP TCP forwarding proxies to the head node identity."
  direction   = "INGRESS"
  priority    = 1000

  source_ranges           = ["35.235.240.0/20"]
  target_service_accounts = [google_service_account.head_node.email]

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
  # Custom networks have implied deny ingress and allow egress rules. No broad
  # internal ingress, public SSH or application firewall rules are added.
}

resource "google_compute_instance" "head_node" {
  project                   = var.project_id
  name                      = local.instance_name
  description               = "Rocky Linux head node for manual Cloud Sandbox setup."
  zone                      = var.availability_zone
  machine_type              = var.instance_type
  allow_stopping_for_update = true
  can_ip_forward            = false
  labels                    = local.labels

  boot_disk {
    auto_delete = true

    initialize_params {
      image  = var.boot_image
      size   = var.boot_disk_size_gb
      type   = "pd-standard"
      labels = local.labels
    }
  }

  network_interface {
    subnetwork = google_compute_subnetwork.sandbox.id

    # Ephemeral external IPv4 for outbound downloads, billed while in use.
    access_config {
      network_tier = "PREMIUM"
    }
  }

  service_account {
    email = google_service_account.head_node.email
    # OAuth scopes do not grant IAM permissions. No IAM roles are assigned to
    # this identity; future workload access must be granted explicitly.
    scopes = ["https://www.googleapis.com/auth/cloud-platform"]
  }

  metadata = {
    enable-oslogin         = "TRUE"
    block-project-ssh-keys = "TRUE"
    serial-port-enable     = "FALSE"
    # Use metadata rather than metadata_startup_script: editing bootstrap must
    # not force recreation of a VM containing manual installation work.
    startup-script = file("${path.module}/startup.sh")
  }

  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }

  lifecycle {
    # The standalone disk attachment owns the secondary disk lifecycle.
    ignore_changes = [attached_disk]

    precondition {
      condition     = startswith(var.availability_zone, "${var.preferred_region}-")
      error_message = "availability_zone must be within preferred_region."
    }
  }

  depends_on = [google_compute_firewall.iap_ssh]
}
