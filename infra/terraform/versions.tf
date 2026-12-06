# Per-environment resources outside Azure: the document pipeline on Google Cloud (Task 4,
# "storage") and the environment's MongoDB Atlas cluster. Shared, one-time foundations stay with
# the bootstrap scripts: setup-gcp.sh (APIs, Artifact Registry, the GitHub identity) and
# setup-cloudflare.sh (the Pages project). infra/terraform/apply.sh runs this; infra/up.sh calls it.
terraform {
  required_version = ">= 1.9"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 6.0"
    }
    mongodbatlas = {
      source  = "mongodb/mongodbatlas"
      version = "~> 2.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
  # The bucket and prefix come from apply.sh: gs://<project>-tfstate, prefix unicloud/<env>
  backend "gcs" {}
}

provider "google" {
  project = var.project_id
  region  = var.region
}

# Reads MONGODB_ATLAS_CLIENT_ID and MONGODB_ATLAS_CLIENT_SECRET (an Atlas service account) from the
# environment. Never put them in a file in the repo.
provider "mongodbatlas" {}