#!/bin/bash
#
# Service account (and optionally an IAM role) for the gearbox and gearbox-middleware pods.
#
# Both deployments run as the kubernetes service account gearbox-sa. By default that
# is a plain service account and the pods keep using the static S3 keys of the
# gearbox bot user (S3_AWS_ACCESS_KEY_ID / S3_AWS_SECRET_ACCESS_KEY in their env file).
#
# With "gearbox_irsa": "true" in the manifest global block the service account is
# bound to an IAM role (IAM roles for service accounts), the pods get short-lived
# credentials from it, and the static keys are removed from the env files. The apps
# need no change: boto3 falls back to its default credential chain when the keys are
# empty. The role gets the same access as the bot user (read/write on the gearbox
# bucket) plus sts:AssumeRole on the prod promotion role when staging_data_mode is on.
#
# The role is only created when it does not exist; if its policy has to change later
# (for example when the promotion role is added) edit it in IAM.
#
# Run by kube-roll-all before the gearbox setups, and by each of them when run alone.
# With --drop-keys-only it only removes the static keys (when the service account
# already has its role); the setups use that after they write their env file.
#

source "${GEN3_HOME}/gen3/lib/utils.sh"
gen3_load "gen3/gen3setup"

sa_name="gearbox-sa"

if ! g3k_manifest_lookup .versions.gearbox > /dev/null 2>&1 && ! g3k_manifest_lookup '.versions["gearbox-middleware"]' > /dev/null 2>&1; then
  gen3_log_info "kube-setup-gearbox-sa exiting - neither gearbox nor gearbox-middleware in manifest"
  exit 0
fi

role_arn_of_sa() {
  g3kubectl get sa "$sa_name" -o json 2> /dev/null | jq -r '.metadata.annotations["eks.amazonaws.com/role-arn"] // empty'
}

# remove the static S3 keys from a g3auto env file, and re-sync the secrets if it changed
drop_static_keys() {
  local envFile="$1"
  [[ -f "$envFile" ]] || return 0
  if grep -qE '^S3_AWS_(ACCESS_KEY_ID|SECRET_ACCESS_KEY)=' "$envFile"; then
    local tmp
    tmp="$(mktemp "${XDG_RUNTIME_DIR:-/tmp}/gearbox_env_XXXXXX")" || return 1
    grep -vE '^S3_AWS_(ACCESS_KEY_ID|SECRET_ACCESS_KEY)=' "$envFile" > "$tmp" && cat "$tmp" > "$envFile"
    /bin/rm -f "$tmp"
    gen3_log_info "removed the static S3 keys from $(basename "$envFile")"
    return 10
  fi
  return 0
}

drop_all_static_keys() {
  local changed=false envFile rc
  for envFile in "$(gen3_secrets_folder)/g3auto/gearbox/gearbox.env" "$(gen3_secrets_folder)/g3auto/gearbox-middleware/gearbox-middleware.env"; do
    drop_static_keys "$envFile"
    rc=$?
    [[ $rc -eq 10 ]] && changed=true
    [[ $rc -ne 0 && $rc -ne 10 ]] && return 1
  done
  if [[ "$changed" == "true" ]]; then
    gen3 secrets sync 'gearbox: drop static S3 keys (gearbox_irsa)'
  fi
  return 0
}

# the setups call this after they (re)generate their env file: the keys are only
# dropped once the service account really has a role
if [[ "$1" == "--drop-keys-only" ]]; then
  if g3k_gearbox_irsa_enabled && [[ -n "$(role_arn_of_sa)" ]]; then
    drop_all_static_keys || exit 1
  fi
  exit 0
fi

if ! g3k_gearbox_irsa_enabled; then
  if ! g3kubectl get sa "$sa_name" > /dev/null 2>&1; then
    g3kubectl create sa "$sa_name" || exit 1
  fi
  gen3_log_info "kube-setup-gearbox-sa - gearbox_irsa is not enabled, $sa_name has no IAM role"
  exit 0
fi

vpc_name="$(gen3 api environment)"
role_name="${vpc_name}-${sa_name}-role"
account_id="$(aws sts get-caller-identity --query Account --output text)" || exit 1

if [[ -z "$(role_arn_of_sa)" ]]; then
  if existing_arn="$(aws iam get-role --role-name "$role_name" --query Role.Arn --output text 2> /dev/null)" && [[ -n "$existing_arn" ]]; then
    gen3_log_info "role $role_name already exists, binding $sa_name to it"
    g3kubectl get sa "$sa_name" > /dev/null 2>&1 || g3kubectl create sa "$sa_name" || exit 1
    g3kubectl annotate --overwrite sa "$sa_name" "eks.amazonaws.com/role-arn=$existing_arn" || exit 1
  else
    creds="$(gen3_secrets_folder)/creds.json"
    bucket="$(jq -r '.gearbox.gearbox_match_conditions_bucket_name // empty' < "$creds" 2> /dev/null)"
    if [[ -z "$bucket" ]]; then
      gen3_log_err "kube-setup-gearbox-sa - no .gearbox.gearbox_match_conditions_bucket_name in creds.json, cannot build the role policy"
      exit 1
    fi
    prod_role=""
    if g3k_config_lookup '.gearbox.staging_data_mode' > /dev/null 2>&1; then
      prod_role="$(g3k_config_lookup '.gearbox.prod_promotion_role_arn' 2> /dev/null)"
    fi
    policyFile="$(mktemp "${XDG_RUNTIME_DIR:-/tmp}/gearbox_sa_policy_XXXXXX")" || exit 1
    jq -n --arg bucket "$bucket" --arg prod "$prod_role" '
      {Version: "2012-10-17", Statement: (
        [{Effect: "Allow", Action: ["s3:PutObject", "s3:GetObject", "s3:List*", "s3:Get*"],
          Resource: ["arn:aws:s3:::\($bucket)", "arn:aws:s3:::\($bucket)/*"]}]
        + (if $prod != "" then [{Effect: "Allow", Action: "sts:AssumeRole", Resource: $prod}] else [] end))}' > "$policyFile"
    # gen3 iam-serviceaccount creates the service account too, so a plain one made
    # by an earlier setup has to go first (no pod is created in between)
    if g3kubectl get sa "$sa_name" > /dev/null 2>&1; then
      g3kubectl delete sa "$sa_name" || exit 1
    fi
    if ! gen3 iam-serviceaccount -c "$sa_name" -p "$policyFile" --role-name "$role_name"; then
      /bin/rm -f "$policyFile"
      gen3_log_err "kube-setup-gearbox-sa - gen3 iam-serviceaccount failed for $sa_name"
      # leave a working plain service account behind so the deployments can start
      g3kubectl get sa "$sa_name" > /dev/null 2>&1 || g3kubectl create sa "$sa_name"
      exit 1
    fi
    /bin/rm -f "$policyFile"
  fi
fi
gen3_log_info "kube-setup-gearbox-sa - $sa_name is bound to $(role_arn_of_sa)"

drop_all_static_keys
