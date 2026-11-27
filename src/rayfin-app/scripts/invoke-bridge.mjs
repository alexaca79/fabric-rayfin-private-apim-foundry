#!/usr/bin/env node
// Copyright (c) Microsoft Corporation.
// SPDX-License-Identifier: MIT
//
// Drives the deployed Rayfin app exactly like the frontend does (RayfinClient through the Rayfin backend), after
// signing in with a delegated Entra token (requires services.auth.fabric.externalEntraExchange: true).
// Prints one JSON object per line.
//
// Modes (BRIDGE_MODE):
//   notebook  One notebook run per request: signin, probe, start, poll..., result | timeout.
//   sql       Warm SQL bridge: signin, probe, sql-state, sql-result (first, warm, parallel), sql-parallel, sql-spoof.
//   all       Both (default).
//
// Required environment variables:
//   RAYFIN_API_URL           Rayfin backend URL from `rayfin up` (rayfinApiUrl)
//   RAYFIN_PUBLISHABLE_KEY   Publishable key from `rayfin up`
//   BRIDGE_NONCE             Text the model must echo; each request appends its own label
// Optional:
//   ENTRA_TOKEN              Delegated Entra token with Item.Execute.All. When unset, the token is acquired silently
//                            from the Rayfin CLI sign-in cache (run `rayfin login` once).
//   ENTRA_SCOPE              Scope for the cached sign-in. Default https://analysis.windows.net/powerbi/api/Item.Execute.All
//   BRIDGE_TIMEOUT_SECONDS   Default 1500
//   BRIDGE_POLL_SECONDS      Notebook result polling interval. Default 20
//   SQL_WARM_REQUESTS        Sequential warm requests after the first one. Default 3
//   SQL_PARALLEL_REQUESTS    Requests sent at the same time. Default 5

import { randomUUID } from 'node:crypto';

import { browserSession } from '@microsoft/rayfin-auth';
import { signInWithEntraToken } from '@microsoft/rayfin-auth-provider-fabric';
import { RayfinClient } from '@microsoft/rayfin-client';
import { dataService } from '@microsoft/rayfin-data';
import { functionsService } from '@microsoft/rayfin-functions';

const SQL_POLL_MS = 1000;
const ENSURE_INTERVAL_MS = 20_000;
const REQUEST_FIELDS = ['id', 'status', 'answer', 'gateway', 'error', 'createdAt', 'pickedUpAt', 'completedAt'];

const emit = (type, data = {}) => console.log(JSON.stringify({ type, ...data }));
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const instruction = (text) => `Reply with exactly this text and nothing else: ${text}`;

async function getEntraToken() {
  if (process.env.ENTRA_TOKEN) return { token: process.env.ENTRA_TOKEN, source: 'ENTRA_TOKEN' };
  const scope = process.env.ENTRA_SCOPE || 'https://analysis.windows.net/powerbi/api/Item.Execute.All';
  // Azure CLI cannot request Item.Execute.All (AADSTS65002), but the Rayfin CLI public client can.
  const { getRayfinAuth } = await import('@microsoft/rayfin-cli/_internal/auth');
  const auth = await getRayfinAuth();
  const result = await auth.acquireToken([scope], { silentOnly: true });
  return { token: result.token, source: 'rayfin-cli-cache' };
}

function describeToken(token) {
  const claims = JSON.parse(Buffer.from(token.split('.')[1], 'base64url').toString());
  return {
    aud: claims.aud,
    oid: claims.oid,
    tid: claims.tid,
    appid: claims.appid ?? claims.azp,
    hasItemExecuteAll: String(claims.scp ?? '').split(' ').includes('Item.Execute.All'),
  };
}

async function runNotebookBridge(client, nonce, timeoutMs, pollMs) {
  const start = await client.functions.startFoundryBridge.invoke({ prompt: instruction(nonce) });
  emit('start', { output: start, expected: nonce });
  const started = Date.now();
  while (Date.now() - started < timeoutMs) {
    await sleep(pollMs);
    const poll = await client.functions.getFoundryBridgeResult.invoke({
      requestId: String(start.requestId),
      jobInstanceId: String(start.jobInstanceId),
    });
    const elapsedSeconds = Math.round((Date.now() - started) / 1000);
    if (poll.status === 'Completed' || poll.status === 'Failed') {
      emit('result', { elapsedSeconds, output: poll });
      return true;
    }
    emit('poll', { elapsedSeconds, status: poll.status, jobStatus: poll.jobStatus ?? null });
  }
  emit('timeout', { elapsedSeconds: Math.round((Date.now() - started) / 1000) });
  return false;
}

