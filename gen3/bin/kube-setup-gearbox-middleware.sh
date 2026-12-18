#!/bin/bash
#
# Deploy the metdata service.
#

source "${GEN3_HOME}/gen3/lib/utils.sh"
gen3_load "gen3/gen3setup"


setup_gearbox_middle() {
  if g3kubectl describe secret gearbox-middleware-g3auto > /dev/null 2>&1; then
    gen3_log_info "gearbox-middleware-g3auto secret already configured"
    return 0
  fi
  

  if [[ ! -f "$secretsFolder/gearbox-middleware.env" || ! -f "$secretsFolder/base64Authz.txt" ]]; then
    local secretsFolder="$(gen3_secrets_folder)/g3auto/gearbox-middleware"

    mkdir -m 0700 -p "$secretsFolder"
    # go ahead and rotate the password whenever we regen this file
    local password="$(gen3 random)"

    local creds_src="$(gen3_secrets_folder)/creds.json"
    if [[ -f "$creds_src" ]]; then

    # Database credentials: creds.json .gearbox (existing commons) or, when that has
    # none, the g3auto/gearbox/dbcreds.json written by `gen3 db setup gearbox`.
    # gearbox-middleware owns the schema and runs in every environment while
    # gearbox (matching, which used to create the database) does not, so create the
    # database here when nobody has yet.
    local db_host db_username db_password db_database db_key
    local dbcreds="$(gen3_secrets_folder)/g3auto/gearbox/dbcreds.json"
    if [[ -z "$(jq -r '.gearbox.db_host // empty' < "$creds_src")" ]]; then
      if [[ ! -f "$dbcreds" ]]; then
        gen3_log_info "no gearbox database credentials yet - creating the database (gen3 db setup gearbox)"
        if ! gen3 db setup gearbox; then
          gen3_log_err "Failed setting up the database for gearbox"
          return 1
        fi
      fi
      if [[ ! -f "$dbcreds" ]]; then
        gen3_log_err "$dbcreds not present after gen3 db setup gearbox"
        return 1
      fi
      db_host="$(jq -r '.db_host // empty' < "$dbcreds")"
      db_username="$(jq -r '.db_username // empty' < "$dbcreds")"
      db_password="$(jq -r '.db_password // empty' < "$dbcreds")"
      db_database="$(jq -r '.db_database // empty' < "$dbcreds")"
    else
      db_host="$(jq -r '.gearbox.db_host // empty' < "$creds_src")"
      db_username="$(jq -r '.gearbox.db_username // empty' < "$creds_src")"
      db_password="$(jq -r '.gearbox.db_password // empty' < "$creds_src")"
      db_database="$(jq -r '.gearbox.db_database // empty' < "$creds_src")"
    fi
    # a missing value would otherwise end up as the string "null" in the secret
    for db_key in db_host db_username db_password db_database; do
      if [[ -z "${!db_key}" ]]; then
        gen3_log_err "gearbox database setting $db_key is empty (from $creds_src or $dbcreds)"
        return 1
      fi
    done

    # Parse the manifest values as booleans. jq -e exits non-zero for false/null,
    # but the string "false" would exit 0, so compare the printed value instead.
    local enable_phi_value bypass_iq_value
    enable_phi_value="$(g3k_config_lookup '.global.enable_phi' 2> /dev/null | tr '[:upper:]' '[:lower:]')"
    if [[ "$enable_phi_value" == "true" ]]; then
      ENABLE_PHI=True
    else
      ENABLE_PHI=False
    fi

    # Previously hardcoded to True; keep that as the default, allow
    # "bypass_important_questions": false in the manifest global block.
    bypass_iq_value="$(g3k_config_lookup '.global.bypass_important_questions' 2> /dev/null | tr '[:upper:]' '[:lower:]')"
    if [[ "$bypass_iq_value" == "false" ]]; then
      BYPASS_IMPORTANT_QUESTIONS=False
    else
      BYPASS_IMPORTANT_QUESTIONS=True
    fi

    cat - > "$secretsFolder/gearbox-middleware.env" <<EOM
DB_HOST=$db_host
DB_USER=$db_username
DB_PASSWORD=$db_password
DB_DATABASE=$db_database
ADMIN_LOGINS=gateway:$password
# READ FROM $GEN3_SECRETS_HOME/creds.json & use jq to read
S3_BUCKET_NAME=$(jq -r .gearbox.gearbox_match_conditions_bucket_name < "$GEN3_SECRETS_HOME/creds.json")
S3_AWS_ACCESS_KEY_ID=$(jq -r .gearbox.gearbox_bucket_aws_key_id < "$GEN3_SECRETS_HOME/creds.json")
S3_AWS_SECRET_ACCESS_KEY=$(jq -r .gearbox.gearbox_bucket_aws_access_key < "$GEN3_SECRETS_HOME/creds.json")
ENABLE_PHI=$ENABLE_PHI
BYPASS_IMPORTANT_QUESTIONS=$BYPASS_IMPORTANT_QUESTIONS
GEOAPIFY_API_KEY=$(jq -r '."gearbox-middleware".geoapify_api_key // ""' < "$creds_src")
EOM

    else
      gen3_log_err "Required file $creds_src not found"
      return 1
    fi

    # make it easy for nginx to get the Authorization header ...
    echo -n "gateway:$password" | base64 > "$secretsFolder/base64Authz.txt"
  fi
  gen3 secrets sync 'setup gearbox-middleware-g3auto secrets'
}

if ! g3k_manifest_lookup '.versions["gearbox-middleware"]' 2> /dev/null; then
  gen3_log_info "kube-setup-gearbox-middleware exiting - gearbox-middleware service not in manifest"
  exit 0
fi

if ! setup_gearbox_middle; then
  gen3_log_err "kube-setup-gearbox-middleware bailing out - secrets failed setup"
  exit 1
fi

if [ -d "$(dirname $(g3k_manifest_path))/gearbox-middleware" ]; then
  if g3kubectl get secrets gearbox-middleware-config > /dev/null 2>&1; then
    # We want to re-create this on every setup to pull the latest state.
    g3kubectl delete secret gearbox-middleware-config
  fi
fi

# service account (and IAM role when global.gearbox_irsa is true); roll all does this itself
[[ -z "$GEN3_ROLL_ALL" ]] && { gen3 kube-setup-gearbox-sa || exit 1; }
# no static S3 keys in the env file once the pods have a role
gen3 kube-setup-gearbox-sa --drop-keys-only || exit 1

[[ -z "$GEN3_ROLL_ALL" ]] && gen3 gitops configmaps

gen3 roll gearbox-middleware
g3kubectl apply -f "${GEN3_HOME}/kube/services/gearbox-middleware/gearbox-middleware-service.yaml"

if [[ -z "$GEN3_ROLL_ALL" ]]; then
  gen3 kube-setup-networkpolicy
  gen3 kube-setup-revproxy
fi

gen3_log_info "The gearbox service has been deployed onto the kubernetes cluster"
gen3_log_info "test with: curl https://commons-host/gearbox-middleware/_status"
