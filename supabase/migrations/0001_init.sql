-- =====================================================================
-- Smoke Shop Stock App — Phase 1 MVP schema
-- Supabase migration: tables, indexes, RLS, storage policies, RPCs
--
-- Tenancy model
--   * Every tenant row carries business_id.
--   * Child rows reference parents with composite (business_id, id) keys,
--     so a row can never point at another business's data.
--   * RLS is enabled on every table. Tenant writes that touch several
--     tables go through SECURITY DEFINER RPCs that re-check membership.
--   * Global catalog tables are read-only to tenants; only the server
--     (service role) writes them.
-- =====================================================================

create schema if not exists extensions;
create extension if not exists pg_trgm  with schema extensions;
create extension if not exists pgcrypto with schema extensions;

-- ---------------------------------------------------------------------
-- Types
-- ---------------------------------------------------------------------
create type public.member_role         as enum ('owner', 'manager', 'employee');
create type public.stock_status        as enum ('low_stock', 'out_of_stock');
create type public.out_scope           as enum ('display', 'store');
create type public.report_state        as enum ('open', 'ordered', 'restocked', 'dismissed');
create type public.confidence_band     as enum ('high', 'medium', 'low');
create type public.recognition_outcome as enum ('pending', 'accepted_top1', 'accepted_topk', 'corrected', 'manual', 'abandoned');
create type public.global_status       as enum ('candidate', 'verified');
create type public.correction_stage    as enum ('employee', 'manager');

-- ---------------------------------------------------------------------
-- Utility functions
-- ---------------------------------------------------------------------
create or replace function public.norm_text(t text)
returns text language sql immutable parallel safe
set search_path = ''
as $$ select trim(regexp_replace(lower(coalesce(t, '')), '[^a-z0-9.%]+', ' ', 'g')) $$;

-- Identity key: ignores case, spaces and punctuation ("TN-9000" = "tn9000").
create or replace function public.norm_key(t text)
returns text language sql immutable parallel safe
set search_path = ''
as $$ select regexp_replace(lower(coalesce(t, '')), '[^a-z0-9.%]+', '', 'g') $$;

create or replace function public.try_uuid(t text)
returns uuid language plpgsql immutable
set search_path = ''
as $$ begin return t::uuid; exception when others then return null; end $$;

create or replace function public.set_updated_at()
returns trigger language plpgsql
set search_path = ''
as $$ begin new.updated_at := now(); return new; end $$;

-- ---------------------------------------------------------------------
-- 1. Businesses
-- ---------------------------------------------------------------------
create table public.businesses (
  id          uuid primary key default gen_random_uuid(),
  name        text not null check (char_length(name) between 1 and 120),
  slug        text unique,
  plan        text,                                  -- unused in Phase 1
  created_by  uuid references auth.users(id) on delete set null,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create trigger businesses_updated_at before update on public.businesses
  for each row execute function public.set_updated_at();

-- ---------------------------------------------------------------------
-- 2. Store locations
-- ---------------------------------------------------------------------
create table public.store_locations (
  id           uuid primary key default gen_random_uuid(),
  business_id  uuid not null references public.businesses(id) on delete cascade,
  name         text not null check (char_length(name) between 1 and 120),
  address      text,
  timezone     text not null default 'America/New_York',
  is_active    boolean not null default true,
  created_at   timestamptz not null default now(),
  unique (business_id, id)
);

-- ---------------------------------------------------------------------
-- 3. Profiles (1:1 with auth.users)
-- ---------------------------------------------------------------------
create table public.profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  full_name   text,
  phone       text,
  created_at  timestamptz not null default now()
);

create or replace function public.handle_new_user()
returns trigger language plpgsql security definer
set search_path = ''
as $$
begin
  insert into public.profiles (id, full_name)
  values (new.id, nullif(new.raw_user_meta_data ->> 'full_name', ''))
  on conflict (id) do nothing;
  return new;
end $$;

create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------------------------------------------------------------------
-- 4. Business members (roles and permissions)
-- ---------------------------------------------------------------------
create table public.business_members (
  id            uuid primary key default gen_random_uuid(),
  business_id   uuid not null references public.businesses(id) on delete cascade,
  user_id       uuid not null references auth.users(id) on delete cascade,
  role          public.member_role not null,
  location_ids  uuid[],                -- null = all locations
  is_active     boolean not null default true,
  created_at    timestamptz not null default now(),
  unique (business_id, user_id)
);
create index business_members_user_idx on public.business_members (user_id) where is_active;

-- Join codes: how managers and employees get into a business.
-- The owner (or a manager, for employees at their own store) creates a
-- short single-use code that carries the role and store(s). The person
-- signs up, enters the code, and lands in the right role and store.
-- Only a hash of the code is stored; the full code is shown once.
create table public.join_codes (
  id            uuid primary key default gen_random_uuid(),
  business_id   uuid not null references public.businesses(id) on delete cascade,
  role          public.member_role not null check (role <> 'owner'),
  location_ids  uuid[] check (location_ids is null or cardinality(location_ids) > 0),  -- null = all locations
  label         text check (char_length(label) <= 80),       -- "who it's for", optional
  email         text check (email = lower(email)),            -- optional: lock the code to one email
  code_hash     text not null unique,
  code_hint     text not null,                                -- last 4 characters, for lists
  created_by    uuid references auth.users(id) on delete set null,
  expires_at    timestamptz not null default now() + interval '7 days',
  used_by       uuid references auth.users(id) on delete set null,
  used_at       timestamptz,
  revoked_at    timestamptz,
  created_at    timestamptz not null default now()
);
create index join_codes_business_idx on public.join_codes (business_id, created_at desc);

-- Failed code attempts, for rate limiting guesses.
create table public.join_code_attempts (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references auth.users(id) on delete cascade,
  created_at  timestamptz not null default now()
);
create index join_code_attempts_user_idx on public.join_code_attempts (user_id, created_at desc);

-- ---------------------------------------------------------------------
-- Membership helpers (used by every policy)
-- ---------------------------------------------------------------------
create or replace function public.is_member(b uuid)
returns boolean language sql stable security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.business_members m
    where m.business_id = b and m.user_id = auth.uid() and m.is_active
  )
