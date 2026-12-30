output "bucket_name" {
  description = "The name of the bucket."
  value       = google_storage_bucket.this.name
}

output "bucket_url" {
  description = "The gs:// URL of the bucket."
  value       = google_storage_bucket.this.url
}

output "labels" {
  description = "The labels on the bucket."
  value       = google_storage_bucket.this.effective_labels
}
