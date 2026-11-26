// Copyright (c) Microsoft Corporation.
// SPDX-License-Identifier: MIT
//
// Rayfin functions for the private APIM -> Foundry bridge.
//
// Rayfin functions run as Fabric User Data Functions on Microsoft-managed compute with public egress, so they cannot
// reach a private endpoint directly (probeDirectApim proves this). Instead, startFoundryBridge runs a Fabric notebook
// whose workspace has a managed private endpoint to the APIM gateway. The notebook calls APIM privately, APIM calls the
// Foundry model through Foundry's private endpoint, and the notebook writes the answer to OneLake, where
// getFoundryBridgeResult picks it up. All external calls use the app identity (the Fabric app item owner).

import { AudienceType, UserDataFunctions, type RayfinContext } from '@microsoft/fabric-user-data-functions';
import { lookup } from 'node:dns/promises';
import { connect } from 'node:net';

import { bridgeConfig } from './bridge-config.js';

const udf = new UserDataFunctions();

const FABRIC_API = 'https://api.fabric.microsoft.com/v1';
const ONELAKE_DFS = 'https://onelake.dfs.fabric.microsoft.com';
const GUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const MAX_PROMPT_LENGTH = 2000;

type AnySchema = Record<string, any>;

function describeError(error: unknown): string {
  if (error instanceof Error) {
    const cause = (error as { cause?: { code?: string; message?: string } }).cause;
    return cause?.code ? `${error.message} (${cause.code})` : error.message;
  }
  return String(error);
}

function probeTcp(host: string, port: number, timeoutMs: number): Promise<Record<string, unknown>> {
  const started = Date.now();
  return new Promise((resolve) => {
    let settled = false;
    const socket = connect({ host, port });
    const finish = (connected: boolean, error: string | null) => {
      if (settled) return;
      settled = true;
      socket.destroy();
      resolve({ host, port, connected, error, elapsedMs: Date.now() - started });
    };
    socket.setTimeout(timeoutMs, () => finish(false, `No TCP connection within ${timeoutMs} ms`));
    socket.once('connect', () => finish(true, null));
    socket.once('error', (error) => finish(false, describeError(error)));
  });
}

function resultFileUrl(requestId: string): string {
  return `${ONELAKE_DFS}/${bridgeConfig.workspaceId}/${bridgeConfig.lakehouseId}/Files/rayfin-bridge/results/${requestId}.json`;
}

/**
 * Starts the private bridge: runs the bridge notebook with the prompt through the Fabric job API.
 * Returns immediately with the IDs needed to poll getFoundryBridgeResult.
 */
udf.func(
  'startFoundryBridge',
  async (ctx: RayfinContext<AnySchema, AudienceType.Fabric>, prompt: string): Promise<Record<string, unknown>> => {
    const text = (prompt ?? '').trim();
    if (text.length < 1 || text.length > MAX_PROMPT_LENGTH) {
      throw new Error(`prompt must be 1-${MAX_PROMPT_LENGTH} characters`);
    }
    const requestId = crypto.randomUUID();
    const url = `${FABRIC_API}/workspaces/${bridgeConfig.workspaceId}/items/${bridgeConfig.notebookId}/jobs/instances?jobType=RunNotebook`;
    const response = await fetch(url, {
      method: 'POST',
      headers: { Authorization: `Bearer ${ctx.Tokens.Fabric}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({
        executionData: {
          parameters: {
            prompt: { value: text, type: 'string' },
            request_id: { value: requestId, type: 'string' },
            apim_foundry_base: { value: bridgeConfig.apimFoundryBaseUrl, type: 'string' },
            result_root: { value: bridgeConfig.resultRoot, type: 'string' },
          },
        },
      }),
    });
    if (response.status !== 202) {
      throw new Error(`Fabric notebook job submission failed: HTTP ${response.status} ${(await response.text()).slice(0, 500)}`);
    }
    const location = response.headers.get('location') ?? '';
    const jobInstanceId = location.split('/').pop() ?? '';
    return { requestId, jobInstanceId, status: 'Submitted', submittedUtc: new Date().toISOString() };
  },
  [],
);

/**
 * Returns the bridge result when the notebook has written it, otherwise the current notebook job status.
 */
udf.func(
  'getFoundryBridgeResult',
  async (
    ctx: RayfinContext<AnySchema, AudienceType.Fabric | AudienceType.Storage>,
    requestId: string,
    jobInstanceId: string,
  ): Promise<Record<string, unknown>> => {
    if (!GUID_PATTERN.test(requestId) || !GUID_PATTERN.test(jobInstanceId)) {
      throw new Error('requestId and jobInstanceId must be GUIDs');
    }
    const jobResponse = await fetch(
      `${FABRIC_API}/workspaces/${bridgeConfig.workspaceId}/items/${bridgeConfig.notebookId}/jobs/instances/${jobInstanceId}`,
      { headers: { Authorization: `Bearer ${ctx.Tokens.Fabric}` } },
    );
    const job = jobResponse.ok
      ? ((await jobResponse.json()) as { status?: string; failureReason?: unknown })
      : { status: `HTTP ${jobResponse.status}` };

    const fileResponse = await fetch(resultFileUrl(requestId), {
      headers: { Authorization: `Bearer ${ctx.Tokens.Storage}`, 'x-ms-version': '2023-11-03' },
    });
    if (fileResponse.status === 200) {
      const result = (await fileResponse.json()) as Record<string, unknown>;
      return { status: 'Completed', jobStatus: job.status ?? null, result };
    }
    const failed = job.status === 'Failed' || job.status === 'Cancelled';
    return { status: failed ? 'Failed' : 'Pending', jobStatus: job.status ?? null, failureReason: job.failureReason ?? null };
  },
  [],
);

/**
 * Tries to reach the private APIM gateway directly from the Rayfin function runtime. This is expected to fail:
 * the runtime resolves the APIM host to its public IP (which APIM rejects) and has no route to the private endpoint.
 */
udf.func(
  'probeDirectApim',
  async (): Promise<Record<string, unknown>> => {
    const url = `${bridgeConfig.apimFoundryBaseUrl}/whoami`;
    const host = new URL(url).hostname;
    let addresses: string[] = [];
    let dnsError: string | null = null;
    try {
      addresses = (await lookup(host, { all: true, family: 4 })).map((entry) => entry.address);
    } catch (error) {
      dnsError = describeError(error);
    }

    let httpStatus: number | null = null;
    let bodySnippet: string | null = null;
    let httpError: string | null = null;
    try {
      const response = await fetch(url, { signal: AbortSignal.timeout(10_000) });
      httpStatus = response.status;
      bodySnippet = (await response.text()).slice(0, 600);
    } catch (error) {
      httpError = describeError(error);
    }

    const tcpToPrivateEndpoint = await probeTcp(bridgeConfig.apimPrivateIp, 443, 6000);
    const publicAccessDisabled = (bodySnippet ?? '').includes('public network access');
    return {
      probe: 'probeDirectApim',
      url,
      dns: { host, addresses, error: dnsError },
      httpStatus,
      bodySnippet,
      httpError,
      tcpToPrivateEndpoint,
      reachedGatewayPrivately: httpStatus === 401 || httpStatus === 200,
      rejectedAsPublicTraffic: publicAccessDisabled,
      region: process.env.REGION_NAME ?? null,
      sku: process.env.WEBSITE_SKU ?? null,
    };
  },
  [],
);
