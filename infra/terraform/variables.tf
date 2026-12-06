variable "env" {
  description = "Environment name: staging, prod or drill"
  type        = string
}

variable "project_id" {
  description = "Google Cloud project that setup-gcp.sh prepared"
  type        = string
}

variable "region" {
  description = "us-central1: Cloud Storage's free tier covers only a few US regions"
  type        = string
  default     = "us-central1"
}

variable "portal_url" {
  description = "The portal's https origin; the only site allowed to upload into the incoming bucket"
  type        = string
}

variable "check_health_path" {
  description = "Path the document-check probes call; / for the placeholder image"
  type        = string
  default     = "/"
}

variable "create_atlas" {
  description = "Create this environment's MongoDB Atlas project, free cluster and user"
  type        = bool
  default     = true
}

variable "atlas_org_id" {
  description = "Atlas organization ID (Organization Settings)"
  type        = string
  default     = ""
}

variable "atlas_region" {
  description = "Atlas name of Google Cloud's Belgium region"
  type        = string
  default     = "WESTERN_EUROPE"
}