-- Crates can be with another vyapari than the one their lot is billed to.
--
-- Why: sales to vyaparis who pay cash on the spot are billed to internal
-- accounts ("N" = nagdi: SHAHID N, PAPPU N, ...). The money must stay there,
-- but the crates are owed back by the vyapari who took them. The two already
-- have their own vyapari_id (auction_transaction for the bill,
-- crate_transaction for the crates) and no money is computed from crate rows,
-- so moving a crate row moves no money. What was missing:
--
--  1. edit_crate_entry (PUT /crate/entry) takes `vyapariId`: who has the
--     crates after the edit. The entry, and every row it is split into, goes to
--     that vyapari; the lot and its bill are not read or written. Left out, the
--     entry stays with its vyapari, as before.
--  2. get_crate_summary_by_date tells the entries of one vyapari apart: each
--     carries its lot's kisan_name and item_name, and the vyapari the lot is
--     billed to (billed_vyapari_id, billed_vyapari_name). Null for manual
--     entries, and billed_* also for entries whose lot is unknown, deleted or
--     replaced.
--  3. A later edit of the lot (edit_auction_by_recreate2 from Auction Entry,
--     edit_auction_transaction from Vyapari Bill) put its crates back on the
--     lot's vyapari, even when only the rate was corrected. Now crates follow
--     the lot's vyapari only while they are with it; crates moved by hand stay
--     where they were put, and so do the new ones when the edit carries
--     `crates` (EDIT CRATES). If several vyaparis share the lot's crates,
--     nothing says who the new ones belong to, so such an edit is refused
--     (AUCTION_VALIDATION) and changes nothing.
--     "Moved by hand" needs no column: it is a crate row whose vyapari is not
--     its lot's.
--  4. get_crates_by_auction_transactions (GET /crate/by-lots) also says who has
--     the crates (vyapari_id, vyapari_name) and who the lot is billed to
--     (billed_vyapari_id), for the two lot edit dialogs.
--
-- Bodies are the live dev ones on 2026-12-15, from crate_append_only.sql (2),
-- auction_crates_inline.sql (1) and auction_edit_crates.sql (3, 4), plus the
-- above. Before applying on his/hmb check that the stage runs the same bodies:
--   select proname, md5(prosrc) from pg_proc where proname in (
--     'edit_crate_entry', 'get_crate_summary_by_date', 'edit_auction_by_recreate2',
--     'edit_auction_transaction', 'get_crates_by_auction_transactions');
--   edit_auction_by_recreate2            1f87cda05dc0e49f7f154aa3b1822c6c
--   edit_auction_transaction             7a5d80222d7da04700f986efd0aefcac
--   edit_crate_entry                     063be195a240a82bdb5892f266c08bc6
--   get_crate_summary_by_date            139a9c97f4ac281c7d1fb2696b6a690f
--   get_crates_by_auction_transactions   ac35f92797a1f7ae356f68a83350b33c
--
-- Apply in one transaction, then deploy the lambda, then the apps (the lambda
-- drops an unknown vyapariId, so an app deployed first would not move crates):
--   psql -v ON_ERROR_STOP=1 -1 -f db/crate_entry_vyapari.sql