$$;

create or replace function public.has_role(b uuid, roles public.member_role[])
returns boolean language sql stable security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.business_members m
    where m.business_id = b and m.user_id = auth.uid() and m.is_active
      and m.role = any (roles)
  )
$$;

create or replace function public.can_access_location(b uuid, loc uuid)
returns boolean language sql stable security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.business_members m
    where m.business_id = b and m.user_id = auth.uid() and m.is_active
      and (m.location_ids is null or loc = any (m.location_ids) or m.role = 'owner')
  )
$$;

create or replace function public.shares_business_with(other uuid)
returns boolean language sql stable security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.business_members me
    join public.business_members them on them.business_id = me.business_id
    where me.user_id = auth.uid() and me.is_active
      and me.role in ('owner', 'manager')
      and them.user_id = other
  )
$$;

-- A business always keeps at least one active owner.
create or replace function public.protect_last_owner()
returns trigger language plpgsql
set search_path = ''
as $$
begin
  if old.role = 'owner' and old.is_active
     and (tg_op = 'DELETE' or new.role <> 'owner' or not new.is_active)
     and exists (select 1 from public.businesses b where b.id = old.business_id)
     and not exists (
       select 1 from public.business_members m
       where m.business_id = old.business_id and m.id <> old.id
         and m.role = 'owner' and m.is_active)
  then
    raise exception 'A business must keep at least one active owner'
      using errcode = 'check_violation';
  end if;
  return coalesce(new, old);
end $$;

create trigger business_members_last_owner
  before update or delete on public.business_members
  for each row execute function public.protect_last_owner();

-- ---------------------------------------------------------------------
-- 7. Product categories (global)
-- ---------------------------------------------------------------------
create table public.product_categories (
  id          uuid primary key default gen_random_uuid(),
  parent_id   uuid references public.product_categories(id) on delete set null,
  name        text not null,
  slug        text not null unique,
  sort_order  int not null default 0
);

-- Brands (global, supporting)
create table public.brands (
  id               uuid primary key default gen_random_uuid(),
  name             text not null,
  normalized_name  text generated always as (public.norm_text(name)) stored unique,
  created_at       timestamptz not null default now()
);

-- ---------------------------------------------------------------------
-- 5. Global products (one row per sellable variant)
-- ---------------------------------------------------------------------
create table public.global_products (
  id              uuid primary key default gen_random_uuid(),
  brand_id        uuid not null references public.brands(id),
  category_id     uuid references public.product_categories(id),
  product_line    text not null,
  variant         text,          -- flavor / color
  size            text,
  strength        text,
  pack_count      int check (pack_count > 0),
  normalized_key  text not null,
  search_text     text not null,
  status          public.global_status not null default 'candidate',
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now()
);
create unique index global_products_key_uq on public.global_products (normalized_key);
create index global_products_search_trgm on public.global_products
  using gin (search_text extensions.gin_trgm_ops);

create or replace function public.global_products_derive()
returns trigger language plpgsql
set search_path = ''
as $$
declare brand_name text;
begin
  select b.name into brand_name from public.brands b where b.id = new.brand_id;
  new.normalized_key := new.brand_id::text
    || '|' || public.norm_key(new.product_line)
    || '|' || public.norm_key(new.variant)
    || '|' || public.norm_key(new.size)
    || '|' || public.norm_key(new.strength)
    || '|' || coalesce(new.pack_count::text, '');
  new.search_text := public.norm_text(
    coalesce(brand_name, '') || ' ' || new.product_line || ' ' || coalesce(new.variant, '')
    || ' ' || coalesce(new.size, '') || ' ' || coalesce(new.strength, ''));
  new.updated_at := now();
  return new;
end $$;

create trigger global_products_derive before insert or update on public.global_products
  for each row execute function public.global_products_derive();

-- Barcodes (global, supporting)
create table public.product_barcodes (
  code               text primary key check (code ~ '^[0-9]{8,14}$'),
  global_product_id  uuid not null references public.global_products(id) on delete cascade,
  created_at         timestamptz not null default now()
);
create index product_barcodes_product_idx on public.product_barcodes (global_product_id);

