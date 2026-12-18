
variable "vpc_name" {
}

variable "bucket_name" {
}

variable "bucket_access_arns" {
  description = "When gearbox bot has to access another bucket that wasn't created by the VPC module"
  type        = "list"
  default     = []
}

variable "is_gearbox_staging" {
  default = false
}

variable "is_gearbox_prod" {
  default = false
}

variable "prod_promotion_role_arn" {
  default     = ""
  description = "Role ARN in PROD that staging can assume. Null in prod."
}

variable "staging_account_id" {
  default     = ""
  description = "Role ARN in PROD that staging can assume. Null in prod."
}

variable "staging_bot_user_name" {
  default     = ""
  description = "Name of the staging gearbox bot IAM user (<staging vpc_name>_gearbox-bot). When set, only that user can assume the promotion role; when empty the whole staging account is trusted."
}

variable "promotion_object_keys" {
  type        = "list"
  description = "Objects in the prod bucket that the promotion role may overwrite (must match the S3_BUCKET_*_KEY_NAME defaults of gearbox)"
  default     = ["match_conditions.json", "match_form.json", "important_questions.json", "gearbox_studies.json", "eligibility_criteria.json"]
}

variable "staging_bucket_name" {
  description = "Name of the staging S3 bucket that the prod promotion role needs read access to"
  default     = ""
}





