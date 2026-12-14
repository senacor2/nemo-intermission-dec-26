# /// script
# requires-python = ">=3.11"
# dependencies = ["diagrams==0.25.1"]
# ///
"""Render the AWS architecture diagram for the README.

Needs Graphviz (`brew install graphviz`). From the repo root:

    uv run docs/diagrams/aws.py

Writes docs/images/aws-architecture-light.png and -dark.png.
"""

from __future__ import annotations

from pathlib import Path

from diagrams import Cluster, Diagram, Edge
from diagrams.aws.compute import EKS
from diagrams.aws.network import NATGateway
from diagrams.aws.security import SingleSignOn
from diagrams.aws.storage import EFS, S3
from diagrams.k8s.compute import Job, Pod
from diagrams.onprem.client import Users
from diagrams.onprem.mlops import Mlflow
from diagrams.onprem.monitoring import Grafana, Prometheus
from diagrams.onprem.network import Internet

OUT = Path(__file__).resolve().parent.parent / "images"

THEMES = {
    "light": {
        "bg": "white",
        "fg": "#1f2328",
        "muted": "#59636e",
        "edge": "#59636e",
        "aws": ("#fff8f0", "#ff9900"),
        "vpc": ("#f3f8ec", "#7aa116"),
        "eks": ("#eef4ff", "#3b6fd8"),
        "node": ("#ffffff", "#9aa4b0"),
        "gpu": ("#f1f8e4", "#76b900"),
        "client": ("#f6f8fa", "#9aa4b0"),
        "plain": ("#ffffff", "#ffffff"),
    },
    "dark": {
        "bg": "#0d1117",
        "fg": "#e6edf3",
        "muted": "#9198a1",
        "edge": "#9198a1",
        "aws": ("#1c1710", "#ff9900"),
        "vpc": ("#141b0f", "#7aa116"),
        "eks": ("#111a2b", "#5b8def"),
        "node": ("#161b22", "#3d444d"),
        "gpu": ("#18220c", "#76b900"),
        # Users/Internet icons are dark outlines: keep them on a light card.
        "client": ("#d1d9e0", "#d1d9e0"),
        "plain": ("#161b22", "#161b22"),
    },
}


def box(t: dict, key: str, *, bold: bool = False) -> dict:
    fill, line = t[key]
    return {
        "bgcolor": fill,
        "pencolor": line,
        "penwidth": "2" if bold else "1.4",
        "fontcolor": "#1f2328" if key == "client" else t["fg"],
        "fontname": "Helvetica-Bold" if bold else "Helvetica",
        "fontsize": "15" if bold else "13",
        "style": "rounded",
        "margin": "18",
    }


def render(theme: str) -> None:
    t = THEMES[theme]
    graph_attr = {
        "bgcolor": t["bg"],
        "fontcolor": t["fg"],
        "fontname": "Helvetica",
        "pad": "0.4",
        "nodesep": "0.55",
        "ranksep": "0.9",
        "splines": "spline",
        "dpi": "130",
    }
    node_attr = {"fontcolor": t["fg"], "fontname": "Helvetica", "fontsize": "12"}
    edge_attr = {"color": t["edge"], "fontcolor": t["muted"], "fontname": "Helvetica", "fontsize": "11"}

    def edge(label: str = "", *, style: str = "solid", color: str | None = None) -> Edge:
        return Edge(label=label, style=style, color=color or t["edge"], fontcolor=t["muted"], penwidth="1.4")

    with Diagram(
        "",
        filename=str(OUT / f"aws-architecture-{theme}"),
        outformat="png",
        show=False,
        direction="LR",
        graph_attr=graph_attr,
        node_attr=node_attr,
        edge_attr=edge_attr,
    ):
        with Cluster("Your laptop", graph_attr=box(t, "client")):
            team = Users("connect.py\nport-forward to 127.0.0.1", fontcolor="#1f2328")

        with Cluster("AWS · us-east-1", graph_attr=box(t, "aws", bold=True)):
            with Cluster("Access", graph_attr=box(t, "plain")):
                sso = SingleSignOn("SSO login\nno static keys")
                api = EKS("EKS API endpoint\nallowed_cidrs only")

            with Cluster("VPC 10.40.0.0/16 · EKS 1.37 · node groups in one AZ", graph_attr=box(t, "vpc", bold=True)):
                with Cluster("system · m7i.2xlarge", graph_attr=box(t, "node")):
                    helix = Pod("NeMo Helix\nAPI · controller · Volcano")
                    mlflow = Mlflow("MLflow")
                    Prometheus("Prometheus · OTel")
                    Grafana("Grafana")

                with Cluster("GPU nodes · cluster placement group", graph_attr=box(t, "gpu", bold=True)):
                    with Cluster("node A · g6e.2xlarge · 1 GPU", graph_attr=box(t, "node")):
                        train = Job("Customizer\nLoRA training")
                    with Cluster("node B · g6e.2xlarge · 1 GPU", graph_attr=box(t, "node")):
                        serve = Pod("vLLM shared/base\n+ LoRA adapters")

                efs = EFS("EFS\nshared job storage")
                nat = NATGateway("NAT gateway")

            data = S3("S3 nemo-helix-data\nHelix files · MLflow artifacts")

        with Cluster("Internet", graph_attr=box(t, "client")):
            ext = Internet("NGC images\nHugging Face weights", fontcolor="#1f2328")

        team >> edge("SSO", style="dashed") >> sso
        team >> edge("kubectl") >> api >> helix
        helix >> edge("trains") >> train
        helix >> edge("serves") >> serve
        [train, serve] >> edge(style="dotted") >> efs
        mlflow >> edge("IRSA", style="dashed") >> data
        # Keep S3 in the storage column next to EFS instead of above the VPC.
        train >> Edge(style="invis") >> data
        serve >> edge("image + weight pulls", style="dashed") >> nat >> ext

if __name__ == "__main__":
    OUT.mkdir(parents=True, exist_ok=True)
    for name in THEMES:
        render(name)
        print(f"wrote {OUT / f'aws-architecture-{name}.png'}")
