import { supabase } from '../common/supabase';
import { logger } from '../common/logger';
import { conflict, notFound } from '../common/error';
import {
  CreatePartyBodySchemaType,
  UpdatePartyBodySchemaType,
  VasuliTransactionBodySchemaType,
} from './validation';
import { LegacyResult } from './party.models';

// The legacy_* functions (db/legacy_parity_api.sql) reproduce the old Spring
// server's party endpoints exactly; see that file for the per-field rules.

export async function createParties(parties: CreatePartyBodySchemaType) {
  logger.debug('RPC: legacy_create_parties', { count: parties.length });
  const { data, error } = await supabase.rpc('legacy_create_parties', { p_payload: parties });
  if (error) {
    if (error.code === '23505') throw conflict('A party with this partyId already exists');
    throw error;
  }
  return data;
}

export async function updateParty(party: UpdatePartyBodySchemaType): Promise<LegacyResult> {
  logger.debug('RPC: legacy_update_party', { partyId: party.id });
  const { data, error } = await supabase.rpc('legacy_update_party', { p: party });
  if (error) throw error;
  return data as LegacyResult;
}

export async function fetchPartyById(partyId: string) {
  logger.debug('RPC: legacy_party_entity', { partyId });
  const { data, error } = await supabase.rpc('legacy_party_entity', { p_party_id: partyId });
  if (error) throw error;
  if (data == null) throw notFound(`Party ${partyId} not found`);
  return data;
}

export async function fetchAllParties(partyType?: 'KISAN' | 'VYAPARI') {
  logger.debug('RPC: legacy_list_parties', { partyType });
  const { data, error } = await supabase.rpc('legacy_list_parties', {
    p_party_type: partyType === 'KISAN' ? 0 : partyType === 'VYAPARI' ? 1 : null,
  });
  if (error) throw error;
  return data;
}

export async function validatePartyCode(
  mobileNumber: string,
  partyCode?: string,
  idNo?: number
) {
  logger.debug('Table: party select by contact', { mobileNumber });
  let query = supabase
    .from('party')
    .select('*')
    .eq('contact', mobileNumber);

  if (partyCode) query = query.eq('party_code', partyCode);
  if (idNo) query = query.eq('id_no', idNo);

  const { data, error } = await query;
  if (error) throw error;
  return data;
}

// ---- profile photos (db/party_photo.sql) ----

export const PARTY_PHOTO_BUCKET = 'party-photos';

export function photoUrlFor(photoPath: string | null | undefined): string | null {
  if (!photoPath) return null;
  return supabase.storage.from(PARTY_PHOTO_BUCKET).getPublicUrl(photoPath).data.publicUrl;
}

// The party's current photo key (null = none); 404 when the party is missing
export async function fetchPartyPhotoPath(partyId: string): Promise<string | null> {
  logger.debug('Table: party select photo_path', { partyId });
  const { data, error } = await supabase
    .from('party')
    .select('photo_path')
    .eq('party_id', partyId)
    .maybeSingle();
  if (error) throw error;
  if (!data) throw notFound(`Party ${partyId} not found`);
  return data.photo_path ?? null;
}

// partyId → photo key for every party that has a photo. Paged, because
// PostgREST caps a plain select at 1000 rows.
export async function fetchPartyPhotoPaths(): Promise<Map<string, string>> {
  logger.debug('Table: party select photo paths');
  const PAGE = 1000;
  const paths = new Map<string, string>();
  for (let from = 0; ; from += PAGE) {
    const { data, error } = await supabase
      .from('party')
      .select('party_id, photo_path')
      .not('photo_path', 'is', null)
      .order('party_id')
      .range(from, from + PAGE - 1);
    if (error) throw error;
    for (const row of data ?? []) paths.set(row.party_id, row.photo_path);
    if (!data || data.length < PAGE) return paths;
  }
}

// A fresh key per upload, never overwritten: the one-year Cache-Control is
// only safe because a changed photo is a different URL.
export async function uploadPartyPhoto(photoPath: string, bytes: Buffer, contentType: string): Promise<void> {
  logger.debug('Storage: party photo upload', { photoPath, bytes: bytes.length });
  const { error } = await supabase.storage
    .from(PARTY_PHOTO_BUCKET)
    .upload(photoPath, bytes, { contentType, upsert: false, cacheControl: '31536000' });
  if (error) throw error;
}

export async function editPartyPhotoPath(partyId: string, photoPath: string | null): Promise<void> {
  logger.debug('Table: party update photo_path', { partyId, photoPath });
  const { data, error } = await supabase
    .from('party')
    .update({ photo_path: photoPath })
    .eq('party_id', partyId)
    .select('party_id');
  if (error) throw error;
  if (!data?.length) throw notFound(`Party ${partyId} not found`);
}

// Best-effort: a leftover file only costs a few KB, so a failed delete must not
// fail the request that already saved the party's new state.
export async function deletePartyPhotoFile(photoPath: string): Promise<void> {
  logger.debug('Storage: party photo delete', { photoPath });
  const { error } = await supabase.storage.from(PARTY_PHOTO_BUCKET).remove([photoPath]);
  if (error) logger.warn('Party photo file not deleted', { photoPath, error: error.message });
}

// Atomic in the RPC: the duplicate check, every insert and each vyapari's
// owed_amount. {code: 400, body: warning} when an unconfirmed duplicate stops
// it, else {code: 200, body: [{ id, vyapariId, amount }]} in request order.
export async function insertVasulies(
  transactions: VasuliTransactionBodySchemaType,
  confirmDuplicate: boolean
): Promise<LegacyResult> {
  logger.debug('RPC: legacy_insert_vasulies', { count: transactions.length, confirmDuplicate });
  const { data, error } = await supabase.rpc('legacy_insert_vasulies', {
    p_payload: transactions,
    p_confirm_duplicate: confirmDuplicate,
  });
  if (error) throw error;
  return data as LegacyResult;
}
