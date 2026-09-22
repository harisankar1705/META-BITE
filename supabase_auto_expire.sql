-- =====================================================================
-- METABITE — auto-expire uncollected orders and refund the wallet
-- Run this once in Supabase SQL Editor.
--
-- Rule: an order becomes "expired" if it's still preparing/ready 15
-- minutes after its ready_at time (i.e. 10 min prep + 15 min grace =
-- 25 min after it was placed) and hasn't been collected. If it was
-- paid from the wallet, the amount is credited straight back.
-- Orders paid via the (simulated) online/UPI flow are just marked
-- expired — there's no real payment to reverse in this demo.
-- =====================================================================

create or replace function expire_order(p_order_id uuid)
returns jsonb
language plpgsql
security definer
as $$
declare
  v_status      text;
  v_user_id     text;
  v_total       numeric;
  v_paid_online boolean;
  v_ready_at    timestamptz;
  v_balance     numeric;
  v_refunded    boolean := false;
begin
  select status, user_id, total, paid_online, ready_at
    into v_status, v_user_id, v_total, v_paid_online, v_ready_at
    from orders where id = p_order_id for update;

  if not found then
    return jsonb_build_object('status', null);
  end if;

  if v_status in ('preparing', 'ready') and now() >= v_ready_at + interval '15 minutes' then
    if not v_paid_online and v_user_id is not null then
      update app_users set balance = balance + v_total where id = v_user_id;
      v_refunded := true;
    end if;
    update orders set status = 'expired' where id = p_order_id;
    v_status := 'expired';
  end if;

  if v_user_id is not null then
    select balance into v_balance from app_users where id = v_user_id;
  end if;

  return jsonb_build_object('status', v_status, 'refunded', v_refunded, 'balance', v_balance);
end;
$$;

grant execute on function expire_order(uuid) to anon, authenticated;
