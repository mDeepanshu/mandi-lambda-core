import type { AWS } from '@serverless/typescript';
import { readFileSync } from 'fs';
import { resolve } from 'path';

// Supabase credentials live in .env (gitignored), never in this file — they are
// secrets and GitHub push protection rejects them. Copy .env.example to .env.
const loadEnv = (): Record<string, string> => {
  try {
    const raw = readFileSync(resolve(__dirname, '.env'), 'utf-8');
    return Object.fromEntries(
      raw
        .split(/\r?\n/)
        .map((line) => line.trim())
        .filter((line) => line && !line.startsWith('#'))
        .map((line) => {
          const eq = line.indexOf('=');
          return [line.slice(0, eq).trim(), line.slice(eq + 1).trim()];
        })
        .filter(([key]) => key)
    );
  } catch {
    return {};
  }
};

const fileEnv = loadEnv();

const supabaseFor = (stage: string) => {
  const suffix = stage.toUpperCase();
  const url = process.env[`SUPABASE_URL_${suffix}`] ?? fileEnv[`SUPABASE_URL_${suffix}`];
  const key = process.env[`SUPABASE_KEY_${suffix}`] ?? fileEnv[`SUPABASE_KEY_${suffix}`];
  if (!url || !key) {
    throw new Error(
      `Missing SUPABASE_URL_${suffix} / SUPABASE_KEY_${suffix}. ` +
        'Copy .env.example to .env and fill in the values for this stage.'
    );
  }
  return { url, key };
};

const stageArg = process.argv.includes('--stage')
  ? process.argv[process.argv.indexOf('--stage') + 1]
  : 'dev';

// WhatsApp Cloud API credentials for /vyapari/notify-vasuli, from .env. Each
// client can have its own sender (WHATSAPP_API_TOKEN_HIS / _HMB ...); the
// unsuffixed name is the shared fallback. Unset = the endpoint answers with an
// error string and sends nothing, so a stage without WhatsApp still deploys.
const whatsappEnv = (name: string) => {
  const staged = `${name}_${stageArg.toUpperCase()}`;
  return process.env[staged] ?? fileEnv[staged] ?? process.env[name] ?? fileEnv[name] ?? '';
};

// Each list holds ONLY that client's own sites. A site in the other client's
// list lets a mis-wired frontend read or write the wrong mandi's data with no
// error, so never share an origin between hmb and his.
const originsByStage: Record<string, string[]> = {
  hmb: [
    'https://auction-hmb.make73.com',
    'https://hmb-auction.make73.com',
    'https://hmb-application.make73.com',
    'https://mandi-hmb.make73.com',
    // HMB Vyapari app (Firebase Hosting site hmb-vyapari + planned custom domain)
    'https://hmb-vyapari.web.app',
    'https://hmb-vyapari.firebaseapp.com',
    'https://hmb-vyapari.make73.com',
    // HMB crate app (Firebase Hosting site hmb-crate, project hmb-crate)
    'https://hmb-crate.web.app',
    'https://hmb-crate.firebaseapp.com',
    'https://hmb-crate.make73.com',
  ],
  his: [
    'https://cratehis.make73.com',
    'https://hiskisanbill.make73.com',
    'https://mandiauction.make73.com',
    'https://his-application.make73.com',
    // his main app (Vercel prod): old server + his lambda (party list, crate)
    'https://mandiapplication.make73.com',
    // HIS Vyapari app (Vercel)
    'https://mva.make73.com',
    'https://mandi-vyapari.vercel.app',
  ],
};

const allowedOrigins = originsByStage[stageArg] ?? ['*'];

// The old server's mirror sends its edit/delete lookups and mark-validated
// calls without a deviceid header (lambda.mirror.device-id is unset on both
// App Runner services), so his/hmb accept a missing header until cutover.
// Present-but-unapproved devices are rejected everywhere. Remove at cutover.
const auctionDeviceHeaderOptional = stageArg === 'his' || stageArg === 'hmb';

