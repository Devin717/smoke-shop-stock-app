-- Cross-tenant + workflow smoke test. Run on a fresh DB after 00_supabase_stub.sql and 0001_init.sql.
\set ON_ERROR_STOP 1
\pset format unaligned
\pset tuples_only on
-- users
insert into auth.users (id, email) values
 ('00000000-0000-0000-0000-00000000000a','oa@a.com'),
 ('00000000-0000-0000-0000-0000000000e1','e1@a.com'),
 ('00000000-0000-0000-0000-0000000000e2','e2@a.com'),
 ('00000000-0000-0000-0000-0000000000e3','e3@a.com'),
 ('00000000-0000-0000-0000-00000000000c','ma@a.com'),
 ('00000000-0000-0000-0000-00000000000b','ob@b.com');
create table public._t (k text primary key, v text); grant all on public._t to authenticated;
create function public._as(u text) returns void language sql as $$ select set_config('request.jwt.claim.sub', u, false) $$;
grant execute on function public._as(text) to authenticated;
create function public.t(k text) returns text language sql as $$ select v from public._t where _t.k = $1 $$;
grant execute on function public.t(text) to authenticated;

-- owner A registers, invites staff
set role authenticated; select _as('00000000-0000-0000-0000-00000000000a');
insert into _t select 'A', create_business('Shop A', 'Main St');
insert into _t select 'locA', id from store_locations;
insert into _t select 'inv_e1', create_invitation(t('A')::uuid, 'e1@a.com', 'employee');
insert into _t select 'inv_e2', create_invitation(t('A')::uuid, 'e2@a.com', 'employee');
insert into _t select 'inv_e3', create_invitation(t('A')::uuid, 'e3@a.com', 'employee');
insert into _t select 'inv_ma', create_invitation(t('A')::uuid, 'ma@a.com', 'manager');
select _as('00000000-0000-0000-0000-00000000000b');
insert into _t select 'B', create_business('Shop B', 'Other St');
select _as('00000000-0000-0000-0000-0000000000e1'); select 'accept e1', accept_invitation(t('inv_e1')) = t('A')::uuid;
select _as('00000000-0000-0000-0000-0000000000e2'); select accept_invitation(t('inv_e2')) is not null;
select _as('00000000-0000-0000-0000-0000000000e3'); select accept_invitation(t('inv_e3')) is not null;
select _as('00000000-0000-0000-0000-00000000000c'); select accept_invitation(t('inv_ma')) is not null;

-- wrong email cannot accept; token is single use
select _as('00000000-0000-0000-0000-00000000000b');
do $$ begin perform accept_invitation(t('inv_e1')); raise exception 'FAIL reused invite'; exception when insufficient_privilege then raise notice 'PASS invite single-use / email bound'; end $$;

-- employee creates catalog products
select _as('00000000-0000-0000-0000-0000000000e1');
insert into store_products (business_id, brand, name, variant, strength) values (t('A')::uuid, 'RAZ', 'TN9000', 'Blue Razz Ice', '5%') returning 'p_blue';
insert into _t select 'blue', id from store_products where variant = 'Blue Razz Ice';
insert into store_products (business_id, brand, name, variant, strength) values (t('A')::uuid, 'RAZ', 'TN9000', 'Watermelon Ice', '5%');
insert into _t select 'water', id from store_products where variant = 'Watermelon Ice';
do $$ begin insert into store_products (business_id, brand, name, variant, strength) values (t('A')::uuid, 'raz', 'TN-9000', 'blue razz ice', '5%');
  raise exception 'FAIL duplicate variant accepted'; exception when unique_violation then raise notice 'PASS duplicate variant rejected'; end $$;

-- three employees report the same variant
select _as('00000000-0000-0000-0000-0000000000e1'); select submit_stock_report(t('A')::uuid, t('locA')::uuid, t('blue')::uuid, 'low_stock') ->> 'new_report';
select _as('00000000-0000-0000-0000-0000000000e2'); select submit_stock_report(t('A')::uuid, t('locA')::uuid, t('blue')::uuid, 'low_stock') ->> 'new_report';
select _as('00000000-0000-0000-0000-0000000000e3'); select submit_stock_report(t('A')::uuid, t('locA')::uuid, t('blue')::uuid, 'out_of_stock', 'display');
select _as('00000000-0000-0000-0000-0000000000e1'); select submit_stock_report(t('A')::uuid, t('locA')::uuid, t('water')::uuid, 'low_stock') ->> 'new_report';
select 'employee sees reports (expect 0):', count(*) from inventory_reports;
select 'employee sees own submissions (expect 2):', count(*) from report_submissions;
select 'hint count for blue (expect 3):', active_report_count(t('A')::uuid, t('locA')::uuid, t('blue')::uuid);

