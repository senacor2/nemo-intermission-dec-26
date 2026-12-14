"""Hello Helix: the smallest useful experiment. Copy _template/ to <name>/ and run from experiments/:

    uv run <name>/hello_helix.py

Needs `uv run connect.py` running in another terminal (Helix on :8080, MLflow on :5001) and
HELIX_WORKSPACE=exp-<name> in the repo's .env. The notebook hello_helix.ipynb has the same cells.

The first run anywhere creates the shared base model shared/base and waits 10 to 20 minutes for it.
"""

from __future__ import annotations

import os
import sys
from datetime import datetime
from pathlib import Path

os.environ.setdefault("MLFLOW_DISABLE_AGENT_HINT", "1")  # quiet MLflow import banner

import mlflow  # noqa: E402
from nemo_helix_plugin.client.client import NemoClient  # noqa: E402
from nemo_helix_plugin.client.errors import NotFoundError  # noqa: E402
from nemo_helix_plugin.files.storage_config import HuggingfaceStorageConfig  # noqa: E402
from nemo_helix_plugin.files.types import CreateFilesetRequest  # noqa: E402
from nemo_helix_plugin.models.types import (  # noqa: E402
    ContainerExecutorConfig,
    CreateModelDeploymentConfigRequest,
    CreateModelDeploymentRequest,
    CreateModelEntityRequest,
    Engine,
    ModelDeploymentConfigModelSpec,
)
from nemo_helix_plugin.workspaces.types import CreateWorkspaceRequest  # noqa: E402

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
HELIX_URL = os.environ.get("NHX_BASE_URL", "http://localhost:8080")
MLFLOW_URL = "http://localhost:5001"
RESERVED = {"shared", "default", "system"}

# The shared base model: one vLLM deployment with LoRA enabled on GPU node B, used by everyone.
SHARED_WS = "shared"
BASE_REPO = "nvidia/Llama-3.1-Nemotron-Nano-8B-v1"  # Hugging Face repo, not gated
BASE_ENTITY = "llama-3.1-nemotron-nano-8b-v1"  # Helix model entity; must be lowercase
BASE_DEPLOYMENT = "base"
SHARED_MODEL = f"{SHARED_WS}/{BASE_ENTITY}"


def dotenv(path: Path) -> dict[str, str]:
    out: dict[str, str] = {}
    if path.is_file():
        for line in path.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, _, v = line.partition("=")
                out[k.strip()] = v.strip().strip("'\"")
    return out


def workspace() -> str:
    ws = os.environ.get("HELIX_WORKSPACE") or dotenv(REPO / ".env").get("HELIX_WORKSPACE", "")
    if not ws:
        sys.exit("Set HELIX_WORKSPACE=exp-<your-name> in the repo's .env (see experiments/README.md).")
    if ws in RESERVED or not ws.startswith("exp-"):
        sys.exit(f"HELIX_WORKSPACE={ws!r} is not allowed: use your own exp-<name> workspace, "
                 f"never {', '.join(sorted(RESERVED))}.")
    return ws


def deployment_status(client: NemoClient) -> str | None:
    """Status of shared/base (CREATED, PENDING, READY, ...), or None if it doesn't exist."""
    try:
        dep = client.models.get_deployment(workspace=SHARED_WS, name=BASE_DEPLOYMENT).data()
    except NotFoundError:
        return None
    return str(getattr(dep.status, "value", dep.status)).upper()


