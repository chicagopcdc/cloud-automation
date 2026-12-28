#!/bin/bash
#
# Installs Karpenter v1 (NodePool / EC2NodeClass, Amazon Linux 2023).
#
# Usage: gen3 kube-setup-karpenter [deploy [--force]|update|remove]
#
# The queue, IAM, helm install and NodePool steps are implemented in gen3/bin/migrate-karpenter-v1.sh
# and are shared with the migration of a commons that still runs Karpenter 0.3x.
# A cluster that still has the old Provisioner / AWSNodeTemplate CRDs must be migrated first:
#   gen3 migrate-karpenter-v1
#
# The chart version comes from KARPENTER_VERSION, then .global.karpenter_version in the manifest,
# then the default of migrate-karpenter-v1.sh. Only Karpenter 1.x is supported.

#set -e

source "${GEN3_HOME}/gen3/lib/utils.sh"
gen3_load "gen3/gen3setup"

ctx="$(g3kubectl config current-context)"
ctxNamespace="$(g3kubectl config view -ojson | jq -r ".contexts | map(select(.name==\"$ctx\")) | .[0] | .context.namespace")"

# Keep in sync with POLICIES in migrate-karpenter-v1.sh
KARPENTER_CONTROLLER_POLICIES="NodeLifecycle IAMIntegration EKSIntegration Interruption ZonalShift ResourceDiscovery"

# Refuse to continue on a cluster that still runs the old (pre v1) Karpenter objects
gen3_karpenter_require_v1() {
  if g3kubectl get crd provisioners.karpenter.sh > /dev/null 2>&1; then
    gen3_log_err "This cluster still has the Karpenter 0.3x CRDs (provisioners.karpenter.sh). Run 'gen3 migrate-karpenter-v1' first."
    return 1
  fi
}

# Sets KARPENTER_VERSION (exported) when the environment or the manifest pins a version
gen3_karpenter_resolve_version() {
  local version="${KARPENTER_VERSION:-}"
  if [[ -z "$version" ]] && g3k_config_lookup .global.karpenter_version > /dev/null 2>&1; then
    version="$(g3k_config_lookup .global.karpenter_version)"
  fi
  version="${version#v}"
  if [[ -n "$version" ]]; then
    if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || "${version%%.*}" -lt 1 ]]; then
      gen3_log_err "Karpenter version '${version}' is not supported, this script installs Karpenter 1.x (x.y.z). Remove .global.karpenter_version from the manifest or set a 1.x version."
      return 1
    fi
    export KARPENTER_VERSION="$version"
  fi
}

