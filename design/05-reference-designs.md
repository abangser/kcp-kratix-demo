# Reference Designs

This document captures the main implementation designs needed to turn the recommended model into a working prototype.

## 1. Promise CRD to KCP `APIResourceSchema`

### Goal

Transform a Promise `.spec.api` CRD into the KCP publication objects needed for tenant consumption.

### Inputs

- Promise metadata
- Promise `.spec.api`
- optional Promise labels and annotations for KCP publication

### Outputs

- one KCP `APIResourceSchema`
- one KCP `APIExport`

### Design

The mapper should:

1. read the CRD from `.spec.api`
2. normalize the schema so semantically equivalent CRDs produce the same publication payload
3. derive a deterministic schema identity from the normalized API
4. create a new immutable `APIResourceSchema` when the schema identity changes
5. update `APIExport.spec.resources`

### Suggested naming

- `APIExport.metadata.name`: Promise name
- `APIResourceSchema.metadata.name`: deterministic hash prefix plus `<plural>.<group>`

Example:

- Promise: `postgres`
- Export: `postgres`
- Schema: `43c5c4396d.postgreses.demo.kcp.kratix.io`

### Rules

- one Promise API maps to one exported API contract
- schema changes create new schema objects
- no hand-managed KCP schema for the same Promise

## 2. Promise Configure publisher stage

### Goal

Publish or update the Promise-defined API in KCP as part of the Promise lifecycle.

### Responsibility

The Promise Configure stage should:

- read the Promise API
- generate the KCP publication objects
- apply them to the KCP provider workspace
- record publication success or failure

### Shape

This could be implemented as either:

- a reusable Promise workflow container
- a dedicated controller triggered by Promise labels

For a proof of concept, a reusable workflow container is simpler.

### Required configuration

- KCP endpoint
- credentials for the provider workspace
- target workspace name
- naming conventions

### Failure handling

- publication failures should fail the Promise Configure stage
- failures should be visible in Promise status and logs
- partial publication should be retried by normal reconciliation

## 3. Handling requests created through bound APIs in KCP workspaces

### Goal

Ensure that resources created by tenants in KCP workspaces become inputs to Kratix Resource Configure workflows.

### Design options

#### Option A: KCP-aware request bridge

Introduce a bridge that watches bound APIs in tenant workspaces and materializes the corresponding Kratix request objects in the platform cluster.

Pros:

- clear separation between KCP tenancy and Kratix execution
- easiest mental model if Kratix still expects local request objects

Cons:

- extra moving part
- status synchronization must be designed carefully

#### Option B: Run Kratix reconciliation directly against KCP

Extend or adapt the relevant controllers so Kratix can reconcile request resources directly from KCP workspaces.

Pros:

- fewer duplicated request objects
- cleaner end-state if it works well

Cons:

- more invasive
- likely harder for a proof of concept

### Recommendation

Use Option A for the first demo.

It keeps the initial design explicit:

- KCP is the system where tenants create requests
- a bridge turns those requests into Kratix execution inputs
- Kratix runs workflows and sends status back

### Bridge responsibilities

The bridge should:

- watch the bound Promise APIs in selected KCP workspaces
- detect create, update, and delete events
- map those events to Kratix request lifecycle actions
- write status back to KCP-visible state

## 4. Lifecycle matrix

### Goal

Make it explicit which lifecycle event generates which outputs.

| Lifecycle event | Primary responsibility | KCP outputs | Other outputs |
| --- | --- | --- | --- |
| `promise.configure` | Publish and evolve product API | `APIResourceSchema`, `APIExport`, provider workspace bootstrap | portal product definitions, docs, shared metadata |
| `resource.configure` | Fulfil request and maintain request state | status updates, optional summary objects | runtime manifests, GitOps payloads, portal resource records |
| `promise.delete` | Retire platform API publication | remove or deprecate export objects according to deletion policy | retire shared portal or catalog assets |
| `resource.delete` | Clean up request-level outputs | remove request-level status or summary objects | delete or archive runtime and portal artefacts |

### Important note

Deletion policy needs careful design. For a proof of concept, it may be safer to document and flag obsolete publication artefacts rather than aggressively deleting shared API objects.

## 5. Portal request path

### Goal

Keep portals useful without letting them bypass KCP.

### Design

Portal integrations should generate:

- discovery views
- product metadata
- request forms or templates

But the submit action should create a resource through the KCP-published API.

### Rule

Portals should be clients of KCP for request creation, not alternative provisioning entry points.

## 6. First implementation candidates

If an engineer starts building this, the best first implementation candidates are:

1. the Promise Configure KCP publisher container
2. the Promise CRD to `APIResourceSchema` mapper
3. the KCP-to-Kratix request bridge
4. the status write-back model