-- 1. PUT /crate/entry
CREATE OR REPLACE FUNCTION public.edit_crate_entry(p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
AS $function$
declare
  v_id bigint := (p_payload->>'id')::bigint;
  v_lines jsonb := case
    when p_payload ? 'crates' then p_payload->'crates'
    else jsonb_build_array(jsonb_build_object(
      'crate_id', p_payload->'crate_id',
      'count', p_payload->'count'))
  end;
  v_vyapari_id text := nullif(p_payload->>'vyapariId', '');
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

  -- who has the crates from now on: the entry and every row it is split into
  if v_vyapari_id is not null then
    if not exists (select 1 from party where party_id = v_vyapari_id and party_type = 1) then
      raise exception 'Vyapari % not found', v_vyapari_id using errcode = '23503';
    end if;
    v_row.vyapari_id := v_vyapari_id;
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
  set vyapari_id = v_row.vyapari_id,
      crate_id = (v_first->>'crate_id')::smallint,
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
$function$;

-- 2. GET /crate/summary
CREATE OR REPLACE FUNCTION public.get_crate_summary_by_date(p_date date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
AS $function$
  with per_crate as (
    select
      ct.vyapari_id,
      ct.crate_id,
      sum(ct.crate_count) as crate_count,
      min(ct.created_at) as created_at,
      jsonb_agg(
        jsonb_build_object(
          'id', ct.id,
          'count', ct.crate_count,
          'source', case when ct.parent_id is null then 'MANUAL' else 'AUCTION' end,
          'parent_id', ct.parent_id,
          'created_at', ct.created_at,
          'kisan_name', k.name,
          'item_name', i.name,
          'billed_vyapari_id', t.vyapari_id,
          'billed_vyapari_name', b.name
        )
        order by ct.created_at, ct.id
      ) as entries
    from crate_transaction ct
    -- the lot's auction (kisan, item), from parent_id: older rows have no line
    -- id. parent_id is text, so only a uuid is cast.
    left join auction a
      on a.auction_id = case when ct.parent_id ~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
                           then ct.parent_id::uuid end
    left join party k on k.party_id = a.kisan_id
    left join items i on i.item_id = a.item_id
    left join auction_transaction t
      on t.auction_transaction_id = ct.auction_transaction_id and t.is_old = 'N'
    left join party b on b.party_id = t.vyapari_id
    where ct.date = p_date
      and ct.txn_type = 'ISSUE'
    group by ct.vyapari_id, ct.crate_id
    having sum(ct.crate_count) <> 0
  )
  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'vyapari_id', t.vyapari_id,
        'vyapari_name', t.vyapari_name,
        'date', p_date,
        'created_at', t.created_at,
        'crates', t.crates
      )
      order by t.vyapari_name
    ),
    '[]'::jsonb
  )
  from (
    select
      pc.vyapari_id,
      p.name as vyapari_name,
      -- earliest issue of the day, across all crates/sources: "when this
      -- vyapari was first given crates" — clients sort on this for the report
      min(pc.created_at) as created_at,
      jsonb_agg(
        jsonb_build_object(
          'crate_id', pc.crate_id,
          'crate_name', c.crate_name,
          'crate_count', pc.crate_count,
          'created_at', pc.created_at,
          'entries', pc.entries
        )
        order by pc.crate_id
      ) as crates
    from per_crate pc
    join party p on p.party_id = pc.vyapari_id
    join crate c on c.id = pc.crate_id
    group by pc.vyapari_id, p.name
  ) t;
$function$;

-- 3. the lot edits
-- The vyapari a lot's crates were moved to by hand, or null while they are with
-- the vyapari it is billed to (or it has none). Refuses a lot whose crates are
-- shared by several vyaparis: new crates for it could be anyone's.
create or replace function public.lot_crates_moved_to(p_auction_transaction_id uuid, p_billed_vyapari_id text)
returns text
language plpgsql
stable
as $fn$
declare
  v_holders text[];
begin
  select array_agg(distinct ct.vyapari_id) into v_holders
    from crate_transaction ct
   where ct.auction_transaction_id = p_auction_transaction_id
     and ct.txn_type = 'ISSUE'
     and ct.crate_count <> 0;

  if cardinality(v_holders) > 1 then
    raise exception 'AUCTION_VALIDATION: the crates of this entry are shared by %; change them in Crate First Entry',
      (select string_agg(p.name, ', ' order by p.name) from party p where p.party_id = any(v_holders));
  end if;
  return nullif(v_holders[1], p_billed_vyapari_id);
end;
$fn$;

CREATE OR REPLACE FUNCTION public.edit_auction_by_recreate2(auction_transaction_ids uuid[], new_payload jsonb, delete_crates_of uuid[] DEFAULT '{}'::uuid[])
 RETURNS boolean
 LANGUAGE plpgsql
AS $function$
declare
  v_ids     uuid[];
  v_given   integer;
  v_live    integer;
  v_new_ids uuid[];
  v_reused  text;
  v_bad     text;
  v_lines   jsonb;   -- lines that replace a lot: [{new_id, old_id, has_crates, billed, moved_to}]
  v_drop    uuid[];  -- deleted lots whose crates go too
