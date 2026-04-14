# Thesis

KCP and Kratix are most complementary when they do not compete to define the same platform API.

The strongest shared model is:

- Kratix defines platform products and their APIs as Promises
- KCP distributes those Promise-defined APIs across tenants and workspaces
- Kratix workflows keep KCP, portals, and fulfilment outputs aligned with the Promise lifecycle

At a high level:

- KCP gives you a Kubernetes-like, multi-tenant control plane with isolated workspaces, API publishing via `APIExport`, API consumption via `APIBinding`, and strong tenancy boundaries
- Kratix gives you a way to define platform APIs as Promises, run workflows on Promise and Resource lifecycle events, and generate artefacts for multiple destinations

## The key idea

The APIs KCP manages tenancy for should be the APIs created by Kratix Promises.

That means:

- the Promise `.spec.api` CRD is the source of truth for the product API
- KCP receives a published form of that API for tenant consumption
- Backstage, Port, Cortex, and similar representations should also be derived from the same Promise

This avoids duplicated API ownership and keeps every representation of the product aligned.

## Division of responsibility

Kratix is strongest at:

- platform product definition
- Promise lifecycle
- Promise and Resource workflows
- multi-destination output generation
- keeping adjacent systems up to date when a Promise changes

KCP is strongest at:

- workspace isolation
- multi-tenant API distribution
- API sharing and binding
- Kubernetes-compatible control-plane semantics

In short:

- Kratix answers: "What is the platform product, and what should happen across its lifecycle?"
- KCP answers: "How do many tenants safely consume that product API?"

## Simple mental model

Think of the combined system like this:

- Kratix is the product-definition and orchestration layer
- KCP is the tenant-facing API plane
- runtime clusters, GitOps repos, portals, cloud accounts, and external systems are destinations fed by Kratix workflows

The important nuance is that KCP is not the original author of the product API. It is the place where that Promise-defined API is published and consumed safely.

## Design rule

Avoid making both systems authoritative for the same concern.

Good split:

- Kratix owns the API contract and workflow execution
- KCP owns API tenancy, distribution, and workspace isolation

Bad split:

- both define the same product API independently
- both own tenancy
- both decide placement for the same artefacts
- both act as the primary control plane for the same product
