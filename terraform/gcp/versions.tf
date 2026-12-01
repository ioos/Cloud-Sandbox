terraform {
  required_version = ">= 1.5.7, < 2.0.0"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 7.0"
    }
  }

  # Deliberately uses local state in this directory, independent of AWS's S3 state.
}

provider "google" {
  project = var.project_id
  region  = var.preferred_region
  zone    = var.availability_zone
  # Authentication uses Application Default Credentials, not a checked-in key.
}
