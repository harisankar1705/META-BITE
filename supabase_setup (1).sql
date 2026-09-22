-- =====================================================================
-- METABITE — Supabase schema
-- Run this once in Supabase: Project → SQL Editor → New query → Run
-- =====================================================================

-- ---------- Tables ----------

create table if not exists app_users (
  id        text primary key,          -- e.g. "JUKUG26BA10326"
  role      text not null,             -- "Student" | "Faculty"
  name      text not null,
  password  text not null,             -- plain text for now (see note at bottom)
  balance   numeric not null default 0
);

create table if not exists menu_items (
  id          text primary key,        -- e.g. "br1"
  category    text not null,
  name        text not null,
  description text,
  price       numeric not null,
  stock       int not null default 0,
  tag         text,
  image_url   text,                    -- photo shown on both apps; set via the admin Menu tab
  is_daily_fruit boolean not null default false, -- true for the "fruit of the day" slot
  sort_order  int not null default 0
);

create table if not exists orders (
  id          uuid primary key default gen_random_uuid(),
  token       text not null,
  user_id     text references app_users(id) on delete set null,
  user_label  text,                   -- snapshot of "name (id)" so history survives a removed user
  total       numeric not null,
  status      text not null default 'preparing', -- preparing | ready | collected
  paid_online boolean not null default false,
  placed_at   timestamptz not null default now(),
  ready_at    timestamptz
);

create table if not exists order_items (
  id        uuid primary key default gen_random_uuid(),
  order_id  uuid not null references orders(id) on delete cascade,
  item_id   text,
  name      text not null,
  price     numeric not null,
  qty       int not null,
  note      text
);

create table if not exists topups (
  id          uuid primary key default gen_random_uuid(),
  user_id     text references app_users(id) on delete set null,
  user_label  text,                   -- snapshot of "name (id)" so history survives a removed user
  amount      numeric not null,
  admin_id    text,
  created_at  timestamptz not null default now()
);

-- ---------- Row Level Security ----------
-- This app has no Supabase Auth session — the student app and the admin app
-- both connect with the same public "publishable" key and do their own
-- ID/password checks in JavaScript. So these policies just allow the app
-- to read/write freely. See the security note at the bottom of this file.

alter table app_users   enable row level security;
alter table menu_items  enable row level security;
alter table orders      enable row level security;
alter table order_items enable row level security;
alter table topups      enable row level security;

create policy "app_users read"   on app_users   for select using (true);
create policy "app_users update" on app_users   for update using (true) with check (true);
create policy "app_users insert" on app_users   for insert with check (true);
create policy "app_users delete" on app_users   for delete using (true);

create policy "menu_items read"  on menu_items  for select using (true);
create policy "menu_items write" on menu_items  for all    using (true) with check (true);

create policy "orders read"      on orders      for select using (true);
create policy "orders write"     on orders      for all    using (true) with check (true);

create policy "order_items read" on order_items for select using (true);
create policy "order_items write" on order_items for all   using (true) with check (true);

create policy "topups read"      on topups      for select using (true);
create policy "topups write"     on topups      for all    using (true) with check (true);

