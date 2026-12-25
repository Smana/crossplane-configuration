"""Turn `crossplane render` output on stdin into objects a cluster without GPU or operators accepts.

Everything the proof is about (ScaledObject, models, Service, image volumes, pod security) is
applied exactly as rendered. Only the vLLM process and its node requirements are replaced.
"""
import sys

import yaml

KEEP = {"Deployment", "Service", "ServiceAccount", "ScaledObject", "AgentgatewayModel",
        "AgentgatewayBackend", "HTTPRoute"}
PYTHON = "docker.io/library/python:3.13-alpine"

out = []
for doc in yaml.safe_load_all(sys.stdin):
    if not doc or doc["kind"] not in KEEP:
        continue
    doc["metadata"].pop("ownerReferences", None)
    if doc["kind"] == "Deployment":
        pod = doc["spec"]["template"]["spec"]
        for field in ("nodeSelector", "tolerations", "runtimeClassName"):
            pod.pop(field, None)
        pod["volumes"].append({"name": "fake", "configMap": {"name": "fake-vllm"}})
        vllm = pod["containers"][0]
        vllm.update(image=PYTHON, command=["python3", "/fake/fake_vllm.py"],
                    resources={"requests": {"cpu": "50m", "memory": "64Mi"}, "limits": {"memory": "128Mi"}})
        vllm.pop("args")
        vllm["volumeMounts"].append({"name": "fake", "mountPath": "/fake", "readOnly": True})
    out.append(doc)
yaml.safe_dump_all(out, sys.stdout, sort_keys=False)
