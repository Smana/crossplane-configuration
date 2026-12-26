# Run: kcl test . -Y settings-example.yaml
import file
import regex
import yaml

_kind = lambda kind: str -> [any] {
    [r for r in items if r.kind == kind]
}
_pod = lambda -> any {
    _kind("Deployment")[0].spec.template.spec
}
_named = lambda kind: str, name: str -> any {
    [r for r in _kind(kind) if r.metadata.name == name][0]
}

test_weights_are_read_only_images = lambda {
    _spec = _pod()
    _images = {v.name: v.image.reference for v in _spec.volumes if v?.image}
    assert _images["base"] == option("params").oxr.spec.model.image
    assert len(_images) == 3, "one image volume for the base model and one per adapter"
    _mounts = {m.mountPath: m for m in _spec.containers[0].volumeMounts}
    assert all_true([_mounts[p].readOnly for p in ["/models/base", "/models/loras/xplane-coder-sql", "/models/loras/xplane-coder-docs"]])
    assert not any_true([v?.persistentVolumeClaim != Undefined for v in _spec.volumes]), "weights never come from a shared volume"
}

test_pod_holds_no_credentials = lambda {
    _spec = _pod()
    assert _spec.automountServiceAccountToken == False
    assert _kind("ServiceAccount")[0].automountServiceAccountToken == False
    assert not _spec.containers[0]?.envFrom
    assert not any_true([e?.valueFrom != Undefined for e in _spec.containers[0].env])
    assert len(_kind("ExternalSecret")) == 0
}

test_pod_is_restricted = lambda {
    _spec = _pod()
    _container = _spec.containers[0].securityContext
    assert _spec.securityContext.runAsNonRoot and _spec.securityContext.seccompProfile.type == "RuntimeDefault"
    assert _container.readOnlyRootFilesystem and not _container.allowPrivilegeEscalation
    assert _container.capabilities.drop == ["ALL"]
}

test_pod_is_offline = lambda {
    _env = {e.name: e.value for e in _pod().containers[0].env}
    assert _env["HF_HUB_OFFLINE"] == "1" and _env["TRANSFORMERS_OFFLINE"] == "1"
}

test_vllm_image_is_pinned_by_digest = lambda {
    assert regex.match(_VLLM_IMAGE, "^vllm/vllm-openai:v[0-9.]+@sha256:[a-f0-9]{64}$")
}

test_zero_is_kept = lambda {
    assert _default(0, 1) == 0 and _default(Undefined, 1) == 1 and _default(None, 1) == 1
    assert _kind("ScaledObject")[0].spec.minReplicaCount == 0
    assert _pod().containers[0].readinessProbe.initialDelaySeconds == 0
}

test_startup_probe_allows_15_minutes = lambda {
    _startup = _pod().containers[0].startupProbe
    assert _startup.periodSeconds * _startup.failureThreshold == 900
}

test_gpu_and_replicas = lambda {
    _res = _pod().containers[0].resources
    assert _res.requests == {cpu = "2", memory = "10Gi", "nvidia.com/gpu" = "1"}
    assert _res.limits == {cpu = "4", memory = "13Gi", "nvidia.com/gpu" = "1"}
    assert not _kind("Deployment")[0].spec?.replicas, "KEDA owns the replica count"
}

# KEDA fires when a query is above activationThreshold, so one request must be enough.
test_triggers = lambda {
    _spec = _kind("ScaledObject")[0].spec
    assert _spec.cooldownPeriod == 900 and _spec.maxReplicaCount == 2
    assert len(_spec.triggers) == 2
    assert all_true([t.metadata.activationThreshold == "0" for t in _spec.triggers])
    _wake = _spec.triggers[0].metadata
    assert _wake.query == "sum(increase(agentgateway_requests_total{backend=~\"(/?llm[:/](model:)?)(xplane-coder|xplane-coder-base|xplane-coder-completions|xplane-coder-sql|xplane-coder-docs)([/:].*)?\"}[2m]))"
    _busy = _spec.triggers[1].metadata
    assert _busy.query == "sum(vllm:num_requests_running{model_name=\"xplane-coder\"}) + sum(vllm:num_requests_waiting{model_name=\"xplane-coder\"})"
    assert _busy.threshold == "8", "another pod is added when each one is full"
}

