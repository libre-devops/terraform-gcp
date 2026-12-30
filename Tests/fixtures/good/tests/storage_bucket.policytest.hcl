policytest {
  targets = ["storage_bucket.policy.hcl"]
}

resource "google_storage_bucket" "public_access_prevented" {
  attrs = {
    public_access_prevention = "enforced"
  }
}

resource "google_storage_bucket" "public_access_inherited" {
  expect_failure = true
  attrs = {
    public_access_prevention = "inherited"
  }
}
