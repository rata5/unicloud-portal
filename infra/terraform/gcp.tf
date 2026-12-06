locals {
  incoming   = "${var.project_id}-incoming-${var.env}"
  documents  = "${var.project_id}-documents-${var.env}"
  service    = "document-check-${var.env}"
  deployer   = "github-deployer@${var.project_id}.iam.gserviceaccount.com"
  disposable = var.env != "prod"
}

data "google_project" "this" {
  project_id = var.project_id
}

# Browsers upload here with signed URLs; document-check moves accepted files on. Private, one
# region, emptied after a day, no soft delete (nothing here needs to come back).
resource "google_storage_bucket" "incoming" {
  name                        = local.incoming
  location                    = upper(var.region)
  storage_class               = "STANDARD"
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = local.disposable

  soft_delete_policy {
    retention_duration_seconds = 0
  }

  lifecycle_rule {
    condition {
      age = 1
    }
    action {
      type = "Delete"
    }
  }

  cors {
    origin          = [var.portal_url]
    method          = ["PUT"]
    response_header = ["Content-Type", "x-goog-content-length-range", "x-goog-meta-kind"]
    max_age_seconds = 3600
  }
}

# Accepted documents. Soft delete keeps a deleted or overwritten object for 7 days, so it can be
# restored (Task 5).
resource "google_storage_bucket" "documents" {
  name                        = local.documents
  location                    = upper(var.region)
  storage_class               = "STANDARD"
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = local.disposable

  soft_delete_policy {
    retention_duration_seconds = 604800
  }
}

# MongoDB dumps (Task 5): private, deleted after 35 days. The backup job writes with an identity
# of its own (guide, Task 5); this file gives no one access
resource "google_storage_bucket" "backups" {
  name                        = "${var.project_id}-backups-${var.env}"
  location                    = upper(var.region)
  storage_class               = "STANDARD"
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = local.disposable

  lifecycle_rule {
    condition {
      age = 35
    }
    action {
      type = "Delete"
    }
  }
}

resource "google_service_account" "portal" {
  account_id   = "portal-${var.env}"
  display_name = "UniCloud portal (${var.env}): uploads and downloads"
}

resource "google_service_account" "checker" {
  account_id   = "document-check-${var.env}"
  display_name = "document-check (${var.env}): checks uploads"
}

resource "google_storage_bucket_iam_member" "portal_uploads" {
  bucket = google_storage_bucket.incoming.name
  role   = "roles/storage.objectCreator"
  member = "serviceAccount:${google_service_account.portal.email}"
}

resource "google_storage_bucket_iam_member" "portal_downloads" {
  bucket = google_storage_bucket.documents.name
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${google_service_account.portal.email}"
}

resource "google_storage_bucket_iam_member" "checker_incoming" {
  bucket = google_storage_bucket.incoming.name
  role   = "roles/storage.objectUser"
  member = "serviceAccount:${google_service_account.checker.email}"
}

resource "google_storage_bucket_iam_member" "checker_documents" {
  bucket = google_storage_bucket.documents.name
  role   = "roles/storage.objectUser"
  member = "serviceAccount:${google_service_account.checker.email}"
}

resource "google_project_iam_member" "checker_receives_events" {
  project = var.project_id
  role    = "roles/eventarc.eventReceiver"
  member  = "serviceAccount:${google_service_account.checker.email}"
}

resource "google_service_account_iam_member" "deployer_runs_as_checker" {
  service_account_id = google_service_account.checker.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${local.deployer}"
}

resource "google_service_account_iam_member" "pubsub_signs_for_checker" {
  service_account_id = google_service_account.checker.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "serviceAccount:service-${data.google_project.this.number}@gcp-sa-pubsub.iam.gserviceaccount.com"
}

# Internal only, 0 to 3 instances. max_instance_count is a real limit on spending (Task 6).
resource "google_cloud_run_v2_service" "check" {
  name                = local.service
  location            = var.region
  ingress             = "INGRESS_TRAFFIC_INTERNAL_ONLY"
  deletion_protection = !local.disposable

  template {
    service_account                  = google_service_account.checker.email
    timeout                          = "300s"
    max_instance_request_concurrency = 8

    scaling {
      min_instance_count = 0
      max_instance_count = 3
    }

    containers {
      # Placeholder until functions/document-check exists; the pipeline deploys the real image
      image = "us-docker.pkg.dev/cloudrun/container/hello"

      resources {
        limits = {
          cpu    = "1"
          memory = "512Mi"
        }
      }

      # Self-healing on Cloud Run (Task 3): traffic only after the startup probe passes,
      # a restart after three failed liveness checks in a row
      startup_probe {
        initial_delay_seconds = 0
        timeout_seconds       = 2
        period_seconds        = 3
        failure_threshold     = 10
        http_get {
          path = var.check_health_path
        }
      }

      liveness_probe {
        timeout_seconds   = 3
        period_seconds    = 30
        failure_threshold = 3
        http_get {
          path = var.check_health_path
        }
      }
    }
  }

  lifecycle {
    # The pipeline (infra/deploy-function.sh) owns the image and its settings
    ignore_changes = [
      template[0].containers[0].image,
      template[0].containers[0].env,
      client,
      client_version,
    ]
  }
}

resource "google_cloud_run_v2_service_iam_member" "checker_invokes" {
  location = google_cloud_run_v2_service.check.location
  name     = google_cloud_run_v2_service.check.name
  role     = "roles/run.invoker"
  member   = "serviceAccount:${google_service_account.checker.email}"
}

# Every new object in the incoming bucket starts document-check (Pub/Sub carries the event)
resource "google_eventarc_trigger" "check" {
  name            = local.service
  location        = var.region
  service_account = google_service_account.checker.email

  matching_criteria {
    attribute = "type"
    value     = "google.cloud.storage.object.v1.finalized"
  }

  matching_criteria {
    attribute = "bucket"
    value     = google_storage_bucket.incoming.name
  }

  destination {
    cloud_run_service {
      service = google_cloud_run_v2_service.check.name
      region  = var.region
    }
  }

  depends_on = [
    google_project_iam_member.checker_receives_events,
    google_cloud_run_v2_service_iam_member.checker_invokes,
  ]
}

output "incoming_bucket" {
  value = google_storage_bucket.incoming.name
}

output "documents_bucket" {
  value = google_storage_bucket.documents.name
}

output "portal_service_account" {
  value = google_service_account.portal.email
}