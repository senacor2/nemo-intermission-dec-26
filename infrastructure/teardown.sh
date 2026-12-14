#!/usr/bin/env bash
# Full teardown of the NeMo Helix cluster (spec T11). Run from infrastructure/ via `make down`.
#
# Deletes: Helix model deployments and jobs, all Helm releases, PVCs/PVs (EBS volumes), the EKS cluster, node
# groups, VPC, NAT gateway, IAM roles, and EFS (unless keep_efs = true).
# Keeps:   the Terraform state bucket, the application bucket (Helix files + MLflow artifacts) and, with
#          keep_efs = true in terraform.tfvars, the EFS file system.
set -euo pipefail

cd "$(dirname "$0")"
if [[ -f ../.env ]]; then
  set -a
  # shellcheck disable=SC1091
  source ../.env
  set +a
fi
CLUSTER_NAME="${CLUSTER_NAME:-nemo-helix}"
AWS_REGION="${AWS_REGION:-us-east-1}"
export AWS_REGION AWS_DEFAULT_REGION="$AWS_REGION"
TF=(terraform -chdir=terraform)
DATA_BUCKET_RESOURCES=(
  aws_s3_bucket.data aws_s3_bucket_versioning.data aws_s3_bucket_server_side_encryption_configuration.data
  aws_s3_bucket_public_access_block.data aws_s3_bucket_ownership_controls.data aws_s3_bucket_policy.data
)
APP_NAMESPACES=(nemo-helix mlflow monitoring)

