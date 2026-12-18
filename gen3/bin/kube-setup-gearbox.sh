#!/bin/bash
#
# Deploy the metdata service.
#

source "${GEN3_HOME}/gen3/lib/utils.sh"
gen3_load "gen3/gen3setup"

setup_database() {
  gen3_log_info "setting up gearbox service ..."

  # `gen3 db setup gearbox` (also run by kube-setup-gearbox-middleware when no database
  # exists yet) syncs a gearbox-g3auto secret that holds only dbcreds.json, so look for
  # the files this service needs rather than just for the secret.
  if g3kubectl get secret gearbox-g3auto -o json 2> /dev/null | jq -e '.data["gearbox.env"] and .data["base64Authz.txt"]' > /dev/null 2>&1; then
    gen3_log_info "gearbox-g3auto secret already configured"
    return 0
  fi
  if [[ -n "$JENKINS_HOME" || ! -f "$(gen3_secrets_folder)/creds.json" ]]; then
    gen3_log_err "skipping db setup in non-adminvm environment"
    return 0
  fi
  # Setup .env file that gearbox-service consumes
  if [[ ! -f "$secretsFolder/gearbox.env" || ! -f "$secretsFolder/base64Authz.txt" ]]; then
    local secretsFolder="$(gen3_secrets_folder)/g3auto/gearbox"
    if [[ ! -f "$secretsFolder/dbcreds.json" ]]; then
      if ! gen3 db setup gearbox; then
        gen3_log_err "Failed setting up database for gearbox service"
        return 1
      fi
    fi
    if [[ ! -f "$secretsFolder/dbcreds.json" ]]; then
      gen3_log_err "dbcreds not present in Gen3Secrets/"
      return 1
    fi

    # go ahead and rotate the password whenever we regen this file
    local password="$(gen3 random)"
    cat - > "$secretsFolder/gearbox.env" <<EOM
DEBUG=0
DB_HOST=$(jq -r .db_host < "$secretsFolder/dbcreds.json")
DB_USER=$(jq -r .db_username < "$secretsFolder/dbcreds.json")
DB_PASSWORD=$(jq -r .db_password < "$secretsFolder/dbcreds.json")
DB_DATABASE=$(jq -r .db_database < "$secretsFolder/dbcreds.json")

# READ FROM $GEN3_SECRETS_HOME/creds.json & use jq to read
S3_BUCKET_NAME=$(jq -r .gearbox.gearbox_match_conditions_bucket_name < "$GEN3_SECRETS_HOME/creds.json")
S3_AWS_ACCESS_KEY_ID=$(jq -r .gearbox.gearbox_bucket_aws_key_id < "$GEN3_SECRETS_HOME/creds.json")
S3_AWS_SECRET_ACCESS_KEY=$(jq -r .gearbox.gearbox_bucket_aws_access_key < "$GEN3_SECRETS_HOME/creds.json")

ADMIN_LOGINS=gateway:$password
EOM
    if g3k_config_lookup '.gearbox.staging_data_mode' >/dev/null 2>&1; then
      if s3_prod_bucket_name=$(g3k_config_lookup '.gearbox.s3_prod_bucket_name' 2>/dev/null) \
        && prod_promotion_role_arn=$(g3k_config_lookup '.gearbox.prod_promotion_role_arn' 2>/dev/null); then

        # Only append if both values are non-empty
        if [[ -n "$s3_prod_bucket_name" && -n "$prod_promotion_role_arn" ]]; then
          echo "S3_PROD_BUCKET_NAME=$s3_prod_bucket_name" >> "$secretsFolder/gearbox.env"
          echo "PROD_PROMOTION_ROLE_ARN=$prod_promotion_role_arn" >> "$secretsFolder/gearbox.env"
        else
          gen3_log_warn "staging_data_mode enabled but prod bucket/role values are empty"
        fi

      else
        gen3_log_warn "staging_data_mode enabled but prod bucket/role keys missing in manifest"
      fi
    fi

    # make it easy for nginx to get the Authorization header ...
    echo -n "gateway:$password" | base64 > "$secretsFolder/base64Authz.txt"
  fi
  gen3 secrets sync 'setup gearbox-g3auto secrets'
}