gen3_deploy_karpenter() {
  # Only do cluster level changes in the default namespace to prevent conflicts
  if [[ ("$ctxNamespace" == "default" || "$ctxNamespace" == "null") ]]; then
    if [[ $ARM || $GPU ]]; then
      gen3_log_err "The ARM and GPU node pools have no Karpenter v1 version yet (only the default NodePool exists in kube/services/karpenter). Add them as v1 manifests in the commons manifest karpenter directory."
      return 1
    fi
    gen3_karpenter_require_v1 || return 1
    gen3_karpenter_resolve_version || return 1
    gen3_log_info "Deploying karpenter"
    # If the karpenter namespace doesn't exist or the force flag isn't in place then deploy
    if [[ ( -z $(g3kubectl get namespaces | grep karpenter) || $FORCE == "true" ) ]]; then
      gen3_log_info "Ensuring that the spot instance service linked role is setup"
      # Ensure the spot instance service linked role is setup
      # It is required for running spot instances
      aws iam create-service-linked-role --aws-service-name spot.amazonaws.com || true

      gen3_log_info "Creating karpenter namespace"
      g3kubectl create namespace karpenter 2> /dev/null || true

      gen3_log_info "Creating karpenter AWS role and k8s service accounts"
      # The controller role is created here, the v1 controller policies are attached to it
      # by 'gen3 migrate-karpenter-v1 iam' below. The helm chart must not create the service account.
      gen3 awsrole create "karpenter-controller-role-$vpc_name" karpenter "karpenter" || true
      gen3 awsrole sa-annotate karpenter "karpenter-controller-role-$vpc_name" karpenter || true

      gen3_log_info "Need to tag the subnets/sg's so that karpenter can discover them automatically"
      # Need to tag the subnets/sg's so that karpenter can discover them automatically
      subnets=$(aws ec2 describe-subnets --filter 'Name=tag:Environment,Values='$vpc_name'' 'Name=tag:Name,Values=eks_private_*' --query 'Subnets[].SubnetId' --output text)
      # Will apprend secondary CIDR block subnets to be tagged as well, and if none are found then will not append anything to list
      subnets+=" $(aws ec2 describe-subnets --filter 'Name=tag:Environment,Values='$vpc_name'' 'Name=tag:Name,Values=eks_secondary_cidr_subnet_*' --query 'Subnets[].SubnetId' --output text)"
      security_groups=$(aws ec2 describe-security-groups --filter 'Name=tag:Name,Values='$vpc_name'-nodes-sg,ssh_eks_'$vpc_name'' --query 'SecurityGroups[].GroupId' --output text) || true
      security_groups_jupyter=$(aws ec2 describe-security-groups --filter 'Name=tag:Name,Values='$vpc_name'-nodes-sg-jupyter,ssh_eks_'$vpc_name'-nodepool-jupyter' --query 'SecurityGroups[].GroupId' --output text) || true
      security_groups_workflow=$(aws ec2 describe-security-groups --filter 'Name=tag:Name,Values='$vpc_name'-nodes-sg-workflow,ssh_eks_'$vpc_name'-nodepool-workflow' --query 'SecurityGroups[].GroupId' --output text) || true

      aws ec2 create-tags --tags "Key=karpenter.sh/discovery,Value=${vpc_name}" --resources ${security_groups} || true
      aws ec2 create-tags --tags "Key=karpenter.sh/discovery,Value=${vpc_name}" --resources ${subnets} || true
      aws ec2 create-tags --tags "Key=karpenter.sh/discovery,Value=${vpc_name}-jupyter" --resources ${security_groups_jupyter} || true
      aws ec2 create-tags --tags "Key=karpenter.sh/discovery,Value=${vpc_name}-workflow" --resources ${security_groups_workflow} || true
      echo '{
        "Version": "2012-10-17",
        "Statement": [
          {
            "Effect": "Allow",
            "Condition": {
              "ArnLike": {
          "aws:SourceArn": "arn:aws:eks:us-east-1:'$(aws sts get-caller-identity --output text --query "Account")':fargateprofile/'$(echo $vpc_name)'/*"
              }
            },
              "Principal": {
              "Service": "eks-fargate-pods.amazonaws.com"
            },
            "Action": "sts:AssumeRole"
          }
        ]
      }' > $XDG_RUNTIME_DIR/fargate-policy.json
      aws iam create-role   --role-name AmazonEKSFargatePodExecutionRole-${vpc_name} --assume-role-policy-document file://"$XDG_RUNTIME_DIR/fargate-policy.json" || true
      aws iam attach-role-policy --policy-arn arn:aws:iam::aws:policy/AmazonEKSFargatePodExecutionRolePolicy  --role-name AmazonEKSFargatePodExecutionRole-${vpc_name} || true
      # Wait for IAM changes to take effect
      sleep 15
      aws eks create-fargate-profile --fargate-profile-name karpenter-profile --cluster-name $vpc_name --pod-execution-role-arn arn:aws:iam::$(aws sts get-caller-identity --output text --query "Account"):role/AmazonEKSFargatePodExecutionRole-${vpc_name} --subnets $subnets --selectors '{"namespace": "karpenter"}' || true

      gen3_log_info "Creating the interruption queue and the EventBridge rules"
      gen3 migrate-karpenter-v1 queue || { gen3_log_err "karpenter interruption queue setup failed"; return 1; }
      gen3_log_info "Creating and attaching the controller IAM policies"
      gen3 migrate-karpenter-v1 iam || { gen3_log_err "karpenter controller policy setup failed"; return 1; }
      gen3_log_info "Installing karpenter using helm"
      gen3 migrate-karpenter-v1 install || { gen3_log_err "karpenter helm install failed"; return 1; }
    fi
    gen3 awsrole sa-annotate karpenter "karpenter-controller-role-$vpc_name" karpenter
    gen3_log_info "Remove cluster-autoscaler"
    gen3 kube-setup-autoscaler --remove
    # Ensure that fluentd is updated if karpenter is deployed to prevent containerd logging issues
    gen3 kube-setup-fluentd --force
    gen3_update_karpenter_configs
  fi
}