-- ---------------------------------------------------------------------
-- 6. Store products (each business's catalog, variant-level)
-- ---------------------------------------------------------------------
create table public.store_products (
  id                 uuid primary key default gen_random_uuid(),
  business_id        uuid not null references public.businesses(id) on delete cascade,
  global_product_id  uuid references public.global_products(id) on delete set null,
  category_id        uuid references public.product_categories(id),
  brand              text not null,
  name               text not null,       -- product line
  variant            text,
  size               text,
  strength           text,
  pack_count         int check (pack_count > 0),
  sku                text,
  is_active          boolean not null default true,
  merged_into_id     uuid,
  created_by         uuid references auth.users(id) on delete set null default auth.uid(),
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now(),
  normalized_key     text generated always as (
                       public.norm_key(brand) || '|' || public.norm_key(name) || '|'
                       || public.norm_key(variant) || '|' || public.norm_key(size) || '|'
                       || public.norm_key(strength) || '|' || coalesce(pack_count::text, '')
                     ) stored,
  search_text        text generated always as (
                       public.norm_text(brand || ' ' || name || ' ' || coalesce(variant, '') || ' '
                       || coalesce(size, '') || ' ' || coalesce(strength, ''))
                     ) stored,
  unique (business_id, id),
  foreign key (business_id, merged_into_id) references public.store_products (business_id, id)
);
-- Different flavors / sizes / strengths are different rows; exact duplicates are rejected.
create unique index store_products_key_uq on public.store_products (business_id, normalized_key)
  where merged_into_id is null;
create index store_products_search_trgm on public.store_products
  using gin (search_text extensions.gin_trgm_ops);
create index store_products_business_idx on public.store_products (business_id, is_active);
create index store_products_global_idx on public.store_products (global_product_id);
create trigger store_products_updated_at before update on public.store_products
  for each row execute function public.set_updated_at();

-- Aliases (tenant, supporting): text that identified a product before
create table public.store_product_aliases (
  id                uuid primary key default gen_random_uuid(),
  business_id       uuid not null,
  store_product_id  uuid not null,
  alias             text not null check (char_length(alias) between 2 and 200),
  alias_norm        text generated always as (public.norm_text(alias)) stored,
  created_at        timestamptz not null default now(),
  foreign key (business_id, store_product_id)
    references public.store_products (business_id, id) on delete cascade,
  unique (business_id, store_product_id, alias_norm)
);
create index store_product_aliases_trgm on public.store_product_aliases
  using gin (alias_norm extensions.gin_trgm_ops);

-- ---------------------------------------------------------------------
-- 8. Product images
-- ---------------------------------------------------------------------
create table public.product_images (
  id            uuid primary key default gen_random_uuid(),
  business_id   uuid not null references public.businesses(id) on delete cascade,
  location_id   uuid,
  storage_path  text not null unique,
  uploaded_by   uuid not null default auth.uid() references auth.users(id),
  width         int,
  height        int,
  bytes         int,
  sha256        text,
  created_at    timestamptz not null default now(),
  unique (business_id, id),
  foreign key (business_id, location_id) references public.store_locations (business_id, id),
  check (storage_path like business_id::text || '/%')
);
create index product_images_business_idx on public.product_images (business_id, created_at desc);

-- ---------------------------------------------------------------------
-- 11. AI recognition results
-- ---------------------------------------------------------------------
create table public.ai_recognition_results (
  id                       uuid primary key default gen_random_uuid(),
  business_id              uuid not null references public.businesses(id) on delete cascade,
  image_id                 uuid not null,
  requested_by             uuid not null default auth.uid() references auth.users(id),
  provider                 text not null,
  model                    text not null,
  barcode_hint             text,
  extracted                jsonb not null default '{}'::jsonb,
  candidates               jsonb not null default '[]'::jsonb,   -- [{store_product_id, global_product_id, score}]
  top_store_product_id     uuid,
  top_confidence           numeric(4,3) check (top_confidence between 0 and 1),
  confidence_band          public.confidence_band not null,
  latency_ms               int,
  outcome                  public.recognition_outcome not null default 'pending',
  chosen_store_product_id  uuid,
  created_at               timestamptz not null default now(),
  resolved_at              timestamptz,
  unique (business_id, id),
  foreign key (business_id, image_id) references public.product_images (business_id, id) on delete cascade,
  foreign key (business_id, top_store_product_id) references public.store_products (business_id, id),
  foreign key (business_id, chosen_store_product_id) references public.store_products (business_id, id)
);
create index ai_recognition_business_idx on public.ai_recognition_results (business_id, created_at desc);

-- ---------------------------------------------------------------------
-- 9. Inventory reports (one consolidated entry per location + variant)
-- ---------------------------------------------------------------------
create table public.inventory_reports (
  id                   uuid primary key default gen_random_uuid(),
  business_id          uuid not null references public.businesses(id) on delete cascade,
  location_id          uuid not null,
  store_product_id     uuid not null,
  stock_status         public.stock_status not null,
  out_scope            public.out_scope,
  state                public.report_state not null default 'open',
  submission_count     int not null default 0,
  reporter_count       int not null default 0,
  first_reported_at    timestamptz not null default now(),
  last_reported_at     timestamptz not null default now(),
  status_changed_at    timestamptz not null default now(),
  previously_reported  boolean not null default false,
  closed_at            timestamptz,
  closed_by            uuid references auth.users(id),
  close_reason         text,
  created_at           timestamptz not null default now(),
  unique (business_id, id),
  foreign key (business_id, location_id) references public.store_locations (business_id, id),
  foreign key (business_id, store_product_id) references public.store_products (business_id, id),
  check ((stock_status = 'out_of_stock') = (out_scope is not null))
);
-- Duplicate consolidation: one active report per location + variant.
create unique index inventory_reports_active_uq
  on public.inventory_reports (business_id, location_id, store_product_id)
  where state in ('open', 'ordered');
create index inventory_reports_dashboard_idx
  on public.inventory_reports (business_id, state, last_reported_at desc);

-- ---------------------------------------------------------------------
-- 10. Report submissions (each employee report)
-- ---------------------------------------------------------------------
create table public.report_submissions (
  id                   uuid primary key default gen_random_uuid(),
  business_id          uuid not null references public.businesses(id) on delete cascade,
  inventory_report_id  uuid not null,
  location_id          uuid not null,
  store_product_id     uuid not null,
  submitted_by         uuid not null default auth.uid() references auth.users(id),
  image_id             uuid,
  recognition_id       uuid,
  stock_status         public.stock_status not null,
  out_scope            public.out_scope,
  note                 text check (char_length(note) <= 500),
  is_repeat            boolean not null default false,
  created_at           timestamptz not null default now(),
  unique (business_id, id),
  foreign key (business_id, inventory_report_id) references public.inventory_reports (business_id, id) on delete cascade,
  foreign key (business_id, location_id) references public.store_locations (business_id, id),
  foreign key (business_id, store_product_id) references public.store_products (business_id, id),
  foreign key (business_id, image_id) references public.product_images (business_id, id),
  foreign key (business_id, recognition_id) references public.ai_recognition_results (business_id, id),
  check ((stock_status = 'out_of_stock') = (out_scope is not null))
);
create index report_submissions_report_idx on public.report_submissions (inventory_report_id, created_at);
create index report_submissions_business_idx on public.report_submissions (business_id, created_at desc);
create index report_submissions_user_idx on public.report_submissions (submitted_by, created_at desc);

-- ---------------------------------------------------------------------
-- 12. Product identification corrections
-- ---------------------------------------------------------------------
create table public.product_identification_corrections (
  id                          uuid primary key default gen_random_uuid(),
  business_id                 uuid not null references public.businesses(id) on delete cascade,
  recognition_id              uuid,
  inventory_report_id         uuid,
  suggested_store_product_id  uuid,
  chosen_store_product_id     uuid not null,
  field_diffs                 jsonb not null default '{}'::jsonb,
  stage                       public.correction_stage not null,
  corrected_by                uuid not null default auth.uid() references auth.users(id),
  created_at                  timestamptz not null default now(),
  foreign key (business_id, recognition_id) references public.ai_recognition_results (business_id, id),
  foreign key (business_id, inventory_report_id) references public.inventory_reports (business_id, id) on delete cascade,
  foreign key (business_id, suggested_store_product_id) references public.store_products (business_id, id),
  foreign key (business_id, chosen_store_product_id) references public.store_products (business_id, id)
);
create index corrections_business_idx on public.product_identification_corrections (business_id, created_at desc);

-- ---------------------------------------------------------------------
-- 13. Activity logs (append-only)
-- ---------------------------------------------------------------------
create table public.activity_logs (
  id           bigint generated always as identity primary key,
  business_id  uuid not null references public.businesses(id) on delete cascade,
  actor_id     uuid references auth.users(id) on delete set null,
  action       text not null,
  entity_type  text,
  entity_id    uuid,
  metadata     jsonb not null default '{}'::jsonb,
  created_at   timestamptz not null default now()
);
create index activity_logs_business_idx on public.activity_logs (business_id, created_at desc);

create or replace function public.block_log_update()
returns trigger language plpgsql
set search_path = ''
as $$ begin raise exception 'activity_logs is append-only'; end $$;

create trigger activity_logs_no_update before update on public.activity_logs
  for each row execute function public.block_log_update();

create or replace function public.log_activity(
  b uuid, p_action text, p_entity_type text, p_entity_id uuid, p_metadata jsonb default '{}'::jsonb)
returns void language sql security definer
set search_path = ''
as $$
  insert into public.activity_logs (business_id, actor_id, action, entity_type, entity_id, metadata)
  values (b, auth.uid(), p_action, p_entity_type, p_entity_id, coalesce(p_metadata, '{}'::jsonb))
$$;

-- =====================================================================
-- Row Level Security
-- =====================================================================
alter table public.businesses                         enable row level security;
alter table public.store_locations                    enable row level security;
alter table public.profiles                           enable row level security;
alter table public.business_members                   enable row level security;
alter table public.join_codes                         enable row level security;
alter table public.join_code_attempts                 enable row level security;
alter table public.product_categories                 enable row level security;
alter table public.brands                             enable row level security;
alter table public.global_products                    enable row level security;
alter table public.product_barcodes                   enable row level security;
alter table public.store_products                     enable row level security;
alter table public.store_product_aliases              enable row level security;
alter table public.product_images                     enable row level security;
alter table public.ai_recognition_results             enable row level security;
alter table public.inventory_reports                  enable row level security;
alter table public.report_submissions                 enable row level security;
alter table public.product_identification_corrections enable row level security;
alter table public.activity_logs                      enable row level security;

-- Businesses
create policy businesses_select on public.businesses for select to authenticated
  using (public.is_member(id));
create policy businesses_update on public.businesses for update to authenticated
  using (public.has_role(id, '{owner}')) with check (public.has_role(id, '{owner}'));

-- Locations
create policy locations_select on public.store_locations for select to authenticated
  using (public.is_member(business_id));
create policy locations_insert on public.store_locations for insert to authenticated
  with check (public.has_role(business_id, '{owner}'));
create policy locations_update on public.store_locations for update to authenticated
  using (public.has_role(business_id, '{owner}')) with check (public.has_role(business_id, '{owner}'));

-- Profiles
create policy profiles_select on public.profiles for select to authenticated
  using (id = auth.uid() or public.shares_business_with(id));
create policy profiles_update on public.profiles for update to authenticated
  using (id = auth.uid()) with check (id = auth.uid());

-- Members
create policy members_select on public.business_members for select to authenticated
  using (user_id = auth.uid() or public.has_role(business_id, '{owner,manager}'));
create policy members_update_owner on public.business_members for update to authenticated
  using (public.has_role(business_id, '{owner}')) with check (public.has_role(business_id, '{owner}'));
create policy members_update_manager on public.business_members for update to authenticated
  using (public.has_role(business_id, '{manager}') and role = 'employee')
  with check (public.has_role(business_id, '{manager}') and role = 'employee');
create policy members_delete_owner on public.business_members for delete to authenticated
  using (public.has_role(business_id, '{owner}'));
-- Inserts happen only through create_business() and accept_join_code().

-- Join codes: owners see all; managers see employee codes. Writes go through
-- create_join_code / revoke_join_code / accept_join_code. Attempts: no client access.
create policy join_codes_select on public.join_codes for select to authenticated
  using (public.has_role(business_id, '{owner}')
         or (public.has_role(business_id, '{manager}') and role = 'employee'));

-- Global catalog: readable by any signed-in user, written only by the service role.
create policy categories_select on public.product_categories for select to authenticated using (true);
create policy brands_select     on public.brands             for select to authenticated using (true);
create policy global_products_select on public.global_products for select to authenticated
  using (status = 'verified' or exists (
    select 1 from public.store_products sp where sp.global_product_id = global_products.id));
create policy barcodes_select on public.product_barcodes for select to authenticated
  using (exists (select 1 from public.global_products g where g.id = product_barcodes.global_product_id));

-- Store catalog
create policy store_products_select on public.store_products for select to authenticated
  using (public.is_member(business_id));
create policy store_products_insert on public.store_products for insert to authenticated
  with check (public.is_member(business_id) and created_by = auth.uid() and merged_into_id is null);
create policy store_products_update on public.store_products for update to authenticated
  using (public.has_role(business_id, '{owner,manager}'))
  with check (public.has_role(business_id, '{owner,manager}'));

create policy aliases_select on public.store_product_aliases for select to authenticated
  using (public.is_member(business_id));
create policy aliases_delete on public.store_product_aliases for delete to authenticated
  using (public.has_role(business_id, '{owner,manager}'));

-- Images
create policy images_select on public.product_images for select to authenticated
  using (public.has_role(business_id, '{owner,manager}') or uploaded_by = auth.uid());
create policy images_insert on public.product_images for insert to authenticated
  with check (public.is_member(business_id) and uploaded_by = auth.uid()
              and (location_id is null or public.can_access_location(business_id, location_id)));

-- Recognition results (inserted by /api/recognize using the user's session)
create policy recognition_select on public.ai_recognition_results for select to authenticated
  using (public.has_role(business_id, '{owner,manager}') or requested_by = auth.uid());
create policy recognition_insert on public.ai_recognition_results for insert to authenticated
  with check (public.is_member(business_id) and requested_by = auth.uid() and outcome = 'pending');

-- Reports and submissions: read by owners/managers (employees read their own
-- submissions); every write goes through the RPCs below.
create policy reports_select on public.inventory_reports for select to authenticated
  using (public.has_role(business_id, '{owner,manager}'));
create policy submissions_select on public.report_submissions for select to authenticated
  using (public.has_role(business_id, '{owner,manager}') or submitted_by = auth.uid());

create policy corrections_select on public.product_identification_corrections for select to authenticated
  using (public.has_role(business_id, '{owner,manager}'));

create policy activity_select on public.activity_logs for select to authenticated
  using (public.has_role(business_id, '{owner,manager}'));

-- =====================================================================
-- RPCs
-- =====================================================================

-- Register a business: business + first location + owner membership, atomically.
create or replace function public.create_business(
  p_name text, p_location_name text, p_timezone text default 'America/New_York')
returns uuid language plpgsql security definer
set search_path = ''
as $$
declare uid uuid := auth.uid(); b uuid; loc uuid;
begin
  if uid is null then raise exception 'Not signed in' using errcode = '42501'; end if;
  insert into public.businesses (name, created_by) values (trim(p_name), uid) returning id into b;
  insert into public.store_locations (business_id, name, timezone)
    values (b, coalesce(nullif(trim(p_location_name), ''), 'Main store'), p_timezone) returning id into loc;
  insert into public.business_members (business_id, user_id, role) values (b, uid, 'owner');
  perform public.log_activity(b, 'business.created', 'business', b, jsonb_build_object('location_id', loc));
  return b;
end $$;

-- Normalize what a person typed: "r7kd m2qx" -> "R7KD-M2QX".
create or replace function public.normalize_join_code(p text)
returns text language sql immutable
set search_path = ''
as $$
  select case when char_length(c) = 8 then left(c, 4) || '-' || right(c, 4) else c end
  from (select upper(regexp_replace(coalesce(p, ''), '[^A-Za-z0-9]', '', 'g')) as c) x
$$;

-- Create a join code. Owners: managers or employees, any store.
-- Managers: employees only, and only for stores they manage.
-- Returns the code once; only its hash is stored.
create or replace function public.create_join_code(
  p_business_id  uuid,
  p_role         public.member_role,
  p_location_ids uuid[] default null,
  p_label        text default null,
  p_email        text default null)
returns text language plpgsql security definer
set search_path = ''
as $$
declare
  alphabet constant text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';  -- no 0/O, 1/I/L
  bytes bytea; code text := ''; jc uuid; my_locs uuid[];
begin
  if p_role = 'owner' then raise exception 'Owners cannot join with a code'; end if;
  if public.has_role(p_business_id, '{owner}') then
    null;
  elsif public.has_role(p_business_id, '{manager}') and p_role = 'employee' then
    select m.location_ids into my_locs from public.business_members m
     where m.business_id = p_business_id and m.user_id = auth.uid() and m.is_active;
    if p_location_ids is null and my_locs is not null then
      raise exception 'Managers must pick one of their own stores' using errcode = '42501';
    end if;
    if my_locs is not null and not (p_location_ids <@ my_locs) then
      raise exception 'Managers can only create codes for their own stores' using errcode = '42501';
    end if;
  else
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  if p_location_ids is not null and exists (
       select 1 from unnest(p_location_ids) l(id)
        where not exists (select 1 from public.store_locations s
                           where s.id = l.id and s.business_id = p_business_id and s.is_active)) then
    raise exception 'Unknown store';
  end if;

  bytes := extensions.gen_random_bytes(8);
  for i in 0..7 loop
    code := code || substr(alphabet, (get_byte(bytes, i) % 31) + 1, 1);
    if i = 3 then code := code || '-'; end if;
  end loop;

  insert into public.join_codes (business_id, role, location_ids, label, email, code_hash, code_hint, created_by)
  values (p_business_id, p_role, p_location_ids, nullif(trim(p_label), ''), nullif(lower(trim(p_email)), ''),
          encode(extensions.digest(code, 'sha256'), 'hex'), right(code, 4), auth.uid())
  returning id into jc;
  perform public.log_activity(p_business_id, 'join_code.created', 'join_code', jc,
                              jsonb_build_object('role', p_role, 'location_ids', p_location_ids, 'label', p_label));
  return code;
end $$;

-- Revoke a code that hasn't been used.
create or replace function public.revoke_join_code(p_id uuid)
returns void language plpgsql security definer
set search_path = ''
as $$
declare c public.join_codes;
begin
  select * into c from public.join_codes where id = p_id for update;
  if c.id is null or not (public.has_role(c.business_id, '{owner}')
       or (public.has_role(c.business_id, '{manager}') and c.role = 'employee' and c.created_by = auth.uid())) then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  update public.join_codes set revoked_at = now() where id = p_id and used_at is null and revoked_at is null;
  perform public.log_activity(c.business_id, 'join_code.revoked', 'join_code', c.id, '{}'::jsonb);
end $$;

-- Join a business with a code, as the signed-in user.
-- Returns {ok, business_id, role, location_ids} or {ok:false, error}.
-- A bad code returns ok:false instead of raising, so the failed attempt is
-- recorded (an exception would roll it back). At most 10 failures per user per hour.
create or replace function public.accept_join_code(p_code text, p_full_name text default null)
returns jsonb language plpgsql security definer
set search_path = ''
as $$
declare uid uuid := auth.uid(); c public.join_codes; my_email text; code text := public.normalize_join_code(p_code);
begin
  if uid is null then raise exception 'Not signed in' using errcode = '42501'; end if;
  if (select count(*) from public.join_code_attempts a
       where a.user_id = uid and a.created_at > now() - interval '1 hour') >= 10 then
    return jsonb_build_object('ok', false, 'error', 'Too many attempts. Try again in an hour.');
  end if;
  select lower(u.email) into my_email from auth.users u where u.id = uid;
  select * into c from public.join_codes
   where code_hash = encode(extensions.digest(code, 'sha256'), 'hex')
     and used_at is null and revoked_at is null and expires_at > now()
   for update;
  if c.id is null or (c.email is not null and c.email <> my_email) then
    insert into public.join_code_attempts (user_id) values (uid);
    return jsonb_build_object('ok', false, 'error', 'That code is invalid, already used or expired.');
  end if;
  insert into public.business_members (business_id, user_id, role, location_ids)
  values (c.business_id, uid, c.role, c.location_ids)
  on conflict (business_id, user_id) do update
    set is_active = true, location_ids = excluded.location_ids,
        role = case when public.business_members.role = 'owner' then 'owner'::public.member_role
                    else excluded.role end;
  update public.join_codes set used_by = uid, used_at = now() where id = c.id;
  if nullif(trim(p_full_name), '') is not null then
    update public.profiles set full_name = trim(p_full_name) where id = uid;
  end if;
  perform public.log_activity(c.business_id, 'join_code.used', 'join_code', c.id,
                              jsonb_build_object('role', c.role, 'location_ids', c.location_ids));
  return jsonb_build_object('ok', true, 'business_id', c.business_id, 'role', c.role, 'location_ids', c.location_ids);
end $$;

-- Severity used for consolidation: low < out on display < out in store.
create or replace function public.status_severity(s public.stock_status, sc public.out_scope)
returns int language sql immutable
set search_path = ''
as $$ select case when s = 'low_stock' then 1 when sc = 'display' then 2 else 3 end $$;

-- Recompute a consolidated report from its submissions (internal).
create or replace function public.recompute_report(p_report_id uuid)
returns void language plpgsql security definer
set search_path = ''
as $$
declare r public.inventory_reports; top record;
begin
  select * into r from public.inventory_reports where id = p_report_id for update;
  if r.id is null then return; end if;

  select s.stock_status, s.out_scope into top
    from public.report_submissions s
   where s.inventory_report_id = p_report_id
   order by public.status_severity(s.stock_status, s.out_scope) desc, s.created_at desc
   limit 1;

  update public.inventory_reports ir set
    submission_count  = agg.cnt,
    reporter_count    = agg.reporters,
    first_reported_at = coalesce(agg.first_at, ir.first_reported_at),
    last_reported_at  = coalesce(agg.last_at, ir.last_reported_at),
    stock_status      = coalesce(top.stock_status, ir.stock_status),
    out_scope         = case when top.stock_status is null then ir.out_scope else top.out_scope end,
    status_changed_at = case
      when top.stock_status is not null
       and (top.stock_status, top.out_scope) is distinct from (ir.stock_status, ir.out_scope)
      then now() else ir.status_changed_at end
  from (
    select count(*)::int as cnt, count(distinct submitted_by)::int as reporters,
           min(created_at) as first_at, max(created_at) as last_at
      from public.report_submissions where inventory_report_id = p_report_id
  ) agg
  where ir.id = p_report_id;

  if top.stock_status is not null
     and (top.stock_status, top.out_scope) is distinct from (r.stock_status, r.out_scope) then
    perform public.log_activity(r.business_id, 'report.status_changed', 'inventory_report', r.id,
      jsonb_build_object('from', r.stock_status, 'from_scope', r.out_scope,
                         'to', top.stock_status, 'to_scope', top.out_scope));
  end if;
end $$;

-- Submit a stock report. Consolidates into the active report for this
-- location + variant, or opens a new one.
create or replace function public.submit_stock_report(
  p_business_id      uuid,
  p_location_id      uuid,
  p_store_product_id uuid,
  p_stock_status     public.stock_status,
  p_out_scope        public.out_scope default null,
  p_image_id         uuid default null,
  p_recognition_id   uuid default null,
  p_note             text default null)
returns jsonb language plpgsql security definer
set search_path = ''
as $$
declare
  uid uuid := auth.uid();
  rid uuid;
  sid uuid;
  was_new boolean;
  v_repeat boolean;
  prev boolean;
  rec public.ai_recognition_results;
  v_outcome public.recognition_outcome;
  alias_text text;
  rep public.inventory_reports;
begin
  if uid is null or not public.is_member(p_business_id) then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  if not public.can_access_location(p_business_id, p_location_id) then
    raise exception 'No access to this location' using errcode = '42501';
  end if;
  if (p_stock_status = 'out_of_stock') <> (p_out_scope is not null) then
    raise exception 'out_scope is required for out_of_stock and must be empty for low_stock';
  end if;
  if not exists (select 1 from public.store_products sp
                  where sp.id = p_store_product_id and sp.business_id = p_business_id
                    and sp.is_active and sp.merged_into_id is null) then
    raise exception 'Unknown or inactive product';
  end if;
  if not exists (select 1 from public.store_locations l
                  where l.id = p_location_id and l.business_id = p_business_id and l.is_active) then
    raise exception 'Unknown or inactive location';
  end if;
  if p_image_id is not null and not exists (
       select 1 from public.product_images i
        where i.id = p_image_id and i.business_id = p_business_id and i.uploaded_by = uid) then
    raise exception 'Unknown image';
  end if;
  if p_recognition_id is not null then
    select * into rec from public.ai_recognition_results a
     where a.id = p_recognition_id and a.business_id = p_business_id
       and a.requested_by = uid and a.outcome = 'pending'
     for update;
    if rec.id is null then raise exception 'Unknown or already used recognition'; end if;
  end if;

  prev := exists (
    select 1 from public.inventory_reports ir
     where ir.business_id = p_business_id and ir.location_id = p_location_id
       and ir.store_product_id = p_store_product_id
       and ir.state in ('restocked', 'dismissed') and ir.closed_at > now() - interval '30 days');

  insert into public.inventory_reports
    (business_id, location_id, store_product_id, stock_status, out_scope, previously_reported)
  values (p_business_id, p_location_id, p_store_product_id, p_stock_status, p_out_scope, prev)
  on conflict (business_id, location_id, store_product_id) where state in ('open', 'ordered')
  do update set last_reported_at = now()
  returning id, (xmax = 0) into rid, was_new;

  v_repeat := exists (
    select 1 from public.report_submissions s
     where s.inventory_report_id = rid and s.submitted_by = uid
       and s.created_at > now() - interval '10 minutes');

  insert into public.report_submissions
    (business_id, inventory_report_id, location_id, store_product_id, submitted_by,
     image_id, recognition_id, stock_status, out_scope, note, is_repeat)
  values
    (p_business_id, rid, p_location_id, p_store_product_id, uid,
     p_image_id, p_recognition_id, p_stock_status, p_out_scope, nullif(trim(p_note), ''), v_repeat)
  returning id into sid;

  perform public.recompute_report(rid);

  -- Close the loop on the AI suggestion (human confirmation happened here).
  if rec.id is not null then
    v_outcome := case
      when rec.top_store_product_id = p_store_product_id then 'accepted_top1'
      when rec.candidates @> jsonb_build_array(jsonb_build_object('store_product_id', p_store_product_id))
        then 'accepted_topk'
      when jsonb_array_length(rec.candidates) > 0 then 'corrected'
      else 'manual' end;
    update public.ai_recognition_results
       set outcome = v_outcome, chosen_store_product_id = p_store_product_id, resolved_at = now()
     where id = rec.id;
    if v_outcome in ('corrected', 'accepted_topk') and rec.top_store_product_id is not null then
      insert into public.product_identification_corrections
        (business_id, recognition_id, inventory_report_id, suggested_store_product_id,
         chosen_store_product_id, stage, corrected_by)
      values (p_business_id, rec.id, rid, rec.top_store_product_id, p_store_product_id, 'employee', uid);
    end if;
    alias_text := left(trim(regexp_replace(
      coalesce(rec.extracted ->> 'brand', '') || ' ' || coalesce(rec.extracted ->> 'product_line', '') || ' '
      || coalesce(rec.extracted ->> 'variant', '') || ' ' || coalesce(rec.extracted ->> 'size', '') || ' '
      || coalesce(rec.extracted ->> 'strength', ''), '\s+', ' ', 'g')), 200);
    if char_length(alias_text) >= 3 then
      insert into public.store_product_aliases (business_id, store_product_id, alias)
      values (p_business_id, p_store_product_id, alias_text)
      on conflict (business_id, store_product_id, alias_norm) do nothing;
    end if;
  end if;

  perform public.log_activity(p_business_id, 'report.submitted', 'report_submission', sid,
    jsonb_build_object('inventory_report_id', rid, 'new_report', was_new, 'is_repeat', v_repeat));

  select * into rep from public.inventory_reports where id = rid;
  return jsonb_build_object(
    'inventory_report_id', rid,
    'submission_id', sid,
    'new_report', was_new,
    'is_repeat', v_repeat,
    'submission_count', rep.submission_count,
    'reporter_count', rep.reporter_count,
    'stock_status', rep.stock_status,
    'out_scope', rep.out_scope);
end $$;

-- For the employee confirm screen: how many reports already exist today (count only).
create or replace function public.active_report_count(
  p_business_id uuid, p_location_id uuid, p_store_product_id uuid)
returns int language sql stable security definer
set search_path = ''
as $$
  select coalesce((
    select ir.submission_count from public.inventory_reports ir
     where public.is_member(p_business_id)
       and ir.business_id = p_business_id and ir.location_id = p_location_id
       and ir.store_product_id = p_store_product_id and ir.state in ('open', 'ordered')), 0)
$$;

-- Manager: change report state.
create or replace function public.set_report_state(
  p_report_id uuid, p_state public.report_state, p_reason text default null)
returns void language plpgsql security definer
set search_path = ''
as $$
declare r public.inventory_reports;
begin
  select * into r from public.inventory_reports where id = p_report_id for update;
  if r.id is null or not public.has_role(r.business_id, '{owner,manager}') then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  if r.state in ('restocked', 'dismissed') then
    raise exception 'Report is already closed';
  end if;
  update public.inventory_reports set
    state = p_state,
    closed_at    = case when p_state in ('restocked', 'dismissed') then now() end,
    closed_by    = case when p_state in ('restocked', 'dismissed') then auth.uid() end,
    close_reason = case when p_state in ('restocked', 'dismissed') then nullif(trim(p_reason), '') end
  where id = p_report_id;
  perform public.log_activity(r.business_id, 'report.state_changed', 'inventory_report', r.id,
    jsonb_build_object('from', r.state, 'to', p_state, 'reason', p_reason));
end $$;

-- Manager: the report is for the wrong product. Moves it onto the right
-- variant, merging into that variant's active report if one exists.
create or replace function public.correct_report_product(
  p_report_id uuid, p_new_store_product_id uuid)
returns uuid language plpgsql security definer
set search_path = ''
as $$
declare r public.inventory_reports; target uuid;
begin
  select * into r from public.inventory_reports where id = p_report_id for update;
  if r.id is null or not public.has_role(r.business_id, '{owner,manager}') then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  if r.state not in ('open', 'ordered') then raise exception 'Report is closed'; end if;
  if r.store_product_id = p_new_store_product_id then return r.id; end if;
  if not exists (select 1 from public.store_products sp
                  where sp.id = p_new_store_product_id and sp.business_id = r.business_id
                    and sp.merged_into_id is null) then
    raise exception 'Unknown product';
  end if;

  insert into public.product_identification_corrections
    (business_id, inventory_report_id, suggested_store_product_id, chosen_store_product_id, stage)
  values (r.business_id, r.id, r.store_product_id, p_new_store_product_id, 'manager');

  select ir.id into target from public.inventory_reports ir
   where ir.business_id = r.business_id and ir.location_id = r.location_id
     and ir.store_product_id = p_new_store_product_id and ir.state in ('open', 'ordered')
   for update;

  if target is null then
    update public.inventory_reports set store_product_id = p_new_store_product_id where id = r.id;
    update public.report_submissions set store_product_id = p_new_store_product_id
     where inventory_report_id = r.id;
    target := r.id;
  else
    update public.report_submissions
       set inventory_report_id = target, store_product_id = p_new_store_product_id
     where inventory_report_id = r.id;
    update public.inventory_reports
       set state = 'dismissed', closed_at = now(), closed_by = auth.uid(),
           close_reason = 'merged into ' || target::text,
           submission_count = 0, reporter_count = 0
     where id = r.id;
    perform public.recompute_report(target);
  end if;

  perform public.log_activity(r.business_id, 'report.product_corrected', 'inventory_report', r.id,
    jsonb_build_object('from_product', r.store_product_id, 'to_product', p_new_store_product_id,
                       'into_report', target));
  return target;
end $$;

-- Manager: merge two store products that are the same item.
create or replace function public.merge_store_products(p_keep uuid, p_remove uuid)
returns void language plpgsql security definer
set search_path = ''
as $$
declare b uuid; rr record;
begin
  select business_id into b from public.store_products where id = p_keep;
  if b is null or p_keep = p_remove
     or not exists (select 1 from public.store_products where id = p_remove and business_id = b)
     or not public.has_role(b, '{owner,manager}') then
    raise exception 'Not allowed' using errcode = '42501';
  end if;

  for rr in select id from public.inventory_reports
             where store_product_id = p_remove and state in ('open', 'ordered') loop
    perform public.correct_report_product(rr.id, p_keep);
  end loop;
  update public.inventory_reports  set store_product_id = p_keep where store_product_id = p_remove;
  update public.report_submissions set store_product_id = p_keep where store_product_id = p_remove;

  insert into public.store_product_aliases (business_id, store_product_id, alias)
  select business_id, p_keep, alias from public.store_product_aliases where store_product_id = p_remove
  on conflict (business_id, store_product_id, alias_norm) do nothing;
  delete from public.store_product_aliases where store_product_id = p_remove;

  update public.store_products set is_active = false, merged_into_id = p_keep where id = p_remove;
  perform public.log_activity(b, 'catalog.products_merged', 'store_product', p_keep,
                              jsonb_build_object('removed', p_remove));
end $$;

-- Candidate retrieval for recognition (runs as the caller; RLS applies).
create or replace function public.match_candidates(
  p_business_id uuid, p_query text, p_brand text default null,
  p_barcode text default null, p_limit int default 10)
returns table (
  source text, store_product_id uuid, global_product_id uuid,
  similarity real, barcode_hit boolean)
language sql stable security invoker
set search_path = ''
as $$
  with q as (
    select public.norm_text(p_query) as qt, public.norm_text(p_brand) as qb
  ),
  bc as (
    select pb.global_product_id as gid from public.product_barcodes pb where pb.code = p_barcode
  ),
  store as (
    select 'store'::text as source, sp.id as store_product_id, sp.global_product_id,
           greatest(
             extensions.similarity(sp.search_text, q.qt),
             coalesce((select max(extensions.similarity(a.alias_norm, q.qt))
                         from public.store_product_aliases a where a.store_product_id = sp.id), 0)
           )::real as similarity,
           coalesce(sp.global_product_id in (select gid from bc), false) as barcode_hit,
           (q.qb <> '' and public.norm_text(sp.brand) = q.qb) as brand_hit
      from public.store_products sp, q
     where sp.business_id = p_business_id and sp.is_active and sp.merged_into_id is null
  ),
  glob as (
    select 'global'::text as source, null::uuid as store_product_id, g.id as global_product_id,
           extensions.similarity(g.search_text, q.qt)::real as similarity,
           coalesce(g.id in (select gid from bc), false) as barcode_hit,
           false as brand_hit
      from public.global_products g, q
     where g.status = 'verified'
       and not exists (select 1 from public.store_products sp
                        where sp.business_id = p_business_id and sp.global_product_id = g.id)
  )
  select source, store_product_id, global_product_id, similarity, barcode_hit
    from (select * from store union all select * from glob) c
   where c.barcode_hit or c.similarity > 0.15 or c.brand_hit
   order by c.barcode_hit desc, (c.source = 'store') desc, c.similarity desc
   limit least(greatest(p_limit, 1), 25)
$$;

-- ---------------------------------------------------------------------
-- Function privileges: nothing callable by anon; internal helpers not
-- callable by clients at all.
-- ---------------------------------------------------------------------
revoke execute on all functions in schema public from public, anon;
grant execute on function
  public.is_member(uuid),
  public.has_role(uuid, public.member_role[]),
  public.can_access_location(uuid, uuid),
  public.shares_business_with(uuid),
  public.norm_text(text),
  public.norm_key(text),
  public.try_uuid(text),
  public.status_severity(public.stock_status, public.out_scope),
  public.create_business(text, text, text),
  public.normalize_join_code(text),
  public.create_join_code(uuid, public.member_role, uuid[], text, text),
  public.revoke_join_code(uuid),
  public.accept_join_code(text, text),
  public.submit_stock_report(uuid, uuid, uuid, public.stock_status, public.out_scope, uuid, uuid, text),
  public.active_report_count(uuid, uuid, uuid),
  public.set_report_state(uuid, public.report_state, text),
  public.correct_report_product(uuid, uuid),
  public.merge_store_products(uuid, uuid),
  public.match_candidates(uuid, text, text, text, int)
to authenticated;
revoke execute on function public.log_activity(uuid, text, text, uuid, jsonb) from authenticated;
revoke execute on function public.recompute_report(uuid) from authenticated;

-- =====================================================================
-- Storage: private photo bucket, path = {business_id}/{yyyy}/{mm}/{uuid}.jpg
-- =====================================================================
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('product-images', 'product-images', false, 5242880,
        array['image/jpeg', 'image/webp', 'image/png'])
on conflict (id) do nothing;

create policy product_images_upload on storage.objects for insert to authenticated
  with check (
    bucket_id = 'product-images'
    and public.is_member(public.try_uuid((storage.foldername(name))[1]))
  );

create policy product_images_read on storage.objects for select to authenticated
  using (
    bucket_id = 'product-images'
    and (
      public.has_role(public.try_uuid((storage.foldername(name))[1]), '{owner,manager}')
      or (owner_id = auth.uid()::text
          and public.is_member(public.try_uuid((storage.foldername(name))[1])))
    )
  );
-- No update or delete policies: photos are immutable for tenants.
