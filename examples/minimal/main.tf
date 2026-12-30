locals {
  region = lookup(var.regions, var.loc, "europe-west2")
  name   = "bkt-${var.short}-${var.loc}-${terraform.workspace}-001-${random_string.suffix.result}"
}

# Bucket names are shared by the whole of Google Cloud, so the name ends in a random suffix.
resource "random_string" "suffix" {
  length  = 6
  special = false
  upper   = false
}

# An empty bucket, which costs nothing. Access is by IAM only (uniform bucket-level access), no
# grant can make it public, and versioning keeps what is overwritten or deleted.
resource "google_storage_bucket" "this" {
  name     = local.name
  location = upper(local.region)

  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"

  versioning {
    enabled = true
  }
}