gen3_update_karpenter_configs() {
  gen3_karpenter_require_v1 || return 1
  # deploy the EC2NodeClass and NodePool, unless the manifest has its own
  if [[ -d $(g3k_manifest_init)/$(g3k_hostname)/manifests/karpenter ]]; then
    gen3_log_info "karpenter manifest found, skipping the default EC2NodeClass and NodePool deployment"
    # apply each manifest in the karpenter folder
    for manifest in $(g3k_manifest_init)/$(g3k_hostname)/manifests/karpenter/*.yaml; do
      g3k_kv_filter $manifest VPC_NAME ${vpc_name} | g3kubectl apply -f -
    done
  else
    gen3_log_info "Adding the default EC2NodeClass and NodePool for karpenter"
    gen3 migrate-karpenter-v1 nodepool
  fi
}

gen3_remove_karpenter() {
  local policy arn version
  # Delete the NodePools first so that Karpenter terminates the nodes it launched
  g3kubectl delete nodepool --all --timeout=300s || true
  g3kubectl delete nodeclaim --all --timeout=300s || true
  helm uninstall karpenter -n karpenter || true
  helm uninstall karpenter-crd -n karpenter || true
  for policy in $KARPENTER_CONTROLLER_POLICIES; do
    arn="arn:aws:iam::$(aws sts get-caller-identity --output text --query Account):policy/KarpenterController${policy}Policy-${vpc_name}"
    aws iam detach-role-policy --role-name "karpenter-controller-role-$vpc_name" --policy-arn "$arn" 1>&2 || true
    for version in $(aws iam list-policy-versions --policy-arn "$arn" --query 'Versions[?IsDefaultVersion==`false`].VersionId' --output text 2> /dev/null); do
      aws iam delete-policy-version --policy-arn "$arn" --version-id "$version" 1>&2 || true
    done
    aws iam delete-policy --policy-arn "$arn" 1>&2 || true
  done
  aws iam delete-role-policy --role-name "karpenter-controller-role-$vpc_name" --policy-name "karpenter-controller-policy" 1>&2 || true
  aws iam delete-role --role-name "karpenter-controller-role-$vpc_name"
  g3kubectl delete namespace karpenter
  gen3_log_warn "The SQS queue karpenter-sqs-${vpc_name} and the Karpenter-${vpc_name}-* EventBridge rules were not removed"
  gen3 kube-setup-autoscaler
}

#---------- main

if [[ -z "$GEN3_SOURCE_ONLY" ]]; then
  # Support sourcing this file for test suite
  command="$1"
  shift
  case "$command" in
    "deploy")
      for flag in $@; do
        if [[ $# -gt 0 ]]; then
          flag="$1"
          shift
        fi
        case "$flag" in
          "--force")
            FORCE=true
            ;;
          "--arm")
            ARM=true
            ;;
        esac
      done
      gen3_deploy_karpenter
      ;;
    "remove")
      gen3_remove_karpenter
      ;;
    "update")
      gen3_update_karpenter_configs
      ;;
    *)
      gen3_deploy_karpenter
      ;;
  esac
fi