def ensure_shared_base(client: NemoClient) -> None:
    """Create the shared base model and its deployment shared/base if missing, then wait until it answers.

    Does nothing but wait when shared/base already exists. The first start pulls the vLLM image and the
    model weights onto GPU node B, which takes 10 to 20 minutes.
    """
    status = deployment_status(client)
    if status is None:
        client.workspaces.create_workspace(
            body=CreateWorkspaceRequest(name=SHARED_WS, description="shared models"), exist_ok=True)
        # A fileset that points at the Hugging Face repo, and a model entity on top of it.
        client.files.create_fileset(
            workspace=SHARED_WS,
            body=CreateFilesetRequest(name=BASE_ENTITY, description=f"HF {BASE_REPO}", cache=True,
                                      storage=HuggingfaceStorageConfig(repo_id=BASE_REPO, repo_type="model")),
            exist_ok=True)
        client.models.create_model(
            workspace=SHARED_WS,
            body=CreateModelEntityRequest(name=BASE_ENTITY, fileset=f"{SHARED_WS}/{BASE_ENTITY}"),
            exist_ok=True)
        # How to serve it: vLLM on one GPU, with LoRA so adapters can be hot-loaded later.
        config = client.models.create_deployment_config(
            workspace=SHARED_WS,
            body=CreateModelDeploymentConfigRequest(
                name=f"{BASE_DEPLOYMENT}-{BASE_ENTITY}",
                engine=Engine.VLLM,
                model_spec=ModelDeploymentConfigModelSpec(model_namespace=SHARED_WS, model_name=BASE_ENTITY,
                                                          lora_enabled=True),
                executor_config=ContainerExecutorConfig(
                    gpu=1, disk_size="50Gi", image_tag="v0.32.0",  # vLLM 0.32, the platform default
                    additional_args=["--max-model-len=8192"]),  # fits model and KV cache on one 48 GB GPU
            ),
            exist_ok=True).data()
        client.models.create_deployment(
            workspace=SHARED_WS, body=CreateModelDeploymentRequest(name=BASE_DEPLOYMENT, config=config.name),
            exist_ok=True)
        print(f"created deployment {SHARED_WS}/{BASE_DEPLOYMENT} (first start takes 10-20 minutes)")
    elif status not in {"CREATED", "PENDING", "READY"}:
        sys.exit(f"{SHARED_WS}/{BASE_DEPLOYMENT} is {status}. Look at it in Studio or with "
                 f"`kubectl -n nemo-helix get pods` before trying again.")

    if status != "READY":
        print(f"waiting for {SHARED_WS}/{BASE_DEPLOYMENT} to be READY ...")
        if not client.models.wait_for_deployment_status(BASE_DEPLOYMENT, "READY", workspace=SHARED_WS,
                                                        timeout=1800, poll_interval=15):
            sys.exit(f"{SHARED_WS}/{BASE_DEPLOYMENT} is still {deployment_status(client)} after 30 minutes.")
    client.models.wait_for_gateway(BASE_DEPLOYMENT, workspace=SHARED_WS, timeout=120)
    if not client.models.wait_for_model(SHARED_MODEL, workspace=SHARED_WS, timeout=300):
        sys.exit(f"{SHARED_MODEL} is not reachable through the gateway after 5 minutes.")
    print(f"{SHARED_MODEL} is ready")


def main() -> None:
    ws = workspace()
    client = NemoClient(base_url=HELIX_URL, workspace=ws)

    # 1. Own workspace (idempotent).
    client.workspaces.create_workspace(body=CreateWorkspaceRequest(name=ws, description="experiment"), exist_ok=True)
    print(f"workspace: {ws}")

    # 2. The shared base model: created on the first run, reused afterwards.
    ensure_shared_base(client)

    # 3. What models can I see?
    for scope in (ws, "shared"):
        names = [m.name for m in client.models.list_models(workspace=scope).items()]
        print(f"models in {scope}: {names or '-'}")

    # 4. One prompt to the shared base model, through the gateway of my workspace.
    model = SHARED_MODEL
    oai = client.models.get_openai_client(workspace=ws)
    resp = oai.chat.completions.create(
        model=model,
        messages=[{"role": "user", "content": "In one sentence: what is LoRA fine-tuning?"}],
        max_tokens=120,
        temperature=0.2,
    )
    answer = resp.choices[0].message.content
    print(f"\n{model} says:\n{answer}\n")

    # 5. Outputs stay local (experiments/**/outputs/ is gitignored).
    out_dir = HERE / "outputs"
    out_dir.mkdir(exist_ok=True)
    (out_dir / "hello_answer.txt").write_text(answer or "", encoding="utf-8")

    # 6. A dummy metric in MLflow experiment exp-<name>.
    mlflow.set_tracking_uri(MLFLOW_URL)
    mlflow.set_experiment(ws)
    with mlflow.start_run(run_name=f"hello-{datetime.now():%Y%m%d-%H%M%S}"):
        mlflow.log_param("model", model)
        mlflow.log_metric("answer_chars", len(answer or ""))
    print(f"logged to MLflow experiment '{ws}': {MLFLOW_URL}")


if __name__ == "__main__":
    main()