begin
  if auction_transaction_ids is null or array_length(auction_transaction_ids, 1) is null then
    raise exception 'auction_transaction_ids cannot be empty';
  end if;
  -- an empty array is valid: the edit dialog sends [] when every lot of the
  -- auction was removed, i.e. "delete these, add nothing" (as on the old server)
  if new_payload is null or jsonb_typeof(new_payload) <> 'array' then
    raise exception 'AUCTION_VALIDATION: new_payload must be an array of auctions';
  end if;

  select array_agg(distinct x) into v_ids from unnest(auction_transaction_ids) as x;
  v_given := cardinality(v_ids);

  select coalesce(jsonb_agg(jsonb_build_object(
           'new_id', nullif(bi->>'auctionTransactionId', ''),
           'old_id', bi->>'replacesAuctionTransactionId',
           'has_crates', coalesce(jsonb_typeof(bi->'crates') = 'array', false))), '[]'::jsonb)
    into v_lines
    from jsonb_array_elements(new_payload) as a(obj)
    cross join lateral jsonb_array_elements(
      case when jsonb_typeof(a.obj->'buyItems') = 'array' then a.obj->'buyItems' else '[]'::jsonb end
    ) as bi
   where nullif(bi->>'replacesAuctionTransactionId', '') is not null;

  select string_agg(l.old_id::text, ', ') into v_bad
    from jsonb_to_recordset(v_lines) as l(old_id uuid)
   where not (l.old_id = any(v_ids));
  if v_bad is not null then
    raise exception 'AUCTION_VALIDATION: replacesAuctionTransactionId % is not one of the entries being replaced', v_bad;
  end if;
  select string_agg(d.old_id::text, ', ') into v_bad
    from (select l.old_id from jsonb_to_recordset(v_lines) as l(old_id uuid)
          group by 1 having count(*) > 1) d;
  if v_bad is not null then
    raise exception 'AUCTION_VALIDATION: replacesAuctionTransactionId repeated: %', v_bad;
  end if;
  if exists (select 1 from jsonb_to_recordset(v_lines) as l(new_id uuid) where l.new_id is null) then
    raise exception 'AUCTION_VALIDATION: a line with replacesAuctionTransactionId needs its own new auctionTransactionId';
  end if;
  select string_agg(x::text, ', ') into v_bad
    from unnest(coalesce(delete_crates_of, '{}')) as x
   where not (x = any(v_ids));
  if v_bad is not null then
    raise exception 'AUCTION_VALIDATION: delete_crates_of % is not one of the entries being replaced', v_bad;
  end if;

  perform 1 from auction_transaction
    where auction_transaction_id = any(v_ids)
    order by auction_transaction_id
    for update;
  select count(*) into v_live from auction_transaction
   where auction_transaction_id = any(v_ids) and is_old = 'N';

  select array_agg((bi->>'auctionTransactionId')::uuid) into v_new_ids
    from jsonb_array_elements(new_payload) as a(obj)
    cross join lateral jsonb_array_elements(
      case when jsonb_typeof(a.obj->'buyItems') = 'array' then a.obj->'buyItems' else '[]'::jsonb end
    ) as bi;

  if v_live < v_given then
    -- Rows to replace are gone or already edited. If every new lot of this
    -- request is already saved, this is a retry of an edit that went through:
    -- succeed without touching anything. Otherwise the screen was stale.
    if v_new_ids is not null
       and not exists (select 1 from unnest(v_new_ids) as n where n is null)
       and not exists (
         select 1 from unnest(v_new_ids) as n
          where not exists (select 1 from auction_transaction t where t.auction_transaction_id = n)
            and not exists (select 1 from auction_tombstone d where d.id = n)) then
      return true;
    end if;
    raise exception 'AUCTION_TXN_STALE: % of % entries to replace no longer exist or were already edited; reload and try again',
      v_given - v_live, v_given;
  end if;

  -- new lots must not reuse an id that is saved or deleted (they would be
  -- skipped as "already saved" and the edit would silently lose them)
  select string_agg(n::text, ', ') into v_reused
    from unnest(v_new_ids) as n
   where n is not null
     and (exists (select 1 from auction_transaction t where t.auction_transaction_id = n)
          or exists (select 1 from auction_tombstone d where d.id = n));
  if v_reused is not null then
    raise exception 'AUCTION_VALIDATION: new entries need new auctionTransactionIds (% already used)', v_reused;
  end if;

  -- For each replaced lot, read before it goes: who it is billed to, and for a
  -- line carrying `crates` who its crates were moved to by hand, if anyone.
  select coalesce(jsonb_agg(l.line || jsonb_build_object(
           'billed', t.vyapari_id,
           'moved_to', case when (l.line->>'has_crates')::boolean
                            then lot_crates_moved_to(t.auction_transaction_id, t.vyapari_id) end)), '[]'::jsonb)
    into v_lines
    from jsonb_array_elements(v_lines) as l(line)
    join auction_transaction t on t.auction_transaction_id = (l.line->>'old_id')::uuid;

  -- Crates that go away with their lot. crate_transaction has no foreign key
  -- to the lot, so delete_auction_transactions leaves crates alone:
  --  * a line carrying `crates` replaces its old lot's crates (the new ones
  --    are written by auction_create_v2 below, linked to the new lot);
  --  * a deleted lot (no line replaces it) loses them if the admin chose to.
  select array_agg(x) into v_drop
    from unnest(coalesce(delete_crates_of, '{}')) as x
   where not exists (select 1 from jsonb_to_recordset(v_lines) as l(old_id uuid) where l.old_id = x);

  delete from crate_transaction ct
   where ct.txn_type = 'ISSUE'
     and ct.auction_transaction_id = any(v_ids)
     and (exists (select 1 from jsonb_to_recordset(v_lines) as l(old_id uuid, has_crates boolean)
                   where l.has_crates and l.old_id = ct.auction_transaction_id)
          or ct.auction_transaction_id = any(coalesce(v_drop, '{}')));

  perform delete_auction_transactions(v_ids);
  if jsonb_array_length(new_payload) > 0 then
    perform auction_create_v2(
      new_payload,
      coalesce((new_payload->0->>'device_id')::integer, (new_payload->0->>'deviceId')::integer)
    );
  end if;

  -- A line without `crates` takes its old lot's crates along: same types and
  -- counts, now on the new lot, its auction and its date (the lot's business
  -- day, the date auction_create_v2 gives new crate rows). They go to the new
  -- lot's vyapari only if they were with the old one's; moved by hand, they stay.
  update crate_transaction ct
     set auction_transaction_id = t.auction_transaction_id,
         parent_id  = t.auction_id::text,
         vyapari_id = case when ct.vyapari_id = l.billed then t.vyapari_id else ct.vyapari_id end,
         date       = t.auction_date::date
    from jsonb_to_recordset(v_lines) as l(new_id uuid, old_id uuid, has_crates boolean, billed text)
    join auction_transaction t on t.auction_transaction_id = l.new_id
   where not l.has_crates
     and ct.auction_transaction_id = l.old_id
     and ct.txn_type = 'ISSUE';

  -- auction_create_v2 gave the new crates of a line with `crates` to the lot's
  -- vyapari; they belong to whoever had the old ones.
  update crate_transaction ct
     set vyapari_id = l.moved_to
    from jsonb_to_recordset(v_lines) as l(new_id uuid, moved_to text)
   where l.moved_to is not null
     and ct.auction_transaction_id = l.new_id
     and ct.txn_type = 'ISSUE';

  return true;
