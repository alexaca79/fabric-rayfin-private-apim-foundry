// Copyright (c) Microsoft Corporation.
// SPDX-License-Identifier: MIT

import { browserSession } from '@microsoft/rayfin-auth';
import {
  ensureSignedInWithFabric,
  initEmbeddedAuth,
  type FabricAuthOptions,
} from '@microsoft/rayfin-auth-provider-fabric';
import { RayfinClient, resolveRayfinConfig } from '@microsoft/rayfin-client';
import { dataService } from '@microsoft/rayfin-data';
import { functionsService } from '@microsoft/rayfin-functions';

import type { AppSchema } from '../rayfin/data/schema';
import type { AppFunctionsSchema } from '../rayfin/functions/src/types';

const SQL_POLL_INTERVAL_MS = 1_000;
const ENSURE_INTERVAL_MS = 20_000;
const NOTEBOOK_POLL_INTERVAL_MS = 10_000;
const MAX_WAIT_MS = 20 * 60_000;
const HEARTBEAT_STALE_SECONDS = 30;

const $ = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;
const authStatus = $<HTMLDivElement>('auth-status');
const bridgeStatus = $<HTMLDivElement>('bridge-status');
const signInButton = $<HTMLButtonElement>('sign-in');
const askButton = $<HTMLButtonElement>('ask');
const askNotebookButton = $<HTMLButtonElement>('ask-notebook');
const probeButton = $<HTMLButtonElement>('probe');
const promptInput = $<HTMLTextAreaElement>('prompt');
const runStatus = $<HTMLDivElement>('run-status');
const output = $<HTMLPreElement>('output');

const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

/** The data API returns SQL datetime2 values (stored in UTC) without a zone designator. */
function parseUtc(value: unknown): Date | null {
  if (value instanceof Date) return value;
  if (typeof value !== 'string' || !value) return null;
  return new Date(/[zZ]|[+-]\d\d:?\d\d$/.test(value) ? value : `${value}Z`);
}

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
    services: { functions: functionsService<AppFunctionsSchema>(), data: dataService<AppSchema>() },
  });
}

type Client = Awaited<ReturnType<typeof createClient>>;

function show(label: string, value: unknown, ok?: boolean) {
  runStatus.textContent = label;
  runStatus.className = `status ${ok === undefined ? '' : ok ? 'ok' : 'bad'}`;
  output.hidden = value === undefined;
  output.textContent = value === undefined ? '' : JSON.stringify(value, null, 2);
}

function setBusy(busy: boolean) {
  askButton.disabled = busy;
  askNotebookButton.disabled = busy;
  probeButton.disabled = busy;
}

/** Reads the heartbeat row the bridge server notebook writes to the app's SQL database. */
async function refreshBridgeStatus(client: Client): Promise<boolean> {
  const [server] = await client.data.BridgeServer.select(['state', 'lastBeatAt', 'processed', 'runtime']).execute();
  const lastBeat = parseUtc(server?.lastBeatAt);
  const age = lastBeat ? Math.round((Date.now() - lastBeat.getTime()) / 1000) : null;
  const warm = server?.state === 'Running' && age !== null && age < HEARTBEAT_STALE_SECONDS;
  bridgeStatus.textContent = warm
    ? `Bridge server: warm (heartbeat ${age} s ago, ${server?.processed ?? 0} answered, ${server?.runtime ?? ''}).`
    : 'Bridge server: stopped. The next prompt starts it, which takes about 1 to 2 minutes.';
  bridgeStatus.className = `status ${warm ? 'ok' : ''}`;
  return warm;
}

/** Warm SQL bridge: write the prompt row directly to SQL, make sure the server runs, and poll the row. */
async function askThroughSqlBridge(client: Client) {
  const user = client.auth.getSession().user;
  if (!user) throw new Error('Sign in first.');
  const started = Date.now();
  const id = crypto.randomUUID();
  await client.data.FoundryRequest.create({
    id,
    prompt: promptInput.value.trim(),
    status: 'Pending',
    createdAt: new Date(),
    owner_id: user.id,
  });
  let ensure = await client.functions.ensureBridgeServer.invoke();
  let lastEnsure = Date.now();
  show(`Prompt saved to SQL. Bridge server: ${String(ensure.state)}.`, { requestId: id, server: ensure });

  while (Date.now() - started < MAX_WAIT_MS) {
    await sleep(SQL_POLL_INTERVAL_MS);
    const [row] = await client.data.FoundryRequest.select([
      'id',
      'status',
      'answer',
      'gateway',
      'error',
      'createdAt',
      'pickedUpAt',
      'completedAt',
    ])
      .where({ id: { eq: id } })
      .execute();
    const elapsed = Math.round((Date.now() - started) / 1000);
    if (row?.status === 'Completed' || row?.status === 'Failed') {
      const gateway = row.gateway ? (JSON.parse(String(row.gateway)) as unknown) : null;
      show(
        row.status === 'Completed'
          ? `Answer received in ${elapsed} s through the warm private bridge.`
          : `The bridge reported a failure after ${elapsed} s.`,
        { answer: row.answer, error: row.error, gateway, requestId: id },
        row.status === 'Completed',
      );
      await refreshBridgeStatus(client);
      return;
    }
    if (row?.status === 'Pending' && Date.now() - lastEnsure > ENSURE_INTERVAL_MS) {
      // The server may have stopped after its idle timeout just before this prompt arrived.
      ensure = await client.functions.ensureBridgeServer.invoke();
      lastEnsure = Date.now();
    }
    show(
      row?.status === 'Processing'
        ? `The bridge server is calling Foundry privately (${elapsed} s)…`
        : `Waiting for the bridge server (${String(ensure.state)}, ${elapsed} s)…`,
      { requestId: id, status: row?.status, server: ensure },
    );
  }
  show('Timed out waiting for the bridge.', undefined, false);
}

/** One notebook per request: start a notebook run for this prompt and poll its OneLake result. */
async function askWithNotebookRun(client: Client) {
  const started = Date.now();
  const start = await client.functions.startFoundryBridge.invoke({ prompt: promptInput.value });
  show('Notebook job submitted. Waiting for the private call to complete…', start);
  while (Date.now() - started < MAX_WAIT_MS) {
    await sleep(NOTEBOOK_POLL_INTERVAL_MS);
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
}

function onClick(button: HTMLButtonElement, action: () => Promise<void>) {
  button.addEventListener('click', async () => {
    setBusy(true);
    try {
      await action();
    } catch (error) {
      show(`Error: ${(error as Error).message}`, undefined, false);
    } finally {
      setBusy(false);
    }
  });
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

  const onSignedIn = () => {
    const email = client.auth.getSession().user?.email;
    authStatus.textContent = `Signed in${email ? ` as ${email}` : ''}.`;
    authStatus.className = 'status ok';
    signInButton.hidden = true;
    setBusy(false);
    refreshBridgeStatus(client).catch((error) => {
      bridgeStatus.textContent = `Bridge status unavailable: ${(error as Error).message}`;
    });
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

  onClick(askButton, () => askThroughSqlBridge(client));
  onClick(askNotebookButton, () => askWithNotebookRun(client));
  onClick(probeButton, async () => {
    const probe = await client.functions.probeDirectApim.invoke();
    show(
      probe.reachedGatewayPrivately ? 'Unexpected: the function reached the gateway.' : 'Direct call blocked, as expected.',
      probe,
      !probe.reachedGatewayPrivately,
    );
  });
}

main().catch((error) => {
  authStatus.textContent = `Startup failed: ${(error as Error).message}`;
  authStatus.className = 'status bad';
});
