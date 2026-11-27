// Copyright (c) Microsoft Corporation.
// SPDX-License-Identifier: MIT

import { date, entity, int, role, set, text, uuid } from '@microsoft/rayfin-core';

/**
 * Heartbeat of the always-on bridge server notebook (table `BridgeServers`, one row).
 *
 * The server notebook updates the row every few seconds while it runs. Signed-in users can read it, so the app can
 * show whether the bridge is warm before submitting a prompt. Only the server notebook writes it.
 */
@entity()
@role('authenticated', 'read')
export class BridgeServer {
  @uuid() id!: string;
  @set('Running', 'Stopped') state!: 'Running' | 'Stopped';
  /** Fabric job instance of the server run, which the notebook looks up through the job API when it starts. */
  @text({ max: 64, optional: true }) jobInstanceId?: string;
  @date({ optional: true }) startedAt?: Date;
  @date() lastBeatAt!: Date;
  @int() processed!: number;
  @text({ max: 200, optional: true }) reason?: string;
  @text({ max: 100, optional: true }) runtime?: string;
}
