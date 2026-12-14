# NeMo Helix on AWS EKS

NVIDIA NeMo Helix 0.11 on three EKS nodes: one system node, one GPU node for training and one for inference. `make up` builds the cluster, and `uv run connect.py` opens the Helix API, Studio, Grafana and MLflow on localhost.

## AWS infrastructure

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/aws-architecture-dark.png">
  <img alt="AWS architecture: EKS cluster in a VPC in us-east-1 with a system node and two GPU nodes, EFS, S3, NAT gateway, access via SSO and the EKS API endpoint" src="docs/images/aws-architecture-light.png">
</picture>

- **Three nodes, one job each.** The system node runs the control plane of the platform. GPU node A runs training jobs and GPU node B serves inference; node labels (`role=training`, `role=serving`) keep the two apart. Volcano schedules training jobs on node A one at a time.
- **No ingress, no load balancer.** The only way in is the EKS API endpoint, which accepts only the `/32` addresses in `allowed_cidrs` and the SSO roles in `admin_principals`. `connect.py` port-forwards the services to `127.0.0.1`.
- **No static keys.** People log in with AWS SSO. Pods reach S3 through IRSA roles bound to named service accounts.
- **Storage:** EFS gives training jobs a shared read-write volume. S3 keeps Helix files and MLflow artifacts, and the bucket is kept when the cluster is torn down. EBS backs Postgres, ClickHouse and Prometheus.
- **Observability:** Prometheus, Grafana (GPU, Training and Inference dashboards) and an OTel Collector run on the system node. MLflow tracks training runs.
- **Code:** Terraform for AWS, Helmfile for the cluster add-ons, and a Makefile that wraps both (`make up`, `make down`). Terraform state lives in a separate S3 bucket. All versions are pinned.

## Repository layout

| Folder | Contents |
|---|---|
| [`infrastructure/`](infrastructure/README.md) | Terraform, Helmfile and a Makefile for the operator (macOS) |
| [`experiments/`](experiments/README.md) | personal workspaces for everyone |
| [`connect.py`](connect.py) | port-forwards to the Helix API, Studio, Grafana and MLflow |
| [`docs/diagrams/`](docs/diagrams/) | source for the diagram above: `uv run docs/diagrams/aws.py` (needs Graphviz) |

Helix auth is off, so anyone with cluster access can do everything in every workspace.

## Prerequisites

You need the AWS CLI v2, kubectl and [uv](https://docs.astral.sh/uv/). uv installs the right Python by itself.

macOS:

```bash
brew install awscli kubectl uv
```

Windows (PowerShell):

```powershell
winget install Amazon.AWSCLI Kubernetes.kubectl astral-sh.uv
```

The operator must add your public IP to `allowed_cidrs` and your AWS SSO role to `admin_principals` (see [infrastructure/README.md](infrastructure/README.md#adding-a-team-member)). The Helix CLI is optional:

```bash
uv tool install "nemo-helix==0.11.0"
```

## Configure

Copy `.env.example` to `.env` in the repo root and fill in what you need. `.env` is gitignored; never commit it.

```bash
cp .env.example .env
```

```powershell
Copy-Item .env.example .env
```

| Key | Who needs it |
|---|---|
| `AWS_PROFILE`, `AWS_REGION`, `CLUSTER_NAME` | everyone |
| `HF_TOKEN` | whoever registers a gated Hugging Face model in Helix |
| `HELIX_WORKSPACE` | experiments: `exp-<your-name>` |
| `NGC_API_KEY` | the operator only |

Log in with AWS SSO. There are no long-lived access keys.

```bash
aws sso login --profile <your-profile>
```

## Connect

From the repo root, in a terminal you keep open:

```bash
uv run connect.py
```

It updates your kubeconfig, starts the port-forwards, restarts any that drop, and sets the Helix CLI context if the CLI is installed. Ctrl+C stops all of them.

| Service | URL |
|---|---|
| Helix API | <http://localhost:8080> |
| NeMo Studio | <http://localhost:8080/studio> |
| Grafana | <http://localhost:3000> (user `admin`) |
| MLflow | <http://localhost:5001> (not 5000: macOS AirPlay Receiver uses that port) |
| Prometheus (only with `--only prometheus`) | <http://localhost:9090> |

The Grafana password is in a Kubernetes secret. connect.py prints the command; here it is for both shells:

```bash
kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 --decode; echo
```

```powershell
[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String((kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}')))
```

Useful options: `--only helix,grafana`, `--profile <aws profile>`, `--workspace exp-alice`, `--skip-kubeconfig`, `--print-only` (show the commands without running them). Exit codes: 3 means aws or kubectl is missing, 4 means AWS login failed, 5 means a local port is taken (an old connect.py may still be running).

Grafana has three dashboards under the `nemo-helix` tag: GPU, Training and Inference (vLLM).

## Experiments

See [experiments/README.md](experiments/README.md). In short: copy `_template` to your own folder, set `HELIX_WORKSPACE=exp-<name>`, and call the shared model. The template's first run creates the shared model `shared/base` (10 to 20 minutes). Don't deploy other models.

## Costs

The cluster costs money for every hour it exists, whether anyone uses it or not. Rough on-demand prices in `us-east-1` (check current pricing before relying on them):

| Item | Per hour |
|---|---|
| 2 × `g6e.2xlarge` (L40S 48 GB; about $2.24 each) | about $4.48 |
| 1 × `m7i.2xlarge` | about $0.40 |
| EKS control plane (standard support) | $0.10 |
| NAT gateway, plus data processing | about $0.045 |

That adds up to about $7.30 per hour, or roughly $175 per day, before EBS, EFS, S3 and data transfer. `helmfile destroy` alone does not stop these costs; the nodes and the NAT gateway keep running until the operator runs `make down`. After a teardown only the two S3 buckets remain (and EFS if `keep_efs = true`).

## Later options

These are out of scope for now:

- Helix auth with OIDC and per-workspace RBAC (Viewer, Editor, Admin). Workspaces would then become real access boundaries.
- EFA and GPUDirect RDMA for multi-node training. AWS offers EFA on G7e only from `g7e.8xlarge` up, so this needs two `g7e.12xlarge` (or larger), the EFA device plugin, Kyverno and `multinodeNetworking.aws` in the Helix chart.
- A second teacher model next to `shared/base` on node B through GPU time-slicing.
