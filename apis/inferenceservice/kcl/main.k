# InferenceService: one vLLM model on a GPU node, stopped when idle, published on ai-gateway.
#
# Conditional resources are appended as `_x = [{...}]; _items += _x`: function-kcl #285
# drops resources when a dict is changed after it was created.
oxr = option("params").oxr
ocds = option("params").ocds
envConfig = option("params").ctx["apiextensions.crossplane.io/environment"]

_cloud = envConfig?.cloud
_privateDomain = envConfig?.privateDomainName or "priv.cloud.ogenki.io"
_name = oxr.metadata.name
_namespace = oxr.metadata.namespace

# A default applies only when the field is unset. `or` also replaces 0.
_default = lambda value: any, fallback: any -> any {
    fallback if value in [None, Undefined] else value
}

_VLLM_IMAGE = "vllm/vllm-openai:v0.35.0@sha256:626d4b152473e627bf5e90e91e4e37a654e9e3701c27926e89acec55a6cc3c56"
_VLLM_PORT = 8000
_GPU_POOL = "gpu-l4"
_GATEWAY = "ai-gateway"
_GATEWAY_NAMESPACE = "ai-gateway"
_PROMETHEUS = "http://vmsingle-victoria-metrics-k8s-stack.observability.svc:8428"

_gpuCount = _default(oxr.spec.gpu?.count, 1)
_maxNumSeqs = _default(oxr.spec.model?.maxNumSeqs, 64)
_minReplicas = _default(oxr.spec.scaling?.minReplicas, 0)
_maxReplicas = _default(oxr.spec.scaling?.maxReplicas, 1)
_idleSeconds = _default(oxr.spec.scaling?.idleSeconds, 1800)
_loraAdapters = oxr.spec?.loraAdapters or []
_gatewayEnabled = oxr.spec?.gateway?.enabled or False
_completionsEnabled = _gatewayEnabled and (oxr.spec?.gateway?.completions or False)
_canaries = oxr.spec?.gateway?.canaries or []

_appLabels = {
    "app.kubernetes.io/name" = _name
    "app.kubernetes.io/instance" = _name
    "app.kubernetes.io/component" = "inference"
    "app.kubernetes.io/part-of" = "ai"
}

# --- Observed state and readiness -------------------------------------------------------
_observed = lambda suffix: str -> any {
    ocds[_name + "-" + suffix]?.Resource if _name + "-" + suffix in ocds else None
}
_hasCondition = lambda conditions: any, ctype: str -> bool {
    any_true([c?.type == ctype and c?.status == "True" for c in conditions or []])
}
_accepted = lambda obj: any -> bool {
    _hasCondition(obj?.status?.parents?[0]?.conditions, "Accepted")
}
_applied = lambda obj: any -> bool {
    any_true([c?.status == "True" and (c?.type or "").endswith("/Applied") for c in obj?.status?.conditions or []])
}

_metadata = lambda name: str, suffix: str, ready: bool -> any {
    {
        name = name
        namespace = _namespace
        annotations = {
            "krm.kcl.dev/composition-resource-name" = _name + "-" + suffix
            if ready:
                "krm.kcl.dev/ready" = "True"
        }
        labels = _appLabels
    }
}

# A Deployment at zero replicas is Available, so replicas are read first.
_servingFor = lambda deployment: any -> any {
    _replicas = deployment?.spec?.replicas or 0
    {status = "False", reason = "Stopped", message = "No pod runs. A request through the gateway starts one."} if _replicas == 0 else ({status = "True", reason = "Available", message = "The model answers requests."} if _hasCondition(deployment?.status?.conditions, "Available") else {status = "False", reason = "Starting", message = "A pod is starting or loading the model."})
}