test_serving_condition = lambda {
    _reason = lambda deployment: any -> str {
        _servingFor(deployment).reason
    }
    _available = {conditions = [{type = "Available", status = "True"}]}
    assert _reason(None) == "Stopped"
    assert _reason({spec = {replicas = 0}, status = _available}) == "Stopped", "a Deployment at zero is Available"
    assert _reason({
        spec = {replicas = 1}
    }) == "Starting"
    assert _reason({spec = {replicas = 1}, status = _available}) == "Available"
}

test_stopped_model_is_ready = lambda {
    assert _kind("Deployment")[0].metadata.annotations["krm.kcl.dev/ready"] == "True"
    assert _kind("Conditions")[0].conditions[0].condition.reason == "Stopped"
}

test_canary_models = lambda {
    _public = _named("AgentgatewayModel", "xplane-coder").spec
    assert [[t.modelRef.name, t.model, t.weight] for t in _public.virtualModel.weighted.targets] == [["xplane-coder-base", "xplane-coder", 85], ["xplane-coder-sql", "xplane-coder-sql", 15]]
    _base = _named("AgentgatewayModel", "xplane-coder-base").spec
    assert _base.visibility == "Internal" and _base.match.model == "xplane-coder"
    assert _base.custom.backendRef.name == "xplane-coder"
    assert [f.type for f in _base.custom.formats] == ["Completions"]
    assert len(_kind("AgentgatewayModel")) == 4, "public, base and one per adapter"
}

test_model_is_ready_when_accepted = lambda {
    assert _named("AgentgatewayModel", "xplane-coder").metadata.annotations["krm.kcl.dev/ready"] == "True"
    assert not _named("AgentgatewayModel", "xplane-coder-base").metadata.annotations?["krm.kcl.dev/ready"]
}

test_completions_route = lambda {
    _rule = _kind("HTTPRoute")[0].spec.rules[0]
    assert _rule.matches[0].path == {type = "Exact", value = "/v1/completions"}
    _backend = _named("AgentgatewayBackend", _rule.backendRefs[0].name).spec
    assert _backend.ai.provider.custom.model == "xplane-coder"
    assert _backend.policies.ai.routes == {"/v1/completions" = "Detect"}
}

test_network_policy = lambda {
    _spec = _kind("CiliumNetworkPolicy")[0].spec
    _peers = [r.fromEndpoints[0].matchLabels for r in _spec.ingress]
    assert _peers[0] == {"io.kubernetes.pod.namespace" = "ai-gateway", "gateway.networking.k8s.io/gateway-name" = "ai-gateway"}
    assert _peers[1]["app.kubernetes.io/name"] == "vmagent"
    assert _peers[2]["app.kubernetes.io/name"] == "evaluator", "a claim adds peers to the defaults"
    assert len(_spec.egress) == 1 and [p.port for p in _spec.egress[0].toPorts[0].ports] == ["53", "53"], "DNS is the only egress"
}

test_args = lambda {
    _args = _pod().containers[0].args
    assert _args == _managedVllmArgs + ["--enforce-eager"], "engineArgs come last"
    _value = lambda flag: str -> str {
        [_args[i + 1] for i in range(len(_args) - 1) if _args[i] == flag][0]
    }
    assert _value("--model") == "/models/base" and _value("--served-model-name") == "xplane-coder"
    assert _value("--kv-offloading-size") == "4" and _value("--reasoning-parser") == "qwen3"
}

# Every flag the module sets must be refused in spec.engineArgs.
test_managed_flags_are_refused = lambda {
    _rules = yaml.decode(file.read("../definition.yaml")).spec.versions[0].schema.openAPIV3Schema.properties.spec["x-kubernetes-validations"]
    _refused = [v.rule for v in _rules if "!a.matches" in v.rule][0]
    _pattern = _refused.split("\"")[1]
    _missing = [a for a in _managedVllmArgs if a.startswith("--") and not regex.match(a, _pattern)]
    assert _missing == [], "add to the engineArgs rule: {}".format(_missing)
    assert all_true([regex.match(a, _pattern) for a in ["--trust-remote-code", "--code-revision=x", "--config=/tmp/x", "--model-loader-extra-config.a=1"]])
    assert not regex.match("--enforce-eager", _pattern)
}

test_status = lambda {
    _status = _kind("InferenceService")[0].status
    assert _status.modelEndpoint == "https://llm.priv.example.com/v1"
    assert _status.servedModelsSummary == "xplane-coder,xplane-coder-sql,xplane-coder-docs"
    assert _status.servedModels[1].canaryWeightPercent == 15 and not _status.servedModels[2]?.canaryWeightPercent
}
