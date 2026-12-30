# No project here: the provider takes it from GOOGLE_PROJECT, which the action exports from
# gcp-project-id.
provider "google" {
  region = local.region
}
