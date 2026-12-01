variable "project_id" {
  description = "Existing GCP project ID with billing enabled (not its display name or project number)."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.project_id))
    error_message = "Supply a valid GCP project ID, 6-30 lowercase letters, digits, or hyphens."
  }
}

variable "preferred_region" {
  description = "GCP region. us-east1 is eligible for the e2-micro Free Tier, subject to account limits."
  type        = string
  default     = "us-east1"
  nullable    = false

  validation {
    condition     = can(regex("^[a-z]+-[a-z]+[0-9]+$", var.preferred_region))
    error_message = "Use a GCP region such as us-east1, not an AWS region."
  }
}

variable "availability_zone" {
  description = "GCP zone within preferred_region; the letter is independent of AWS zone letters."
  type        = string
  default     = "us-east1-b"
  nullable    = false

  validation {
    condition     = can(regex("^[a-z]+-[a-z]+[0-9]+-[a-z]$", var.availability_zone))
    error_message = "Use a GCP zone such as us-east1-b."
  }
}

variable "instance_type" {
  description = "GCP machine type. e2-micro is for initial setup, not large Spack builds."
  type        = string
  default     = "e2-micro"
  nullable    = false

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]+$", var.instance_type))
    error_message = "Supply a nonempty GCP machine type such as e2-micro or e2-standard-2."
  }
}

variable "nameprefix" {
  description = "Unique deployment prefix. Lowercased and normalized to hyphens for GCP names."
  type        = string
  default     = "ioos_cloud_sandbox"
  nullable    = false

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,22}[a-z0-9]$", trim(replace(lower(var.nameprefix), "/[^a-z0-9-]/", "-"), "-")))
    error_message = "After normalization the prefix must start with a letter, end with a letter/digit, and contain 3-24 characters (the service account ID requires at least 6)."
  }
}

variable "name_tag" {
  description = "Human-readable head node name, normalized into the GCP name label."
  type        = string
  default     = "IOOS-Cloud-Sandbox"
  nullable    = false
}

variable "project_tag" {
  description = "Project label, independent of the GCP project_id."
  type        = string
  default     = "IOOS-Cloud-Sandbox"
  nullable    = false
}

variable "subnet_cidr" {
  description = "Explicit IPv4 subnet range; GCP VPC networks have no VPC-wide CIDR."
  type        = string
  default     = "10.0.0.0/24"
  nullable    = false

  validation {
    condition     = can(cidrnetmask(var.subnet_cidr))
    error_message = "Supply a valid IPv4 CIDR, such as 10.0.0.0/24."
  }
}

variable "boot_disk_size_gb" {
  description = "Disposable boot disk capacity in GB. Deleting/replacing the VM deletes ALL guest files."
  type        = number
  default     = 30
  nullable    = false

  validation {
    condition     = var.boot_disk_size_gb >= 20 && floor(var.boot_disk_size_gb) == var.boot_disk_size_gb
    error_message = "Use an integer boot disk size of at least 20 GB for the Rocky image."
  }
}

variable "boot_image" {
  description = "GCP image family or pinned image path; the default is the standard Rocky Linux 10 family."
  type        = string
  default     = "projects/rocky-linux-cloud/global/images/family/rocky-linux-10"
  nullable    = false

  validation {
    condition     = can(regex("^projects/[^/]+/global/images/(family/)?[^/]+$", var.boot_image))
    error_message = "Use projects/IMAGE_PROJECT/global/images/family/FAMILY or projects/IMAGE_PROJECT/global/images/IMAGE."
  }
}
