-- 1. Fix B Harisankar's balance back to something sane
--    (change 500 to whatever it should actually be)
update app_users set balance = 500 where id = '26JSOFT101';

-- 2. Add a safety rail so a balance this large can never be stored again,
--    whether it comes from the app or a manual edit in Supabase's Table Editor
alter table app_users
  add constraint balance_reasonable check (balance >= 0 and balance <= 100000);
