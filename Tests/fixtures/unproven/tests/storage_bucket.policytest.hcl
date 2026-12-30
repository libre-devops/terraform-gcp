policytest {
  targets = ["storage_bucket.policy.hcl"]
}

resource "google_storage_bucket" "public_access_prevented" {
  attrs = {
    public_access_prevention = "enforced"
  }
}