const serverlessConfiguration: AWS = {
  service: 'mandi-lambda-core',
  frameworkVersion: '4',

  // ❌ removed serverless-esbuild (now built-in)
  plugins: ['serverless-offline'],

  provider: {
    name: 'aws',
    runtime: 'nodejs20.x',
    region: 'ap-south-1',
    stage: '${opt:stage, "dev"}',

    apiGateway: {
      minimumCompressionSize: 1024,
      shouldStartNameWithService: true,
    },

    httpApi: {
      cors: {
        allowedOrigins,
        allowedHeaders: [
          'Content-Type',
          'Authorization',
          'X-Amz-Date',
          'X-Api-Key',
          'X-Amz-Security-Token',
          'deviceId',
          // Sent by the Vyapari app on /vyapari/ledger to hide non-validated entries
          'vyapariCode',
        ],
        allowedMethods: ['OPTIONS', 'GET', 'POST', 'PUT', 'DELETE', 'PATCH'],
        allowCredentials: false,
      },
    },

    environment: {
      AWS_NODEJS_CONNECTION_REUSE_ENABLED: '1',
      NODE_OPTIONS: '--enable-source-maps --stack-trace-limit=1000',
      SUPABASE_URL: '${self:custom.supabase.${self:provider.stage}.url}',
      SUPABASE_KEY: '${self:custom.supabase.${self:provider.stage}.key}',
      LOG_LEVEL: '${opt:logLevel, "INFO"}',
      SERVICE_NAME: 'mandi-lambda-core',
      // Read from the deploy shell, NOT committed — the TTS alphabet is seeded
      // offline by `npm run seed:tts`, so the Lambda only needs this for the
      // rare on-demand render of a token that was never seeded.
      SARVAM_API_KEY: '${env:SARVAM_API_KEY, ""}',
    },
  },

  functions: {
    crate: {
      handler: 'src/crate/handler.handler',
      logRetentionInDays: 30,
      events: [
        { httpApi: { path: '/crate', method: 'get' } },
        { httpApi: { path: '/crate', method: 'post' } },
        { httpApi: { path: '/crate/{proxy+}', method: 'get' } },
        { httpApi: { path: '/crate/{proxy+}', method: 'post' } },
        { httpApi: { path: '/crate/{proxy+}', method: 'put' } },
      ],
    },
    party: {
      handler: 'src/party/handler.handler',
      logRetentionInDays: 30,
      events: [
        { httpApi: { path: '/party', method: 'post' } },
        { httpApi: { path: '/party', method: 'patch' } },
        { httpApi: { path: '/party/{proxy+}', method: 'get' } },
        { httpApi: { path: '/party/{proxy+}', method: 'post' } },
        { httpApi: { path: '/party/{proxy+}', method: 'put' } },
        { httpApi: { path: '/party/{proxy+}', method: 'delete' } },
      ],
    },
    item: {
      handler: 'src/item/handler.handler',
      logRetentionInDays: 30,
      events: [
        { httpApi: { path: '/item/{proxy+}', method: 'get' } },
        { httpApi: { path: '/item/{proxy+}', method: 'post' } },
        { httpApi: { path: '/listItems', method: 'get' } },
        { httpApi: { path: '/createItem', method: 'post' } },
        // the frontends' "add item" posts to the API root (old-server route)
        { httpApi: { path: '/', method: 'post' } },
      ],
    },
    kisan: {
      handler: 'src/kisan/handler.handler',
      logRetentionInDays: 30,
      events: [
        { httpApi: { path: '/kisan/{proxy+}', method: 'get' } },
        { httpApi: { path: '/kisan/{proxy+}', method: 'post' } },
      ],
    },
    device: {
      handler: 'src/device/handler.handler',
      logRetentionInDays: 30,
      events: [
        { httpApi: { path: '/device/{proxy+}', method: 'get' } },
        { httpApi: { path: '/device/{proxy+}', method: 'post' } },
        { httpApi: { path: '/device/{proxy+}', method: 'put' } },
      ],
    },
    vyapari: {
      handler: 'src/vyapari/handler.handler',
      logRetentionInDays: 30,
      // ledger-list batches for the frontend ledger cache sync (180 days x 100
      // vyaparis) take ~2-5.6s on his; a cold DB cache hit the 6s default.
      // HTTP API caps integrations at 30s.
      timeout: 29,
      environment: {
        WHATSAPP_API_TOKEN: whatsappEnv('WHATSAPP_API_TOKEN'),
        WHATSAPP_API_PHONE_CODE: whatsappEnv('WHATSAPP_API_PHONE_CODE'),
      },
      events: [
        { httpApi: { path: '/vyapari/{proxy+}', method: 'get' } },
        { httpApi: { path: '/vyapari/{proxy+}', method: 'post' } },
        { httpApi: { path: '/vyapari/{proxy+}', method: 'put' } },
      ],
    },
    auction: {
      handler: 'src/auction/handler.handler',
      logRetentionInDays: 30,
      // the 6s default timed out ~5% of his calls (cold DB cache on the day's
      // ledger/list); HTTP API caps integrations at 30s
      timeout: 29,
      environment: {
        AUCTION_DEVICE_HEADER_OPTIONAL: String(auctionDeviceHeaderOptional),
      },
      events: [
        { httpApi: { path: '/auction', method: 'post' } },
        { httpApi: { path: '/auction/{proxy+}', method: 'get' } },
        { httpApi: { path: '/auction/{proxy+}', method: 'post' } },
        { httpApi: { path: '/auction/{proxy+}', method: 'delete' } },
        { httpApi: { path: '/auction/{proxy+}', method: 'patch' } },
      ],
    },
    tts: {
      handler: 'src/tts/handler.handler',
      logRetentionInDays: 30,
      events: [
        { httpApi: { path: '/tts/{proxy+}', method: 'get' } },
        { httpApi: { path: '/tts/{proxy+}', method: 'post' } },
      ],
    },
    bill: {
      handler: 'src/bill/handler.handler',
      logRetentionInDays: 30,
      events: [
        { httpApi: { path: '/bills/{proxy+}', method: 'get' } },
        { httpApi: { path: '/bills/{proxy+}', method: 'post' } },
        { httpApi: { path: '/bills/{proxy+}', method: 'patch' } },
        // previous-bill dialog and bill save use the old server's root paths
        { httpApi: { path: '/vyapari-bill', method: 'get' } },
        { httpApi: { path: '/vyapari-bill', method: 'post' } },
      ],
    },
  },

  package: {
    individually: true,
  },

  // ✅ NEW: ESBuild config moved under `custom` to satisfy types

  custom: {
    esbuild: {
      bundle: true,
      minify: false,
      sourcemap: true,
      target: 'node20',
      platform: 'node',
      concurrency: 10,
      external: ['aws-sdk'],
    },
    supabase: {
      [stageArg]: supabaseFor(stageArg),
    },
  },
};

export default serverlessConfiguration;