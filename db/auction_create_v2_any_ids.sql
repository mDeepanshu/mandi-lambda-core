-- auction_create_v2: look up already-saved lots by id instead of joining the
-- whole of auction_transaction.
--
-- The "auctionTransactionId already saved with different values" check joined
-- auction_v2_items(payload) to auction_transaction. The planner cannot see
-- inside the jsonb, guesses thousands of lots, and picks a merge join that walks
-- the entire pkey: 460k rows / 37.8k buffers / ~8.8 s per POST /auction on his
-- (2026-11-24), growing with the table. Filtering on `= any(v_txn_ids)` makes it
-- an index probe for just the ids in the request (~2 ms). Same rows, same
-- errors, same result; edit_auction_by_recreate2 calls this, so edits speed up.
--
-- Stage-agnostic (no money formula). Same definition as db/auction_write_v2.sql.
--   psql -v ON_ERROR_STOP=1 -1 -f db/auction_create_v2_any_ids.sql
-- Rollback: re-run the previous definition (git show HEAD:db/auction_write_v2.sql).

create or replace function public.auction_create_v2(p_payload jsonb, p_device_id integer)
returns jsonb
language plpgsql
as $fn$
declare
  v_payload jsonb;
  v_bad     text;
  v_items   jsonb;  -- lots to insert now (not saved, not deleted)
  v_ins     jsonb;  -- lots actually inserted by this call
  v_txn_ids uuid[]; -- every lot id in the request
