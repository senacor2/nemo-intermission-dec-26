# Experiments

Free space for trying things against the shared NeMo Helix cluster. Everything here runs on macOS and Windows.

## Rules

- Work only in your own folder (`experiments/<name>/`) and your own Helix workspace `exp-<name>`.
- Never put keys, tokens or `.env` files in this folder. Secrets live in the repo-root `.env`, which git ignores.
- Don't create model deployments. Node B has one GPU and `shared/base` uses it. Call the shared model, or your own adapters on it. The template creates `shared/base` on its first run if it doesn't exist yet.
- Don't change anything in the `shared` workspace.
- Outputs go to `<name>/outputs/`, which git ignores. Don't commit data files.

Two things affect other people:

- Training jobs run on node A, which has one GPU, so Volcano queues jobs one after another. Agree with the team before starting long runs.
- A multi-node training job needs both GPU nodes, so `shared/base` has to be deleted while it trains. During that time calls to the shared model fail.

## Getting started

Prerequisites: the tools from the [root README](../README.md#prerequisites) and access to the cluster (ask the operator to add your IP and AWS principal).

1. Copy the template to a folder named after you:

   ```bash
   cp -r _template alice
   ```

   ```powershell
   Copy-Item -Recurse _template alice
   ```

2. In the repo-root `.env` (copy it from `.env.example` if you don't have one), set your workspace:

   ```
   HELIX_WORKSPACE=exp-alice
   ```

3. In a second terminal, from the repo root, open the port-forwards and keep them running:

   ```bash
   uv run connect.py
   ```

4. From `experiments/`, run the template:

   ```bash
   uv run alice/hello_helix.py
   ```

   It creates `exp-alice` if needed, creates the shared base model `shared/base` if nobody has yet (the first start takes 10 to 20 minutes), lists the models you can see, sends one prompt to the shared base model, saves the answer to `alice/outputs/` and logs a metric to the MLflow experiment `exp-alice` (<http://localhost:5001>).

For the notebook version, start Jupyter from `experiments/` and open `alice/hello_helix.ipynb`:

```bash
uv run jupyter lab
```

The first `uv run` installs the dependencies from `uv.lock` into `experiments/.venv` (about 750 MB). The template refuses `shared`, `default`, `system` and any workspace not starting with `exp-`.