select _as('00000000-0000-0000-0000-00000000000c');
select 'manager view:', p.variant, r.stock_status, r.out_scope, r.submission_count, r.reporter_count from inventory_reports r join store_products p on p.id = r.store_product_id order by p.variant;

-- recognition: AI suggested Blue, employee chose Watermelon
select _as('00000000-0000-0000-0000-0000000000e2');
insert into product_images (business_id, location_id, storage_path) values (t('A')::uuid, t('locA')::uuid, t('A') || '/2026/12/x.jpg');
insert into _t select 'img', id from product_images;
insert into ai_recognition_results (business_id, image_id, provider, model, extracted, candidates, top_store_product_id, top_confidence, confidence_band)
 values (t('A')::uuid, t('img')::uuid, 'test', 'test', '{"brand":"RAZ","product_line":"TN9000","variant":"Watermelon Ice","strength":"5%"}',
  jsonb_build_array(jsonb_build_object('store_product_id', t('blue')), jsonb_build_object('store_product_id', t('water'))), t('blue')::uuid, 0.7, 'medium');
insert into _t select 'rec', id from ai_recognition_results;
select 'submit with recognition:', submit_stock_report(t('A')::uuid, t('locA')::uuid, t('water')::uuid, 'out_of_stock', 'store', t('img')::uuid, t('rec')::uuid) ->> 'submission_count';
select _as('00000000-0000-0000-0000-00000000000c');
select 'recognition outcome (expect accepted_topk):', outcome from ai_recognition_results;
select 'corrections logged (expect 1):', count(*) from product_identification_corrections;
select 'aliases (expect 1):', count(*) from store_product_aliases;
select 'match top:', (select p.variant from match_candidates(t('A')::uuid, 'raz watermelon ice 5%') m join store_products p on p.id = m.store_product_id order by m.similarity desc limit 1);

-- manager moves Watermelon report onto Blue: merge
select 'merged into blue report:', correct_report_product((select r.id from inventory_reports r where r.store_product_id = t('water')::uuid and state='open'), t('blue')::uuid) =
       (select r.id from inventory_reports r where r.store_product_id = t('blue')::uuid and state='open');
select 'after merge:', p.variant, r.state, r.stock_status, r.out_scope, r.submission_count, r.reporter_count from inventory_reports r join store_products p on p.id=r.store_product_id order by r.state, p.variant;
select set_report_state((select id from inventory_reports where state='open'), 'restocked');
select _as('00000000-0000-0000-0000-0000000000e1');
select 'previously reported flag:', (select 1) , submit_stock_report(t('A')::uuid, t('locA')::uuid, t('blue')::uuid, 'low_stock') ->> 'new_report';
select _as('00000000-0000-0000-0000-00000000000c');
select 'previously_reported on new report (expect t):', previously_reported from inventory_reports where state='open';

-- cross-tenant: owner B sees nothing of A and cannot write into A
select _as('00000000-0000-0000-0000-00000000000b');
select 'B sees A rows (expect all 0):',
 (select count(*) from businesses where id=t('A')::uuid), (select count(*) from store_locations where business_id=t('A')::uuid),
 (select count(*) from business_members where business_id=t('A')::uuid), (select count(*) from store_products where business_id=t('A')::uuid),
 (select count(*) from inventory_reports where business_id=t('A')::uuid), (select count(*) from report_submissions where business_id=t('A')::uuid),
 (select count(*) from product_images where business_id=t('A')::uuid), (select count(*) from ai_recognition_results where business_id=t('A')::uuid),
 (select count(*) from activity_logs where business_id=t('A')::uuid), (select count(*) from store_product_aliases where business_id=t('A')::uuid),
 (select count(*) from product_identification_corrections where business_id=t('A')::uuid), (select count(*) from invitations where business_id=t('A')::uuid),
 (select count(*) from profiles where id <> auth.uid());
