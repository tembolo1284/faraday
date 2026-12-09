provider "aws" {
  region = "us-east-1"

  default_tags {
    tags = {
      Project   = "Faraday"
      ManagedBy = "Terraform"
      Purpose   = "TerraformState"
    }
  }
}
