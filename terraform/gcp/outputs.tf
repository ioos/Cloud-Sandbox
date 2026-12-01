output "project_id" {
  description = "GCP project containing this deployment."
  value       = var.project_id
}

output "instance_id" {
  description = "Numeric Compute Engine instance ID (not an AWS EC2 ID)."
  value       = google_compute_instance.head_node.instance_id
}

output "instance_name" {
  description = "Compute Engine head node name."
  value       = google_compute_instance.head_node.name
}

output "availability_zone" {
  description = "GCP zone needed for instance administration."
  value       = google_compute_instance.head_node.zone
}

output "instance_private_ip" {
  description = "Internal IPv4 address."
  value       = google_compute_instance.head_node.network_interface[0].network_ip
}

output "instance_public_ip" {
  description = "Ephemeral external IPv4; may change after stopping and starting the VM."
  value       = google_compute_instance.head_node.network_interface[0].access_config[0].nat_ip
}

output "network_id" {
  description = "Global VPC network identifier."
  value       = google_compute_network.sandbox.id
}

output "subnet_id" {
  description = "Regional subnetwork identifier."
  value       = google_compute_subnetwork.sandbox.id
}

output "service_account_email" {
  description = "VM identity; also needed when granting scoped human login permissions."
  value       = google_service_account.head_node.email
}

output "login_command" {
  description = "SSH using IAP and OS Login; run as a user with the documented login permissions."
  value       = "gcloud compute ssh ${google_compute_instance.head_node.name} --project=${var.project_id} --zone=${var.availability_zone} --tunnel-through-iap"
}
