import { z } from 'zod';

const nonEmptyString = z.string().trim().min(1);
const dateString = z.string().regex(/^\d{4}-\d{2}-\d{2}$/, 'Date must be in YYYY-MM-DD format');

export const createCrateBodySchema = z
  .object({
    crateName: nonEmptyString,
    total: z.coerce.number(),
    closingAmount: z.coerce.number(),
  })
  .passthrough();

export const crateDateQuerySchema = z.object({
  p_date: dateString,
});

// GET /crate/by-lots?ids=<uuid>,<uuid>: auction lots (auction_transaction ids)
// whose crates the auction edit dialog shows. Capped like one edit's lots.
export const cratesByLotsQuerySchema = z.object({
  ids: z
    .string()
    .transform((v) => v.split(',').map((s) => s.trim()).filter(Boolean))
    .pipe(z.array(z.uuid()).min(1).max(200)),
});

export const crateLedgerQuerySchema = z.object({
  p_from_date: dateString,
  p_to_date: dateString,
  p_vyapari_id: nonEmptyString,
});

export const pendingCratesQuerySchema = z.object({
  p_vyapari_id: nonEmptyString,
});

export const crateReturnBodySchema = z
  .object({
    vyapariId: nonEmptyString,
    date: dateString,
    crates: z
      .array(
        z.object({
          crate_id: z.coerce.number().int().positive(),
          count: z.coerce.number().int().positive(),
        })
      )
      .min(1),
  })
  .passthrough();

export const crateIssueBodySchema = crateReturnBodySchema;

export const editCrateSummaryBodySchema = z
  .object({
    vyapariId: nonEmptyString,
    date: dateString,
    crates: z
      .array(
        z.object({
          crate_id: z.coerce.number().int().positive(),
          // absolute final total for this crate on this date; replaces the
          // crate's manual entries with one, 0 removes them
          count: z.coerce.number().int().min(0),
        })
      )
      .min(1)
      .refine(
        (crates) => new Set(crates.map((c) => c.crate_id)).size === crates.length,
        'crate_id must be unique'
      ),
  })
  .passthrough();

export const editCrateVasuliBodySchema = editCrateSummaryBodySchema
  .extend({
    // present only when reassigning the entry to a different vyapari
    newVyapariId: nonEmptyString.optional(),
    // re-sent as true after the client confirms the 409 merge preview
    confirmMerge: z.coerce.boolean().optional(),
  })
  .refine(
    (b) => b.newVyapariId !== b.vyapariId,
    { message: 'newVyapariId must differ from vyapariId', path: ['newVyapariId'] }
  )
  .refine(
    (b) => !b.confirmMerge || !!b.newVyapariId,
    { message: 'confirmMerge is only valid with newVyapariId', path: ['confirmMerge'] }
  );

export const editCrateAuctionEntryBodySchema = z
  .object({
    id: z.coerce.number().int().positive(),
    crate_id: z.coerce.number().int().positive(),
    // absolute new count for this entry; 0 deletes it
    count: z.coerce.number().int().min(0),
  })
  .passthrough();

const crateEntryLineSchema = z.object({
  crate_id: z.coerce.number().int().positive(),
  // absolute count, positive for returns too; 0 drops the line
  count: z.coerce.number().int().min(0).max(32767),
});

// Any entry (manual or auction, issue or return). Either {id, crate_id, count}
// or {id, crates: [...]} to split the entry across crate types; normalized to
// {id, vyapariId, crates} for the RPC.
export const editCrateEntryBodySchema = z
  .object({
    id: z.coerce.number().int().positive(),
    // who has the crates after the edit; left out, the entry stays where it is
    vyapariId: nonEmptyString.optional(),
    crate_id: z.coerce.number().int().positive().optional(),
    count: z.coerce.number().int().min(0).max(32767).optional(),
    crates: z.array(crateEntryLineSchema).min(1).optional(),
  })
  .passthrough()
  .refine(
    (b) => (b.crates !== undefined) !== (b.crate_id !== undefined || b.count !== undefined),
    'Send either crates, or crate_id and count'
  )
  .refine(
    (b) => b.crates !== undefined || (b.crate_id !== undefined && b.count !== undefined),
    { message: 'crate_id and count are both required', path: ['crate_id'] }
  )
  .transform((b) => ({
    id: b.id,
    vyapariId: b.vyapariId,
    crates: b.crates ?? [{ crate_id: b.crate_id as number, count: b.count as number }],
  }));

