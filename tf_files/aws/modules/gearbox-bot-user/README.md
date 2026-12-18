# TL;DR

Terraform module that creates an user to access a data-bucket:

* a single user and its key

and, for GEARBOx, the pieces of the staging to prod data promotion (below).

This module should not be ran alone. It is part of the VPC module.

# GEARBOx promotion (staging bucket to prod bucket)

The "deploy to prod" step of gearbox-matching (`POST /gearbox/deploy-prod-data`) copies five
JSON files from the staging data bucket (`<staging vpc>-data-bucket-with-versioning`) to the
prod data bucket. The gearbox bot user of the **staging** account assumes a role in the **prod**
account and does the copy with it. The prod gearbox-middleware notices the new files by itself
(it polls the bucket, see its README).

## What exists where

| | staging account | prod account |
|---|---|---|
| Terraform flag | `is_gearbox_staging = true` | `is_gearbox_prod = true` |
| bot user | `<vpc>_gearbox-bot`, with an inline policy allowing `sts:AssumeRole` on the prod role (`prod_promotion_role_arn`) | (its own bot user, no promotion rights) |
| role | none | `<vpc>-staging-promote-to-prod-role`, with policy `<vpc>-staging-promote-to-prod-policy` |
| bucket policy | lets the prod role read the staging bucket (`allow_prod_role_read`) | none |
| bucket lifecycle | `_deploy_backups/` rule | `_deploy_backups/` rule (promotion backups are written here) |

The prod role may: read the prod bucket, **put** only the five promoted objects
(`promotion_object_keys`) and `_deploy_backups/*`, **delete** only under `_deploy_backups/*`, and
read the staging bucket. Each promotion copies the current prod files to
`_deploy_backups/<deploy id>/`, copies the staging files over them, and deletes the backups; a
failed copy restores them. Leftovers expire through the lifecycle rule
(`deploy_backups_expiration_days`, default 30, then `deploy_backups_noncurrent_expiration_days`, default 7).

## Setting up a new pair of environments (Terraform)

Order matters because staging needs the prod role ARN.

1. **Prod** commons variables: `is_gearbox_prod = true`, `staging_account_id = "<staging account id>"`,
   `staging_bucket_name = "<staging vpc>-data-bucket-with-versioning"`, and
   `staging_bot_user_name = "<staging vpc>_gearbox-bot"` so that only that user (not the whole staging
   account) can assume the role. Apply, then note the output `gearbox-bot-prod_promotion_role_arn`.
2. **Staging** commons variables: `is_gearbox_staging = true`, `prod_promotion_role_arn = "<the arn from step 1>"`. Apply.
3. Staging manifest, top level `gearbox` block (read by `gen3 kube-setup-gearbox` into `gearbox.env`):
   `"staging_data_mode": true`, `"s3_prod_bucket_name": "<prod bucket>"`, `"prod_promotion_role_arn": "<arn>"`. Roll gearbox.
4. Check with the read-only steps below.

If the staging bot user is ever replaced, rewrite the trust of the prod role: IAM stores a user principal
as its unique id, so a recreated user with the same name is not trusted any more.
When the pods use an IAM role instead of the bot user (`gearbox_irsa`, see `gen3 kube-setup-gearbox-sa`),
set `staging_promotion_principal_arn` to that role's ARN instead of `staging_bot_user_name`.

## Existing environments with a stale Terraform state (CLI)

The gearbox dev and prod states are not safe to apply (plans show large destroys), so the changes above were
applied by hand on the prod VM on 2026-12-18. Use the same files when an environment needs them again.
`<...>` are placeholders; keep the JSON files next to the notes of the environment.

*Lifecycle* (`put-bucket-lifecycle-configuration` replaces everything: start from `get-bucket-lifecycle-configuration` and keep the existing rules):

```json
{"Rules": [
  {"ID": "<existing rule, unchanged>", "...": "..."},
  {"ID": "expire-deploy-backups", "Status": "Enabled", "Filter": {"Prefix": "_deploy_backups/"},
   "Expiration": {"Days": 30}, "NoncurrentVersionExpiration": {"NoncurrentDays": 7}}
]}
```
```
aws s3api put-bucket-lifecycle-configuration --bucket <prod bucket> --lifecycle-configuration file://lifecycle.json
```

*Role permissions* (`aws iam create-policy-version --policy-arn <policy arn> --policy-document file://policy.json --set-as-default`;
IAM keeps 5 versions, delete an old non-default one first if needed):

```json
{"Version": "2012-10-17", "Statement": [
  {"Effect": "Allow", "Action": ["s3:ListBucket"], "Resource": "arn:aws:s3:::<prod bucket>"},
  {"Effect": "Allow", "Action": ["s3:GetObject", "s3:GetObjectVersion"], "Resource": "arn:aws:s3:::<prod bucket>/*"},
  {"Effect": "Allow", "Action": ["s3:PutObject"], "Resource": [
    "arn:aws:s3:::<prod bucket>/match_conditions.json", "arn:aws:s3:::<prod bucket>/match_form.json",
    "arn:aws:s3:::<prod bucket>/important_questions.json", "arn:aws:s3:::<prod bucket>/gearbox_studies.json",
    "arn:aws:s3:::<prod bucket>/eligibility_criteria.json", "arn:aws:s3:::<prod bucket>/_deploy_backups/*"]},
  {"Effect": "Allow", "Action": ["s3:DeleteObject"], "Resource": "arn:aws:s3:::<prod bucket>/_deploy_backups/*"},
  {"Effect": "Allow", "Action": ["s3:GetObject", "s3:GetObjectVersion", "s3:ListBucket"],
   "Resource": ["arn:aws:s3:::<staging bucket>", "arn:aws:s3:::<staging bucket>/*"]}
]}
```

*Trust* (`aws iam update-assume-role-policy --role-name <role> --policy-document file://trust.json`, do this last):

```json
{"Version": "2012-10-17", "Statement": [{"Effect": "Allow",
  "Principal": {"AWS": "arn:aws:iam::<staging account id>:user/<staging vpc>_gearbox-bot"}, "Action": "sts:AssumeRole"}]}
```

Before changing anything save the current policy version id, the trust document and the lifecycle configuration.
Roll back with `aws iam set-default-policy-version --version-id <old>`, the saved trust file, and the saved lifecycle file.

## Checks (read-only, run on the staging admin VM)

Load the bot user's keys from `g3auto/gearbox/gearbox.env` into `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` (never print them), then:

1. `aws sts assume-role --role-arn <prod role arn> --role-session-name check` works; the staging VM's own admin role must be refused.
2. With the temporary credentials from step 1: `aws s3api head-object` succeeds on a staging key with `--version-id` (what the pinned copy needs) and on a prod key.
3. Optional write check under the backup prefix only: `aws s3api copy-object --bucket <prod bucket> --key _deploy_backups/iam-check/x.json --copy-source <prod bucket>/match_form.json`, then `delete-object` on it. A put on any other key must give `AccessDenied`.
