# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Open port-forwards from this laptop to NeMo Helix, Grafana, MLflow (and optionally Prometheus).

    uv run connect.py [--region us-east-1] [--cluster nemo-helix] [--profile <aws profile>]
                      [--workspace <helix workspace>] [--only helix,grafana,mlflow,prometheus]
                      [--skip-kubeconfig] [--print-only]

Defaults come from .env at the repo root, CLI flags override them. Works on macOS and Windows.
Every forward binds 127.0.0.1 only.

Exit codes: 0 ok / Ctrl+C, 2 bad arguments, 3 aws or kubectl missing, 4 AWS auth failed,
5 local port already in use.
"""

from __future__ import annotations

import argparse
import os
import platform
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass, field
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent
IS_WINDOWS = platform.system() == "Windows"

HELIX_CLI_CONTEXT = "nemo-helix-aws"
HELIX_SDK_VERSION = "0.11.0"


@dataclass(frozen=True)
class Forward:
    key: str
    namespace: str
    service: str
    local_port: int
    remote_port: int
    path: str = "/"
    default: bool = True  # False: only started when named in --only


# Service names and ports.
# Helix API service of chart 0.11.0, port 8080:
# https://docs.nvidia.com/nemo-helix/v0.11/documentation/kubernetes-deployment/helm/helm-reference.md
FORWARDS: dict[str, Forward] = {
    f.key: f
    for f in (
        Forward("helix", "nemo-helix", "nemo-helix-api", 8080, 8080),
        Forward("grafana", "monitoring", "kube-prometheus-stack-grafana", 3000, 80),
        # Local 5001, not 5000: macOS AirPlay Receiver listens on *:5000 and answers 403 Forbidden.
        Forward("mlflow", "mlflow", "mlflow", 5001, 5000),
        Forward("prometheus", "monitoring", "kube-prometheus-stack-prometheus", 9090, 9090, default=False),
    )
}
# Studio is served by the Helix API under /studio (no separate service, no port 8081):
# https://docs.nvidia.com/nemo-helix/v0.11/documentation/studio.md
STUDIO_ALIAS = "studio"
STUDIO_PATH = "/studio"

GRAFANA_PASSWORD_CMD_POSIX = (
    "kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 --decode; echo"
)
GRAFANA_PASSWORD_CMD_PWSH = (
    "[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String("
    "(kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}')))"
)

POLL_S = 2.0
BACKOFF_MAX_S = 30.0


def log(msg: str) -> None:
    print(f"[connect {time.strftime('%H:%M:%S')}] {msg}", flush=True)


def read_dotenv(path: Path) -> dict[str, str]:
    """Minimal .env parser: KEY=VALUE lines, # comments, optional quotes, optional 'export '."""
    values: dict[str, str] = {}
    if not path.is_file():
        return values
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[len("export "):].lstrip()
        key, sep, value = line.partition("=")
        if not sep:
            continue
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        values[key.strip()] = value
    return values


def parse_args(argv: list[str] | None, env: dict[str, str]) -> argparse.Namespace:
    def pick(name: str, default: str | None = None) -> str | None:
        return os.environ.get(name) or env.get(name) or default

    p = argparse.ArgumentParser(description="Port-forwards to NeMo Helix on EKS (127.0.0.1 only).")
    p.add_argument("--region", default=pick("AWS_REGION", "us-east-1"))
    p.add_argument("--cluster", default=pick("CLUSTER_NAME", "nemo-helix"))
    p.add_argument("--profile", default=pick("AWS_PROFILE"))
    p.add_argument("--workspace", default=pick("HELIX_WORKSPACE"))
    p.add_argument("--only", default=None, help="comma list of: helix,studio,grafana,mlflow,prometheus")
    p.add_argument("--skip-kubeconfig", action="store_true")
    p.add_argument("--print-only", action="store_true", help="print the commands and exit")
    args = p.parse_args(argv)

    if args.only:
        keys = []
        for k in (s.strip() for s in args.only.split(",")):
            if not k:
                continue
            if k == STUDIO_ALIAS:
                k = "helix"  # Studio is part of the Helix API service
            if k not in FORWARDS:
                p.error(f"unknown service '{k}' in --only (choose from {STUDIO_ALIAS},{','.join(FORWARDS)})")
            if k not in keys:
                keys.append(k)
        args.services = keys
    else:
        args.services = [k for k, f in FORWARDS.items() if f.default]
    return args