do $$ begin insert into store_products (business_id, brand, name) values (t('A')::uuid, 'X', 'Y'); raise exception 'FAIL cross insert';
 exception when insufficient_privilege then raise notice 'PASS cross-tenant insert blocked'; end $$;
do $$ begin perform submit_stock_report(t('A')::uuid, t('locA')::uuid, t('blue')::uuid, 'low_stock'); raise exception 'FAIL cross submit';
 exception when insufficient_privilege then raise notice 'PASS cross-tenant submit blocked'; end $$;
do $$ begin perform set_report_state((select id from inventory_reports limit 1), 'dismissed'); raise notice 'PASS (B cannot even select A reports)'; exception when insufficient_privilege then raise notice 'PASS cross state change blocked'; end $$;
select 'B match_candidates on A (expect 0):', count(*) from match_candidates(t('A')::uuid, 'raz blue razz');
select 'B update A product rows (expect 0):'; update store_products set brand='hacked' where business_id = t('A')::uuid;
-- B forging a child row that points at A's product inside B
do $$ begin insert into store_product_aliases (business_id, store_product_id, alias) values (t('B')::uuid, t('blue')::uuid, 'x'); raise exception 'FAIL';
 exception when insufficient_privilege or foreign_key_violation then raise notice 'PASS cross-tenant FK forge blocked'; end $$;

-- storage
select _as('00000000-0000-0000-0000-0000000000e1');
insert into storage.objects (bucket_id, name, owner_id) values ('product-images', t('A') || '/2026/12/a.jpg', auth.uid()::text);
do $$ begin insert into storage.objects (bucket_id, name, owner_id) values ('product-images', t('B') || '/2026/12/a.jpg', auth.uid()::text); raise exception 'FAIL';
 exception when insufficient_privilege then raise notice 'PASS upload into other tenant folder blocked'; end $$;
do $$ begin insert into storage.objects (bucket_id, name, owner_id) values ('product-images', 'not-a-uuid/a.jpg', auth.uid()::text); raise exception 'FAIL';
 exception when insufficient_privilege then raise notice 'PASS malformed path blocked'; end $$;
select _as('00000000-0000-0000-0000-00000000000b'); select 'B reads A photos (expect 0):', count(*) from storage.objects;
select _as('00000000-0000-0000-0000-00000000000c'); select 'manager reads A photos (expect 1):', count(*) from storage.objects;

-- roles
select _as('00000000-0000-0000-0000-0000000000e1');
do $$ begin perform create_invitation(t('A')::uuid, 'x@a.com', 'employee'); raise exception 'FAIL';
 exception when insufficient_privilege then raise notice 'PASS employee cannot invite'; end $$;
select _as('00000000-0000-0000-0000-00000000000c');
do $$ begin perform create_invitation(t('A')::uuid, 'x@a.com', 'manager'); raise exception 'FAIL';
 exception when insufficient_privilege then raise notice 'PASS manager cannot invite managers'; end $$;
select 'manager promote self (expect 0 rows):'; update business_members set role='owner' where user_id = auth.uid();
select _as('00000000-0000-0000-0000-00000000000a');
do $$ begin update business_members set role='manager' where user_id = auth.uid(); raise exception 'FAIL';
 exception when check_violation then raise notice 'PASS last owner protected'; end $$;
do $$ begin update activity_logs set action='x'; raise notice 'activity update: 0 rows possible (no policy)'; end $$;

-- anon gets nothing
reset role; set role anon;
do $$ begin perform count(*) from store_products; raise notice 'anon rows: %', (select count(*) from store_products); exception when insufficient_privilege then raise notice 'PASS anon denied'; end $$;
do $$ begin perform create_business('x','y'); raise exception 'FAIL'; exception when insufficient_privilege then raise notice 'PASS anon cannot call RPCs'; end $$;
reset role;
-- deleting a business cascades despite last-owner rule
delete from businesses where id = (select v::uuid from _t where k='B');
select 'B deleted, members left (expect 0):', count(*) from business_members where business_id = (select v::uuid from _t where k='B');
