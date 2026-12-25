#!/usr/bin/env bash
# Prove start-on-request and stop-when-idle with the real gateway controller, KEDA and
# VictoriaMetrics. Usage: run.sh up | objects | test. Needs docker, k3d, helm, kubectl, crossplane.
set -euo pipefail
cd "$(dirname "$0")/../.."
here=tests/scale-to-zero
k() { kubectl --context k3d-scale-to-zero "$@"; }

up() {
  k3d cluster create scale-to-zero --image "${K3S_IMAGE:-rancher/k3s:v1.37.4-k3s1}" --wait \
    --k3s-arg '--disable=traefik@server:0' \
    --k3s-arg '--kubelet-arg=eviction-hard=nodefs.available<1Gi,imagefs.available<1Gi@server:*;agent:*'
  k apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.7.0/experimental-install.yaml
  helm --kube-context k3d-scale-to-zero upgrade --install agentgateway-crds \
    oci://cr.agentgateway.dev/charts/agentgateway-crds --version v1.8.1 -n agentgateway-system --create-namespace
  helm --kube-context k3d-scale-to-zero upgrade --install agentgateway \
    oci://cr.agentgateway.dev/charts/agentgateway --version v1.8.1 -n agentgateway-system --wait
  helm --kube-context k3d-scale-to-zero upgrade --install keda keda \
    --repo https://kedacore.github.io/charts --version 2.21.2 -n keda --create-namespace --wait
  k apply -f "$here/platform.yaml"
  k -n ai-gateway wait gateway/ai-gateway --for=condition=Programmed --timeout=180s
  k -n observability rollout status deployment/victoria-metrics --timeout=180s
  k -n llm create configmap fake-vllm --from-file="$here/fake_vllm.py" --dry-run=client -o yaml | k apply -f -
  objects
}

objects() {
  mkdir -p build
  if [ -e "$here/objects.yaml" ]; then
    cp "$here/objects.yaml" build/proof.yaml
  else
    digest=$(docker buildx imagetools inspect busybox:1.37 --format '{{.Manifest.Digest}}')
    sed "s#WEIGHTS_IMAGE#docker.io/library/busybox@$digest#" "$here/claim.yaml" > build/proof-claim.yaml
    crossplane render build/proof-claim.yaml apis/inferenceservice/composition-aws.yaml functions.yaml \
      --extra-resources examples/environmentconfig.yaml | python3 "$here/prepare.py" > build/proof.yaml
  fi
  deploy
}

# The field manager stands in for Crossplane, which applies with server-side apply.
deploy() { k apply --server-side --force-conflicts --field-manager=composition -f build/proof.yaml; }

replicas() { k -n llm get deployment xplane-proof -o jsonpath='{.spec.replicas}'; }
until_replicas() { # <count> <seconds>
  local end=$((SECONDS + $2))
  until [ "$(replicas)" = "$1" ]; do
    [ "$SECONDS" -lt "$end" ] || { echo "FAIL: replicas=$(replicas), want $1 within $2 s"; exit 1; }
    sleep 2
  done
}
stays_at() { # <count> <seconds>
  local end=$((SECONDS + $2))
  while [ "$SECONDS" -lt "$end" ]; do
    [ "$(replicas)" = "$1" ] || { echo "FAIL: replicas=$(replicas), want $1 for $2 s"; exit 1; }
    sleep 2
  done
}
ask() { # <path> <answer time in seconds>; prints the HTTP status
  curl -s -o /dev/null -w '%{http_code}\n' "localhost:18080$1" -H 'Content-Type: application/json' \
    -d "{\"model\":\"xplane-proof\",\"prompt\":\"hi\",\"max_tokens\":$2,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}"
}
query() {
  k -n observability exec deployment/victoria-metrics -- \
    wget -qO- "http://127.0.0.1:8428/api/v1/query?query=$1"
}
forward() {
  k -n ai-gateway port-forward service/ai-gateway 18080:8080 >/dev/null &
  forward_pid=$!
  trap 'kill "$forward_pid" 2>/dev/null || true' EXIT
  sleep 3
}

run_tests() {
  forward
  echo "1. a new claim settles at zero and stays there without traffic"
  until_replicas 0 180; stays_at 0 180

  echo "2. the first request ever answers 503 and starts the model"
  [ "$(ask /v1/chat/completions 0)" = 503 ]
  until_replicas 1 75
  query agentgateway_requests_total | tee build/backend-label.json; echo
  k -n llm rollout status deployment/xplane-proof --timeout=180s
  [ "$(ask /v1/chat/completions 0)" = 200 ]
  k -n llm exec deployment/xplane-proof -- test -e /models/base/bin/busybox
  if k -n llm exec deployment/xplane-proof -- touch /models/base/x 2>/dev/null; then
    echo "FAIL: the weights are writable"; exit 1
  fi

  echo "3. an answer longer than the wake window and idleSeconds is not cut"
  [ "$(ask /v1/chat/completions 270)" = 200 ]

  echo "4. it stops when idle, and a request on the existing series starts it again"
  until_replicas 0 300
  ask /v1/chat/completions 0; until_replicas 1 75
  until_replicas 0 300

  echo "5. autocomplete starts it too"
  ask /v1/completions 0; until_replicas 1 75
  until_replicas 0 300

  echo "6. restarting the metrics store (persisted) or the gateway does not start it"
  # `kill 1` restarts the container in place and preserves `/data` (persisted store).
  # To test an empty store instead, ensure >= 10 prior requests first (VictoriaMetrics'
  # `increase` heuristic treats an initial sample < 10 as growth from zero), then run
  # `k -n observability rollout restart deployment/victoria-metrics` and verify `stays_at 0 180`.
  k -n observability exec deployment/victoria-metrics -- kill 1
  stays_at 0 180
  k -n ai-gateway rollout restart deployment/ai-gateway
  k -n ai-gateway rollout status deployment/ai-gateway --timeout=120s
  stays_at 0 180

  echo "7. forced on, forced off, and the composition keeps the annotation"
  k -n llm annotate scaledobject/xplane-proof autoscaling.keda.sh/paused-replicas=1
  until_replicas 1 60; deploy; stays_at 1 150
  k -n llm annotate --overwrite scaledobject/xplane-proof autoscaling.keda.sh/paused-replicas=0
  until_replicas 0 60; deploy; stays_at 0 60
  k -n llm annotate scaledobject/xplane-proof autoscaling.keda.sh/paused-replicas-
  echo "PASS"
}

case "${1:-}" in
  up) up ;;
  objects) objects ;;
  test) run_tests ;;
  *) echo "usage: run.sh up | objects | test" >&2; exit 2 ;;
esac