# --- vLLM arguments ---------------------------------------------------------------------
_modelArgs = ["--model", "/models/base", "--served-model-name", _name, "--max-model-len", str(_default(oxr.spec.model?.contextWindow, 4096)), "--max-num-seqs", str(_maxNumSeqs), "--gpu-memory-utilization", "0.92"]
_kvOffloadArgs = ["--kv-offloading-size", str(_default(oxr.spec?.cache?.kvOffload?.sizeGB, 16))] if oxr.spec?.cache?.kvOffload?.enabled else []
_toolCallArgs = ["--enable-auto-tool-choice", "--tool-call-parser", oxr.spec.model.toolCallParser] if oxr.spec.model?.toolCallParser else []
_reasoningArgs = ["--reasoning-parser", oxr.spec.model.reasoningParser] if oxr.spec.model?.reasoningParser else []
_loraArgs = (["--enable-lora", "--max-loras", str(len(_loraAdapters)), "--max-lora-rank", "64", "--lora-modules"] + [a.name + "=/models/loras/" + a.name for a in _loraAdapters]) if _loraAdapters else []
_managedVllmArgs = _modelArgs + _kvOffloadArgs + _toolCallArgs + _reasoningArgs + _loraArgs
_engineArgs = oxr.spec?.engineArgs or []

# --- Pod --------------------------------------------------------------------------------
_gpuResource = {"nvidia.com/gpu" = str(_gpuCount)}
# Sized to fit g6.xlarge and g2-standard-4 (4 vCPU, 16 GiB RAM) with kubelet/daemonset headroom.
_resources = {
    requests = (oxr.spec?.resources?.requests or {cpu = "2", memory = "10Gi"}) | _gpuResource
    limits = (oxr.spec?.resources?.limits or {cpu = "4", memory = "13Gi"}) | _gpuResource
}

_weightVolumes = [{name = "base", image = {reference = oxr.spec.model.image, pullPolicy = "IfNotPresent"}}] + [{name = "lora-" + str(i), image = {reference = a.image, pullPolicy = "IfNotPresent"}} for i, a in _loraAdapters]
_weightMounts = [{name = "base", mountPath = "/models/base", readOnly = True}] + [{name = "lora-" + str(i), mountPath = "/models/loras/" + a.name, readOnly = True} for i, a in _loraAdapters]

_probe = lambda settings: any, initialDelay: int, period: int, timeout: int, failures: int -> any {
    {
        httpGet = {path = "/health", port = "http"}
        initialDelaySeconds = _default(settings?.initialDelaySeconds, initialDelay)
        periodSeconds = _default(settings?.periodSeconds, period)
        timeoutSeconds = _default(settings?.timeoutSeconds, timeout)
        failureThreshold = _default(settings?.failureThreshold, failures)
    }
}

_serviceAccount = {
    apiVersion = "v1"
    kind = "ServiceAccount"
    metadata = _metadata(_name, "serviceaccount", _observed("serviceaccount") != None)
    automountServiceAccountToken = False
}

