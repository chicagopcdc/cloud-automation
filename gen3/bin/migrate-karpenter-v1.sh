#!/bin/bash
#
# One-time migration of a commons from Karpenter 0.3x (Provisioner / AWSNodeTemplate, Amazon Linux 2)
# to Karpenter v1 (NodePool / EC2NodeClass, Amazon Linux 2023).
#
# Usage: gen3 migrate-karpenter-v1 [preflight|queue|iam|remove-old|install|nodepool|all|cleanup-old-iam]
#   all              queue + iam + remove-old + install + nodepool, asking before each destructive step
#   cleanup-old-iam  delete the old inline controller policy once the new one is verified
#
# Environment: KARPENTER_VERSION (default 1.14.5), ASSUME_YES=true to skip the prompts
#
# Before running:
#   * every workload must already run on non Karpenter nodes (for example an AL2023 managed node group),
#     the old Karpenter nodes are not drained by this script and the script refuses to run while they exist
#   * the Karpenter controller runs on Fargate and uses IRSA (service account "karpenter" in namespace "karpenter")

source "${GEN3_HOME}/gen3/lib/utils.sh"
gen3_load "gen3/gen3setup"

KARPENTER_VERSION="${KARPENTER_VERSION:-1.14.5}"
vpc_name="${vpc_name:-$(gen3 api environment)}"
REGION="${AWS_REGION:-$(aws configure get region 2>/dev/null)}"
REGION="${REGION:-us-east-1}"
ACCOUNT="$(aws sts get-caller-identity --output text --query Account)"
NODE_PROFILE="${vpc_name}_EKS_workers"
CONTROLLER_ROLE="karpenter-controller-role-${vpc_name}"
QUEUE_NAME="karpenter-sqs-${vpc_name}"
IAM_DIR="${GEN3_HOME}/kube/services/karpenter/iam"
POLICIES="NodeLifecycle IAMIntegration EKSIntegration Interruption ZonalShift ResourceDiscovery"
BACKUP_DIR="${HOME}/karpenter-v1-backup-$(date +%Y%m%d%H%M)"

confirm() {
  [[ "$ASSUME_YES" == "true" ]] && return 0
  local yn
  while true; do
    read -r -p "$1 (yes/no): " yn
    case $yn in
      [Yy]*) return 0 ;;
      [Nn]*) return 1 ;;
      *) echo "Please answer yes or no." ;;
    esac
  done
}

die() { gen3_log_err "$@"; exit 1; }

preflight() {
  gen3_log_info "Cluster: ${vpc_name}, account: ${ACCOUNT}, region: ${REGION}, target Karpenter: ${KARPENTER_VERSION}"
  local ns
  ns="$(g3kubectl config view --minify -o jsonpath='{.contexts[0].context.namespace}')"
  [[ -z "$ns" || "$ns" == "default" ]] || die "Namespace must be default"
  command -v helm > /dev/null || die "helm is required"
  [[ -d "$IAM_DIR" ]] || die "Missing $IAM_DIR, pull the latest cloud-automation"
  local old
  old="$(g3kubectl get nodes -l 'karpenter.sh/provisioner-name' -o name 2>/dev/null; g3kubectl get nodes -l 'karpenter.sh/nodepool' -o name 2>/dev/null)"
  [[ -z "$old" ]] || die "Karpenter managed nodes still exist, drain and delete them first: $old"
  aws iam get-role --role-name "$CONTROLLER_ROLE" > /dev/null || die "Controller role $CONTROLLER_ROLE not found"
  aws iam get-instance-profile --instance-profile-name "$NODE_PROFILE" > /dev/null || die "Instance profile $NODE_PROFILE not found"
  g3kubectl -n karpenter get sa karpenter -o jsonpath='{.metadata.annotations.eks\.amazonaws\.com/role-arn}' | grep -q . \
    || die "Service account karpenter/karpenter has no IRSA role annotation"
  if [[ -d "$(g3k_manifest_init)/$(g3k_hostname)/manifests/karpenter" ]]; then
    gen3_log_warn "The manifest has a karpenter directory. Update it to the v1 files (EC2NodeClass, NodePool) in kube/services/karpenter, kube-setup-karpenter applies the files of that directory instead of the defaults."
  fi
  mkdir -p "$BACKUP_DIR"
  g3kubectl get provisioner,awsnodetemplate -o yaml > "$BACKUP_DIR/v1alpha-objects.yaml" 2>/dev/null
  helm -n karpenter get values karpenter -a > "$BACKUP_DIR/helm-values.yaml" 2>/dev/null
  g3kubectl -n karpenter get deploy karpenter -o yaml > "$BACKUP_DIR/controller-deploy.yaml" 2>/dev/null
  aws iam get-role-policy --role-name "$CONTROLLER_ROLE" --policy-name karpenter-controller-policy \
    --query PolicyDocument --output json > "$BACKUP_DIR/old-controller-policy.json" 2>/dev/null
  gen3_log_info "Backups written to $BACKUP_DIR"
}