/** One prompt through the warm SQL bridge, the same steps as the frontend's primary button. */
async function sqlRequest(client, phase, expected, timeoutMs) {
  const user = client.auth.getSession().user;
  const id = randomUUID();
  const started = Date.now();
  await client.data.FoundryRequest.create({
    id,
    prompt: instruction(expected),
    status: 'Pending',
    createdAt: new Date(),
    owner_id: user.id,
  });
  const createMs = Date.now() - started;
  let ensure = await client.functions.ensureBridgeServer.invoke();
  const firstEnsure = ensure;
  let startedServer = Boolean(ensure.started);
  let lastEnsure = Date.now();
  let ensureCalls = 1;
  while (Date.now() - started < timeoutMs) {
    await sleep(SQL_POLL_MS);
    const [row] = await client.data.FoundryRequest.select(REQUEST_FIELDS).where({ id: { eq: id } }).execute();
    if (row && (row.status === 'Completed' || row.status === 'Failed')) {
      return { phase, id, expected, elapsedMs: Date.now() - started, createMs, firstEnsure, startedServer, ensureCalls, row };
    }
    if ((!row || row.status === 'Pending') && Date.now() - lastEnsure > ENSURE_INTERVAL_MS) {
      ensure = await client.functions.ensureBridgeServer.invoke();
      startedServer = startedServer || Boolean(ensure.started);
      lastEnsure = Date.now();
      ensureCalls += 1;
    }
  }
  return { phase, id, expected, elapsedMs: Date.now() - started, createMs, firstEnsure, startedServer, ensureCalls, row: null, timeout: true };
}

async function readServerState(client) {
  const rows = await client.data.BridgeServer.select(['id', 'state', 'jobInstanceId', 'lastBeatAt', 'startedAt', 'processed', 'reason', 'runtime']).execute();
  return rows[0] ?? null;
}

async function runSqlBridge(client, nonce, timeoutMs) {
  emit('sql-state', { when: 'before', server: await readServerState(client) });

  emit('sql-result', await sqlRequest(client, 'first', `${nonce}-SQL1`, timeoutMs));
  const warmRequests = Number(process.env.SQL_WARM_REQUESTS ?? '3');
  for (let i = 1; i <= warmRequests; i++) {
    emit('sql-result', await sqlRequest(client, 'warm', `${nonce}-WARM${i}`, timeoutMs));
  }

  const parallelRequests = Number(process.env.SQL_PARALLEL_REQUESTS ?? '5');
  const batchStarted = Date.now();
  const batch = await Promise.all(
    Array.from({ length: parallelRequests }, (_, i) => sqlRequest(client, 'parallel', `${nonce}-PAR${i + 1}`, timeoutMs)),
  );
  batch.forEach((result) => emit('sql-result', result));
  emit('sql-parallel', { count: parallelRequests, batchMs: Date.now() - batchStarted });

  // Users may only set the prompt fields; an attempt to write the answer must not create a "Completed" row.
  const spoofId = randomUUID();
  let spoof;
  try {
    await client.data.FoundryRequest.create({
      id: spoofId,
      prompt: 'spoof attempt',
      status: 'Completed',
      answer: 'SPOOFED-ANSWER',
      createdAt: new Date(),
      owner_id: client.auth.getSession().user.id,
    });
    const [row] = await client.data.FoundryRequest.select(['id', 'status', 'answer']).where({ id: { eq: spoofId } }).execute();
    spoof = { rejected: false, storedAnswer: row?.answer ?? null };
  } catch (error) {
    spoof = { rejected: true, message: String(error?.message ?? error).slice(0, 300) };
  }
  emit('sql-spoof', spoof);
  emit('sql-state', { when: 'after', server: await readServerState(client) });
}

async function main() {
  const { RAYFIN_API_URL, RAYFIN_PUBLISHABLE_KEY, BRIDGE_NONCE } = process.env;
  const mode = (process.env.BRIDGE_MODE ?? 'all').toLowerCase();
  const timeoutMs = Number(process.env.BRIDGE_TIMEOUT_SECONDS ?? '1500') * 1000;
  const pollMs = Number(process.env.BRIDGE_POLL_SECONDS ?? '20') * 1000;
  for (const [name, value] of Object.entries({ RAYFIN_API_URL, RAYFIN_PUBLISHABLE_KEY, BRIDGE_NONCE })) {
    if (!value) throw new Error(`Missing environment variable ${name}`);
  }

  const client = RayfinClient.create({
    baseUrl: RAYFIN_API_URL,
    publishableKey: RAYFIN_PUBLISHABLE_KEY,
    auth: browserSession({ storage: false }),
    services: { functions: functionsService(), data: dataService() },
  });

  const entra = await getEntraToken();
  const session = await signInWithEntraToken(client.auth, { entraToken: entra.token });
  emit('signin', {
    authenticated: session?.isAuthenticated ?? true,
    tokenSource: entra.source,
    token: describeToken(entra.token),
    rayfinUserId: client.auth.getSession().user?.id ?? null,
  });

  emit('probe', { output: await client.functions.probeDirectApim.invoke() });

  let ok = true;
  if (mode === 'all' || mode === 'notebook') {
    ok = (await runNotebookBridge(client, `${BRIDGE_NONCE}-NB`, timeoutMs, pollMs)) && ok;
  }
  if (mode === 'all' || mode === 'sql') {
    await runSqlBridge(client, BRIDGE_NONCE, timeoutMs);
  }
  return ok ? 0 : 1;
}

main()
  .then((code) => process.exit(code))
  .catch((error) => {
    emit('error', { message: error?.message ?? String(error), code: error?.code ?? null, name: error?.name ?? null });
    process.exit(1);
  });
