# Recommended Model

## Recommendation

The strongest joint model is:
- Kratix defines the product API
- KCP distributes that API to tenants
- Kratix workflows keep the KCP publication and all adjacent integrations current

To be more specific, platform teams will:

- define the platform API once in a Kratix Promise
- treat the Promise `.spec.api` CRD as the source of truth
- publish that API into KCP for tenancy and consumption
- use Kratix workflows to keep the KCP-published API and its related artefacts up to date

In this model:

- Kratix owns platform product definition
- KCP owns multi-tenant API distribution and workspace isolation
- Promise and Resource workflows keep KCP and all other destinations aligned with the Promise lifecycle

This is closer to the way Kratix manages developer portal configuration (e.g. Backstage, Port, and Cortex):

- Promise-level lifecycle generates platform-wide integration artefacts from the Promise definition
- Resource-level lifecycle generates per-request artefacts from individual Resources
- generated outputs are scheduled to the correct destination

The same pattern should be used for KCP publication.

## Core model

### 1. The Promise API is the contract

Kratix already defines a platform API as part of the Promise. The `.spec.api` field is a CRD manifest, and when the Promise changes, Kratix updates the underlying CRD and reruns workflows.

That means the platform team should not separately hand-author the same API in KCP.

Instead:

- the Promise CRD is the canonical schema
- KCP receives a derived publication of that schema
- any portal, catalog, or documentation outputs are also derived from the same Promise

This avoids schema drift across systems.

### 2. KCP is the tenancy and distribution plane for Promise APIs

KCP should expose the APIs that come from Kratix Promises, not independently invented APIs.

Use KCP for:

- workspace isolation
- API sharing through `APIExport` and `APIBinding`
- tenant-specific consumption of Promise APIs
- authz boundaries around who can bind and use which Promise APIs

The mental model becomes:

- a Promise defines the product API
- a KCP provider workspace publishes that API
- consumer workspaces bind it
- platform users create resources against the bound API in their own workspace

### 3. Kratix workflows are the publication mechanism

The publication of a Promise API to KCP should be treated as a generated integration output, exactly like portal configuration.

That means:

- `promise.configure` generates or updates the KCP API publication artefacts
- `resource.configure` generates or updates per-resource outputs and status artefacts
- `promise.delete` retires the publication
- `resource.delete` cleans up per-resource generated state if needed

This pattern aligns with the documented Backstage integration model, where Promise Configure generates Promise-level entities and Resource Configure generates request-level entities.

## Design structure

### Promise-driven KCP publisher

The cleanest structure is a reusable "KCP publisher" stage or controller that Promise authors opt into.

Suggested opt-in:

- a Promise label such as `kratix.io/kcp: "true"`

Suggested execution model:

- a Promise Configure workflow stage reads the Promise `.spec.api`
- it converts that CRD into the KCP publication objects
- it applies those objects to a KCP provider workspace
- it updates the relevant `APIExport`

This is directly analogous to the Backstage controller/generator model:

- Promise metadata triggers automatic generation
- the generated artefacts are derived from the Promise API
- destination targeting is controlled centrally
- customization can be layered on later

### Immutable schema publication

KCP's `APIResourceSchema` is immutable, so Promise API publication should follow an append-and-point model rather than in-place mutation.

The workflow stage should:

1. Read and normalize the Promise CRD from `.spec.api`.
2. Project it into a KCP `APIResourceSchema`.
3. Name the schema using a deterministic version or hash suffix.
4. Create the new `APIResourceSchema` if the schema changed.
5. Update the Promise's `APIExport.spec.latestResourceSchemas` to point at the latest schema.

This follows the same basic evolution model described in KCP's API export design and sync agent lifecycle:

- schema definitions are immutable
- a changed CRD becomes a new `APIResourceSchema`
- the `APIExport` is updated to reference the latest schema

### Provider workspace ownership

Keep publication ownership simple.

Suggested structure:

- a dedicated KCP provider workspace for shared Promise APIs
- one `APIExport` per Promise, or per tightly related Promise family
- consumer workspaces bind to those exports

This gives a clear ownership model:

- Kratix owns the Promise
- the KCP publication stage owns the corresponding export objects
- consumers only interact through `APIBinding`

## Lifecycle responsibilities

### Promise workflows publish and evolve APIs

Promise-level lifecycle should be responsible for:

- reading the Promise `.spec.api`
- generating or updating KCP publication artefacts
- evolving exported APIs when the Promise changes
- retiring publication when the Promise is deleted

This keeps platform-wide API publication tied to the Promise definition rather than to any individual request.

### Resource workflows fulfil requests and maintain request outputs

`resource.configure` should be responsible for generating and refreshing artefacts such as:

- runtime manifests
- GitOps payloads
- Backstage, Port, or Cortex records
- tenant-visible status documents
- optional KCP-side summary objects if you want a richer control-plane view

The important rule is that Promise-level publication and resource-level fulfilment stay distinct:

- Promise workflows publish and evolve the API
- Resource workflows fulfil requests and maintain request-level state

## Reconciliation model

### Promise updates drive republishing

Kratix already guarantees an important behaviour: when the Promise spec changes, Promise Configure is rerun and Resource Configure is rerun for all existing Resources.

