output "snapshot_bucket" {
  description = "Bucket the observer reads its limits file from and publishes snapshots to."
  value       = aws_s3_bucket.snapshot.id
}

output "coinbase_secret_arn" {
  description = "Secret that holds the Coinbase View-only key."
  value       = aws_secretsmanager_secret.coinbase.arn
}

output "repository_urls" {
  description = "Registry addresses of the two watcher images."
  value       = { for name, repository in aws_ecr_repository.desk : name => repository.repository_url }
}

output "instance_id" {
  description = "The observer host, reached through SSM only."
  value       = aws_instance.observer.id
}
