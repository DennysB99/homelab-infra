# State encryption. Only OpenTofu reads .tofu files; Terraform can't encrypt local state.
# The passphrase is terraform.state_passphrase in secrets.yaml; ./tofu.sh passes it in.
variable "state_passphrase" {
  type        = string
  sensitive   = true
  description = "Encrypts terraform.tfstate and saved plans"
}

terraform {
  encryption {
    key_provider "pbkdf2" "main" {
      passphrase = var.state_passphrase
    }

    method "aes_gcm" "main" {
      keys = key_provider.pbkdf2.main
    }

    state {
      method   = method.aes_gcm.main
      enforced = true
    }

    plan {
      method   = method.aes_gcm.main
      enforced = true
    }
  }
}
