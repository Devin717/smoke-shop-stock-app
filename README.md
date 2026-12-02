# Smoke Shop Stock App

AI-powered inventory reporting for smoke shops, vape shops and specialty retail.

An employee photographs a product that's running low or sold out. The app identifies it (barcode first, then a vision AI that reads brand, flavor, size and strength), the employee confirms it, and the report lands in one consolidated entry per product and location. Managers review, filter and export everything from a dashboard.

**Status:** Phase 1 (MVP) planning. This repo holds the clickable demo and the database foundation.

## What's here

| Path | What it is |
| --- | --- |
| `docs/index.html` | Clickable demo of the employee phone app and the manager dashboard. Sample data only, AI simulated. |
| `supabase/migrations/0001_init.sql` | Full Supabase schema: 17 tables, indexes, Row Level Security, storage policies and RPCs. |
| `supabase/tests/` | Local test harness proving tenant isolation and the reporting workflow. |

## Try the demo

Open `docs/index.html` in any browser. No build step.

To host it on GitHub Pages: **Settings → Pages → Build and deployment → Deploy from a branch → `main` / `/docs`**. Pages needs a public repo on GitHub's free plan.

The demo opens on a profile picker. Each profile sees only what its role allows:

- **Employee (phone app, limited):** scan with a demo photo or your own, confirm the product, pick a status and submit. A product that isn't in the catalog gets added by scanning it: the AI fills in brand, product, flavor, size, strength and category, and the employee confirms. Also includes a no-signal mode, "My reports" with status fixes, and a profile page listing what the employee can and can't do.
- **Manager (one store):** reports for their store only, with filters, grouping, bulk actions, product correction and order sheet export. Catalog edits, approving products that staff added by scanning, and merging duplicates. Can invite and deactivate employees at their store.
- **Owner (everything):** an overview of every location, all reports, the full team (roles, managers, locations), locations, activity, AI accuracy, settings, and a database view of every table with CSV copy.

All three profiles share one dataset, so a report sent from the phone appears on the dashboards. Nothing is saved between page loads.

## Database

The migration targets Supabase (Postgres 15+).

```bash
supabase db push            # or apply supabase/migrations/0001_init.sql to your project
```

Key design points:

- **Multi-tenant:** every tenant row carries `business_id`; composite foreign keys stop cross-business links; RLS on every table.
- **Roles:** owner, manager, employee, enforced in policies and RPCs. A business always keeps at least one owner.
- **Duplicate consolidation:** one active report per location and product variant (partial unique index). Different flavors, sizes and strengths never merge.
- **AI never saves on its own:** recognition results are stored as `pending` and only resolved by a human confirmation in `submit_stock_report`.
- **Photos:** private bucket, path `{business_id}/{yyyy}/{mm}/{uuid}.jpg`, tenant-scoped storage policies.

### Running the tests locally

The tests run on plain Postgres 16 with a small stand-in for Supabase's `auth` and `storage` schemas.

```bash
createdb stock_test
psql -d stock_test -c "create role anon nologin; create role authenticated nologin; create role service_role nologin bypassrls;"
psql -d stock_test -f supabase/tests/00_supabase_stub.sql
psql -d stock_test -f supabase/migrations/0001_init.sql
psql -d stock_test -f supabase/tests/01_rls_workflow_test.sql
```

Every line should read `PASS` or match its `(expect …)` value. The roles are cluster-wide, so skip that line if they already exist.

## Roadmap

1. **M0 Foundations:** repo, Supabase projects, CI, generated types
2. **M1 Tenancy, auth and roles**
3. **M2 Catalog**
4. **M3 Capture and reporting**
5. **M4 AI recognition**
6. **M5 Manager dashboard**
7. **M6 Exports (Excel, CSV, PDF)**
8. **M7 Hardening and pilot**

Later phases (not in the MVP): customer demand tracking, then distributor and warehouse integration.
