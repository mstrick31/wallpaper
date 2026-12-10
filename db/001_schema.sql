-- Wallpaper picker — schema "wallpaper" in the Supabase project "Wallpaper Evaluation Tool".
-- Tables are not exposed to the API. The page reaches them only through the
-- public.wp_* functions below, each of which checks the shared access code.

create schema if not exists wallpaper;

create table wallpaper.settings (
  key   text primary key,
  value text not null
);

create table wallpaper.rooms (
  id         text primary key,                 -- 'downstairs', 'kids'
  name       text not null,
  wall_sqft  numeric(8,1) not null,            -- already includes waste allowance
  sort       smallint not null default 0
);

create table wallpaper.products (
  id                  uuid primary key default gen_random_uuid(),
  name                text not null,
  merchant            text not null,
  url                 text not null,
  colorway            text,
  sold_by             text not null default 'roll'
                      check (sold_by in ('roll','double_roll','yard','panel','sample','other')),
  roll_width_in       numeric(6,2),
  roll_length_ft      numeric(6,2),
  coverage_sqft       numeric(8,2),            -- per unit sold; filled from width x length if blank
  price_per_unit      numeric(10,2),
  min_units           integer not null default 1,
  shipping_est        numeric(10,2),
  pattern_repeat_in   numeric(6,2),
  match_type          text check (match_type in ('straight','half_drop','random','none')),
  material            text,                    -- vinyl, non-woven, grasscloth, paper, fabric...
  cleanability        text check (cleanability in ('scrubbable','washable','spot_clean','not_washable')),
  install_type        text check (install_type in ('peel_and_stick','prepasted','paste_the_wall','unpasted')),
  other_versions      text,                    -- e.g. "also sold as traditional at $X"
  sample_available    boolean,
  sample_price        numeric(10,2),
  sample_status       text not null default 'none'
                      check (sample_status in ('none','ordered','received','on_wall')),
  lead_time           text,
  notes               text,
  created_at          timestamptz not null default now()
);

create table wallpaper.images (
  id            uuid primary key default gen_random_uuid(),
  product_id    uuid not null references wallpaper.products(id) on delete cascade,
  kind          text not null check (kind in ('pattern','room','wall_photo')),
  storage_path  text,                          -- path inside the "wallpaper" bucket; null until copied
  source_url    text,                          -- where it was copied from (merchant)
  room_id       text references wallpaper.rooms(id),  -- for wall photos
  uploaded_by   text,
  sort          smallint not null default 0,
  created_at    timestamptz not null default now()
);

create table wallpaper.candidates (
  id          uuid primary key default gen_random_uuid(),
  product_id  uuid not null references wallpaper.products(id) on delete cascade,
  room_id     text not null references wallpaper.rooms(id),
  stage       text not null default 'considering'
              check (stage in ('considering','sample','finalist','chosen','rejected')),
  units_override integer,                      -- if the merchant's calculator says otherwise
  notes       text,
  created_at  timestamptz not null default now(),
  unique (product_id, room_id)
);

create table wallpaper.votes (
  candidate_id  uuid not null references wallpaper.candidates(id) on delete cascade,
  voter         text not null check (voter in ('rachel','michael','samantha','nathan')),
  reaction      text check (reaction in ('veto','neutral','like','love')),
  comment       text,
  updated_at    timestamptz not null default now(),
  primary key (candidate_id, voter)
);

alter table wallpaper.settings   enable row level security;
alter table wallpaper.rooms      enable row level security;
alter table wallpaper.products   enable row level security;
alter table wallpaper.images     enable row level security;
alter table wallpaper.candidates enable row level security;
alter table wallpaper.votes      enable row level security;
revoke all on schema wallpaper from anon, authenticated;

-- Cost math lives here so the page and chats agree.
create view wallpaper.v_candidates as
select c.id as candidate_id, c.room_id, r.name as room_name, r.wall_sqft, c.stage, c.notes as candidate_notes,
       p.*,
       coalesce(p.coverage_sqft, round(p.roll_width_in / 12.0 * p.roll_length_ft, 2)) as unit_sqft,
       coalesce(c.units_override,
         greatest(p.min_units,
           ceil(r.wall_sqft / nullif(coalesce(p.coverage_sqft, p.roll_width_in / 12.0 * p.roll_length_ft), 0))::int)) as units_needed
from wallpaper.candidates c
join wallpaper.products p on p.id = c.product_id
join wallpaper.rooms r on r.id = c.room_id;

