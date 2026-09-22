-- =====================================================================
-- METABITE — allow removing a person even if they have past orders/topups
-- Run this once in Supabase SQL Editor.
-- =====================================================================

-- Orders: keep a text snapshot of who placed it, and let user_id go null
-- (instead of blocking deletion) if that person is later removed.
alter table orders alter column user_id drop not null;
alter table orders add column if not exists user_label text;
update orders o
  set user_label = coalesce(o.user_label, u.name || ' (' || o.user_id || ')')
  from app_users u
  where u.id = o.user_id and o.user_label is null;
alter table orders drop constraint if exists orders_user_id_fkey;
alter table orders add constraint orders_user_id_fkey
  foreign key (user_id) references app_users(id) on delete set null;

-- Topups: same treatment
alter table topups alter column user_id drop not null;
alter table topups add column if not exists user_label text;
update topups t
  set user_label = coalesce(t.user_label, u.name || ' (' || t.user_id || ')')
  from app_users u
  where u.id = t.user_id and t.user_label is null;
alter table topups drop constraint if exists topups_user_id_fkey;
alter table topups add constraint topups_user_id_fkey
  foreign key (user_id) references app_users(id) on delete set null;

-- Update place_order so every new order is labeled at the moment it's placed
create or replace function place_order(
  p_user_id text,
  p_items jsonb,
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
    'order_id', v_order_id, 'token', v_token, 'total', v_total,
    'placed_at', v_now, 'ready_at', v_ready, 'balance', v_balance
  );
end;
$$;

grant execute on function place_order(text, jsonb, boolean) to anon, authenticated;