def install_hint(tool: str) -> str:
    if IS_WINDOWS:
        pkg = {"aws": "Amazon.AWSCLI", "kubectl": "Kubernetes.kubectl"}[tool]
        return f"winget install {pkg}"
    pkg = {"aws": "awscli", "kubectl": "kubectl"}[tool]
    return f"brew install {pkg}"


def check_tools() -> None:
    missing = [t for t in ("aws", "kubectl") if shutil.which(t) is None]
    if missing:
        for t in missing:
            log(f"'{t}' not found on PATH. Install it with: {install_hint(t)}")
        sys.exit(3)


def kubeconfig_cmd(args: argparse.Namespace) -> list[str]:
    cmd = ["aws", "eks", "update-kubeconfig", "--region", args.region, "--name", args.cluster]
    if args.profile:
        cmd += ["--profile", args.profile]
    return cmd


def update_kubeconfig(args: argparse.Namespace) -> None:
    res = subprocess.run(kubeconfig_cmd(args), capture_output=True, text=True)
    if res.returncode != 0:
        err = (res.stderr or res.stdout).strip()
        log(f"aws eks update-kubeconfig failed: {err}")
        login = "aws sso login" + (f" --profile {args.profile}" if args.profile else "")
        log(f"Log in first: {login}")
        sys.exit(4)
    log(res.stdout.strip() or "kubeconfig updated")


def port_forward_cmd(f: Forward) -> list[str]:
    # Never --address 0.0.0.0: the forwards must not be reachable from the network.
    return [
        "kubectl", "port-forward", "--address", "127.0.0.1",
        "-n", f.namespace, f"svc/{f.service}", f"{f.local_port}:{f.remote_port}",
    ]


def port_free(port: int) -> bool:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        if not IS_WINDOWS:
            # Allow rebinding a port in TIME_WAIT from a previous run (same semantics as kubectl's own bind).
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            s.bind(("127.0.0.1", port))
        except OSError:
            return False
    return True


def check_ports(forwards: list[Forward]) -> None:
    taken = [f for f in forwards if not port_free(f.local_port)]
    if taken:
        for f in taken:
            log(f"Local port {f.local_port} ({f.key}) is already in use. Free it and run again "
                f"(ports are fixed; other tools rely on them). An old connect.py may still be running.")
        sys.exit(5)


@dataclass
class Child:
    fwd: Forward
    proc: subprocess.Popen | None = None
    restarts: int = 0
    next_start: float = 0.0
    backoff: float = 1.0
    started_at: float = field(default=0.0)
    errlog: object = None

    def start(self) -> None:
        # stderr to a temp file, not a pipe: a pipe nobody reads fills up and blocks kubectl.
        if self.errlog is None:
            self.errlog = tempfile.TemporaryFile(mode="w+", encoding="utf-8")
        self.errlog.seek(0)
        self.errlog.truncate()
        kwargs: dict = {"stdout": subprocess.DEVNULL, "stderr": self.errlog}
        if IS_WINDOWS:
            # Own process group: Ctrl+C in the console goes to us only; we terminate children ourselves.
            kwargs["creationflags"] = subprocess.CREATE_NEW_PROCESS_GROUP
        else:
            kwargs["start_new_session"] = True
        self.proc = subprocess.Popen(port_forward_cmd(self.fwd), **kwargs)
        self.started_at = time.monotonic()


def stop_all(children: list[Child]) -> None:
    for c in children:
        if c.proc and c.proc.poll() is None:
            c.proc.terminate()
    deadline = time.monotonic() + 5
    for c in children:
        if c.proc is None:
            continue
        try:
            c.proc.wait(timeout=max(0.1, deadline - time.monotonic()))
        except subprocess.TimeoutExpired:
            c.proc.kill()
            c.proc.wait()


