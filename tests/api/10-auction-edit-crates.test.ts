import { randomUUID } from 'node:crypto';
import { beforeAll, describe, expect, it } from 'vitest';
import { api, unwrap, today } from './helpers/client';
import { getSeed, Seed } from './helpers/seed';

// db/auction_edit_crates.sql: PATCH /auction/edit-auction keeps each lot's
// crates with the lot. A line names the lot it replaces; with `crates` it
// replaces that lot's crates, without them it moves them (to its vyapari,
// auction and date). A lot no line replaces loses its crates only when listed
// in deleteCratesOfAuctionTransactionIds.

interface LotCrate {
  auction_transaction_id: string;
  id: number;
  crate_id: number;
  crate_count: number;
}

const cratesOf = async (lotId: string): Promise<LotCrate[]> =>
  unwrap<LotCrate[]>(await api.get(`/crate/by-lots?ids=${lotId}`)) ?? [];

const split = (rows: LotCrate[]) =>
  rows.map((r) => `${r.crate_id}x${r.crate_count}`).sort();

const lot = (s: Seed, o: { id?: string; vyapariId?: string; quantity: number; crates?: any[]; replaces?: string }) => ({
  auctionTransactionId: o.id ?? randomUUID(),
  ...(o.replaces ? { replacesAuctionTransactionId: o.replaces } : {}),
  vyapariId: o.vyapariId ?? s.vyapariAId,
  rate: 10,
  quantity: o.quantity,
  chungi: 0,
  ...(o.crates ? { crates: o.crates } : {}),
});

const auctionBody = (s: Seed, lots: any[]) => [
  { auctionId: randomUUID(), kisanId: s.kisanId, itemId: s.itemId, auctionDate: `${today()}T12:00:00`, buyItems: lots },
];

const editBody = (s: Seed, replace: string[], lots: any[], deleteCratesOf?: string[]) => ({
  deleteAuctionTransactionDto: { auctionTransactionIds: replace },
  addAuctionDtos: lots.length ? auctionBody(s, lots) : [],
  ...(deleteCratesOf ? { deleteCratesOfAuctionTransactionIds: deleteCratesOf } : {}),
});

// removes the lots and their crates, so test runs leave no crate balance behind
const cleanup = (ids: string[]) =>
  api.patch('/auction/edit-auction', {
    deleteAuctionTransactionDto: { auctionTransactionIds: ids },
    addAuctionDtos: [],
    deleteCratesOfAuctionTransactionIds: ids,
  });