-- ---------- Food photo storage ----------
-- A public bucket the admin page uploads photos to, and both apps read
-- from via plain public URLs (no signing needed since it's public).

insert into storage.buckets (id, name, public)
values ('food-images', 'food-images', true)
on conflict (id) do nothing;

create policy "food images public read"   on storage.objects for select using (bucket_id = 'food-images');
create policy "food images public insert" on storage.objects for insert with check (bucket_id = 'food-images');
create policy "food images public update" on storage.objects for update using (bucket_id = 'food-images') with check (bucket_id = 'food-images');
create policy "food images public delete" on storage.objects for delete using (bucket_id = 'food-images');

-- ---------- Realtime ----------
alter publication supabase_realtime add table menu_items;
alter publication supabase_realtime add table orders;
alter publication supabase_realtime add table app_users;

-- ---------- Atomic "place order" function ----------
-- Locks the user row and the affected menu rows, checks stock and balance,
-- then writes the order + order_items, decrements stock, and (if paying
-- from wallet) deducts the balance — all in one transaction, so two people
-- ordering the last item at the same moment can't both succeed.

create or replace function place_order(
  p_user_id text,
  p_items jsonb,        -- [{ "item_id": "br1", "qty": 2, "note": "less spicy" }, ...]
  p_paid_online boolean
) returns jsonb
language plpgsql
security definer
as $$
declare
  v_balance   numeric;
  v_total     numeric := 0;
  v_token     text;
  v_now       timestamptz := now();
  v_ready     timestamptz;
  v_order_id  uuid;
  v_name      text;
  rec         record;
  v_stock     int;
begin
  select balance, name into v_balance, v_name from app_users where id = p_user_id for update;
  if not found then
    raise exception 'User not found';
  end if;

  -- lock every affected menu row and check stock
  for rec in select * from jsonb_to_recordset(p_items) as x(item_id text, qty int, note text)
  loop
    select stock into v_stock from menu_items where id = rec.item_id for update;
    if v_stock is null then
      raise exception 'Item % not found', rec.item_id;
    end if;
    if v_stock < rec.qty then
      raise exception 'Not enough stock for %', rec.item_id;
    end if;
  end loop;

  select coalesce(sum(x.qty * mi.price), 0) into v_total
  from jsonb_to_recordset(p_items) as x(item_id text, qty int, note text)
  join menu_items mi on mi.id = x.item_id;

  if not p_paid_online and v_total > v_balance then
    raise exception 'Insufficient wallet balance';
  end if;

  v_token := chr(65 + floor(random() * 26)::int) || '-' || floor(10 + random() * 89)::int;
  v_ready := v_now + interval '10 minutes';

  insert into orders (token, user_id, user_label, total, status, paid_online, placed_at, ready_at)
  values (v_token, p_user_id, v_name || ' (' || p_user_id || ')', v_total, 'preparing', p_paid_online, v_now, v_ready)
  returning id into v_order_id;

  for rec in select * from jsonb_to_recordset(p_items) as x(item_id text, qty int, note text)
  loop
    update menu_items set stock = stock - rec.qty where id = rec.item_id;

    insert into order_items (order_id, item_id, name, price, qty, note)
    select v_order_id, mi.id, mi.name, mi.price, rec.qty, rec.note
    from menu_items mi where mi.id = rec.item_id;
  end loop;

  if not p_paid_online then
    update app_users set balance = balance - v_total where id = p_user_id;
    select balance into v_balance from app_users where id = p_user_id;
  end if;

  return jsonb_build_object(
    'order_id', v_order_id,
    'token', v_token,
    'total', v_total,
    'placed_at', v_now,
    'ready_at', v_ready,
    'balance', v_balance
  );
end;
$$;

grant execute on function place_order(text, jsonb, boolean) to anon, authenticated;

-- ---------- Seed data ----------

insert into app_users (id, role, name, password, balance) values
  ('JUKUG26BA10326',  'Student', 'Muhammed Nifal T.A', '0978', 350),
  ('JUKUG26BBA11630', 'Student', 'Abaan Muhammed',      '5551', 220),
  ('26JSOFT101',      'Student', 'B Harisankar',        '2008', 500),
  ('FAC101',          'Faculty', 'Arya Sajeevan',       '4444', 800),
  ('FAC121',          'Faculty', 'Angel Paul',          '5555', 150)
on conflict (id) do nothing;

insert into menu_items (id, category, name, description, price, tag, stock, is_daily_fruit, sort_order) values
  ('br1','Breakfast','Porotta','Layered Kerala flatbread with curry',15,'Kerala special',20,false,1),
  ('br2','Breakfast','Chapathi','Soft wheat flatbread with curry',12,null,18,false,2),
  ('br3','Breakfast','Dosa','Crisp dosa with chutney and sambar',30,'Popular',16,false,3),

  ('lu1','Lunch','Meals','Rice, curry, thoran, pickle and sides',70,'Chef''s pick',24,false,1),
  ('lu2','Lunch','Chicken Biriyani','Kerala-style biriyani with raita',110,'Popular',14,false,2),
  ('lu3','Lunch','Veg Biriyani','Fragrant rice, vegetables and raita',85,null,10,false,3),

  ('sn1','Snacks & Evening Bites','Meat Roll','Spiced meat filling in a crisp roll',30,null,15,false,1),
  ('sn2','Snacks & Evening Bites','Samosa','Crisp pastry with spiced filling',15,null,22,false,2),
  ('sn3','Snacks & Evening Bites','Vada','Crisp lentil fritter',12,null,20,false,3),
  ('sn4','Snacks & Evening Bites','Parippu Vada','Kerala-style dal fritter with onion',15,null,18,false,4),

  ('be1','Beverages','Chai','Hot milk tea with Kerala spices',15,null,30,false,1),
  ('be2','Beverages','Filter Coffee','Strong South Indian filter coffee',20,null,24,false,2),
  ('be3','Beverages','Fresh Lime','Fresh lime drink, sweet or salted',25,null,20,false,3),
  ('be4','Beverages','Avil Milk','Kerala-style aval, banana and milk',45,null,12,false,4),
  ('be5','Beverages','Fruit Juice','Fresh fruit juice of the day',35,'Today''s fruit',15,true,5)
on conflict (id) do nothing;

-- =====================================================================
-- SECURITY NOTE
-- This app checks ID + password against the app_users table entirely in
-- client-side JavaScript, using the public "publishable" key. That key is
-- visible to anyone who views your page source, which means with the
-- policies above, anyone could also query app_users directly (e.g. via the
-- browser console) and read every password and balance. That's fine for a
-- prototype/demo, but before this is used with real students' data, move
-- login to Supabase Auth (or at least a server-side check) and tighten the
-- RLS policies so a row can only be read/updated by its owner. Ask me and
-- I can do that migration next.
-- =====================================================================
