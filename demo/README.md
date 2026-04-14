# Step 1 Implementation: Minimal Promise

This step defines the product API once in Kratix and publishes that same API into KCP.
The tenant binding for the next step is described in [`demo/README.md`](/Users/abbybangser/dev/tmp/kcp-qs/demo/README.md).

## What is implemented

- one minimal `Postgres` Promise
- exactly three request fields in the Promise API: `storage`, `team`, and `environment`
- a small first schema so Step 7 can add `version`
- an inline `promise.configure` pipeline that turns the Promise API into KCP publication objects
- an inline `resource.configure` pipeline that renders Kubernetes-native output

## Files

- `promise.yaml`: the Promise to apply to the Kratix platform cluster
- `request.yaml`: a sample request showing the Promise API contract in use

## Design choices

- `storage` is a required string in `Gi` units such as `5Gi`
- `team` is a required DNS-label-style identifier so it is easy to reuse in names and labels later
- `environment` is a required enum with `dev`, `staging`, and `prod`
- the API is namespaced because the demo story later relies on tenant-scoped requests
- the schema is intentionally narrow so republication stays easy to show
- the workflow uses a standard `python:3.12-alpine` image with an inline script in the Pipeline spec rather than a separately built custom image
- both inline Python workflows use `kratix-sdk`
- the Promise Configure workflow uses `read_promise_input()` and `write_status()` to render the KCP artefacts, then applies them directly to KCP with a mounted provider-workspace kubeconfig
- the Promise metadata includes workspace annotations so Step 3 can bind to the published `APIExport`
- the KCP schema name is derived from a deterministic hash of the Promise CRD spec so Promise API changes create a new immutable schema reference
- the workflow needs a `kcp-provider-kubeconfig` Secret on the platform cluster so `promise.configure` can publish into `root:kcp-demo-provider`
- the workflow writes a `ConfigMap` and a `PersistentVolumeClaim`, and both take values from the request fields
- KCP publication is part of `spec.workflows.promise.configure`
- the Promise Configure pipeline reads the Promise through `kratix_sdk.KratixSDK().read_promise_input()`
- the same pipeline renders the KCP publication objects and applies them directly into the provider workspace with a mounted kubeconfig Secret
- the implementation stays inline so the demo can show the ownership model without any separate controller or helper script

## How to use: Promise

Apply the Promise to the platform cluster:

```sh
kubectl --context "${PLATFORM_CONTEXT}" create secret generic kcp-provider-kubeconfig \
  --from-file=config=.demo/kcp/provider.kubeconfig \
  -n default
kubectl apply -f demo/promise.yaml
```

Confirm Kratix accepted it:

```sh
kubectl get promises postgres
kubectl get crd postgreses.demo.kcp.kratix.io
kubectl explain postgreses.demo.kcp.kratix.io.spec
```

Confirm the Promise Configure workflow published the KCP artefacts:

```sh
kubectl --kubeconfig .demo/kcp/admin.kubeconfig --context root:kcp-demo-provider get apiresourceschemas.apis.kcp.io
kubectl --kubeconfig .demo/kcp/admin.kubeconfig --context root:kcp-demo-provider get apiexports.apis.kcp.io postgres -o yaml
```

Create a sample request after the Promise is available:

```sh
kubectl apply -f demo/request.yaml
```

Check that Kratix processed the request:

```sh
kubectl get works -n default
kubectl describe work -n default payments-dev
```

Inspect the rendered outputs:

```sh
kubectl get configmap payments-dev-connection-info -n default -o yaml
kubectl get pvc payments-dev-data -n default -o yaml
```

Expected result:

- Kratix accepts the Promise
- the product API exists as the Promise source contract
- the Promise also emits the KCP publication objects used in Step 2

## How to use: Resource

Create the request through KCP as described in [`demo/kcp-bridge/README.md`](/Users/abbybangser/dev/tmp/kcp-qs/demo/kcp-bridge/README.md), then verify the outputs and reflected status.

On the platform cluster:

```sh
kubectl --context "${PLATFORM_CONTEXT}" get configmap payments-dev-connection-info -n default -o yaml
kubectl --context "${PLATFORM_CONTEXT}" get pvc payments-dev-data -n default -o yaml
```

On the KCP tenant workspace:

```sh
kubectl --context "${KCP_CONTEXT}" ws root:kcp-demo-tenant
kubectl --context "${KCP_CONTEXT}" get postgres payments-dev -n default -o yaml
```

Expected result:
- Kratix creates the runtime manifests in the platform cluster
- the KCP-side request shows `status.kratix`