log() { printf '\n== %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

keep_efs=false
if grep -Eq '^[[:space:]]*keep_efs[[:space:]]*=[[:space:]]*true' terraform/terraform.tfvars 2>/dev/null; then
  keep_efs=true
fi

# ---- 1. confirm -------------------------------------------------------------------------------------------------
account=$(aws sts get-caller-identity --query Account --output text) || die "AWS login needed: aws sso login"
cat <<EOF
This deletes the EKS cluster '$CLUSTER_NAME' in account $account ($AWS_REGION):
  - all Helix model deployments and jobs, all Helm releases
  - all PVCs/PVs (EBS volumes): Grafana, Prometheus, Helix and MLflow Postgres data (MLflow run history is lost)
  - EKS cluster and node groups, VPC, NAT gateway, IAM roles$( [[ $keep_efs == false ]] && echo ", EFS file system" )
It keeps:
  - s3://nemo-helix-tfstate-$account (Terraform state)
  - s3://nemo-helix-data-$account-$AWS_REGION (Helix files, MLflow artifacts)$( [[ $keep_efs == true ]] && printf '\n  - the EFS file system (keep_efs = true)' )
EOF
read -r -p "Type the cluster name ($CLUSTER_NAME) to continue: " answer
[[ "$answer" == "$CLUSTER_NAME" ]] || die "aborted"

k8s_cleanup=true
if ! aws eks describe-cluster --name "$CLUSTER_NAME" >/dev/null 2>&1; then
  k8s_cleanup=false
  log "cluster $CLUSTER_NAME not found; skipping Kubernetes cleanup"
elif [[ -z "$(aws eks list-nodegroups --cluster-name "$CLUSTER_NAME" --query 'nodegroups[]' --output text)" ]]; then
  # No nodes means no pods and no attached volumes. This also covers a rerun after a terraform destroy that
  # already removed the access entries (kubectl would get Unauthorized). Leftover EBS volumes are checked below.
  k8s_cleanup=false
  log "cluster $CLUSTER_NAME has no node groups; skipping Kubernetes cleanup"
fi

if [[ $k8s_cleanup == true ]]; then
  aws eks update-kubeconfig --name "$CLUSTER_NAME" --region "$AWS_REGION" >/dev/null
  if ! kubectl get --raw /readyz --request-timeout=15s >/dev/null 2>&1; then
    my_ip=$(curl -s --max-time 5 https://checkip.amazonaws.com || echo unknown)
    allowed=$(aws eks describe-cluster --name "$CLUSTER_NAME" --query 'cluster.resourcesVpcConfig.publicAccessCidrs' \
      --output text)
    die "cannot reach the API of $CLUSTER_NAME. Your public IP is $my_ip; the endpoint allows: $allowed.
If your IP changed, put it into allowed_cidrs in terraform/terraform.tfvars, run 'make tf-apply' (or, to change
only the endpoint: aws eks update-cluster-config --name $CLUSTER_NAME --resources-vpc-config \\
publicAccessCidrs=$my_ip/32,endpointPublicAccess=true,endpointPrivateAccess=true) and rerun."
  fi
  if ! kubectl auth can-i '*' '*' --all-namespaces >/dev/null 2>&1; then
    arn=$(aws sts get-caller-identity --query Arn --output text)
    die "no cluster-admin access to $CLUSTER_NAME (access entry missing?). Grant it to your IAM role (not the
assumed-role session $arn) and rerun:
  aws eks create-access-entry --cluster-name $CLUSTER_NAME --principal-arn <role ARN>
  aws eks associate-access-policy --cluster-name $CLUSTER_NAME --principal-arn <role ARN> \\
    --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy --access-scope type=cluster"
  fi

  # ---- 2. Helix-managed workloads -------------------------------------------------------------------------------
  log "stopping Helix (no reconciliation while its workloads are deleted)"
  kubectl -n nemo-helix scale deployment -l app.kubernetes.io/managed-by=Helm --replicas=0 2>/dev/null || true
  log "deleting Helix model deployments and jobs (resources in nemo-helix not managed by Helm)"
  kubectl -n nemo-helix delete deployments.apps,statefulsets.apps,jobs.batch \
    -l 'app.kubernetes.io/managed-by!=Helm' --ignore-not-found --wait=true --timeout=600s || true
  if kubectl get crd jobs.batch.volcano.sh >/dev/null 2>&1; then
    kubectl -n nemo-helix delete jobs.batch.volcano.sh --all --ignore-not-found --wait=true --timeout=600s || true
  fi
  kubectl -n nemo-helix delete pods --all --ignore-not-found --wait=true --timeout=300s || true

  # ---- 3. Helm releases ------------------------------------------------------------------------------------------
  # A bring-up that stopped before Helm (e.g. GPU capacity errors) has no releases and no .generated/outputs.yaml,
  # which helmfile needs; skip it then instead of failing.
  if releases=$(helm list -A -q) && [[ -z "$releases" ]]; then
    log "no Helm releases in the cluster; skipping helmfile destroy"
  else
    log "helmfile destroy"
    helmfile destroy || die "helmfile destroy failed; fix and rerun"
  fi

  # ---- 4. volumes ------------------------------------------------------------------------------------------------
  log "deleting PVCs in ${APP_NAMESPACES[*]}"
  for ns in "${APP_NAMESPACES[@]}"; do
    kubectl -n "$ns" delete pvc --all --ignore-not-found --wait=true --timeout=600s || true
  done
  log "waiting for all PVs to be released and deleted"
  for _ in $(seq 1 60); do
    remaining=$(kubectl get pv -o name 2>/dev/null | wc -l | tr -d ' ')
    [[ "$remaining" == "0" ]] && break
    echo "  $remaining PV(s) left"
    sleep 10
  done
  remaining=$(kubectl get pv -o name 2>/dev/null | wc -l | tr -d ' ')
  [[ "$remaining" == "0" ]] || { kubectl get pv; die "PVs still exist; delete them before destroying the cluster"; }
fi

log "checking for EBS volumes tagged nemo-helix/cluster=$CLUSTER_NAME"
vols=$(aws ec2 describe-volumes --filters "Name=tag:nemo-helix/cluster,Values=$CLUSTER_NAME" \
  --query 'Volumes[].[VolumeId,State,Size]' --output text)
if [[ -n "$vols" ]]; then
  echo "$vols"
  die "EBS volumes of the cluster remain (above). Delete them (aws ec2 delete-volume --volume-id ...) and rerun."
fi

# ---- 5. Terraform -----------------------------------------------------------------------------------------------
log "terraform: releasing kept resources from state"
"${TF[@]}" init -input=false -backend-config=../.generated/backend.hcl >/dev/null
state=$("${TF[@]}" state list)
for r in "${DATA_BUCKET_RESOURCES[@]}"; do
  if grep -qx "$r" <<<"$state"; then "${TF[@]}" state rm "$r"; fi
done
if [[ $keep_efs == true ]] && grep -qx 'aws_efs_file_system.jobs' <<<"$state"; then
  efs_id=$("${TF[@]}" output -raw efs_id 2>/dev/null || true)
  "${TF[@]}" state rm aws_efs_file_system.jobs
fi

log "terraform destroy"
# Empty import variables: the import blocks in imports.tf must never adopt the kept resources during a destroy
# (kept.auto.tfvars from the last `make up` may still name them).
"${TF[@]}" destroy -input=false -auto-approve -var kept_data_bucket= -var kept_efs_id=

# ---- 6. what remains --------------------------------------------------------------------------------------------
log "done. Remaining (not managed by Terraform any more):"
echo "  s3://nemo-helix-data-$account-$AWS_REGION  (Helix files under helix/, MLflow artifacts under mlflow/)"
echo "  s3://nemo-helix-tfstate-$account  (Terraform state, managed by infrastructure/bootstrap)"
[[ $keep_efs == true ]] && echo "  EFS ${efs_id:-<id>}  (re-imported by the next 'make up')"
cat <<EOF

The next 'make up' re-imports the kept bucket$( [[ $keep_efs == true ]] && echo " and EFS" ) automatically.
To delete them for good (irreversible):
  aws s3 rm s3://nemo-helix-data-$account-$AWS_REGION --recursive   # versioned bucket: also delete old versions, e.g. in the console
  aws s3api delete-bucket --bucket nemo-helix-data-$account-$AWS_REGION
$( [[ $keep_efs == true ]] && echo "  aws efs delete-file-system --file-system-id ${efs_id:-<id>}  # after deleting its mount targets" )
  # state bucket: remove prevent_destroy in bootstrap/main.tf, then terraform -chdir=bootstrap destroy
EOF
