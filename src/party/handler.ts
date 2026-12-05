import { APIGatewayProxyEventV2, Context } from 'aws-lambda';
import { handleError } from '../common/error';
import { initLogger, logger } from '../common/logger';
import { route } from './routes';

export const handler = async (event: APIGatewayProxyEventV2, context: Context) => {
  initLogger(context);
  const start = Date.now();
  const { method, path } = event.requestContext.http;

  // who: the device and the app (origin) behind every call
  logger.info('Request received', { method, path, deviceId: event.headers?.deviceid, origin: event.headers?.origin });
  // a photo upload is ~30 KB of base64 — log its size, not the bytes
  const isPhoto = path === '/party/photo';
  logger.info('Request payload', {
    body: isPhoto ? `<${event.body?.length ?? 0} chars>` : event.body,
    query: event.queryStringParameters,
  });

  try {
    const response = await route(event);
    logger.info('Request completed', { method, path, statusCode: response.statusCode, durationMs: Date.now() - start });
    logger.info('Response body', { body: response.body });
    return response;
  } catch (err) {
    return handleError(err, 'Party Lambda Error');
  }
};
