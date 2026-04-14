# Architecture Diagram

This document shows the recommended KCP and Kratix integration from the perspective of a platform API defined by a Promise and published to tenants through KCP.

## Overview

The important flow is:

1. A platform team defines a product API in a Kratix Promise.
2. A Promise Configure workflow publishes that API into KCP.
3. Tenants bind the exported API into their workspaces.
4. Developers create resources through KCP, including from portals.
5. Kratix fulfils those resources and keeps adjacent systems updated.

## Mermaid diagram

```mermaid
flowchart LR
    PT[Platform Team]
    PR[Promise\n.spec.api is source of truth]
    PC[Promise Configure Workflow\nKCP publisher stage]
    KW[KCP Provider Workspace]
    ARS[APIResourceSchema\nimmutable published schema]
    AEX[APIExport\nlatestResourceSchemas]
    TW[Tenant Workspace]
    ABI[APIBinding]
    DEV[Developer or Portal]
    RES[Resource in KCP\nbound Promise API]
    RC[Resource Configure Workflow]
    RT[Runtime Destinations]
    PO[Portals\nBackstage Port Cortex]
    VIEW[View resource state\nin KCP or portals]
    ST[Status and derived artefacts]

    PT --> PR
    PR --> PC
    PC --> KW
    KW --> ARS
    KW --> AEX
    AEX --> ABI
    TW --> ABI
    DEV --> TW
    DEV -->|request via KCP| RES
    ABI --> RES
    RES --> RC
    RC --> RT
    RC --> PO
    RC --> ST
    ST --> TW
    RES --> VIEW
    PO --> VIEW
```

## Reading the diagram

### Product definition

The Promise is the authoritative definition of the product API. No separate hand-authored KCP schema should exist for the same product.

### API publication

The Promise Configure workflow is responsible for turning the Promise CRD into KCP publication objects:

- `APIResourceSchema`
- `APIExport`
- optional provider workspace bootstrap objects

### Tenant consumption

Tenants consume the API through `APIBinding` in their own KCP workspaces. This is the point where KCP adds its value:

- isolation
- consistent tenancy
- central API distribution

### Request path

Requests should enter through KCP even when initiated from a portal. Portals can help users discover products and submit requests, but the request should ultimately become a resource created against the KCP-published API.

### Viewing path

The resource should be visible in both places:

- directly in KCP as the primary API object
- in portals as a generated or synchronized representation of the same product request

That means portals are valid viewing surfaces, but KCP remains the canonical API surface and request entry point.

### Fulfilment path

Once the resource exists in KCP, Kratix Resource Configure workflows generate:

- runtime manifests
- GitOps payloads
- portal records
- status and other derived artefacts

## Diagram notes

- The diagram is intentionally logical rather than implementation-specific.
- A real implementation may introduce a dedicated publisher controller, workspace automation, or portal adapters.
- If you demo this, keep the first version to one Promise and one provider workspace.
