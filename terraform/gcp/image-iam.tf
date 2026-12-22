resource "google_project_iam_custom_role" "image_source" {
  project     = var.project_id
  role_id     = "${replace(local.nameprefix, "-", "_")}_image_source"
  title       = "${local.nameprefix} worker image source"
  description = "Read the head instance and snapshot its boot disk."

  permissions = [
    "compute.instances.get",
    "compute.disks.createSnapshot",
  ]

  depends_on = [google_project_service.required]
}

resource "google_compute_instance_iam_member" "image_source" {
  project       = var.project_id
  zone          = google_compute_instance.head_node.zone
  instance_name = google_compute_instance.head_node.name
  role          = google_project_iam_custom_role.image_source.name
  member        = "serviceAccount:${google_service_account.head_node.email}"
}

resource "google_compute_disk_iam_member" "image_source" {
  project = var.project_id
  zone    = google_compute_instance.head_node.zone
  name    = basename(google_compute_instance.head_node.boot_disk[0].source)
  role    = google_project_iam_custom_role.image_source.name
  member  = "serviceAccount:${google_service_account.head_node.email}"
}

# New snapshots and images are created in the project. Grant only the
# permissions the script needs to create, label, and verify those artifacts.
resource "google_project_iam_custom_role" "image_builder" {
  project     = var.project_id
  role_id     = "${replace(local.nameprefix, "-", "_")}_image_builder"
  title       = "${local.nameprefix} worker image builder"
  description = "Create worker boot images from snapshots and verify the results."

  permissions = [
    "compute.globalOperations.get",
    "compute.images.create",
    "compute.images.get",
    "compute.images.setLabels",
    "compute.snapshots.create",
    "compute.snapshots.get",
    "compute.snapshots.setLabels",
    "compute.snapshots.useReadOnly",
  ]

  depends_on = [google_project_service.required]
}

resource "google_project_iam_member" "image_builder" {
  project = var.project_id
  role    = google_project_iam_custom_role.image_builder.name
  member  = "serviceAccount:${google_service_account.head_node.email}"
}
