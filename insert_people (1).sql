-- Add one or more people directly to METABITE.
-- id       = their login ID (must be unique)
-- role     = 'Student' or 'Faculty'
-- name     = full name
-- password = their login PIN/password
-- balance  = starting wallet balance in Rs.

insert into app_users (id, role, name, password, balance) values
  ('JUKUG26BA10327', 'Student', 'Full Name Here', '1234', 300),
  ('JUKUG26BA10328', 'Student', 'Another Student', '5678', 300),
  ('FAC131',         'Faculty', 'Some Teacher',    '9999', 500)
on conflict (id) do nothing;   -- skips any row whose id already exists, instead of erroring