def print_urls(forwards: list[Forward]) -> None:
    rows = []
    for f in forwards:
        rows.append((f.key, f"http://localhost:{f.local_port}{f.path}"))
        if f.key == "helix":
            rows.append(("studio", f"http://localhost:{f.local_port}{STUDIO_PATH}"))
    width = max(len(k) for k, _ in rows)
    print()
    print("  Service".ljust(width + 4) + "URL")
    for k, url in rows:
        print(f"  {k.ljust(width)}  {url}")
    print()
    if any(f.key == "grafana" for f in forwards):
        print("  Grafana user: admin. Password:")
        print(f"    zsh:        {GRAFANA_PASSWORD_CMD_POSIX}")
        print(f"    PowerShell: {GRAFANA_PASSWORD_CMD_PWSH}")
        print()


def helix_cli_cmd(workspace: str | None) -> list[str]:
    # CLI contexts: https://docs.nvidia.com/nemo-helix/v0.11/documentation/reference/cli-reference/connect-to-deployments.md
    cmd = ["nemo", "config", "set", "--context", HELIX_CLI_CONTEXT, "--base-url", "http://localhost:8080"]
    if workspace:
        cmd += ["--workspace", workspace]
    return cmd + ["--activate"]


def configure_helix_cli(workspace: str | None) -> None:
    if shutil.which("nemo") is None:
        log(f'Helix CLI not found. Install it with: uv tool install "nemo-helix=={HELIX_SDK_VERSION}"')
        log(f"then run: {' '.join(helix_cli_cmd(workspace))}")
        return
    res = subprocess.run(helix_cli_cmd(workspace), capture_output=True, text=True)
    if res.returncode == 0:
        log(f"Helix CLI context '{HELIX_CLI_CONTEXT}' -> http://localhost:8080"
            + (f", workspace {workspace}" if workspace else ""))
    else:
        log(f"Could not set the Helix CLI context: {(res.stderr or res.stdout).strip()}")


def supervise(children: list[Child]) -> None:
    for c in children:
        c.start()
        log(f"{c.fwd.key}: 127.0.0.1:{c.fwd.local_port} -> {c.fwd.namespace}/svc/{c.fwd.service}:{c.fwd.remote_port}")
    while True:
        time.sleep(POLL_S)
        now = time.monotonic()
        for c in children:
            if c.proc is not None:
                code = c.proc.poll()
                if code is None:
                    # Healthy for a minute: reset backoff.
                    if now - c.started_at > 60:
                        c.backoff = 1.0
                    continue
                c.errlog.seek(0)
                err = c.errlog.read().strip().splitlines()
                last = err[-1] if err else ""
                log(f"{c.fwd.key}: port-forward exited ({code}) {last} -> restart in {c.backoff:.0f}s")
                c.proc = None
                c.next_start = now + c.backoff
                c.backoff = min(c.backoff * 2, BACKOFF_MAX_S)
            elif now >= c.next_start:
                c.restarts += 1
                c.start()
                log(f"{c.fwd.key}: restarted (#{c.restarts})")


def main(argv: list[str] | None = None) -> int:
    env = read_dotenv(REPO_ROOT / ".env")
    args = parse_args(argv, env)
    forwards = [FORWARDS[k] for k in args.services]

    if args.print_only:
        if not args.skip_kubeconfig:
            print(" ".join(kubeconfig_cmd(args)))
        for f in forwards:
            print(" ".join(port_forward_cmd(f)))
        print(" ".join(helix_cli_cmd(args.workspace)))
        return 0

    check_tools()
    if not args.skip_kubeconfig:
        update_kubeconfig(args)
    check_ports(forwards)
    if "helix" in args.services:
        configure_helix_cli(args.workspace)
    print_urls(forwards)

    def _interrupt(signum, frame):  # SIGTERM (and a SIGINT that was ignored) end the run like Ctrl+C
        raise KeyboardInterrupt

    signal.signal(signal.SIGINT, _interrupt)
    if hasattr(signal, "SIGTERM"):
        signal.signal(signal.SIGTERM, _interrupt)
    if IS_WINDOWS and hasattr(signal, "SIGBREAK"):
        signal.signal(signal.SIGBREAK, _interrupt)

    children = [Child(f) for f in forwards]
    try:
        supervise(children)
    except KeyboardInterrupt:
        log("stopping port-forwards ...")
    finally:
        stop_all(children)
    log("all port-forwards stopped")
    return 0


if __name__ == "__main__":
    sys.exit(main())
