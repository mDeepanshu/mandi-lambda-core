import { APIGatewayProxyEventV2, Context } from 'aws-lambda';
import { gzipIfLarge } from '../common/compress';
import { handleError } from '../common/error';
import { initLogger, logger } from '../common/logger';
import { route } from './routes';

// Routes whose responses are gzipped (see common/compress.ts). Only the office
// app's ledger SYNC batches for now: ~1.4 MB of JSON per 100 vyaparis, ~0.1 MB
// gzipped.
const GZIP_PATHS = new Set(['/vyapari/ledger-list']);

export const handler = async (event: APIGatewayProxyEventV2, context: Context) => {
  initLogger(context);
  const start = Date.now();
  const { method, path } = event.requestContext.http;

  // who: the device and the app (origin) behind every call
  logger.info('Request received', { method, path, deviceId: event.headers?.deviceid, origin: event.headers?.origin });
  logger.info('Request payload', { body: event.body, query: event.queryStringParameters });

  try {
    const response = await route(event);
    logger.info('Request completed', { method, path, statusCode: response.statusCode, durationMs: Date.now() - start });
    logger.info('Response body', { body: response.body });
    return GZIP_PATHS.has(path) ? gzipIfLarge(event, response) : response;
  } catch (e) {
    return handleError(e, 'Vyapari Lambda Error');
  }
};
