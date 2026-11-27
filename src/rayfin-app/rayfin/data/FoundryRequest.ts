// Copyright (c) Microsoft Corporation.
// SPDX-License-Identifier: MIT

import { date, entity, role, set, text, uuid } from '@microsoft/rayfin-core';

/**
 * One prompt for the private Foundry bridge (table `FoundryRequests` in the app's SQL database).
 *
 * The app writes the row directly to SQL through the Rayfin data API as the signed-in user. The bridge server
 * notebook claims Pending rows, calls the private APIM gateway through the Fabric managed private endpoint, and
 * writes the answer and the gateway evidence back to the same row. Users can only create and read their own rows,
 * and can only set the prompt fields; the answer columns are written by the bridge server.
 */
@entity()
@role('authenticated', 'create', {
  policy: (claims, item) => claims.sub.eq(item.owner_id),
  include: ['id', 'prompt', 'status', 'createdAt', 'owner_id'],
})
@role('authenticated', 'read', {
  policy: (claims, item) => claims.sub.eq(item.owner_id),
})
export class FoundryRequest {
  @uuid() id!: string;
  @text({ min: 1, max: 2000 }) prompt!: string;
  @set('Pending', 'Processing', 'Completed', 'Failed') status!: 'Pending' | 'Processing' | 'Completed' | 'Failed';
  @text({ max: 4000, optional: true }) answer?: string;
  /** JSON evidence reported by APIM: private endpoint connection, caller IP, token audience, model. */
  @text({ max: 4000, optional: true }) gateway?: string;
  @text({ max: 1000, optional: true }) error?: string;
  @date() createdAt!: Date;
  @date({ optional: true }) pickedUpAt?: Date;
  @date({ optional: true }) completedAt?: Date;
  @text({ max: 128 }) owner_id!: string;
}
