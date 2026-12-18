
#------------- LOGGING
resource "aws_s3_bucket" "log_bucket" {
  bucket = "${var.vpc_name}-data-bucket-with-versioning-log"

  # ACL to allow S3 log delivery
  acl = "log-delivery-write"

  # Server-side encryption to match current state
  server_side_encryption_configuration {
    rule {
      apply_server_side_encryption_by_default {
        sse_algorithm = "AES256"
      }
    }
  }

  tags = {
    Purpose = "s3 bucket log bucket"
  }
}



resource "aws_s3_bucket" "data_bucket" {
  bucket = "${var.vpc_name}-data-bucket-with-versioning"
  versioning {
    enabled = true
  }

  lifecycle_rule {
    enabled = true
    noncurrent_version_expiration {
        days = "${var.noncurrent_version_expiration_days}"
    }
  }

  # promotion backups written by the gearbox "deploy to prod" step
  # (_deploy_backups/<deploy id>/<key>); they are only needed to roll back a
  # failed promotion, so they must not live forever
  lifecycle_rule {
    id      = "expire-deploy-backups"
    enabled = true
    prefix  = "_deploy_backups/"

    expiration {
      days = "${var.deploy_backups_expiration_days}"
    }

    # the bucket is versioned: expiring the current object only adds a delete
    # marker, the versions below are what actually frees the space
    noncurrent_version_expiration {
      days = "${var.deploy_backups_noncurrent_expiration_days}"
    }
  }

  server_side_encryption_configuration {
    rule {
      apply_server_side_encryption_by_default {
        sse_algorithm = "AES256"
      }
    }
  }

  logging {
    target_bucket = "${aws_s3_bucket.log_bucket.id}"
    target_prefix = "log/"
  }

  cors_rule {
    allowed_headers = ["*"]
    allowed_methods = ["GET","POST"]
    # CORS requires the full URL including protocol so adding it here
    allowed_origins = ["https://${element(var.gearbox_allowed_origins,0)}"]
    expose_headers = ["Access-Control-Allow-Origin","ETag","x-csrf-token","Content-Security-Policy"]
    max_age_seconds = 3000
  }

  tags = { 
    Name        = "${var.vpc_name}-data-bucket-with-versioning"
    Environment = "${var.environment}"
    Purpose     = "${var.purpose}"
  }

}

#------------ RESTRICT PUBLIC ACCESS
resource "aws_s3_bucket_public_access_block" "data_bucket_privacy" {
  bucket = "${aws_s3_bucket.data_bucket.id}"

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