-- ---------- access code ----------
create or replace function wallpaper.code_ok(p_code text) returns boolean
language plpgsql security definer set search_path = '' as $$
declare ok boolean;
begin
  select extensions.crypt(lower(trim(coalesce(p_code,''))), s.value) = s.value into ok
  from wallpaper.settings s where s.key = 'access_code_hash';
  if not coalesce(ok, false) then
    perform pg_sleep(1);   -- slows guessing
    return false;
  end if;
  return true;
end $$;

create or replace function public.wp_check(p_code text) returns boolean
language sql security definer set search_path = '' as $$ select wallpaper.code_ok(p_code) $$;

create or replace function wallpaper.require(p_code text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not wallpaper.code_ok(p_code) then raise exception 'bad code' using errcode = '28000'; end if;
end $$;

-- ---------- writes ----------
create or replace function public.wp_vote(p_code text, p_candidate uuid, p_voter text, p_reaction text, p_comment text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform wallpaper.require(p_code);
  insert into wallpaper.votes (candidate_id, voter, reaction, comment)
  values (p_candidate, p_voter, nullif(p_reaction,''), nullif(trim(p_comment),''))
  on conflict (candidate_id, voter) do update
    set reaction = excluded.reaction, comment = excluded.comment, updated_at = now();
end $$;

create or replace function public.wp_set_stage(p_code text, p_candidate uuid, p_stage text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform wallpaper.require(p_code);
  update wallpaper.candidates set stage = p_stage where id = p_candidate;
end $$;

create or replace function public.wp_set_sample(p_code text, p_product uuid, p_status text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform wallpaper.require(p_code);
  update wallpaper.products set sample_status = p_status where id = p_product;
end $$;

-- Add or remove a product as a candidate for a room (removing deletes that room's votes).
create or replace function public.wp_set_room(p_code text, p_product uuid, p_room text, p_on boolean)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform wallpaper.require(p_code);
  if p_on then
    insert into wallpaper.candidates (product_id, room_id) values (p_product, p_room)
    on conflict (product_id, room_id) do nothing;
  else
    delete from wallpaper.candidates where product_id = p_product and room_id = p_room;
  end if;
end $$;

-- Called by the edge function after it stores a file.
create or replace function wallpaper.add_image(p_product uuid, p_kind text, p_path text, p_source text, p_room text, p_by text)
returns uuid language sql security definer set search_path = '' as $$
  insert into wallpaper.images (product_id, kind, storage_path, source_url, room_id, uploaded_by, sort)
  values (p_product, p_kind, p_path, p_source, p_room, p_by,
          (select coalesce(max(sort)+1,0) from wallpaper.images where product_id = p_product and kind = p_kind))
  returning id $$;

revoke all on function wallpaper.code_ok(text), wallpaper.require(text),
  wallpaper.add_image(uuid,text,text,text,text,text) from public, anon, authenticated;
revoke all on function public.wp_check(text),
  public.wp_vote(text,uuid,text,text,text), public.wp_set_stage(text,uuid,text),
  public.wp_set_sample(text,uuid,text), public.wp_set_room(text,uuid,text,boolean) from public;
grant execute on function public.wp_check(text),
  public.wp_vote(text,uuid,text,text,text), public.wp_set_stage(text,uuid,text),
  public.wp_set_sample(text,uuid,text), public.wp_set_room(text,uuid,text,boolean) to anon, authenticated;

-- ---------- seed ----------
insert into wallpaper.rooms (id, name, wall_sqft, sort) values
  ('downstairs', 'Downstairs bath', 80, 1),
  ('kids', 'Kids'' bath', 45, 2);

insert into wallpaper.settings (key, value) values
  ('image_base_url', 'https://aoxdaeroyqsgkomdvzzx.supabase.co/storage/v1/object/public/wallpaper/');
-- access_code_hash is set separately (not committed).

-- Public-read image bucket; only the edge function (service role) writes to it.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('wallpaper', 'wallpaper', true, 15728640, array['image/jpeg','image/png','image/webp','image/gif'])
on conflict (id) do nothing;

-- ================= images & reads =================
-- Image handling. Merchant images are recorded with source_url and no storage_path;
-- the edge function "wallpaper-files" copies them into the bucket the first time the page loads.


-- Rows for the page: url is null until the copy exists.
create or replace function public.wp_load(p_code text) returns json
language plpgsql security definer set search_path = '' as $$
declare base text;
begin
  perform wallpaper.require(p_code);
  select value into base from wallpaper.settings where key = 'image_base_url';
  return json_build_object(
    'rooms', (select coalesce(json_agg(r order by r.sort), '[]') from wallpaper.rooms r),
    'candidates', (select coalesce(json_agg(json_build_object(
        'candidate_id', v.candidate_id, 'room_id', v.room_id, 'stage', v.stage, 'candidate_notes', v.candidate_notes,
        'product_id', v.id, 'name', v.name, 'merchant', v.merchant, 'url', v.url, 'colorway', v.colorway,
        'sold_by', v.sold_by, 'roll_width_in', v.roll_width_in, 'roll_length_ft', v.roll_length_ft,
        'unit_sqft', v.unit_sqft, 'price_per_unit', v.price_per_unit, 'units_needed', v.units_needed,
        'shipping_est', v.shipping_est,
        'total_cost', round(v.units_needed * v.price_per_unit + coalesce(v.shipping_est,0), 2),
        'wall_sqft', v.wall_sqft, 'pattern_repeat_in', v.pattern_repeat_in, 'match_type', v.match_type,
        'material', v.material, 'cleanability', v.cleanability, 'install_type', v.install_type,
        'other_versions', v.other_versions, 'sample_available', v.sample_available,
        'sample_price', v.sample_price, 'sample_status', v.sample_status, 'lead_time', v.lead_time,
        'notes', v.notes, 'created_at', v.created_at
      ) order by v.created_at), '[]') from wallpaper.v_candidates v),
    'images', (select coalesce(json_agg(json_build_object(
        'id', i.id, 'product_id', i.product_id, 'kind', i.kind, 'room_id', i.room_id,
        'url', case when i.storage_path is null then null else base || i.storage_path end,
        'uploaded_by', i.uploaded_by, 'created_at', i.created_at
      ) order by i.kind, i.sort, i.created_at), '[]') from wallpaper.images i),
    'pending_images', (select count(*) from wallpaper.images where storage_path is null),
    'votes', (select coalesce(json_agg(vt), '[]') from wallpaper.votes vt)
  );
end $$;

-- Service-role only (edge function).
create or replace function public.wp_admin_pending_images()
returns table (id uuid, product_id uuid, source_url text)
language sql security definer set search_path = '' as $$
  select id, product_id, source_url from wallpaper.images
  where storage_path is null and source_url is not null order by created_at limit 20 $$;

create or replace function public.wp_admin_set_image_path(p_image uuid, p_path text)
returns void language sql security definer set search_path = '' as $$
  update wallpaper.images set storage_path = p_path where id = p_image $$;

create or replace function public.wp_admin_add_image(p_product uuid, p_kind text, p_path text, p_source text, p_room text, p_by text)
returns uuid language sql security definer set search_path = '' as $$
  select wallpaper.add_image(p_product, p_kind, p_path, p_source, p_room, p_by) $$;

revoke all on function public.wp_admin_pending_images(), public.wp_admin_set_image_path(uuid,text),
  public.wp_admin_add_image(uuid,text,text,text,text,text) from public, anon, authenticated;
grant execute on function public.wp_admin_pending_images(), public.wp_admin_set_image_path(uuid,text),
  public.wp_admin_add_image(uuid,text,text,text,text,text) to service_role;

-- Code-gated: remove one of your own wall photos. Returns the storage path to delete.
create or replace function public.wp_delete_image(p_code text, p_image uuid)
returns text language plpgsql security definer set search_path = '' as $$
declare path text;
begin
  perform wallpaper.require(p_code);
  delete from wallpaper.images where id = p_image and kind = 'wall_photo' returning storage_path into path;
  return path;
end $$;
revoke all on function public.wp_delete_image(text,uuid) from public, anon, authenticated;
grant execute on function public.wp_delete_image(text,uuid) to service_role;

revoke all on function public.wp_load(text) from public;
grant execute on function public.wp_load(text) to anon, authenticated;

-- 002: neutral 'product' kind for store photos whose subject isn't labeled.
alter table wallpaper.images drop constraint images_kind_check;
alter table wallpaper.images add constraint images_kind_check check (kind in ('pattern','room','product','wall_photo'));

-- 003: second listed repeat value (view and wp_load recreated to include it; see Supabase migration wallpaper_003_repeat_alt).
alter table wallpaper.products add column pattern_repeat_alt_in numeric(6,2);

-- 004: links suggested from the page's + button; wp_request / wp_cancel_request; wp_load returns 'requests'. See Supabase migration wallpaper_004_requests.
-- 005: products.needs_review / products.source; wp_admin_get_request, wp_admin_autoadd (service role). See migration wallpaper_005_autoadd.
