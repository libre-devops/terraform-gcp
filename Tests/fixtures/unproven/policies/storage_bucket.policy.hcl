# tfpolicy test passes this folder. The policy action fails it, because no test breaks the policy.
policy {
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "8.12.0"
    }
  }
}

resource_policy "google_storage_bucket" "public_access_prevention" {
  enforcement_level = "advisory"

  enforce {
    condition     = attrs.public_access_prevention == "enforced"
    error_message = "Set public_access_prevention to enforced, so that the bucket refuses a grant that makes it public."
  }
}
