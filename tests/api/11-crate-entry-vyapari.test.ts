import { randomUUID } from 'node:crypto';
import { beforeAll, describe, expect, it } from 'vitest';
import { api, unwrap, today } from './helpers/client';
import { owed } from './helpers/party';
import { getSeed, NAMES, Seed } from './helpers/seed';

// db/crate_entry_vyapari.sql: a crate entry can be with another vyapari than the
// one its lot is billed to (a cash sale billed to an internal "N" account).
// PUT /crate/entry with vyapariId moves the crates and no money, and editing
// the lot afterwards leaves them where they were put.
//
// In these tests A stands for the internal account and B for the real vyapari.

interface LotCrate {
  id: number;
  crate_id: number;
  crate_count: number;
  vyapari_id: string;
  vyapari_name: string;
}

describe('crates with another vyapari than their lot', () => {
  let s: Seed;
  let typeA: number;
  let typeB: number;

  beforeAll(async () => {
    s = await getSeed();
    const crates = unwrap<any[]>(await api.get('/crate')) ?? [];
    expect(crates.length).toBeGreaterThanOrEqual(2);
    [typeA, typeB] = crates.map((c) => Number(c.id));
  });

  const auction = (lots: any[]) => [
    { auctionId: randomUUID(), kisanId: s.kisanId, itemId: s.itemId, auctionDate: `${today()}T12:00:00`, buyItems: lots },
  ];

  // a lot billed to A, with `count` crates of one type; returns its id
  const sell = async (count: number): Promise<string> => {
    const id = randomUUID();
    const line = {
      auctionTransactionId: id, vyapariId: s.vyapariAId, rate: 10, quantity: count, chungi: 0,
      crates: [{ crate_id: typeA, count }],
    };
    unwrap(await api.post('/auction', auction([line])));
    return id;
  };

  const cratesOf = async (lotId: string): Promise<LotCrate[]> =>
    unwrap<LotCrate[]>(await api.get(`/crate/by-lots?ids=${lotId}`)) ?? [];
  const held = async (lotId: string) =>
    (await cratesOf(lotId)).map((c) => `${c.vyapari_id === s.vyapariBId ? 'B' : 'A'}:${c.crate_id}x${c.crate_count}`).sort();

  const putEntry = (id: number, body: object) => api.put('/crate/entry', { id, ...body });
  const moveToB = async (lotId: string) => {
    for (const c of await cratesOf(lotId)) {
      unwrap(await putEntry(c.id, { vyapariId: s.vyapariBId, crate_id: c.crate_id, count: c.crate_count }));
    }
  };

  // Auction Entry's edit and Vyapari Bill's edit of one lot; return the new lot id
  const editInAuctionEntry = (lotId: string, newId: string, change: object) =>
    api.patch('/auction/edit-auction', {
      deleteAuctionTransactionDto: { auctionTransactionIds: [lotId] },
      addAuctionDtos: auction([
        { auctionTransactionId: newId, replacesAuctionTransactionId: lotId, vyapariId: s.vyapariAId, rate: 12, quantity: 5, chungi: 0, ...change },
      ]),
    });
  const editInVyapariBill = (lotId: string, newId: string, change: object) =>
    api.post('/auction/edit-auction-transaction', {
      auctionTransactionId: lotId, newAuctionTransactionId: newId, vyapariId: s.vyapariAId,
      rate: 12, quantity: 5, bag: null, chungi: 0, bagWiseQuantity: [], ...change,
    });
  const EDITS = [
    ['Auction Entry', editInAuctionEntry],
    ['Vyapari Bill', editInVyapariBill],
  ] as const;

  // removes the lots, their money and their crates
  const cleanup = async (ids: string[]) =>
    unwrap(
      await api.patch('/auction/edit-auction', {
        deleteAuctionTransactionDto: { auctionTransactionIds: ids },
        addAuctionDtos: [],
        deleteCratesOfAuctionTransactionIds: ids,
      })
    );

  const pending = async (vyapariId: string, crateId: number): Promise<number> => {
    const rows = unwrap<any[]>(await api.get(`/crate/pending-crates?p_vyapari_id=${vyapariId}`)) ?? [];
    return Number(rows.find((r) => Number(r.crate_id) === crateId)?.pending_count ?? 0);
  };
  // the entry as Crate First Entry lists it, with the vyapari it is listed under
  const listed = async (entryId: number) => {
    const rows = unwrap<any[]>(await api.get(`/crate/summary?p_date=${today()}`)) ?? [];
    return rows
      .flatMap((r) => r.crates.flatMap((c: any) => c.entries.map((e: any) => ({ ...e, under: r.vyapari_id }))))
      .filter((e) => Number(e.id) === entryId);
  };

  it('moves the crates to the other vyapari and no money', async () => {
    const before = {
      owedA: await owed(s.vyapariAId), owedB: await owed(s.vyapariBId),
      cratesA: await pending(s.vyapariAId, typeA), cratesB: await pending(s.vyapariBId, typeA),
    };
    const lotId = await sell(5); // 5 x 10 = 50
    const [entry] = await cratesOf(lotId);

    // the list says which lot the entry is, so entries of one vyapari can be told apart
    const lotOfEntry = { kisan_name: NAMES.kisan, item_name: NAMES.item, billed_vyapari_id: s.vyapariAId, billed_vyapari_name: NAMES.vyapariA };
    expect(await listed(entry.id)).toEqual([expect.objectContaining({ under: s.vyapariAId, count: 5, ...lotOfEntry })]);

    const saved = unwrap<any>(await putEntry(entry.id, { vyapariId: s.vyapariBId, crates: [{ crate_id: typeA, count: 5 }] }));
    expect(saved).toMatchObject({ id: entry.id, vyapari_id: s.vyapariBId, vyapari_name: NAMES.vyapariB, count: 5 });

    expect(await pending(s.vyapariAId, typeA)).toBe(before.cratesA);
    expect(await pending(s.vyapariBId, typeA)).toBe(before.cratesB + 5);
    expect(await owed(s.vyapariAId)).toBeCloseTo(before.owedA + 50, 2); // still A's sale
    expect(await owed(s.vyapariBId)).toBeCloseTo(before.owedB, 2);
    // now listed under B only, still naming the vyapari on the bill
    expect(await listed(entry.id)).toEqual([expect.objectContaining({ under: s.vyapariBId, count: 5, ...lotOfEntry })]);
    expect(await cratesOf(lotId)).toEqual([
      expect.objectContaining({ vyapari_id: s.vyapariBId, vyapari_name: NAMES.vyapariB, billed_vyapari_id: s.vyapariAId }),
    ]);

    // an edit that names no vyapari leaves the crates with B
    unwrap(await putEntry(entry.id, { crate_id: typeB, count: 5 }));
    expect(await held(lotId)).toEqual([`B:${typeB}x5`]);

    await cleanup([lotId]);
    expect(await pending(s.vyapariBId, typeA)).toBe(before.cratesB);
    expect(await owed(s.vyapariAId)).toBeCloseTo(before.owedA, 2);
  });

  it('moves every piece when the entry is split in the same edit', async () => {
    const lotId = await sell(5);
    const [entry] = await cratesOf(lotId);
    unwrap(await putEntry(entry.id, { vyapariId: s.vyapariBId, crates: [{ crate_id: typeA, count: 3 }, { crate_id: typeB, count: 2 }] }));
    expect(await held(lotId)).toEqual([`B:${typeA}x3`, `B:${typeB}x2`].sort());
    await cleanup([lotId]);
  });

  it('refuses an unknown vyapari, a kisan and an empty id, and changes nothing', async () => {
    const lotId = await sell(5);
    const [entry] = await cratesOf(lotId);
    for (const vyapariId of ['NO_SUCH_PARTY', s.kisanId, '', '  ']) {
      const r = await putEntry(entry.id, { vyapariId, crates: [{ crate_id: typeB, count: 5 }] });
      expect(r.status, `vyapariId "${vyapariId}"`).toBe(400);
    }
    expect(await held(lotId)).toEqual([`A:${typeA}x5`]);
    await cleanup([lotId]);
  });

  describe.each(EDITS)('a later edit of the lot in %s', (_screen, edit) => {
    it('keeps moved crates with B when the rate is corrected', async () => {
      const before = { owedA: await owed(s.vyapariAId), owedB: await owed(s.vyapariBId) };
      const lotId = await sell(5);
      await moveToB(lotId);
      const newId = randomUUID();
      expect((await edit(lotId, newId, {})).status).toBe(200);
      expect((await edit(lotId, newId, {})).status).toBe(200); // retry
      expect(await held(newId)).toEqual([`B:${typeA}x5`]);
      expect(await owed(s.vyapariAId)).toBeCloseTo(before.owedA + 60, 2); // 5 x 12, still A's
      expect(await owed(s.vyapariBId)).toBeCloseTo(before.owedB, 2);
      await cleanup([newId]);
    });

    it('gives the new crates of EDIT CRATES to B too', async () => {
      const lotId = await sell(5);
      await moveToB(lotId);
      const newId = randomUUID();
      expect((await edit(lotId, newId, { crates: [{ crate_id: typeA, count: 4 }, { crate_id: typeB, count: 1 }] })).status).toBe(200);
      expect(await held(newId)).toEqual([`B:${typeA}x4`, `B:${typeB}x1`].sort());
      await cleanup([newId]);
    });

    it('moves the crates with the lot again once the lot is billed to B', async () => {
      const lotId = await sell(5);
      await moveToB(lotId);
      const billedToB = randomUUID();
      expect((await edit(lotId, billedToB, { vyapariId: s.vyapariBId })).status).toBe(200);
      expect(await held(billedToB)).toEqual([`B:${typeA}x5`]);
      const backToA = randomUUID();
      expect((await edit(billedToB, backToA, {})).status).toBe(200);
      expect(await held(backToA)).toEqual([`A:${typeA}x5`]);
      await cleanup([backToA]);
    });

    it('keeps crates shared by two vyaparis apart, and refuses new crates for such a lot', async () => {
      const lotId = await sell(5);
      const [entry] = await cratesOf(lotId);
      // the buyers took 3 and 2 of the same type: split, then move one piece
      unwrap(await putEntry(entry.id, { crates: [{ crate_id: typeA, count: 3 }, { crate_id: typeA, count: 2 }] }));
      const second = (await cratesOf(lotId)).find((c) => c.id !== entry.id)!;
      unwrap(await putEntry(second.id, { vyapariId: s.vyapariBId, crate_id: typeA, count: 2 }));
      const shared = [`A:${typeA}x3`, `B:${typeA}x2`];
      expect(await held(lotId)).toEqual(shared);

      const owedA = await owed(s.vyapariAId);
      const refused = await edit(lotId, randomUUID(), { crates: [{ crate_id: typeB, count: 5 }] });
      expect(refused.status).toBe(400);
      expect(refused.body.responseMessage).toContain(`shared by ${NAMES.vyapariA}, ${NAMES.vyapariB}`);
      expect(await held(lotId)).toEqual(shared); // the lot, its money and its crates are as they were
      expect(await owed(s.vyapariAId)).toBeCloseTo(owedA, 2);

      const newId = randomUUID();
      expect((await edit(lotId, newId, {})).status).toBe(200);
      expect(await held(newId)).toEqual(shared);
      await cleanup([newId]);
    });
  });
});
