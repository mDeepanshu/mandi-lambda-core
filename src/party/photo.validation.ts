import { z } from 'zod';

// Kept out of validation.ts on purpose: the vyapari Lambda imports that file,
// and esbuild can't tree-shake zod schema constructors, so anything added there
// lands in (and redeploys) the vyapari bundle too.

const nonEmptyString = z.string().trim().min(1);

// image: base64 of the phone-compressed photo, with or without a
// "data:image/...;base64," prefix. The service checks the decoded bytes (≤ 200
// KB, JPEG/PNG/WebP); this cap only stops a huge body before it is decoded.
export const uploadPartyPhotoBodySchema = z.object({
  partyId: nonEmptyString,
  image: nonEmptyString.max(300_000, 'image is too large; compress it to under 200 KB'),
});

export const deletePartyPhotoQuerySchema = z.object({
  partyId: nonEmptyString,
});

export type UploadPartyPhotoBodySchemaType = z.infer<typeof uploadPartyPhotoBodySchema>;