This is exactly what a KCP publication design needs.

If a Promise API changes:

- Kratix reruns `promise.configure`
- the KCP publisher generates a new `APIResourceSchema`
- the `APIExport` is updated
- existing `APIBinding`s receive the changed API automatically in KCP
- Kratix reruns `resource.configure` for all existing Resources so downstream artefacts can be updated as well

This is the key reason to make the Promise the source of truth. The update propagation model already exists.

### Treat KCP like a managed integration target

Architecturally, KCP publication should look like another managed integration target.

That means the generated objects for KCP should be emitted by workflows in a way that feels like other Kratix-generated outputs:

- Promise Configure emits provider-side KCP publication artefacts
- Resource Configure emits request-related outputs
- destination routing is explicit
- customization is supported without forking the core Promise

Over time this could become a first-class integration with:

- labels for opt-in
- a customization CRD
- default naming conventions
- destination selectors for KCP publication targets

## What should be generated

For a Promise called `postgres`, the Promise Configure workflow should generate at least:

- one `APIResourceSchema` derived from the Promise CRD
- one `APIExport` that references the latest schema
- optional RBAC/bootstrap manifests for the provider workspace
- optional binding guidance or automation for consumer workspace types

The Resource Configure workflow should generate:

- the fulfilment outputs needed by the Promise
- optional portal entries
- any user-visible status artefacts that should remain aligned with the request lifecycle

## Suggested end-to-end flow

1. A platform team authors a `Postgres` Promise in Kratix.
2. The Promise `.spec.api` defines the `Postgres` request contract.
3. The Promise is labelled for KCP publication.
4. `promise.configure` runs and generates a KCP `APIResourceSchema` plus `APIExport` in a provider workspace.
5. Tenant workspaces create `APIBinding`s to that export.
6. Developers create `Postgres` resources through the bound API in their own KCP workspace.
7. Kratix `resource.configure` fulfils the request and writes runtime and portal outputs.
8. If the Promise API changes later, Kratix reruns the publication flow, KCP updates the exported API, and Kratix reruns all resource workflows so derived outputs stay in sync.

## Keeping KCP publication up to date

The structure and lifecycle model above imply a concrete reconciliation approach.

### Source of truth

- Promise `.spec.api` is authoritative
- KCP `APIResourceSchema` and `APIExport` are derived artefacts

### Update trigger

- any Promise spec update causes Kratix to rerun Promise and Resource configure workflows

### Publication behaviour

- unchanged Promise API should reuse the existing immutable schema reference
- changed Promise API should create a new `APIResourceSchema`
- the export should be updated to point at the new latest schema

### Consumer behaviour

- existing `APIBinding`s should receive new or changed APIs automatically
- changed permission claims should be treated separately, because claim acceptance is not automatic

### Drift repair

- normal Kratix reconciliation should repair most drift
- manual reconciliation labels can be used to force reruns when needed

## Design constraints to document early

### Rule 1: The Promise owns the API contract

Do not maintain a separate hand-written KCP schema for the same product.

### Rule 2: KCP publication is generated

Treat KCP objects as outputs of the Promise lifecycle, not as manual setup.

### Rule 3: Promise Configure publishes API, Resource Configure fulfils requests

Do not blur platform API publication into request fulfilment logic.

### Rule 4: KCP schema evolution must respect immutability

A changed Promise API means a new published schema object, not an in-place edit to the old one.

### Rule 5: KCP is the base and if it is being used, portals should make requests through it

If Backstage, Port, Cortex, and KCP are all representing the same product, all of them should be generated from the same Promise and resource lifecycle inputs. But all requests should be serviced by KCP, even those made by a portal.

## Suggested next documents

The next useful documents to write are:

1. A Mermaid JS diagram of this architecture from the perspective of a platform API being published.
2. Documentation for an engineer to demo/proof of concept this workflow with clear TODO items for missing implementations.
3. A reference design for each TODO item in the demo workflow. These may include:
    * A mapping guide from Promise CRD to KCP `APIResourceSchema`.
    * A controller/workflow design for handling requests created through bound APIs in KCP workspaces.
    * A lifecycle matrix showing what `promise.configure`, `resource.configure`, `promise.delete`, and `resource.delete` each generate.

## Sources

These notes are based on the current project documentation:

- KCP exporting and binding APIs: https://docs.kcp.io/kcp/v0.29/concepts/apis/exporting-apis/
- KCP `APIResourceSchema` reference: https://docs.kcp.io/kcp/v0.28/reference/crd/apis.kcp.io/apiresourceschemas/
- KCP API lifecycle in the sync agent: https://docs.kcp.io/api-syncagent/main/publish-resources/api-lifecycle/
- Kratix API and Promise CRDs: https://docs.kratix.io/main/platform-concepts/api
- Kratix updates: https://docs.kratix.io/main/reference/promises/updates
- Kratix workflows: https://docs.kratix.io/main/reference/workflows
- Kratix resource workflows: https://docs.kratix.io/main/reference/resources/workflows
- Kratix Backstage controller: https://docs.kratix.io/ske/integrations/backstage/generating-backstage-components
- Kratix Backstage generator: https://docs.kratix.io/ske/integrations/backstage/generator
