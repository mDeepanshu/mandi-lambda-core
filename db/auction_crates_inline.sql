-- Auction crates travel INSIDE POST /auction, linked to their auction line.
--
-- Before: the auction app saved the auction, then posted each line's crates
-- separately to POST /crate/issue. Those rows had no link to the line, and a
-- failed or retried crate post lost or doubled crates. Now each buyItem may
-- carry  crates: [{crate_id?, count}]  and auction_create_v2 writes one
-- crate_transaction row per entry, in the same transaction as the lot.
--
--  * crate_transaction.auction_transaction_id — the line the crates came with.
--    Deliberately NO foreign key: auction edit/delete is not handled yet, and
--    the agreed behaviour is that the crate rows keep the old (stale) line id
--    instead of blocking, cascading or clearing anything. parent_id (auction_id)
--    is still set, so every reader and the AUCTION source label are unchanged.
--  * crate.is_default — the crate used when an entry has no crate_id (the app's
--    CRATE switch is off). At most one per client.
--  * Lines without `crates` keep the old shape (auction-level crate_id x the
--    line's crate_count), so older app versions keep working; that path now
--    also links the line and falls back to the default crate instead of
--    writing a row with a NULL crate_id.
--  * Only lines inserted by this call get crates (as before), so a retried
--    request carrying client ids never duplicates them.
--  * The crate row's date is the lot's date (the auction's business day), as
--    the app's old POST /crate/issue sent it; the old path used the line's own
--    auctionDate, which is NULL when a line carries none.
--  * No default configured and no crate_id: the auction still saves, those
--    crate entries are skipped, and the result reports cratesSkipped.
--  * edit_crate_entry (PUT /crate/entry): split rows also copy the line id.
--
-- auction_create_v2 is identical on dev/his/hmb (it calls auction_txn_amount,
-- the per-client money formula, which this file does not touch). Check before
-- applying:  select md5(prosrc) from pg_proc where proname = 'auction_create_v2'
-- must be the same on the target as on dev before this migration.
--
-- Apply in one transaction, naming the stage's default crate:
--   psql -v ON_ERROR_STOP=1 -v default_crate=1 -1 -f db/auction_crates_inline.sql   # dev: A
--   psql -v ON_ERROR_STOP=1 -v default_crate=4 -1 -f db/auction_crates_inline.sql   # his: HIS
--   psql -v ON_ERROR_STOP=1 -v default_crate=2 -1 -f db/auction_crates_inline.sql   # hmb: HMB

alter table crate add column if not exists is_default boolean not null default false;
create unique index if not exists crate_single_default on crate (is_default) where is_default;

update crate set is_default = (id = :default_crate);
-- the id must exist, else no crate is the default (division by zero aborts)
select 1 / (select count(*)::int from crate where is_default) as default_crate_set;

alter table crate_transaction add column if not exists auction_transaction_id uuid;
create index if not exists idx_crate_transaction_auction_txn on crate_transaction (auction_transaction_id);

create or replace function public.auction_create_v2(p_payload jsonb, p_device_id integer)
 RETURNS jsonb
 LANGUAGE plpgsql
AS $function$
declare
  v_payload jsonb;
  v_bad     text;
  v_items   jsonb;  -- lots to insert now (not saved, not deleted)
  v_ins     jsonb;  -- lots actually inserted by this call
  v_txn_ids uuid[]; -- every lot id in the request
  v_default_crate smallint;  -- crate for entries without a crate_id
  v_crates_skipped integer;  -- such entries when no default is set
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
               when bc.ids is not null then format('crate %s not found', bc.ids)
             end as why
      from auction_v2_items(v_payload) i
      -- crate_ids in the line's `crates` that are not in the crate master
      left join lateral (
        select string_agg(e->>'crate_id', ', ') as ids
          from jsonb_array_elements(
                 case when jsonb_typeof(v_payload->(i.a_ord - 1)->'buyItems'->(i.b_ord - 1)->'crates') = 'array'
                      then v_payload->(i.a_ord - 1)->'buyItems'->(i.b_ord - 1)->'crates'
                      else '[]'::jsonb end) as e
         where nullif(e->>'crate_id', '') is not null
           and not exists (select 1 from crate c where c.id::text = e->>'crate_id')
      ) bc on true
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

  -- Crates issued with the lots -- new lots only, so a retry adds none. One
  -- row per entry of the line's `crates`, linked to the line; a line without
  -- `crates` uses the old shape (the auction's crate_id x crate_count). No
  -- crate_id means the default crate; with no default those are skipped.
  select c.id into v_default_crate from crate c where c.is_default limit 1;

  -- The crate date is the lot's own date (auction_transaction.auction_date
  -- above: the header's business day, else today in IST), so a line sent
  -- without its own auctionDate no longer gets a NULL-dated crate row.
  with lines as (
    select x.a_ord, x.b_ord, x.auction_id, x.auction_transaction_id, x.vyapari_id,
           coalesce(x.header_date::date, (now() at time zone 'Asia/Kolkata')::date) as item_date,
           x.crate_count, a.crate_id as auction_crate_id,
           v_payload->(x.a_ord - 1)->'buyItems'->(x.b_ord - 1)->'crates' as crates
      from jsonb_to_recordset(v_items) as x(
             a_ord integer, b_ord integer, auction_id uuid, auction_transaction_id uuid,
             vyapari_id text, crate_count smallint, header_date timestamp)
      join auction_v2_auctions(v_payload, p_device_id) a on a.auction_id = x.auction_id
     where x.auction_transaction_id in (
             select y.auction_transaction_id from jsonb_to_recordset(v_ins) as y(auction_transaction_id uuid))
  ),
  entries as (
    select l.a_ord, l.b_ord, c.o, l.auction_id, l.auction_transaction_id, l.vyapari_id, l.item_date,
           coalesce(nullif(c.e->>'crate_id', '')::smallint, v_default_crate) as crate_id,
           (c.e->>'count')::integer as cnt
      from lines l
      cross join lateral jsonb_array_elements(l.crates) with ordinality as c(e, o)
     where jsonb_typeof(l.crates) = 'array'
    union all
    select l.a_ord, l.b_ord, 1, l.auction_id, l.auction_transaction_id, l.vyapari_id, l.item_date,
           coalesce(l.auction_crate_id, v_default_crate),
           l.crate_count
      from lines l
     where jsonb_typeof(l.crates) is distinct from 'array'
  ),
  ins as (
    insert into crate_transaction (vyapari_id, crate_id, crate_count, parent_id, auction_transaction_id, date, txn_type)
    select e.vyapari_id, e.crate_id, e.cnt::smallint, e.auction_id::text, e.auction_transaction_id, e.item_date, 'ISSUE'
      from entries e
     where e.cnt > 0 and e.crate_id is not null
     order by e.a_ord, e.b_ord, e.o
    returning 1
  )
  select count(*) into v_crates_skipped
    from entries e
   where e.cnt > 0 and e.crate_id is null;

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
    'cratesSkipped', v_crates_skipped,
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
$function$

;

-- PUT /crate/entry (see db/crate_entry_split.sql): split rows also carry the
-- entry's auction line, like its parent_id and created_at.
create or replace function edit_crate_entry(p_payload jsonb)
returns jsonb
language plpgsql
as $$
declare
  v_id bigint := (p_payload->>'id')::bigint;
  v_lines jsonb := case
    when p_payload ? 'crates' then p_payload->'crates'
    else jsonb_build_array(jsonb_build_object(
      'crate_id', p_payload->'crate_id',
      'count', p_payload->'count'))
  end;
  v_row crate_transaction%rowtype;
  v_first jsonb;
  v_ids bigint[];
  v_entries jsonb;
  v_result jsonb;
begin
  select * into v_row from crate_transaction where id = v_id for update;
  if not found then
    raise exception 'Crate entry % not found', v_id using errcode = '23503';
  end if;

  -- the lines that carry crates, in payload order
  select l into v_first
  from jsonb_array_elements(v_lines) with ordinality as t(l, ord)
  where (l->>'count')::int > 0
  order by ord
  limit 1;

  if v_first is null then
    delete from crate_transaction where id = v_id;
    return jsonb_build_object('id', v_id, 'deleted', true, 'entries', '[]'::jsonb);
  end if;

  update crate_transaction
  set crate_id = (v_first->>'crate_id')::smallint,
      crate_count = (case when txn_type = 'RETURN' then -1 else 1 end
                     * (v_first->>'count')::int)::smallint
  where id = v_id;

  with ins as (
    insert into crate_transaction (vyapari_id, crate_id, crate_count, date, parent_id, auction_transaction_id, txn_type, created_at)
    select
      v_row.vyapari_id,
      (l->>'crate_id')::smallint,
      (case when v_row.txn_type = 'RETURN' then -1 else 1 end * (l->>'count')::int)::smallint,
      v_row.date,
      v_row.parent_id,
      v_row.auction_transaction_id,
      v_row.txn_type,
      v_row.created_at
    from jsonb_array_elements(v_lines) with ordinality as t(l, ord)
    where (l->>'count')::int > 0
    order by ord
    offset 1
    returning id
  )
  select array_agg(id order by id) into v_ids from ins;

  select jsonb_agg(
           jsonb_build_object(
             'id', ct.id,
             'vyapari_id', ct.vyapari_id,
             'vyapari_name', v.name,
             'date', ct.date,
             'txn_type', ct.txn_type,
             'source', case when ct.parent_id is null then 'MANUAL' else 'AUCTION' end,
             'parent_id', ct.parent_id,
             'auction_transaction_id', ct.auction_transaction_id,
             'crate_id', ct.crate_id,
             'crate_name', c.crate_name,
             'count', abs(ct.crate_count),
             'created_at', ct.created_at
           )
           order by ct.id <> v_id, ct.id
         )
  into v_entries
  from crate_transaction ct
  join party v on v.party_id = ct.vyapari_id
  join crate c on c.id = ct.crate_id
  where ct.id = v_id or ct.id = any(coalesce(v_ids, '{}'));

  v_result := (v_entries->0) || jsonb_build_object('entries', v_entries);
  return v_result;
end;
$$;