create_queue() {
  gen3_log_info "Ensuring SQS interruption queue ${QUEUE_NAME}"
  local queue_url queue_arn
  queue_url="$(aws sqs get-queue-url --queue-name "$QUEUE_NAME" --query QueueUrl --output text 2>/dev/null)" || \
    queue_url="$(aws sqs create-queue --queue-name "$QUEUE_NAME" --attributes MessageRetentionPeriod=300,SqsManagedSseEnabled=true --query QueueUrl --output text)" || die "Could not create queue"
  queue_arn="$(aws sqs get-queue-attributes --queue-url "$queue_url" --attribute-names QueueArn --query Attributes.QueueArn --output text)"
  local policy
  policy="$(jq -n -c --arg arn "$queue_arn" '{Version:"2008-10-17",Id:"EC2InterruptionPolicy",Statement:[
      {Effect:"Allow",Principal:{Service:["events.amazonaws.com","sqs.amazonaws.com"]},Action:"sqs:SendMessage",Resource:$arn},
      {Sid:"DenyHTTP",Effect:"Deny",Principal:"*",Action:"sqs:*",Resource:$arn,Condition:{Bool:{"aws:SecureTransport":"false"}}}]}')"
  jq -n --arg p "$policy" '{Policy:$p}' > "$XDG_RUNTIME_DIR/sqs-attrs.json"
  aws sqs set-queue-attributes --queue-url "$queue_url" --attributes "file://$XDG_RUNTIME_DIR/sqs-attrs.json" || die "Could not set the queue policy"

  # EventBridge rules: create when missing, make sure each one targets the queue (keep an existing target id to avoid duplicates)
  declare -A patterns=(
    [SpotInterruptionRule]='{"source":["aws.ec2"],"detail-type":["EC2 Spot Instance Interruption Warning"]}'
    [RebalanceRule]='{"source":["aws.ec2"],"detail-type":["EC2 Instance Rebalance Recommendation"]}'
    [ScheduledChangeRule]='{"source":["aws.health"],"detail-type":["AWS Health Event"]}'
    [InstanceStateChangeRule]='{"source":["aws.ec2"],"detail-type":["EC2 Instance State-change Notification"]}'
  )
  local r rule tid
  for r in "${!patterns[@]}"; do
    rule="Karpenter-${vpc_name}-${r}"
    aws events describe-rule --name "$rule" > /dev/null 2>&1 || aws events put-rule --name "$rule" --event-pattern "${patterns[$r]}" > /dev/null
    tid="$(aws events list-targets-by-rule --rule "$rule" --query 'Targets[0].Id' --output text 2>/dev/null)"
    [[ -z "$tid" || "$tid" == "None" ]] && tid=1
    aws events put-targets --rule "$rule" --targets "Id=${tid},Arn=${queue_arn}" > /dev/null || die "Could not set the target of $rule"
  done
  gen3_log_info "Queue ready: ${queue_arn}"
}

create_iam() {
  local node_role node_role_arn queue_arn f name arn tmp v
  node_role="$(aws iam get-instance-profile --instance-profile-name "$NODE_PROFILE" --query 'InstanceProfile.Roles[0].RoleName' --output text)"
  node_role_arn="$(aws iam get-role --role-name "$node_role" --query Role.Arn --output text)"
  queue_arn="arn:aws:sqs:${REGION}:${ACCOUNT}:${QUEUE_NAME}"
  gen3_log_info "Creating the Karpenter v1 controller policies for role ${CONTROLLER_ROLE} (nodes use ${node_role_arn})"
  tmp="$(mktemp "$XDG_RUNTIME_DIR/karpenter-policy_XXXXXX")"
  for f in $POLICIES; do
    name="KarpenterController${f}Policy-${vpc_name}"
    arn="arn:aws:iam::${ACCOUNT}:policy/${name}"
    sed -e "s#__REGION__#${REGION}#g" -e "s#__ACCOUNT_ID__#${ACCOUNT}#g" -e "s#__CLUSTER_NAME__#${vpc_name}#g" \
        -e "s#__NODE_ROLE_ARN__#${node_role_arn}#g" -e "s#__QUEUE_ARN__#${queue_arn}#g" \
        "${IAM_DIR}/controller-policy-${f}.json" > "$tmp"
    jq -e . "$tmp" > /dev/null || die "Rendered policy ${f} is not valid JSON"
    if aws iam get-policy --policy-arn "$arn" > /dev/null 2>&1; then
      for v in $(aws iam list-policy-versions --policy-arn "$arn" --query 'Versions[?IsDefaultVersion==`false`].VersionId' --output text); do
        aws iam delete-policy-version --policy-arn "$arn" --version-id "$v" > /dev/null
      done
      aws iam create-policy-version --policy-arn "$arn" --policy-document "file://$tmp" --set-as-default > /dev/null || die "Could not update $name"
    else
      aws iam create-policy --policy-name "$name" --policy-document "file://$tmp" > /dev/null || die "Could not create $name"
    fi
    aws iam attach-role-policy --role-name "$CONTROLLER_ROLE" --policy-arn "$arn" || die "Could not attach $name"
  done
  rm -f "$tmp"
  aws iam list-attached-role-policies --role-name "$CONTROLLER_ROLE" --query 'AttachedPolicies[].PolicyName'
}