end;
$function$;

CREATE OR REPLACE FUNCTION public.edit_auction_transaction(p_auction_transaction_id uuid, p_bag integer, p_bag_wise_quantity text, p_chungi integer, p_new_vyapari_id text, p_quantity numeric, p_rate numeric, p_new_auction_transaction_id uuid DEFAULT NULL::uuid, p_crates jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
AS $function$
declare
  v_old     auction_transaction%rowtype;
  v_dup     auction_transaction%rowtype;
  v_new_id  uuid := coalesce(p_new_auction_transaction_id, gen_random_uuid());
  v_default_crate smallint;
  v_crate_date    date;
  v_crate_vyapari text;
begin
  -- retry of an edit that already went through: the replacement row exists
  if p_new_auction_transaction_id is not null then
    select * into v_dup from auction_transaction
     where auction_transaction_id = p_new_auction_transaction_id;
    if found then
      if v_dup.parent_id is distinct from p_auction_transaction_id::text then
        raise exception 'AUCTION_ID_CONFLICT: newAuctionTransactionId % already belongs to another entry',
          p_new_auction_transaction_id;
      end if;
      return jsonb_build_object('auctionTransactionId', v_dup.auction_transaction_id, 'alreadySaved', true);
    end if;
    if exists (select 1 from auction_tombstone where id = p_new_auction_transaction_id) then
      return jsonb_build_object('auctionTransactionId', p_new_auction_transaction_id, 'alreadySaved', true, 'deleted', true);
    end if;
  end if;

  select * into v_old from auction_transaction
   where auction_transaction_id = p_auction_transaction_id
   for update;
  if not found then
    raise exception 'Auction transaction not found';
  end if;
  if v_old.is_old = 'Y' then
    raise exception 'AUCTION_TXN_STALE: transaction % was already edited; reload and edit the current entry',
      p_auction_transaction_id;
  end if;

  if not exists (select 1 from party where party_id = p_new_vyapari_id and party_type = 1) then
    raise exception 'Invalid vyapari id';
  end if;
  if p_quantity is null or p_quantity < 0 or p_rate is null or p_rate < 0 then
    raise exception 'AUCTION_VALIDATION: quantity and rate must be numbers >= 0';
  end if;

  perform 1 from party
    where party_id in (v_old.vyapari_id, p_new_vyapari_id)
    order by party_id
    for no key update;

  update auction_transaction set is_old = 'Y'
   where auction_transaction_id = p_auction_transaction_id;

  insert into auction_transaction (
    auction_transaction_id, auction_date, auction_id, bag, quantity, rate, chungi,
    vyapari_id, parent_id, bag_wise_quantity, is_old
  ) values (
    v_new_id, v_old.auction_date, v_old.auction_id, p_bag, p_quantity, p_rate, coalesce(p_chungi, 0),
    p_new_vyapari_id, p_auction_transaction_id::text, p_bag_wise_quantity, 'N'
  );

  if jsonb_typeof(p_crates) = 'array' then
    -- the admin's new split replaces the lot's crates, for whoever had them:
    -- the vyapari they were moved to by hand, else the lot's
    v_crate_vyapari := coalesce(lot_crates_moved_to(p_auction_transaction_id, v_old.vyapari_id), p_new_vyapari_id);
    select min(ct.date) into v_crate_date from crate_transaction ct
     where ct.auction_transaction_id = p_auction_transaction_id
       and ct.txn_type = 'ISSUE';
    v_crate_date := coalesce(v_crate_date, v_old.auction_date::date,
                             (now() at time zone 'Asia/Kolkata')::date);
    select c.id into v_default_crate from crate c where c.is_default limit 1;

    delete from crate_transaction
     where auction_transaction_id = p_auction_transaction_id
       and txn_type = 'ISSUE';

    insert into crate_transaction (vyapari_id, crate_id, crate_count, parent_id, auction_transaction_id, date, txn_type)
    select v_crate_vyapari, e.crate_id, e.cnt::smallint, v_old.auction_id::text, v_new_id, v_crate_date, 'ISSUE'
      from (
        select coalesce(nullif(c.e->>'crate_id', '')::smallint, v_default_crate) as crate_id,
               (c.e->>'count')::integer as cnt, c.o
          from jsonb_array_elements(p_crates) with ordinality as c(e, o)
      ) e
     where e.cnt > 0 and e.crate_id is not null
     order by e.o;
  else
    -- the lot's crates go with it, to the new row, and to its vyapari unless
    -- they were moved to another one by hand
    update crate_transaction
       set auction_transaction_id = v_new_id,
           vyapari_id = case when vyapari_id = v_old.vyapari_id then p_new_vyapari_id else vyapari_id end
     where auction_transaction_id = p_auction_transaction_id
       and txn_type = 'ISSUE';
  end if;

  update party
     set owed_amount = coalesce(owed_amount, 0)
                       - auction_txn_amount(v_old.rate, v_old.chungi, v_old.quantity, v_old.bag)
   where party_id = v_old.vyapari_id;
  update party
     set owed_amount = coalesce(owed_amount, 0)
                       + auction_txn_amount(p_rate, coalesce(p_chungi, 0), p_quantity, p_bag)
   where party_id = p_new_vyapari_id;

  return jsonb_build_object('auctionTransactionId', v_new_id, 'alreadySaved', false);
end;
$function$;

-- 4. GET /crate/by-lots
CREATE OR REPLACE FUNCTION public.get_crates_by_auction_transactions(p_ids uuid[])
 RETURNS jsonb
 LANGUAGE sql
 STABLE
AS $function$
  select coalesce(
           jsonb_agg(
             jsonb_build_object(
               'auction_transaction_id', ct.auction_transaction_id,
               'id', ct.id,
               'crate_id', ct.crate_id,
               'crate_name', c.crate_name,
               'crate_count', ct.crate_count,
               'vyapari_id', ct.vyapari_id,
               'vyapari_name', p.name,
               'billed_vyapari_id', t.vyapari_id)
             order by ct.auction_transaction_id, ct.id),
           '[]'::jsonb)
    from crate_transaction ct
    left join crate c on c.id = ct.crate_id
    left join party p on p.party_id = ct.vyapari_id
    left join auction_transaction t
      on t.auction_transaction_id = ct.auction_transaction_id and t.is_old = 'N'
   where ct.auction_transaction_id = any(p_ids)
     and ct.txn_type = 'ISSUE'
     and ct.crate_count <> 0;
$function$;
