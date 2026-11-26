// Copyright (c) Microsoft Corporation.
// SPDX-License-Identifier: MIT

import { browserSession } from '@microsoft/rayfin-auth';
import {
  ensureSignedInWithFabric,
  initEmbeddedAuth,
  type FabricAuthOptions,
} from '@microsoft/rayfin-auth-provider-fabric';
import { RayfinClient, resolveRayfinConfig } from '@microsoft/rayfin-client';
import { functionsService } from '@microsoft/rayfin-functions';

import type { AppFunctionsSchema } from '../rayfin/functions/src/types';

const POLL_INTERVAL_MS = 10_000;
const MAX_WAIT_MS = 20 * 60_000;

const $ = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;
const authStatus = $<HTMLDivElement>('auth-status');
const signInButton = $<HTMLButtonElement>('sign-in');
const askButton = $<HTMLButtonElement>('ask');
const probeButton = $<HTMLButtonElement>('probe');
const promptInput = $<HTMLTextAreaElement>('prompt');
const runStatus = $<HTMLDivElement>('run-status');
const output = $<HTMLPreElement>('output');

async function createClient() {
  const apiUrl = import.meta.env.VITE_RAYFIN_API_URL;
  const publishableKey = import.meta.env.VITE_RAYFIN_PUBLISHABLE_KEY;
  if (!apiUrl || !publishableKey) {
    throw new Error("Missing Rayfin settings. Run 'npx rayfin up' first.");
  }
  const resolved = await resolveRayfinConfig({
    apiUrl,
    publishableKey,
    workspaceId: import.meta.env.VITE_FABRIC_WORKSPACE_ID,
    itemId: import.meta.env.VITE_FABRIC_ITEM_ID,
    portalUrl: import.meta.env.VITE_FABRIC_PORTAL_URL,
  });
  return RayfinClient.create({
    baseUrl: resolved.baseUrl!,
    publishableKey: resolved.publishableKey!,
    runtimeConfig: resolved.runtimeConfig,
    auth: browserSession({ storage: true }),
    services: { functions: functionsService<AppFunctionsSchema>() },
  });
}

function show(label: string, value: unknown, ok?: boolean) {
  runStatus.textContent = label;
  runStatus.className = `status ${ok === undefined ? '' : ok ? 'ok' : 'bad'}`;
  output.hidden = value === undefined;
  output.textContent = value === undefined ? '' : JSON.stringify(value, null, 2);
}

function setBusy(busy: boolean) {
  askButton.disabled = busy;
  probeButton.disabled = busy;
}

async function main() {
  const client = await createClient();
  const runtime = client.runtimeConfig ?? {};
  const fabricOptions: FabricAuthOptions = {
    workspaceId: runtime.workspaceId ?? '',
    projectId: runtime.itemId ?? '',
    fabricPortalUrl: runtime.portalUrl ?? 'https://app.fabric.microsoft.com/',
    tenantId: runtime.tenantId,
    returnOrigin: window.location.origin,
  };

  const onSignedIn = (email?: string) => {
    authStatus.textContent = `Signed in${email ? ` as ${email}` : ''}.`;
    authStatus.className = 'status ok';
    signInButton.hidden = true;
    setBusy(false);
  };

  const session = await initEmbeddedAuth(client.auth, fabricOptions);
  if (session?.isAuthenticated) {
    onSignedIn();
  } else {
    authStatus.textContent = 'Open this app from the Fabric portal, or sign in with Fabric.';
    signInButton.hidden = false;
    signInButton.addEventListener('click', async () => {
      try {
        await ensureSignedInWithFabric(client.auth, fabricOptions);
        onSignedIn();
      } catch (error) {
        authStatus.textContent = `Sign-in failed: ${(error as Error).message}`;
        authStatus.className = 'status bad';
      }
    });
  }

  askButton.addEventListener('click', async () => {
    setBusy(true);
    const started = Date.now();
    try {
      const start = await client.functions.startFoundryBridge.invoke({ prompt: promptInput.value });
      show('Notebook job submitted. Waiting for the private call to complete…', start);
      while (Date.now() - started < MAX_WAIT_MS) {
        await new Promise((resolve) => setTimeout(resolve, POLL_INTERVAL_MS));
        const poll = await client.functions.getFoundryBridgeResult.invoke({
          requestId: String(start.requestId),
          jobInstanceId: String(start.jobInstanceId),
        });
        const elapsed = Math.round((Date.now() - started) / 1000);
        if (poll.status === 'Completed') {
          const result = poll.result as { response?: { answer?: string; gateway?: unknown } };
          show(`Answer received in ${elapsed} s through the private bridge.`, {
            answer: result.response?.answer,
            gateway: result.response?.gateway,
            details: poll.result,
          }, true);
          return;
        }
        if (poll.status === 'Failed') {
          show(`Bridge failed after ${elapsed} s.`, poll, false);
          return;
        }
        show(`Waiting for the notebook (${String(poll.jobStatus ?? 'starting')}, ${elapsed} s)…`, poll);
      }
      show('Timed out waiting for the bridge.', undefined, false);
    } catch (error) {
      show(`Error: ${(error as Error).message}`, undefined, false);
    } finally {
      setBusy(false);
    }
  });

  probeButton.addEventListener('click', async () => {
    setBusy(true);
    try {
      const probe = await client.functions.probeDirectApim.invoke();
      show(
        probe.reachedGatewayPrivately ? 'Unexpected: the function reached the gateway.' : 'Direct call blocked, as expected.',
        probe,
        !probe.reachedGatewayPrivately,
      );
    } catch (error) {
      show(`Error: ${(error as Error).message}`, undefined, false);
    } finally {
      setBusy(false);
    }
  });
}

main().catch((error) => {
  authStatus.textContent = `Startup failed: ${(error as Error).message}`;
  authStatus.className = 'status bad';
});
