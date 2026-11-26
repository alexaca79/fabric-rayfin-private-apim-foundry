#!/usr/bin/env node
// Copyright (c) Microsoft Corporation.
// SPDX-License-Identifier: MIT
//
// Invokes the deployed Rayfin functions exactly like the frontend does (RayfinClient through the Rayfin backend),
// after signing in with a delegated Entra token (requires services.auth.fabric.externalEntraExchange: true).
// Prints one JSON object per line: signin, probe, start, poll..., result | error | timeout.
//
// Required environment variables:
//   RAYFIN_API_URL           Rayfin backend URL from `rayfin up` (rayfinApiUrl)
//   RAYFIN_PUBLISHABLE_KEY   Publishable key from `rayfin up`
//   BRIDGE_PROMPT            Prompt to send through the private bridge
// Optional:
//   ENTRA_TOKEN              Delegated Entra token with Item.Execute.All. When unset, the token is acquired silently
//                            from the Rayfin CLI sign-in cache (run `rayfin login` once).
//   ENTRA_SCOPE              Scope for the cached sign-in. Default https://analysis.windows.net/powerbi/api/Item.Execute.All
//   BRIDGE_TIMEOUT_SECONDS   Default 1500
//   BRIDGE_POLL_SECONDS      Default 20

import { browserSession } from '@microsoft/rayfin-auth';
import { signInWithEntraToken } from '@microsoft/rayfin-auth-provider-fabric';
import { RayfinClient } from '@microsoft/rayfin-client';
import { functionsService } from '@microsoft/rayfin-functions';

const emit = (type, data = {}) => console.log(JSON.stringify({ type, ...data }));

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

async function main() {
  const { RAYFIN_API_URL, RAYFIN_PUBLISHABLE_KEY, BRIDGE_PROMPT } = process.env;
  const timeoutMs = Number(process.env.BRIDGE_TIMEOUT_SECONDS ?? '1500') * 1000;
  const pollMs = Number(process.env.BRIDGE_POLL_SECONDS ?? '20') * 1000;
  for (const [name, value] of Object.entries({ RAYFIN_API_URL, RAYFIN_PUBLISHABLE_KEY, BRIDGE_PROMPT })) {
    if (!value) throw new Error(`Missing environment variable ${name}`);
  }

  const client = RayfinClient.create({
    baseUrl: RAYFIN_API_URL,
    publishableKey: RAYFIN_PUBLISHABLE_KEY,
    auth: browserSession({ storage: false }),
    services: { functions: functionsService() },
  });

  const entra = await getEntraToken();
  const session = await signInWithEntraToken(client.auth, { entraToken: entra.token });
  emit('signin', { authenticated: session?.isAuthenticated ?? true, tokenSource: entra.source, token: describeToken(entra.token) });

  const probe = await client.functions.probeDirectApim.invoke();
  emit('probe', { output: probe });

  const start = await client.functions.startFoundryBridge.invoke({ prompt: BRIDGE_PROMPT });
  emit('start', { output: start });

  const started = Date.now();
  while (Date.now() - started < timeoutMs) {
    await new Promise((resolve) => setTimeout(resolve, pollMs));
    const poll = await client.functions.getFoundryBridgeResult.invoke({
      requestId: String(start.requestId),
      jobInstanceId: String(start.jobInstanceId),
    });
    const elapsedSeconds = Math.round((Date.now() - started) / 1000);
    if (poll.status === 'Completed' || poll.status === 'Failed') {
      emit('result', { elapsedSeconds, output: poll });
      return 0;
    }
    emit('poll', { elapsedSeconds, status: poll.status, jobStatus: poll.jobStatus ?? null });
  }
  emit('timeout', { elapsedSeconds: Math.round((Date.now() - started) / 1000) });
  return 1;
}

main()
  .then((code) => process.exit(code))
  .catch((error) => {
    emit('error', { message: error?.message ?? String(error), code: error?.code ?? null, name: error?.name ?? null });
    process.exit(1);
  });
