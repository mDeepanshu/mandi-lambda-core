import * as repo from './party.repo';
import { auditOwed } from '../common/owed-audit';
import { badRequest } from '../common/error';
import { logger } from '../common/logger';
import {
  CreatePartyBodySchemaType,
  UpdatePartyBodySchemaType,
  VasuliTransactionBodySchemaType,
} from './validation';
import { UploadPartyPhotoBodySchemaType } from './photo.validation';

export const createParty = (parties: CreatePartyBodySchemaType) =>
  auditOwed('party create', parties.map((p) => p.partyId), () => repo.createParties(parties));

// hmb's edit can set owed_amount
export const updateParty = (party: UpdatePartyBodySchemaType) =>
  auditOwed('party edit', [party.id as string | undefined], () => repo.updateParty(party));

// photoUrl is added here rather than in the legacy_* SQL, which is per-client
// and kept identical to the old server; old frontends just ignore the field.
export async function getPartyById(partyId: string) {
  const [party, photoPath] = await Promise.all([
    repo.fetchPartyById(partyId),
    repo.fetchPartyPhotoPath(partyId),
  ]);
  return { ...(party as Record<string, unknown>), photoUrl: repo.photoUrlFor(photoPath) };
}

export async function listAllParties(partyType?: 'KISAN' | 'VYAPARI') {
  const [parties, photoPaths] = await Promise.all([
    repo.fetchAllParties(partyType),
    repo.fetchPartyPhotoPaths(),
  ]);
  return ((parties ?? []) as Record<string, unknown>[]).map((p) => ({
    ...p,
    photoUrl: repo.photoUrlFor(photoPaths.get(p.partyId as string)),
  }));
}

// ---- profile photos ----

const MAX_PHOTO_BYTES = 200 * 1024;

// Trust the bytes, not a client-sent type: sniff the file signature.
function photoTypeOf(bytes: Buffer): { contentType: string; ext: string } | null {
  if (bytes.length > 3 && bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff)
    return { contentType: 'image/jpeg', ext: 'jpg' };
  if (bytes.length > 8 && bytes.subarray(0, 8).equals(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])))
    return { contentType: 'image/png', ext: 'png' };
  if (bytes.length > 12 && bytes.toString('ascii', 0, 4) === 'RIFF' && bytes.toString('ascii', 8, 12) === 'WEBP')
    return { contentType: 'image/webp', ext: 'webp' };
  return null;
}

function decodePhoto(image: string): Buffer {
  const base64 = image.replace(/^data:[^;,]*;base64,/, '').replace(/\s/g, '');
  if (!/^[A-Za-z0-9+/]+={0,2}$/.test(base64)) throw badRequest('image must be base64');
  return Buffer.from(base64, 'base64');
}

export async function uploadPartyPhoto({ partyId, image }: UploadPartyPhotoBodySchemaType) {
  const bytes = decodePhoto(image);
  if (bytes.length > MAX_PHOTO_BYTES)
    throw badRequest(`image is ${Math.ceil(bytes.length / 1024)} KB; compress it to under 200 KB`);
  const type = photoTypeOf(bytes);
  if (!type) throw badRequest('image must be a JPEG, PNG or WebP');

  const oldPath = await repo.fetchPartyPhotoPath(partyId); // 404s an unknown party before any upload
  const safeId = partyId.replace(/[^A-Za-z0-9_-]/g, '_');
  const newPath = `${safeId}/${Date.now()}.${type.ext}`;

  await repo.uploadPartyPhoto(newPath, bytes, type.contentType);
  try {
    await repo.editPartyPhotoPath(partyId, newPath);
  } catch (e) {
    await repo.deletePartyPhotoFile(newPath); // don't strand the file
    throw e;
  }
  if (oldPath && oldPath !== newPath) await repo.deletePartyPhotoFile(oldPath);

  logger.info('Party photo saved', { partyId, photoPath: newPath, bytes: bytes.length });
  return { partyId, photoUrl: repo.photoUrlFor(newPath) };
}

// Idempotent: removing a photo that isn't there is still a success
export async function deletePartyPhoto(partyId: string) {
  const oldPath = await repo.fetchPartyPhotoPath(partyId);
  if (oldPath) {
    await repo.editPartyPhotoPath(partyId, null);
    await repo.deletePartyPhotoFile(oldPath);
  }
  logger.info('Party photo removed', { partyId, photoPath: oldPath });
  return { partyId, photoUrl: null };
}

export const validatePartyCode = (
  mobileNumber: string,
  partyCode?: string,
  idNo?: number
) =>
  repo.validatePartyCode(mobileNumber, partyCode, idNo);

export const vasuliTransaction = (
  transactions: VasuliTransactionBodySchemaType,
  confirmDuplicate: boolean
) =>
  auditOwed('vasuli insert', transactions.map((t) => t.vyapariId), () =>
    repo.insertVasulies(transactions, confirmDuplicate)
  );