_deployment = {
    apiVersion = "apps/v1"
    kind = "Deployment"
    # Ready once it exists: a stopped model is healthy. The Serving condition reports the pod.
    metadata = _metadata(_name, "deployment", _observed("deployment") != None)
    spec = {
        # No `replicas`: KEDA owns it.
        selector = {matchLabels = _appLabels}
        # The old pod must release its GPU before the new one can be scheduled.
        strategy = {type = "Recreate"}
        template = {
            metadata = {labels = _appLabels}
            spec = {
                serviceAccountName = _name
                automountServiceAccountToken = False
                nodeSelector = {"cloud.google.com/compute-class" = _GPU_POOL} if _cloud == "gcp" else {"karpenter.sh/nodepool" = _GPU_POOL}
                tolerations = [{key = "nvidia.com/gpu", operator = "Exists", effect = "NoSchedule"}]
                # GKE has no `nvidia` RuntimeClass and rejects a pod that names one.
                if _cloud != "gcp":
                    runtimeClassName = "nvidia"
                terminationGracePeriodSeconds = 60
                securityContext = {seccompProfile = {type = "RuntimeDefault"}, runAsNonRoot = True, runAsUser = 1001, fsGroup = 1001}
                volumes = _weightVolumes + [{name = "cache", emptyDir = {}}, {name = "tmp", emptyDir = {}}, {name = "shm", emptyDir = {medium = "Memory", sizeLimit = "8Gi"}}]
                containers = [{
                    name = "vllm"
                    image = _VLLM_IMAGE
                    args = _managedVllmArgs + _engineArgs
                    securityContext = {allowPrivilegeEscalation = False, readOnlyRootFilesystem = True, runAsNonRoot = True, capabilities = {drop = ["ALL"]}}
                    env = [
                        {name = "HF_HUB_OFFLINE", value = "1"}
                        {name = "TRANSFORMERS_OFFLINE", value = "1"}
                        {name = "HF_HOME", value = "/cache/huggingface"}
                        {name = "XDG_CACHE_HOME", value = "/cache"}
                        {name = "HOME", value = "/tmp"}
                        # The image has no passwd entry for uid 1001; vLLM reads $USER first.
                        {name = "USER", value = "vllm"}
                    ]
                    ports = [{containerPort = _VLLM_PORT, name = "http", protocol = "TCP"}]
                    resources = _resources
                    volumeMounts = _weightMounts + [{name = "cache", mountPath = "/cache"}, {name = "tmp", mountPath = "/tmp"}, {name = "shm", mountPath = "/dev/shm"}]
                    livenessProbe = _probe(oxr.spec?.healthProbes?.liveness, 60, 30, 10, 3)
                    readinessProbe = _probe(oxr.spec?.healthProbes?.readiness, 30, 10, 5, 3)
                    # 15 minutes to load and compile. The image pull is not counted.
                    startupProbe = _probe({}, 0, 10, 5, 90)
                }]
            }
        }
    }
}

_service = {
    apiVersion = "v1"
    kind = "Service"
    metadata = _metadata(_name, "service", _observed("service")?.spec?.clusterIP != None)
    spec = {
        type = "ClusterIP"
        selector = _appLabels
        ports = [{name = "http", port = _VLLM_PORT, targetPort = "http", protocol = "TCP"}]
    }
}

# --- Start and stop ---------------------------------------------------------------------

# Standalone agentgateway 1.8.1 emits `/<namespace>:model:<name>:<idx>`, while the controller
# may emit `<namespace>/<name>/...`. Match both; Task 6 Step 5 verifies the exact shape in
# `build/backend-label.json`.
_gatewayBackends = [_name, _name + "-base", _name + "-completions"] + [a.name for a in _loraAdapters]
_wakeQuery = "sum(increase(agentgateway_requests_total{backend=~\"(/?" + _namespace + "[:/](model:)?)(" + "|".join(_gatewayBackends) + ")([/:].*)?\"}[2m]))"
_busyQuery = "sum(vllm:num_requests_running{model_name=\"" + _name + "\"}) + sum(vllm:num_requests_waiting{model_name=\"" + _name + "\"})"

_prometheusTrigger = lambda query: str, threshold: str -> any {
    {
        type = "prometheus"
        metadata = {serverAddress = _PROMETHEUS, query = query, threshold = threshold, activationThreshold = "0"}
    }
}

_scaledObject = {
    apiVersion = "keda.sh/v1alpha1"
    kind = "ScaledObject"
    metadata = _metadata(_name, "scaledobject", _hasCondition(_observed("scaledobject")?.status?.conditions, "Ready"))
    spec = {
        scaleTargetRef = {apiVersion = "apps/v1", kind = "Deployment", name = _name}
        minReplicaCount = _minReplicas
        maxReplicaCount = _maxReplicas
        pollingInterval = 15
        cooldownPeriod = _idleSeconds
        # The wake threshold is out of reach on purpose: it starts the first pod, and only
        # the busy trigger adds more.
        triggers = [_prometheusTrigger(_wakeQuery, "1000000"), _prometheusTrigger(_busyQuery, str(_maxNumSeqs))]
    }
}