# gearbox (matching) only serves the admin / data-preparation tools. It is deployed
# only while those are enabled (global.enable_admin_tools, see g3k_admin_tools_enabled).
# When they are switched off, do not deploy it and remove a previously deployed one,
# otherwise the revproxy (which routes to every service that exists in the cluster)
# keeps sending /gearbox/ to it. Secrets, the database and gearbox-middleware (which
# owns the schema migrations) are left alone.
if ! g3k_admin_tools_enabled; then
  gen3_log_info "kube-setup-gearbox - global.enable_admin_tools is false, gearbox is not deployed"
  removed=false
  for resource in hpa/gearbox-deployment deployment/gearbox-deployment service/gearbox-service; do
    if g3kubectl get "$resource" > /dev/null 2>&1; then
      gen3_log_warn "kube-setup-gearbox - removing $resource (admin tools are disabled)"
      g3kubectl delete "$resource" && removed=true
    fi
  done
  # kube-roll-all runs the revproxy setup itself after this
  if [[ "$removed" == "true" && -z "$GEN3_ROLL_ALL" ]]; then
    gen3 kube-setup-revproxy
  fi
  exit 0
fi

if ! g3k_manifest_lookup .versions.gearbox 2> /dev/null; then
  gen3_log_info "kube-setup-gearbox exiting - gearbox service not in manifest"
  exit 0
fi

if ! setup_database; then
  gen3_log_err "kube-setup-gearbox bailing out - database failed setup"
  exit 1
fi

if [[ -f "$(gen3_secrets_folder)/creds.json" ]]; then
  echo "Creating gearbox portal configs and merging from $(gen3_secrets_folder)/creds.json"
  S3_BUCKET_NAME=$(jq -r .gearbox.gearbox_match_conditions_bucket_name < "$GEN3_SECRETS_HOME/creds.json")
  # Create gitops.json for gearbox frontend
  hostname="$(gen3 api hostname)"
  gitops_path="$HOME/cdis-manifest/$hostname/portal"
  # create portal DIR if it doesn't exists
  if [[ ! -d "$gitops_path" ]]; then
    echo "Creating portal directory"
    mkdir "$gitops_path"
  fi
  if [[ ! -f "$gitops_path/gitops.json" ]]; then
    echo "Creating GEARBOx gitops.json"
    touch "$gitops_path/gitops.json"
    cat - > "$gitops_path/gitops.json" <<EOM
{
  "s3_bucket": "https://$S3_BUCKET_NAME.s3.amazonaws.com"
}
EOM
  fi
fi


# The gearbox-config secret is a collection of arbitrary files at <manifest dir>/gearbox
# Today, we only care about that secret if the directory exists. See gearbox-deploy and that
# this secret will be marked as optional for the pod, so it is OK if this secret is not created.
if [ -d "$(dirname $(g3k_manifest_path))/gearbox" ]; then
  if g3kubectl get secrets gearbox-config > /dev/null 2>&1; then
    # We want to re-create this on every setup to pull the latest state.
    g3kubectl delete secret gearbox-config
  fi
fi

# Sync the manifest config from manifest.json (or manifests/gearbox.json) to the k8s config map.
# This may not actually create the manifest-gearbox config map if the user did not specify any gearbox
# keys in their manifest configuration.
# service account (and IAM role when global.gearbox_irsa is true); roll all does this itself
[[ -z "$GEN3_ROLL_ALL" ]] && { gen3 kube-setup-gearbox-sa || exit 1; }
# no static S3 keys in the env file once the pods have a role
gen3 kube-setup-gearbox-sa --drop-keys-only || exit 1

[[ -z "$GEN3_ROLL_ALL" ]] && gen3 gitops configmaps


gen3 roll gearbox
g3kubectl apply -f "${GEN3_HOME}/kube/services/gearbox/gearbox-service.yaml"

if [[ -z "$GEN3_ROLL_ALL" ]]; then
  gen3 kube-setup-networkpolicy
  gen3 kube-setup-revproxy
fi

gen3_log_info "The gearbox service has been deployed onto the kubernetes cluster"
gen3_log_info "test with: curl https://commons-host/gearbox/_status"
