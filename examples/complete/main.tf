locals {
  region = lookup(var.regions, var.loc, "europe-west2")
  name   = "bkt-${var.short}-${var.loc}-${terraform.workspace}-002-${random_string.suffix.result}"

  # deployed_branch and deployed_repo are left out when empty, as they are outside CI. A label value
  # holds lower case letters, digits, underscores and hyphens, 63 characters at most, so anything
  # else in a branch name or a repository URL becomes a hyphen and the value is cut to fit: a
  # branch name should never be what fails a plan.
  labels = { for k, v in {
    environment     = terraform.workspace
    managed_by      = "terraform"
    deployed_branch = var.deployed_branch
    deployed_repo   = var.deployed_repo
  } : k => substr(replace(lower(v), "/[^a-z0-9_-]+/", "-"), 0, 63) if v != "" }
}

# Bucket names are shared by the whole of Google Cloud, so the name ends in a random suffix.
resource "random_string" "suffix" {
  length  = 6
  special = false
  upper   = false
}

# An empty bucket, which costs nothing. Access is by IAM only (uniform bucket-level access), no
# grant can make it public, and versioning keeps what is overwritten or deleted. It carries the git
# context the action exports, as labels.
resource "google_storage_bucket" "this" {
  name     = local.name
  location = upper(local.region)

  storage_class               = "STANDARD"
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  labels                      = local.labels

  versioning {
    enabled = true
  }

  # A deleted object can be brought back for seven days.
  soft_delete_policy {
    retention_duration_seconds = 604800
  }

  # Versions that are no longer the live one do not pile up for ever.
  lifecycle_rule {
    condition {
      days_since_noncurrent_time = var.noncurrent_version_days
    }
    action {
      type = "Delete"
    }
  }
}