_items = [_serviceAccount, _deployment, _service, _scaledObject]

# --- Gateway ----------------------------------------------------------------------------
_gatewayParent = [{group = "gateway.networking.k8s.io", kind = "Gateway", name = _GATEWAY, namespace = _GATEWAY_NAMESPACE}]
# Declare Completions only: agentgateway translates /v1/messages and /v1/responses for vLLM.
_vllmProvider = {
    backendRef = {group = "", kind = "Service", name = _name, port = _VLLM_PORT}
    formats = [{type = "Completions"}]
}
_model = lambda name: str, suffix: str, spec: any -> any {
    {
        apiVersion = "agentgateway.dev/v1alpha1"
        kind = "AgentgatewayModel"
        metadata = _metadata(name, suffix, _accepted(_observed(suffix)))
        spec = {parentRefs = _gatewayParent} | spec
    }
}
_concrete = {provider = "Custom", custom = _vllmProvider}

if _gatewayEnabled:
    # With canaries, the public name is a weighted model over the internal base model.
    _baseModels = [
        _model(_name, "model", {
            virtualModel = {
                weighted = {
                    targets = [{modelRef = {name = _name + "-base"}, model = _name, weight = 100 - sum([c.weightPercent for c in _canaries], 0)}] + [{modelRef = {name = c.adapter}, model = c.adapter, weight = c.weightPercent} for c in _canaries]
                }
            }
        })
        _model(_name + "-base", "model-base", _concrete | {match = {model = _name}, visibility = "Internal"})
    ] if _canaries else [_model(_name, "model", _concrete)]
    _items += _baseModels
    _adapterModels = [_model(a.name, "model-lora-" + str(i), _concrete) for i, a in _loraAdapters]
    _items += _adapterModels

# agentgateway's model list has no /v1/completions endpoint, so autocomplete gets a route.
# The path carries no model name: one claim per gateway can set `completions`.
if _completionsEnabled:
    _completions = [
        {
            apiVersion = "agentgateway.dev/v1alpha1"
            kind = "AgentgatewayBackend"
            metadata = _metadata(_name + "-completions", "completions-backend", _hasCondition(_observed("completions-backend")?.status?.conditions, "Accepted"))
            spec = {
                ai = {
                    provider = {custom = _vllmProvider | {model = _name}}
                }
                policies = {
                    ai = {
                        routes = {"/v1/completions" = "Detect"}
                    }
                }
            }
        }
        {
            apiVersion = "gateway.networking.k8s.io/v1"
            kind = "HTTPRoute"
            metadata = _metadata(_name + "-completions", "completions-route", _accepted(_observed("completions-route")))
            spec = {
                parentRefs = _gatewayParent
                rules = [{
                    matches = [{
                        path = {type = "Exact", value = "/v1/completions"}
                    }]
                    backendRefs = [{group = "agentgateway.dev", kind = "AgentgatewayBackend", name = _name + "-completions"}]
                }]
            }
        }
    ]
    _items += _completions

