import { APIGatewayProxyEventV2 } from 'aws-lambda';
import { gzipSync } from 'zlib';
import { logger } from './logger';

// HTTP API does not compress responses, so a handler opts in per route by
// passing its response through here. The body is gzipped only when the caller
// accepts gzip (browsers always do; a script that doesn't gets plain JSON) and
// is big enough for compression to pay off.
const MIN_BYTES = 10 * 1024;

export function gzipIfLarge<T extends { body?: string; headers?: Record<string, string> }>(
  event: APIGatewayProxyEventV2,
  response: T
): T & { isBase64Encoded?: boolean } {
  const acceptsGzip = /\bgzip\b/i.test(event.headers?.['accept-encoding'] ?? '');
  if (!acceptsGzip || typeof response.body !== 'string') return response;

  const bytes = Buffer.byteLength(response.body);
  if (bytes < MIN_BYTES) return response;

  const start = Date.now();
  const gzipped = gzipSync(response.body);
  logger.info('Response compressed', { bytes, gzipBytes: gzipped.length, ms: Date.now() - start });

  return {
    ...response,
    headers: { ...response.headers, 'Content-Encoding': 'gzip', Vary: 'Accept-Encoding' },
    body: gzipped.toString('base64'),
    isBase64Encoded: true,
  };
}
