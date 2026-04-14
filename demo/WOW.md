# KCP + Kratix Demo: Fastest Path To Value

What this demo will showcase:
- one API contract starts in the Promise
- that API is published into KCP for tenant self-service
- the tenant creates a `Postgres` in KCP, not directly in Kratix
- Kratix fulfils it and writes a visible status summary back
- a Promise update republishes the API and reconciles the existing request again

## Setup

Prepare everything once:

```sh
./scripts/setup-local-demo.sh
source .demo/env.sh
```

That setup gives the Promise direct publish access to the KCP provider workspace and creates one bridge deployment per tenant on the platform cluster.

## kcp Tenants

Create another tenant later without rebuilding the whole environment:

```sh
./scripts/create-tenant.sh another-demo-tenant
source .demo/env.sh
```

See what exists locally and switch the shell back to an existing tenant without recreating it:

```sh
./scripts/list-tenants.sh
./scripts/use-tenant.sh kcp-demo-tenant
source .demo/env.sh
```

## Kratix Promises

Show the shape of the platform:

```sh
./scripts/demo-wow.sh status
```

Show the handoff from KCP self-service to Kratix fulfilment:

```sh
./scripts/demo-wow.sh request --request-name payments-demo
```

Show that the Promise still owns the product and can roll a safe API update through both sides:

```sh
./scripts/demo-wow.sh upgrade --request-name payments-demo
```

If you do not know which context or request name to use, run:

```sh
./scripts/demo-wow.sh status
```

The script also prints the same status output when `request` or `upgrade` are missing required selectors or target a request that does not exist.
If you want to override the active tenant, `--context` accepts either the full KCP context (`root:abby`) or just the tenant name (`abby`).

## Multi-Tenant Demo

Show the real power of KCP: multiple isolated tenants sharing the same platform API.

```sh
# Create two independent teams
./scripts/create-tenant.sh team-alpha
./scripts/create-tenant.sh team-beta
source .demo/env.sh

# Each team creates their own Postgres through KCP
./scripts/demo-wow.sh request --context team-alpha --request-name alpha-db
./scripts/demo-wow.sh request --context team-beta --request-name beta-db

# Status shows both tenants with isolated requests
./scripts/demo-wow.sh status
```

Key observations:
- Each tenant only sees their own resources in KCP
- Platform team sees all requests via Kratix on the platform cluster
- One Promise update would reconcile resources across all tenants

## Reset

Start fresh without tearing down the environment:

```sh
./scripts/demo-wow.sh reset
```

This deletes all requests, mirrored resources, and resets the Promise to v0.1.0.