# --- Network policy ---------------------------------------------------------------------
_vllmPort = [{ports = [{port = str(_VLLM_PORT), protocol = "TCP"}]}]
_gatewayIngress = [{
    fromEndpoints = [{
        matchLabels = {"io.kubernetes.pod.namespace" = _GATEWAY_NAMESPACE, "gateway.networking.k8s.io/gateway-name" = _GATEWAY}
    }]
    toPorts = _vllmPort
}]
_metricsIngress = [{
    fromEndpoints = [{
        matchLabels = {"io.kubernetes.pod.namespace" = "observability", "app.kubernetes.io/name" = "vmagent"}
    }]
    toPorts = _vllmPort
}]
_dnsEgress = [{
    toEndpoints = [{
        matchLabels = {"io.kubernetes.pod.namespace" = "kube-system", "k8s-app" = "kube-dns"}
    }]
    toPorts = [{
        ports = [{port = "53", protocol = "UDP"}, {port = "53", protocol = "TCP"}]
        rules = {
            dns = [{matchPattern = "*"}]
        }
    }]
}]
_networkPolicy = {
    apiVersion = "cilium.io/v2"
    kind = "CiliumNetworkPolicy"
    metadata = _metadata(_name, "cilium-netpol", True)
    spec = {
        endpointSelector = {matchLabels = _appLabels}
        # A claim adds peers; it cannot remove the gateway or the metrics scrape.
        ingress = _gatewayIngress + _metricsIngress + (oxr.spec?.networkPolicies?.ingress or [])
        egress = _dnsEgress + (oxr.spec?.networkPolicies?.egress or [])
    }
}

# --- Observability ----------------------------------------------------------------------
_vmServiceScrape = {
    apiVersion = "operator.victoriametrics.com/v1beta1"
    kind = "VMServiceScrape"
    metadata = _metadata(_name, "vmservicescrape", _applied(_observed("vmservicescrape")))
    spec = {
        selector = {matchLabels = _appLabels}
        endpoints = [{port = "http", path = "/metrics", interval = oxr.spec?.observability?.metrics?.interval or "30s", scrapeTimeout = "10s"}]
    }
}

# The claim stays Ready when its pod cannot start, so an alert has to say it.
_defaultRules = [
    {
        alert = "InferenceServiceNotStarting"
        expr = "kube_deployment_status_replicas_unavailable{namespace=\"" + _namespace + "\",deployment=\"" + _name + "\"} > 0"
        "for" = "20m"
        labels = {severity = "warning", model = _name}
        annotations = {summary = _name + " has not started", description = "A pod of " + _name + " was asked for 20 minutes ago and is not available."}
    }
    {
        alert = "InferenceServiceErrorRateHigh"
        # vLLM counts a failed request as finished_reason="abort".
        expr = "sum(rate(vllm:request_success_total{model_name=\"" + _name + "\",finished_reason=\"abort\"}[10m])) / sum(rate(vllm:request_success_total{model_name=\"" + _name + "\"}[10m])) > 0.05"
        "for" = "10m"
        labels = {severity = "critical", model = _name}
        annotations = {summary = "Abort rate above 5% on " + _name, description = "More than 5% of requests to " + _name + " were aborted over 10 minutes."}
    }
]
_vmRule = {
    apiVersion = "operator.victoriametrics.com/v1beta1"
    kind = "VMRule"
    metadata = _metadata(_name, "vmrule", _applied(_observed("vmrule")))
    spec = {
        groups = oxr.spec?.observability?.alertingRules?.groups or [{name = _name + "-slo", rules = _defaultRules}]
    }
}

# --- Status -----------------------------------------------------------------------------
_canaryWeight = {c.adapter: c.weightPercent for c in _canaries}
_servedModels = [{name = _name, kind = "base"}] + [{name = a.name, kind = "adapter", **({canaryWeightPercent = _canaryWeight[a.name]} if a.name in _canaryWeight else {})} for a in _loraAdapters]
_status = {
    **option("params").dxr
    status: {
        servedModels = _servedModels
        servedModelsSummary = ",".join([m.name for m in _servedModels])
        **({modelEndpoint = "https://llm." + _privateDomain + "/v1"} if _gatewayEnabled else {})
    }
}
_conditions = {
    apiVersion = "meta.krm.kcl.dev/v1alpha1"
    kind = "Conditions"
    conditions = [{
        target = "Composite"
        force = True
        condition = {type = "Serving"} | _servingFor(_observed("deployment"))
    }]
}

_items += [_networkPolicy, _vmServiceScrape, _vmRule, _status, _conditions]

items = _items
