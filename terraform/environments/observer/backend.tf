terraform {
  backend "s3" {
    bucket       = "faraday-tfstate-41fa72a208f1de0b2976971e8d"
    key          = "observer/terraform.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}
