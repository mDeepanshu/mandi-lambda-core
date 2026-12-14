-- Auction edit keeps each lot's crates in step with the lot.
--
-- Before: PATCH /auction/edit-auction (edit_auction_by_recreate2) deleted the
-- checked lots and re-created the rest under new ids, and never touched
-- crate_transaction. The crate rows were left on the deleted lot id: hidden
-- from /crate/auction-list once the auction header went, still counted in
-- summary, ledger, vasuli and stock. Sending `crates` in the edit would have
-- added new rows on top of the old ones (double count).
--
-- Now each re-created line may name the lot it replaces:
--   buyItems[]: { auctionTransactionId: <new id>, replacesAuctionTransactionId: <old id>, crates?: [...] }
--  * line WITH `crates`   -> the old lot's ISSUE rows are deleted and
--    auction_create_v2 writes `crates` on the new lot (the admin's new split).
--  * line WITHOUT `crates`-> the old lot's ISSUE rows move to the new lot,
--    its vyapari, its auction and its date; types and counts unchanged.
--  * lot not replaced by any line (deleted in the dialog) -> its ISSUE rows
--    are deleted only if listed in delete_crates_of (the admin said so);
--    otherwise they stay, on the stale id, as before.
-- Callers that send neither field behave exactly as before.
--
-- The single-lot edit (edit_auction_transaction, Vyapari Bill) moves the lot's
-- crates with it too, or replaces them with the `crates` it is sent (Vyapari
-- Bill's EDIT CRATES); see the end of this file.
--
-- A retry of an edit that went through is still caught by the "every new lot
-- already saved" check below and returns before touching anything, so crates
-- are never deleted, moved or written twice.
--
-- The 2-argument edit_auction_by_recreate2 is dropped so PostgREST sees one
-- function; the new parameter has a default, so the current lambda (which
-- sends two arguments) keeps working until it is redeployed.
--
-- Apply on each stage (dev, his, hmb) in one transaction:
--   psql -v ON_ERROR_STOP=1 -1 -f db/auction_edit_crates.sql
-- Needs db/auction_crates_inline.sql (auction_create_v2 with `crates`,
-- crate_transaction.auction_transaction_id) applied first.

-- GET /crate/by-lots: the ISSUE crate rows linked to these lots.
create or replace function public.get_crates_by_auction_transactions(p_ids uuid[])
returns jsonb
language sql
stable
as $fn$
  select coalesce(
           jsonb_agg(
             jsonb_build_object(
               'auction_transaction_id', ct.auction_transaction_id,
               'id', ct.id,
               'crate_id', ct.crate_id,
               'crate_name', c.crate_name,
               'crate_count', ct.crate_count)
             order by ct.auction_transaction_id, ct.id),
           '[]'::jsonb)
    from crate_transaction ct
    left join crate c on c.id = ct.crate_id
   where ct.auction_transaction_id = any(p_ids)
     and ct.txn_type = 'ISSUE'
     and ct.crate_count <> 0;
$fn$;

drop function if exists public.edit_auction_by_recreate2(uuid[], jsonb);

create or replace function public.edit_auction_by_recreate2(
  auction_transaction_ids uuid[],
  new_payload jsonb,
  delete_crates_of uuid[] default '{}'
)
returns boolean
language plpgsql
as $fn$
declare
  v_ids     uuid[];
  v_given   integer;
  v_live    integer;
  v_new_ids uuid[];
  v_reused  text;
  v_bad     text;
  v_lines   jsonb;   -- lines that replace a lot: [{new_id, old_id, has_crates}]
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
  -- counts, now on the new lot, its vyapari, its auction and its date (the
  -- lot's business day, the date auction_create_v2 gives new crate rows).
  update crate_transaction ct
     set auction_transaction_id = t.auction_transaction_id,
         parent_id  = t.auction_id::text,
         vyapari_id = t.vyapari_id,
         date       = t.auction_date::date
    from jsonb_to_recordset(v_lines) as l(new_id uuid, old_id uuid, has_crates boolean)
    join auction_transaction t on t.auction_transaction_id = l.new_id
   where not l.has_crates
     and ct.auction_transaction_id = l.old_id
     and ct.txn_type = 'ISSUE';

  return true;
end;
$fn$;

-- POST /auction/edit-auction-transaction (Vyapari Bill's EDIT DATA) re-creates
-- one lot under a new id (the old row stays as history, is_old = 'Y') and
-- moves its money to the vyapari it names. It never touched crate_transaction:
-- after a vyapari change the lot's crates stayed on the old vyapari and the old
-- lot id, so Auction Entry then found no crates on the lot (and EDIT CRATES
-- there would have issued them a second time). Now the lot's crates follow it,
-- as with an edit-auction line:
--  * without p_crates -> the old lot's ISSUE rows move to the new row and its
--    vyapari, types and counts unchanged. The lot keeps its auction and date
--    here, so the crates keep theirs.
--  * with p_crates (EDIT CRATES ticked in Vyapari Bill) -> the old lot's ISSUE
--    rows are deleted and p_crates written on the new row, for its vyapari,
--    one row per entry with count > 0; no crate_id = the default crate. They
--    keep the old crates' date, else the lot's.
-- A retry returns before this point, so crates are moved or written once.
--
-- Body as in db/auction_write_v2.sql (the live dev copy on 2026-12-14), plus
-- the crates. auction_txn_amount, the per-client formula, is not touched.
-- Check before applying on his/hmb that the stage runs that same body:
--   select md5(prosrc) from pg_proc where proname = 'edit_auction_transaction'
-- was 9600fab952a8717a0443e40ea602b796 on dev before this migration.
-- The 8-argument function is dropped so PostgREST sees one; p_crates has a
-- default, so a lambda that does not send it keeps working.
drop function if exists public.edit_auction_transaction(uuid, integer, text, integer, text, numeric, numeric, uuid);
create or replace function public.edit_auction_transaction(
  p_auction_transaction_id     uuid,
  p_bag                        integer,
  p_bag_wise_quantity          text,
  p_chungi                     integer,
  p_new_vyapari_id             text,
  p_quantity                   numeric,
  p_rate                       numeric,
  p_new_auction_transaction_id uuid default null,
  p_crates                     jsonb default null
) returns jsonb
language plpgsql
as $fn$
declare
  v_old     auction_transaction%rowtype;
  v_dup     auction_transaction%rowtype;
  v_new_id  uuid := coalesce(p_new_auction_transaction_id, gen_random_uuid());
  v_default_crate smallint;
  v_crate_date    date;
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
    -- the admin's new split replaces the lot's crates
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
    select p_new_vyapari_id, e.crate_id, e.cnt::smallint, v_old.auction_id::text, v_new_id, v_crate_date, 'ISSUE'
      from (
        select coalesce(nullif(c.e->>'crate_id', '')::smallint, v_default_crate) as crate_id,
               (c.e->>'count')::integer as cnt, c.o
          from jsonb_array_elements(p_crates) with ordinality as c(e, o)
      ) e
     where e.cnt > 0 and e.crate_id is not null
     order by e.o;
  else
    -- the lot's crates go with it, to the new row and its vyapari
    update crate_transaction
       set auction_transaction_id = v_new_id,
           vyapari_id = p_new_vyapari_id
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
$fn$;

notify pgrst, 'reload schema';
