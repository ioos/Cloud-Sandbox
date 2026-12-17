# Copy to my.tfvars in this directory (ignored by Git). No credentials belong here.
project_id        = "gcp-ioos-sandbox"
preferred_region  = "us-east1"
availability_zone = "us-east1-b"
instance_type     = "e2-micro"
nameprefix        = "rocky10-sandbox"
name_tag          = "Cloud-Sandbox-Rocky10"
project_tag       = "IOOS-Cloud-Sandbox"
subnet_cidr       = "10.0.0.0/24"
boot_disk_size_gb = 30
boot_image        = "projects/rocky-linux-cloud/global/images/family/rocky-linux-10"
nfs_disk_size_gb  = 100
