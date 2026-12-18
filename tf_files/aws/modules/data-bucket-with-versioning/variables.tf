variable "vpc_name" {
  # default "something"
}

variable "environment" {
  # value for 'Environment' key to tag the new resources with
}

variable "purpose" {
  default = "data bucket"
}

variable "bucket_lifecycle_filter_prefix" {
  default = ""
}
variable "noncurrent_version_expiration_days" {
  default = 180
}

variable "deploy_backups_expiration_days" {
  description = "Days after which promotion backups under _deploy_backups/ are deleted"
  default     = 30
}

variable "deploy_backups_noncurrent_expiration_days" {
  description = "Days after which the old versions of expired promotion backups under _deploy_backups/ are deleted"
  default     = 7
}

variable "gearbox_allowed_origins" {
  # value for CORS allowed origins for gearbox S3 bucket 
  type = "list"
  default = []
}
