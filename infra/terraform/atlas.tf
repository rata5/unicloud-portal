# One free M0 cluster per environment. Atlas allows one M0 per project, so each environment
# gets its own project. Atlas offers no free backups for M0: see the dump job in Task 5.
resource "mongodbatlas_project" "env" {
  count  = var.create_atlas ? 1 : 0
  name   = "unicloud-${var.env}"
  org_id = var.atlas_org_id
}

resource "mongodbatlas_advanced_cluster" "env" {
  count        = var.create_atlas ? 1 : 0
  project_id   = mongodbatlas_project.env[0].id
  name         = "unicloud-${var.env}"
  cluster_type = "REPLICASET"

  replication_specs = [
    {
      region_configs = [
        {
          provider_name         = "TENANT"
          backing_provider_name = "GCP"
          region_name           = var.atlas_region
          priority              = 7
          electable_specs = {
            instance_size = "M0"
          }
        }
      ]
    }
  ]
}

resource "random_password" "mongo" {
  count   = var.create_atlas ? 1 : 0
  length  = 32
  special = false
}

# Only the portal writes, and only to the unicloud database
resource "mongodbatlas_database_user" "portal" {
  count              = var.create_atlas ? 1 : 0
  project_id         = mongodbatlas_project.env[0].id
  username           = "portal-${var.env}"
  password           = random_password.mongo[0].result
  auth_database_name = "admin"

  roles {
    role_name     = "readWrite"
    database_name = "unicloud"
  }

  scopes {
    name = mongodbatlas_advanced_cluster.env[0].name
    type = "CLUSTER"
  }
}

# Container Apps on the consumption plan has no fixed outbound address, so the list cannot be
# narrowed to it; the password and TLS protect the cluster. The security engineer reviews this.
resource "mongodbatlas_project_ip_access_list" "anywhere" {
  count      = var.create_atlas ? 1 : 0
  project_id = mongodbatlas_project.env[0].id
  cidr_block = "0.0.0.0/0"
  comment    = "Azure Container Apps (no fixed outbound IP)"
}

output "mongodb_uri" {
  sensitive = true
  value = var.create_atlas ? format("mongodb+srv://%s:%s@%s/unicloud?retryWrites=true&w=majority",
    mongodbatlas_database_user.portal[0].username,
    random_password.mongo[0].result,
    trimprefix(mongodbatlas_advanced_cluster.env[0].connection_strings.standard_srv, "mongodb+srv://")
  ) : ""
}