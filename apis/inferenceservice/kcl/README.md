# InferenceService

One claim runs one vLLM model on a GPU node, publishes it on the `ai-gateway`, and stops it when
nobody uses it. `examples/inferenceservice-basic.yaml` is the smallest claim and
`examples/inferenceservice-complete.yaml` shows every field; the XRD describes each one.

## Weights

`model.image` and `loraAdapters[].image` are container images with the files at their root, by digest.
They mount read-only at `/models/base` and `/models/loras/<name>`. The pod has no Secret, no API token
and no network access except DNS, and runs with the Hugging Face libraries offline.

## Start and stop

With `scaling.minReplicas: 0` the model is stopped until a request arrives. That request gets a 503 at
once and starts the pod; the client retries. The pod stops `idleSeconds` after the last request.

```bash
kubectl -n llm annotate scaledobject/<claim> autoscaling.keda.sh/paused-replicas=1               # keep it on
kubectl -n llm annotate --overwrite scaledobject/<claim> autoscaling.keda.sh/paused-replicas=0   # keep it off
kubectl -n llm annotate scaledobject/<claim> autoscaling.keda.sh/paused-replicas-                # automatic
```

- Creating a claim starts one pod for a few seconds, until KEDA sets the replicas to zero.
- Ten or more first requests within one 30 s scrape, on a gateway that never served this model, are
  not seen as an increase. The next request starts the model.
- If the metrics store loses its data, a model with fewer than ten requests on record may start once.

## Status

`Ready` means the objects were accepted, so a stopped model is Ready. `Serving` says whether it
answers: reason `Stopped`, `Starting` or `Available`. The alert `InferenceServiceNotStarting` fires
when a requested pod is not available after 20 minutes.

## Engine flags

`engineArgs` adds vLLM flags as `--flag` or `--flag=value`. The XRD refuses the flags this module sets
and those that would run code from the weights or read another configuration file.

## Tests

`kcl test . -Y settings-example.yaml` here, `task check` at the root, and `tests/scale-to-zero/run.sh`
for start and stop on a local cluster.
