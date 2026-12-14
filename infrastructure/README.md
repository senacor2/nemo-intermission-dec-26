# Operator guide

Bring-up, upgrades and teardown of the cluster. Everything in this folder assumes macOS with zsh or bash; run `make` from `infrastructure/`. The Makefile reads `../.env`.

## What gets built

| Layer | Tool | Contents |
|---|---|---|
| State bucket | Terraform, local state (`bootstrap/`) | `nemo-helix-tfstate-<account>`: versioned, encrypted, TLS only, `prevent_destroy` |
| AWS | Terraform, S3 state (`terraform/`) | VPC (2 AZs, one NAT gateway), EKS 1.37, node groups `ng-system`, `ng-train`, `ng-serve` in one AZ, EFS, app bucket `nemo-helix-data-<account>-<region>`, IRSA roles |
| Add-ons | Helmfile, tier `addons` | GPU Operator (driver and toolkit come with the AL2023 NVIDIA AMI), Volcano |
| Observability | Helmfile, tier `observability` | kube-prometheus-stack, OTel Collector, MLflow |
| Platform | Helmfile, tier `helix` | NeMo Helix 0.11.0 |

Every version (Terraform, providers, modules, charts, images) is pinned.

## Prerequisites

```bash
brew install awscli terraform kubectl helm helmfile uv gettext openssl
helm plugin install https://github.com/databus23/helm-diff --version v3.15.16
```

Terraform must be exactly 1.17.3 (`brew install terraform` may give another version; use `tfenv` or the HashiCorp release if needed). You also need:

- an AWS SSO login with admin rights in the target account (`aws sso login --profile <profile>`, and `AWS_PROFILE` in `.env`)
- an NGC API key with access to the NeMo Helix chart and images (`NGC_API_KEY` in `.env`)
- G and VT vCPU quota of at least 16 and standard vCPU quota of at least 8 in `AWS_REGION` from `.env` (Terraform takes its region from there too)

`make check` verifies the tools, the AWS identity, both quotas and which AZs offer the GPU instance type (`g6e.2xlarge` by default, `gpu_instance_type`). All nodes go into one AZ, `node_az` in `terraform.tfvars` (any AZ of the region, e.g. `us-east-1d`); the control plane always uses the region's first two AZs. GPU capacity is often short: if node groups stay in `CREATING` with `InsufficientInstanceCapacity`, an AZ that offers the type has none free. To find one before building, reserve the two GPU instances AZ by AZ with `aws ec2 create-capacity-reservation --instance-type g6e.2xlarge --instance-platform Linux/UNIX --instance-count 2 --instance-match-criteria open --end-date-type unlimited --availability-zone <az>`: it fails at once without capacity, and on success the GPU nodes launch into the reservation. It is billed like two running instances, so cancel it (`aws ec2 cancel-capacity-reservation`) once the nodes run; they keep running.

With only one GPU available, set `train_node_count = 0` in `terraform.tfvars`: `ng-train` then has no node and `ng-serve` gets the GPU (vLLM, teacher, evaluation work; training jobs do not). To add the training node later, set `train_node_count = 1`, run `make tf-apply`, and scale the node group (the EKS module ignores desired-size changes after creation):

```bash
aws eks update-nodegroup-config --cluster-name nemo-helix \
  --nodegroup-name "$(aws eks list-nodegroups --cluster-name nemo-helix --query "nodegroups[?starts_with(@,'ng-train')]|[0]" --output text)" \
  --scaling-config minSize=1,maxSize=1,desiredSize=1
```

## First bring-up

1. Create the state bucket. This runs once per account and writes `.generated/backend.hcl`:

   ```bash
   make bootstrap
   ```

2. Copy `terraform/terraform.tfvars.example` to `terraform/terraform.tfvars` and fill in `allowed_cidrs` (one `/32` per person) and `admin_principals` (SSO role ARNs). The file is gitignored.