describe('auction edit keeps crates with their lot', () => {
  let s: Seed;
  let crateA: number;
  let crateB: number;

  beforeAll(async () => {
    s = await getSeed();
    const crates = unwrap<any[]>(await api.get('/crate')) ?? [];
    expect(crates.length).toBeGreaterThanOrEqual(2);
    [crateA, crateB] = crates.map((c) => Number(c.id));
  });

  it('a line with crates replaces the old lot\'s crates; a retry changes nothing', async () => {
    const old = lot(s, { quantity: 10, crates: [{ crate_id: crateA, count: 10 }] });
    unwrap(await api.post('/auction', auctionBody(s, [old])));
    expect(split(await cratesOf(old.auctionTransactionId))).toEqual([`${crateA}x10`]);

    const next = lot(s, {
      quantity: 10,
      replaces: old.auctionTransactionId,
      crates: [{ crate_id: crateA, count: 7 }, { crate_id: crateB, count: 3 }],
    });
    const body = editBody(s, [old.auctionTransactionId], [next]);
    expect((await api.patch('/auction/edit-auction', body)).status).toBe(200);
    expect((await api.patch('/auction/edit-auction', body)).status).toBe(200); // retry

    expect(await cratesOf(old.auctionTransactionId)).toEqual([]);
    expect(split(await cratesOf(next.auctionTransactionId))).toEqual([`${crateA}x7`, `${crateB}x3`].sort());
    await cleanup([next.auctionTransactionId]);
    expect(await cratesOf(next.auctionTransactionId)).toEqual([]);
  });

  it('a line without crates moves them to the new lot and its new vyapari', async () => {
    const old = lot(s, { quantity: 4, crates: [{ crate_id: crateA, count: 4 }] });
    unwrap(await api.post('/auction', auctionBody(s, [old])));

    const next = lot(s, { quantity: 4, vyapariId: s.vyapariBId, replaces: old.auctionTransactionId });
    expect((await api.patch('/auction/edit-auction', editBody(s, [old.auctionTransactionId], [next]))).status).toBe(200);

    const moved = await cratesOf(next.auctionTransactionId);
    expect(split(moved)).toEqual([`${crateA}x4`]);
    expect(await cratesOf(old.auctionTransactionId)).toEqual([]);
    const listed = (unwrap<any[]>(await api.get(`/crate/auction-list?p_date=${today()}`)) ?? []).find(
      (r) => r.id === moved[0].id
    );
    expect(String(listed?.vyapari_id)).toBe(s.vyapariBId);
    await cleanup([next.auctionTransactionId]);
  });

  // What the crate screens show per vyapari: the entry ids listed under them in
  // today's summary (Crate First Entry), and their pending count of a type.
  const summaryIdsOf = async (vyapariId: string): Promise<number[]> => {
    const rows = unwrap<any[]>(await api.get(`/crate/summary?p_date=${today()}`)) ?? [];
    return rows
      .filter((r) => String(r.vyapari_id) === vyapariId)
      .flatMap((r) => r.crates.flatMap((c: any) => c.entries.map((e: any) => Number(e.id))));
  };
  const pendingOf = async (vyapariId: string, crateId: number): Promise<number> => {
    const rows = unwrap<any[]>(await api.get(`/crate/pending-crates?p_vyapari_id=${vyapariId}`)) ?? [];
    return Number(rows.find((r) => Number(r.crate_id) === crateId)?.pending_count ?? 0);
  };

  it('a vyapari change with new crates puts them on the new vyapari only', async () => {
    const before = {
      aA: await pendingOf(s.vyapariAId, crateA),
      bA: await pendingOf(s.vyapariBId, crateA),
      bB: await pendingOf(s.vyapariBId, crateB),
    };
    const old = lot(s, { quantity: 6, crates: [{ crate_id: crateA, count: 6 }] });
    unwrap(await api.post('/auction', auctionBody(s, [old])));
    expect(await pendingOf(s.vyapariAId, crateA)).toBe(before.aA + 6);

    const next = lot(s, {
      quantity: 6,
      vyapariId: s.vyapariBId,
      replaces: old.auctionTransactionId,
      crates: [{ crate_id: crateA, count: 4 }, { crate_id: crateB, count: 2 }],
    });
    expect((await api.patch('/auction/edit-auction', editBody(s, [old.auctionTransactionId], [next]))).status).toBe(200);

    const now = await cratesOf(next.auctionTransactionId);
    expect(split(now)).toEqual([`${crateA}x4`, `${crateB}x2`].sort());
    expect(await cratesOf(old.auctionTransactionId)).toEqual([]);
    const listedB = await summaryIdsOf(s.vyapariBId);
    const listedA = await summaryIdsOf(s.vyapariAId);
    for (const c of now) {
      expect(listedB).toContain(c.id);
      expect(listedA).not.toContain(c.id);
    }
    expect(await pendingOf(s.vyapariAId, crateA)).toBe(before.aA);
    expect(await pendingOf(s.vyapariBId, crateA)).toBe(before.bA + 4);
    expect(await pendingOf(s.vyapariBId, crateB)).toBe(before.bB + 2);

    await cleanup([next.auctionTransactionId]);
    expect(await pendingOf(s.vyapariBId, crateA)).toBe(before.bA);
    expect(await pendingOf(s.vyapariBId, crateB)).toBe(before.bB);
  });

  it('crates split in Crate First Entry all move with a vyapari change', async () => {
    const before = {
      aA: await pendingOf(s.vyapariAId, crateA),
      aB: await pendingOf(s.vyapariAId, crateB),
      bA: await pendingOf(s.vyapariBId, crateA),
      bB: await pendingOf(s.vyapariBId, crateB),
    };
    const old = lot(s, { quantity: 5, crates: [{ crate_id: crateA, count: 5 }] });
    unwrap(await api.post('/auction', auctionBody(s, [old])));

    // the Edit Crates dialog's split: 5 x A -> 3 x A + 2 x B (PUT /crate/entry)
    const [entry] = await cratesOf(old.auctionTransactionId);
    unwrap(
      await api.put('/crate/entry', {
        id: entry.id,
        crates: [{ crate_id: crateA, count: 3 }, { crate_id: crateB, count: 2 }],
      })
    );
    const pieces = await cratesOf(old.auctionTransactionId);
    expect(split(pieces)).toEqual([`${crateA}x3`, `${crateB}x2`].sort()); // both pieces stay on the lot

    const next = lot(s, { quantity: 5, vyapariId: s.vyapariBId, replaces: old.auctionTransactionId });
    expect((await api.patch('/auction/edit-auction', editBody(s, [old.auctionTransactionId], [next]))).status).toBe(200);

    const moved = await cratesOf(next.auctionTransactionId);
    expect(moved.map((c) => c.id).sort()).toEqual(pieces.map((c) => c.id).sort()); // same rows, moved
    expect(split(moved)).toEqual([`${crateA}x3`, `${crateB}x2`].sort());
    expect(await cratesOf(old.auctionTransactionId)).toEqual([]);
    const listedB = await summaryIdsOf(s.vyapariBId);
    const listedA = await summaryIdsOf(s.vyapariAId);
    for (const c of moved) {
      expect(listedB).toContain(c.id);
      expect(listedA).not.toContain(c.id);
    }
    expect(await pendingOf(s.vyapariAId, crateA)).toBe(before.aA);
    expect(await pendingOf(s.vyapariAId, crateB)).toBe(before.aB);
    expect(await pendingOf(s.vyapariBId, crateA)).toBe(before.bA + 3);
    expect(await pendingOf(s.vyapariBId, crateB)).toBe(before.bB + 2);

    await cleanup([next.auctionTransactionId]);
  });

  it('the single-lot edit (Vyapari Bill) moves the crates and keeps a NAG lot without bags', async () => {
    const before = { a: await pendingOf(s.vyapariAId, crateA), b: await pendingOf(s.vyapariBId, crateA) };
    const old = lot(s, { quantity: 4, crates: [{ crate_id: crateA, count: 4 }] }); // no bag: a NAG line
    unwrap(await api.post('/auction', auctionBody(s, [old])));
    const rows = await cratesOf(old.auctionTransactionId);

    const newId = randomUUID();
    const edit = {
      auctionTransactionId: old.auctionTransactionId,
      newAuctionTransactionId: newId,
      vyapariId: s.vyapariBId,
      rate: 10,
      quantity: 4,
      bag: null,
      chungi: 0,
      bagWiseQuantity: [],
    };
    expect((await api.post('/auction/edit-auction-transaction', edit)).status).toBe(200);
    expect((await api.post('/auction/edit-auction-transaction', edit)).status).toBe(200); // retry

    const moved = await cratesOf(newId);
    expect(moved.map((c) => c.id).sort()).toEqual(rows.map((c) => c.id).sort()); // same rows, moved once
    expect(split(moved)).toEqual([`${crateA}x4`]);
    expect(await cratesOf(old.auctionTransactionId)).toEqual([]);
    const listedB = await summaryIdsOf(s.vyapariBId);
    const listedA = await summaryIdsOf(s.vyapariAId);
    for (const c of moved) {
      expect(listedB).toContain(c.id);
      expect(listedA).not.toContain(c.id);
    }
    expect(await pendingOf(s.vyapariAId, crateA)).toBe(before.a);
    expect(await pendingOf(s.vyapariBId, crateA)).toBe(before.b + 4);

    const txns = unwrap<any[]>(
      await api.get(`/auction/list-auction-transaction?startDate=${today()}&endDate=${today()}&deviceId=`)
    ) ?? [];
    const saved = txns.find((t) => t.auctionTransactionId === newId);
    expect(saved?.vyapariId ?? saved?.vyapari_id).toBe(s.vyapariBId);
    expect(saved?.bag).toBeNull(); // was turned into 0
    expect(Number(saved?.quantity)).toBe(4);

    await cleanup([newId]);
    expect(await pendingOf(s.vyapariBId, crateA)).toBe(before.b);
  });

  it('the single-lot edit still requires bag, and keeps a bag count as given', async () => {
    const old = lot(s, { quantity: 40, crates: [{ crate_id: crateA, count: 4 }] });
    unwrap(await api.post('/auction', auctionBody(s, [old])));
    const base = { auctionTransactionId: old.auctionTransactionId, vyapariId: s.vyapariAId, rate: 10, quantity: 40, chungi: 0 };
    expect((await api.post('/auction/edit-auction-transaction', base)).status).toBe(400); // bag missing

    const newId = randomUUID();
    expect((await api.post('/auction/edit-auction-transaction', { ...base, newAuctionTransactionId: newId, bag: 4 })).status).toBe(200);
    const txns = unwrap<any[]>(
      await api.get(`/auction/list-auction-transaction?startDate=${today()}&endDate=${today()}&deviceId=`)
    ) ?? [];
    expect(txns.find((t) => t.auctionTransactionId === newId)?.bag).toBe(4);
    expect(split(await cratesOf(newId))).toEqual([`${crateA}x4`]); // same vyapari: crates still follow the lot
    await cleanup([newId]);
  });

  it('the single-lot edit with crates (EDIT CRATES) replaces them on the new vyapari; a retry changes nothing', async () => {
    const before = {
      aA: await pendingOf(s.vyapariAId, crateA),
      bA: await pendingOf(s.vyapariBId, crateA),
      bB: await pendingOf(s.vyapariBId, crateB),
    };
    const old = lot(s, { quantity: 5, crates: [{ crate_id: crateA, count: 5 }] }); // a NAG line
    unwrap(await api.post('/auction', auctionBody(s, [old])));
    const [oldRow] = await cratesOf(old.auctionTransactionId);

    const newId = randomUUID();
    const edit = {
      auctionTransactionId: old.auctionTransactionId,
      newAuctionTransactionId: newId,
      vyapariId: s.vyapariBId,
      rate: 10,
      quantity: 5,
      bag: null,
      chungi: 0,
      bagWiseQuantity: [],
      // a 0 count writes no row
      crates: [{ crate_id: crateA, count: 3 }, { crate_id: crateB, count: 2 }, { crate_id: crateB, count: 0 }],
    };
    expect((await api.post('/auction/edit-auction-transaction', edit)).status).toBe(200);
    expect((await api.post('/auction/edit-auction-transaction', edit)).status).toBe(200); // retry

    const now = await cratesOf(newId);
    expect(split(now)).toEqual([`${crateA}x3`, `${crateB}x2`].sort());
    expect(now.map((c) => c.id)).not.toContain(oldRow.id); // new rows, the old one is gone
    expect(await cratesOf(old.auctionTransactionId)).toEqual([]);
    const listedB = await summaryIdsOf(s.vyapariBId);
    const listedA = await summaryIdsOf(s.vyapariAId);
    for (const c of now) {
      expect(listedB).toContain(c.id);
      expect(listedA).not.toContain(c.id);
    }
    expect(await pendingOf(s.vyapariAId, crateA)).toBe(before.aA);
    expect(await pendingOf(s.vyapariBId, crateA)).toBe(before.bA + 3);
    expect(await pendingOf(s.vyapariBId, crateB)).toBe(before.bB + 2);

    // a bad split is refused before anything is saved
    const bad = await api.post('/auction/edit-auction-transaction', {
      ...edit,
      auctionTransactionId: newId,
      newAuctionTransactionId: randomUUID(),
      crates: [{ crate_id: crateA, count: -1 }],
    });
    expect(bad.status).toBe(400);
    expect(split(await cratesOf(newId))).toEqual([`${crateA}x3`, `${crateB}x2`].sort());

    await cleanup([newId]);
    expect(await pendingOf(s.vyapariBId, crateA)).toBe(before.bA);
    expect(await pendingOf(s.vyapariBId, crateB)).toBe(before.bB);
  });

  it('a deleted lot keeps its crates unless the admin asked to delete them', async () => {
    const keep = lot(s, { quantity: 2, crates: [{ crate_id: crateA, count: 2 }] });
    const drop = lot(s, { quantity: 3, crates: [{ crate_id: crateA, count: 3 }] });
    unwrap(await api.post('/auction', auctionBody(s, [keep, drop])));

    const r = await api.patch(
      '/auction/edit-auction',
      editBody(s, [keep.auctionTransactionId, drop.auctionTransactionId], [], [drop.auctionTransactionId])
    );
    expect(r.status).toBe(200);
    expect(await cratesOf(drop.auctionTransactionId)).toEqual([]);
    expect(split(await cratesOf(keep.auctionTransactionId))).toEqual([`${crateA}x2`]);

    // the kept rows are on a deleted lot now; remove them directly
    for (const c of await cratesOf(keep.auctionTransactionId)) {
      unwrap(await api.put('/crate/entry', { id: c.id, crate_id: c.crate_id, count: 0 }));
    }
  });

  it('refuses a line that replaces a lot not being edited', async () => {
    const old = lot(s, { quantity: 1 });
    unwrap(await api.post('/auction', auctionBody(s, [old])));
    const stray = lot(s, { quantity: 1, replaces: randomUUID() });
    const r = await api.patch('/auction/edit-auction', editBody(s, [old.auctionTransactionId], [stray]));
    expect(r.status).toBe(400);
    await cleanup([old.auctionTransactionId]);
  });
});
