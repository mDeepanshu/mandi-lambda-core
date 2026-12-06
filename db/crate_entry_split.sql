-- edit_crate_entry can now SPLIT one entry across crate types, atomically.
--
-- Why: the crate summary's per-entry edit dialog lets the operator re-split an
-- entry (2 x A -> 1 x A + 1 x B). With only {id, crate_id, count} it could not
-- express that, so it sent the vyapari's day totals to PUT /crate/summary —
-- which replaces EVERY manual row of each crate type it is sent with one row.
-- Untouched entries of the same type were merged into one, and since the
-- summary's totals include auction rows (which edit_crate_summary never
-- replaces), an auction row of that type was counted twice.
--
-- Payload, either shape:
--   {id, crate_id, count}                    one line (the old contract)
--   {id, crates: [{crate_id, count}, ...]}   the entry becomes these lines
-- `count` is the absolute number of crates (positive for returns too; RETURN
-- rows are stored negative). Lines with count 0 are dropped; if none is left the
-- entry is deleted. The first remaining line updates the entry in place (it
-- keeps its id); each further line is a new row copying the entry's vyapari,
-- date, txn_type, parent_id (auction link) and created_at, so the pieces stay
-- one movement at one time. No other row is read or written.
--
-- Response: the old single-entry object for the entry itself, plus `entries`,
-- every row the entry became (the entry first). On delete: {id, deleted: true,
-- entries: []}.
--
-- Same on every client (no owed/chungi math): apply as-is to dev, his and hmb.
--   psql -v ON_ERROR_STOP=1 -1 -f db/crate_entry_split.sql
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
    insert into crate_transaction (vyapari_id, crate_id, crate_count, date, parent_id, txn_type, created_at)
    select
      v_row.vyapari_id,
      (l->>'crate_id')::smallint,
      (case when v_row.txn_type = 'RETURN' then -1 else 1 end * (l->>'count')::int)::smallint,
      v_row.date,
      v_row.parent_id,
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