3. Check the plan, then build everything:

   ```bash
   make tf-plan
   make up
   ```

   `make up` runs `tf-apply`, writes the Terraform outputs to `.generated/`, updates the kubeconfig, applies the storage classes, creates the namespaces and secrets, and syncs the three Helmfile tiers in order. The Volcano admission webhook has to answer before Helix is installed; `helm-addons` waits for it. Creating the EKS control plane and the GPU nodes takes most of the time.

4. Check that the API is up: `uv run connect.py` from the repo root, then open <http://localhost:8080/studio>. The first run of the experiment template (`experiments/`) creates the shared base model `shared/base`.

Every target is idempotent. If something fails halfway, fix it and rerun the same target or `make up`.

Secrets: `make secrets` creates `ngc-api` and `nvcrimagepullsecret` in `nemo-helix` from `NGC_API_KEY`, and generates random passwords for Grafana (`monitoring/grafana-admin`) and the MLflow Postgres (`mlflow/mlflow-postgresql`) only if those secrets don't exist yet. None of them is ever written to disk or git.

## Adding a team member

1. Add their public IP as a `/32` to `allowed_cidrs` and their SSO role ARN to `admin_principals` in `terraform/terraform.tfvars`. For SSO, use the role ARN (`arn:aws:iam::<account>:role/aws-reserved/sso.amazonaws.com/<region>/AWSReservedSSO_<PermissionSet>_<id>`), not the assumed-role session ARN that `aws sts get-caller-identity` prints.
2. Apply:

   ```bash
   make tf-apply
   ```

3. Send them the root [README](../README.md). They need only the AWS CLI, kubectl and uv.

## Upgrades

1. Bump the pinned version: chart versions in `helmfile.yaml`, Terraform providers and modules in `terraform/versions.tf` and `terraform/*.tf`, the EKS version in `terraform.tfvars`.
2. Read the release notes.
3. Look at the changes, then roll them out:

   ```bash
   make diff
   make up
   ```

For a Helix upgrade, bump the SDK pin in `experiments/pyproject.toml` to the same version and run `uv lock` there.

## Day-to-day targets

| Target | What it does |
|---|---|
| `make help` | list all targets |
| `make diff` | `helmfile diff` for all releases |
| `make helm-helix` | reinstall only Helix (after changing `values/nemo-helix.yaml.gotmpl`) |
| `make dashboards` | reload the Grafana dashboards from `dashboards/*.json` |
| `make outputs` | rewrite `.generated/outputs.*` from Terraform |
| `make kubeconfig` | update your kubeconfig |

## Teardown

```bash
make down
```

`teardown.sh` asks you to type the cluster name, then:

1. scales the Helix services to zero and deletes the model deployments and jobs Helix created, so no GPU pod holds a volume
2. runs `helmfile destroy`
3. deletes the PVCs in `nemo-helix`, `mlflow` and `monitoring`, waits until all PVs are gone, and stops with an error if any EBS volume tagged `nemo-helix/cluster=nemo-helix` remains
4. removes the app bucket (and EFS if `keep_efs = true`) from Terraform state, then runs `terraform destroy`
5. prints what is left and the commands to delete it by hand

What survives a teardown:

| Kept | Contents | Lost |
|---|---|---|
| `nemo-helix-data-<account>-<region>` | Helix files (`helix/`), MLflow artifacts (`mlflow/`) | MLflow run history (it lived in Postgres on EBS) |
| `nemo-helix-tfstate-<account>` | Terraform state | Grafana settings, Prometheus metrics, Helix database |
| EFS, only with `keep_efs = true` | job working directories | |

The next `make up` re-imports the kept bucket (and EFS) into Terraform state as part of the apply, so a rebuild works without manual steps: `make tf-import-kept` writes the ones that exist to `terraform/kept.auto.tfvars`, and the import blocks in `terraform/imports.tf` adopt them. `make tf-plan` does the same, so the plan shows them as imports. The MLflow artifacts are still in S3 after a rebuild, but the runs that pointed to them are gone.

`helmfile destroy` on its own does not stop the AWS bill. The GPU nodes and the NAT gateway run until `terraform destroy`.