remove_old() {
  local left
  left="$(g3kubectl get nodepools.karpenter.sh,nodeclaims.karpenter.sh,ec2nodeclasses.karpenter.k8s.aws,machines.karpenter.sh -o name 2>/dev/null)"
  [[ -z "$left" ]] || die "Unexpected Karpenter objects exist, refusing to delete the CRDs: $left"
  g3kubectl get provisioner,awsnodetemplate
  confirm "Delete the old Provisioners and AWSNodeTemplates, uninstall Karpenter, and remove its CRDs and webhooks?" || return 1
  g3kubectl delete provisioner --all --timeout=120s
  g3kubectl delete awsnodetemplate --all --timeout=120s
  helm uninstall karpenter -n karpenter || gen3_log_warn "helm uninstall failed or release not found, continuing"
  # 0.22 to 0.2x also have defaulting.webhook.karpenter.sh, 0.32 does not
  g3kubectl delete mutatingwebhookconfiguration defaulting.webhook.karpenter.k8s.aws defaulting.webhook.karpenter.sh --ignore-not-found
  g3kubectl delete validatingwebhookconfiguration validation.webhook.config.karpenter.sh validation.webhook.karpenter.k8s.aws validation.webhook.karpenter.sh --ignore-not-found
  g3kubectl delete crd provisioners.karpenter.sh awsnodetemplates.karpenter.k8s.aws machines.karpenter.sh nodepools.karpenter.sh nodeclaims.karpenter.sh ec2nodeclasses.karpenter.k8s.aws --ignore-not-found
  g3kubectl -n karpenter get sa karpenter > /dev/null || die "Service account karpenter disappeared, recreate it with the IRSA annotation before installing"
}

install_v1() {
  # dnsPolicy=Default: the controller runs on Fargate, whose pods (cluster security group) cannot reach CoreDNS on the
  # EC2 nodes (workers security group). The 0.32.x chart defaulted to Default, the v1 chart defaults to ClusterFirst.
  gen3_log_info "Installing Karpenter ${KARPENTER_VERSION}"
  helm upgrade --install karpenter-crd oci://public.ecr.aws/karpenter/karpenter-crd --version "${KARPENTER_VERSION}" --namespace karpenter || die "CRD chart failed"
  helm upgrade --install karpenter oci://public.ecr.aws/karpenter/karpenter --version "${KARPENTER_VERSION}" --namespace karpenter --wait --timeout 10m \
    --set settings.clusterName="${vpc_name}" \
    --set settings.interruptionQueue="${QUEUE_NAME}" \
    --set serviceAccount.create=false \
    --set serviceAccount.name=karpenter \
    --set dnsPolicy=Default \
    --set controller.env[0].name=AWS_REGION \
    --set controller.env[0].value="${REGION}" \
    --set controller.resources.requests.cpu=1 \
    --set controller.resources.requests.memory=1Gi \
    --set controller.resources.limits.cpu=1 \
    --set controller.resources.limits.memory=1Gi \
    --set logLevel=info || die "Controller chart failed"
  g3kubectl -n karpenter get pods -o wide
}

apply_nodepool() {
  g3k_kv_filter "${GEN3_HOME}/kube/services/karpenter/ec2NodeClassDefault.yaml" VPC_NAME "${vpc_name}" | g3kubectl apply -f - || die "EC2NodeClass failed"
  g3kubectl apply -f "${GEN3_HOME}/kube/services/karpenter/nodePoolDefault.yaml" || die "NodePool failed"
  g3kubectl wait --for=condition=Ready ec2nodeclass/default --timeout=180s || gen3_log_warn "EC2NodeClass not Ready, check: kubectl describe ec2nodeclass default"
  g3kubectl wait --for=condition=Ready nodepool/default --timeout=180s || gen3_log_warn "NodePool not Ready, check: kubectl describe nodepool default"
  g3kubectl get ec2nodeclass,nodepool
  gen3_log_info "Verify with: kubectl apply -f ${GEN3_HOME}/kube/services/karpenter/v1SmokeTest.yaml (then delete it)"
}

cleanup_old_iam() {
  confirm "Delete the old inline policy karpenter-controller-policy from ${CONTROLLER_ROLE}?" || return 1
  aws iam delete-role-policy --role-name "$CONTROLLER_ROLE" --policy-name karpenter-controller-policy
}

#---------- main
if [[ -z "$GEN3_SOURCE_ONLY" ]]; then
  case "${1:-all}" in
    preflight) preflight ;;
    queue) create_queue ;;
    iam) create_iam ;;
    remove-old) preflight && remove_old ;;
    install) install_v1 ;;
    nodepool) apply_nodepool ;;
    cleanup-old-iam) cleanup_old_iam ;;
    all)
      preflight || exit 1
      create_queue || exit 1
      create_iam || exit 1
      remove_old || exit 1
      install_v1 || exit 1
      apply_nodepool
      ;;
    *) die "Unknown command $1" ;;
  esac
fi
