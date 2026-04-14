# Step 4 Implementation: Create A Resource Through KCP

Step 4 keeps self-service in KCP and fulfilment in Kratix.
[`demo/kcp-bridge/bridge.py`](/Users/abbybangser/dev/tmp/kcp-qs/demo/kcp-bridge/bridge.py) mirrors the tenant request into the platform cluster.
Kratix then handles the mirrored object through the existing workflow in [`demo/promise.yaml`](/Users/abbybangser/dev/tmp/kcp-qs/demo/promise.yaml).

## What is in scope

- [`demo/kcp-bridge/bridge.py`](/Users/abbybangser/dev/tmp/kcp-qs/demo/kcp-bridge/bridge.py) watches one Promise API in one tenant workspace
- the demo runs one bridge deployment per tenant instead of retargeting one shared deployment
- it copies `spec` as-is, appends tenant identity to the Kratix-side object name, and stores source metadata in annotations
- it writes a short `status.kratix` summary back to the KCP-side object
- [`demo/kcp-bridge/request.yaml`](/Users/abbybangser/dev/tmp/kcp-qs/demo/kcp-bridge/request.yaml) is the demo request

## Demo flow

Create a tenant. The onboarding script writes the tenant kubeconfig, binds the API, creates the tenant-specific kubeconfig Secret on the platform cluster, and deploys that tenant's bridge:

```sh
./scripts/create-tenant.sh kcp-demo-tenant
source .demo/env.sh
kubectl --context "${PLATFORM_CONTEXT}" rollout status deployment/kcp-kratix-bridge-kcp-demo-tenant -n default
kubectl --context "${PLATFORM_CONTEXT}" logs deployment/kcp-kratix-bridge-kcp-demo-tenant -n default
```

Local mode still works:

```sh
python3 demo/kcp-bridge/bridge.py \
  --source-context "${KCP_CONTEXT}" \
  --destination-context "${PLATFORM_CONTEXT}"
```

Create the request in the tenant workspace:

```sh
kubectl --context "${KCP_CONTEXT}" ws root:kcp-demo-tenant
kubectl --context "${KCP_CONTEXT}" apply -f demo/kcp-bridge/request.yaml
kubectl --context "${KCP_CONTEXT}" get postgreses.demo.kcp.kratix.io -n default
```

Confirm the mirrored request on the platform cluster:

```sh
kubectl --context "${PLATFORM_CONTEXT}" get postgreses.demo.kcp.kratix.io -n default
kubectl --context "${PLATFORM_CONTEXT}" get works -n default
kubectl --context "${PLATFORM_CONTEXT}" describe postgres payments-dev--root-kcp-demo-tenant-$(printf '%s' 'root:kcp-demo-tenant' | shasum -a 256 | cut -c1-10) -n default
```

## Current scope

- create, update, and delete are mirrored for one resource type in one namespace
- each tenant bridge uses in-cluster auth for the destination and a mounted tenant-specific KCP kubeconfig for the source
- mirrored object names are tenant-qualified on the Kratix side, while the original KCP name remains in `demo.kcp.kratix.io/source-name`
- the bridge stays separate from Kratix controllers so the handoff remains visible in the demo