begin
  if p_payload is null or jsonb_typeof(p_payload) <> 'array' or jsonb_array_length(p_payload) = 0 then
    raise exception 'AUCTION_VALIDATION: payload must be a non-empty array of auctions';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_payload) as a(obj)
    where case when jsonb_typeof(a.obj->'buyItems') = 'array'
               then jsonb_array_length(a.obj->'buyItems') = 0
               else true end
  ) then
    raise exception 'AUCTION_VALIDATION: every auction needs a non-empty buyItems array';
  end if;

  -- Fix every id up front. Callers that send their own (the auction app) keep
  -- them; older callers get fresh ones, exactly as before.
  select jsonb_agg(
           a.obj || jsonb_build_object(
             'auctionId', coalesce(nullif(a.obj->>'auctionId', ''), gen_random_uuid()::text),
             'buyItems', (
               select jsonb_agg(
                        b.bi || jsonb_build_object(
                          'auctionTransactionId',
                          coalesce(nullif(b.bi->>'auctionTransactionId', ''), gen_random_uuid()::text))
                        order by b.o)
               from jsonb_array_elements(a.obj->'buyItems') with ordinality as b(bi, o)))
           order by a.o)
    into v_payload
    from jsonb_array_elements(p_payload) with ordinality as a(obj, o);

  -- The lot ids as a plain array. Lookups into auction_transaction filter on
  -- `= any(v_txn_ids)` so the planner probes the pkey for just these rows;
  -- a bare join to auction_v2_items() got a merge join that walked the whole
  -- pkey (460k rows, ~9s on his).
  select array_agg(i.auction_transaction_id) into v_txn_ids
    from auction_v2_items(v_payload) i;

  -- ids must be unique within the request
  select string_agg(d.id::text, ', ') into v_bad
    from (select auction_transaction_id as id from auction_v2_items(v_payload)
          group by 1 having count(*) > 1) d;
  if v_bad is not null then
    raise exception 'AUCTION_VALIDATION: auctionTransactionId repeated in one request: %', v_bad;
  end if;
  select string_agg(d.id::text, ', ') into v_bad
    from (select auction_id as id from auction_v2_auctions(v_payload, p_device_id)
          group by 1 having count(*) > 1) d;
  if v_bad is not null then
    raise exception 'AUCTION_VALIDATION: auctionId repeated in one request: %', v_bad;
  end if;

  -- auction-level checks
  select string_agg(format('auction %s: %s', x.a_ord, x.why), '; ' order by x.a_ord) into v_bad
    from (
      select a.a_ord,
             case
               when a.kisan_id is null then 'kisanId missing'
               when not exists (select 1 from party p where p.party_id = a.kisan_id and p.party_type = 0)
                 then format('kisan %s not found', a.kisan_id)
               when a.item_id is null then 'itemId missing'
               when not exists (select 1 from items i where i.item_id = a.item_id)
                 then format('item %s not found', a.item_id)
               when a.device_id is null then 'deviceId missing'
             end as why
      from auction_v2_auctions(v_payload, p_device_id) a
    ) x
   where x.why is not null;
  if v_bad is not null then
    raise exception 'AUCTION_VALIDATION: %', v_bad;
  end if;

  -- lot-level checks
  select string_agg(format('auction %s lot %s: %s', x.a_ord, x.b_ord, x.why), '; ' order by x.a_ord, x.b_ord)
    into v_bad
    from (
      select i.a_ord, i.b_ord,
             case
               when i.vyapari_id is null then 'vyapariId missing'
               when not exists (select 1 from party p where p.party_id = i.vyapari_id and p.party_type = 1)
                 then format('vyapari %s not found', i.vyapari_id)
               when i.quantity is null or i.quantity < 0 then 'quantity must be a number >= 0'
               when i.rate is null or i.rate < 0 then 'rate must be a number >= 0'
             end as why
      from auction_v2_items(v_payload) i
    ) x
   where x.why is not null;
  if v_bad is not null then
    raise exception 'AUCTION_VALIDATION: %', v_bad;
  end if;

  -- Lock every buyer, in a fixed order, BEFORE writing. Two devices selling to
  -- the same vyaparis now queue here instead of deadlocking later.
  perform 1 from party
    where party_id in (select vyapari_id from auction_v2_items(v_payload))
    order by party_id
    for no key update;

  -- An id that is already saved must be the same thing it was saved as.
  select string_agg(a.auction_id::text, ', ') into v_bad
    from auction_v2_auctions(v_payload, p_device_id) a
    join auction x on x.auction_id = a.auction_id
   where x.kisan_id is distinct from a.kisan_id or x.item_id is distinct from a.item_id;
  if v_bad is not null then
    raise exception 'AUCTION_ID_CONFLICT: auctionId % is already saved for a different kisan/item', v_bad;
  end if;

  select string_agg(i.auction_transaction_id::text, ', ') into v_bad
    from auction_v2_items(v_payload) i
    join auction_transaction t on t.auction_transaction_id = i.auction_transaction_id
   where t.auction_transaction_id = any(v_txn_ids)
     and (t.auction_id is distinct from i.auction_id
       or t.vyapari_id is distinct from i.vyapari_id
       or t.quantity   is distinct from i.quantity
       or t.rate       is distinct from i.rate
       or coalesce(t.chungi, 0) <> i.chungi);
  if v_bad is not null then
    raise exception 'AUCTION_ID_CONFLICT: auctionTransactionId % is already saved with different values', v_bad;
  end if;

  -- Lots still to insert: not saved yet and not deleted since.
  select coalesce(jsonb_agg(to_jsonb(i) order by i.a_ord, i.b_ord), '[]'::jsonb) into v_items
    from auction_v2_items(v_payload) i
   where not exists (select 1 from auction_transaction t where t.auction_transaction_id = i.auction_transaction_id)
     and not exists (select 1 from auction_tombstone d where d.id = i.auction_transaction_id);

  select string_agg(distinct x.auction_id::text, ', ') into v_bad
    from jsonb_to_recordset(v_items) as x(auction_id uuid)
    join auction_tombstone d on d.id = x.auction_id
   where not exists (select 1 from auction a where a.auction_id = x.auction_id);
  if v_bad is not null then
    raise exception 'AUCTION_ID_CONFLICT: auction % was deleted; new lots need a new auctionId', v_bad;
  end if;

  -- auctions that have something new to hold
  insert into auction (auction_id, kisan_id, item_id, total_bags, auction_date, device_id)
  select a.auction_id, a.kisan_id, a.item_id, a.total_bags,
         coalesce(a.auction_date, (now() at time zone 'Asia/Kolkata')), a.device_id
    from auction_v2_auctions(v_payload, p_device_id) a
   where a.auction_id in (select x.auction_id from jsonb_to_recordset(v_items) as x(auction_id uuid))
   order by a.a_ord
  on conflict (auction_id) do nothing;

  -- the lots; RETURNING yields only rows this call inserted
  with ins as (
    insert into auction_transaction (
      auction_transaction_id, auction_id, auction_date, vyapari_id, quantity, bag,
      rate, chungi, bag_wise_quantity, validated, is_old
    )
    -- the header's date (the operator's business day, so list and ledger
    -- agree) at the lot's own entry time; no lot time -> the header's
    select x.auction_transaction_id, x.auction_id,
           coalesce(x.header_date::date + x.item_ts::time, x.header_date,
                    (now() at time zone 'Asia/Kolkata')),
           x.vyapari_id, x.quantity, x.bag, x.rate, x.chungi, x.bag_wise_quantity, 'N', 'N'
      from jsonb_to_recordset(v_items) as x(
             a_ord integer, b_ord integer, auction_id uuid, auction_transaction_id uuid,
             vyapari_id text, quantity numeric, rate numeric, chungi integer, bag integer,
             bag_wise_quantity text, header_date timestamp, item_ts timestamp)
     order by x.a_ord, x.b_ord   -- txn_no is assigned in this order
    on conflict (auction_transaction_id) do nothing
    returning auction_transaction_id, auction_id, vyapari_id, rate, chungi, quantity, bag
  )
  select coalesce(jsonb_agg(to_jsonb(ins)), '[]'::jsonb) into v_ins from ins;

  -- crates issued with the lots (append-only, one row per lot) -- new lots only
  insert into crate_transaction (vyapari_id, crate_id, crate_count, parent_id, date, txn_type)
  select x.vyapari_id, a.crate_id, x.crate_count, x.auction_id::text, x.item_date, 'ISSUE'
    from jsonb_to_recordset(v_items) as x(
           auction_id uuid, auction_transaction_id uuid, vyapari_id text,
           crate_count smallint, item_date date)
    join auction_v2_auctions(v_payload, p_device_id) a on a.auction_id = x.auction_id
   where x.crate_count > 0
     and x.auction_transaction_id in (
           select y.auction_transaction_id from jsonb_to_recordset(v_ins) as y(auction_transaction_id uuid));

  -- money moves only for what was inserted
  update party p
     set owed_amount = coalesce(p.owed_amount, 0) + t.amount
    from (
      select y.vyapari_id, sum(auction_txn_amount(y.rate, y.chungi, y.quantity, y.bag)) as amount
        from jsonb_to_recordset(v_ins) as y(vyapari_id text, rate numeric, chungi numeric, quantity numeric, bag numeric)
       group by y.vyapari_id
    ) t
   where p.party_id = t.vyapari_id;

  return jsonb_build_object(
    'created', jsonb_array_length(v_ins),
    'alreadySaved', (select count(*) from auction_v2_items(v_payload)) - jsonb_array_length(v_ins),
    'auctions', (
      select jsonb_agg(
               jsonb_build_object(
                 'auctionId', a.auction_id,
                 'transactions', (
                   select jsonb_agg(
                            jsonb_build_object(
                              'auctionTransactionId', i.auction_transaction_id,
                              'status', case
                                when exists (select 1 from jsonb_to_recordset(v_ins) as y(auction_transaction_id uuid)
                                              where y.auction_transaction_id = i.auction_transaction_id) then 'CREATED'
                                when exists (select 1 from auction_tombstone d where d.id = i.auction_transaction_id) then 'DELETED'
                                else 'ALREADY_SAVED' end)
                            order by i.b_ord)
                     from auction_v2_items(v_payload) i
                    where i.a_ord = a.a_ord))
               order by a.a_ord)
        from auction_v2_auctions(v_payload, p_device_id) a)
  );
end;
$fn$;

notify pgrst, 'reload schema';
