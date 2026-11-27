// Copyright (c) Microsoft Corporation.
// SPDX-License-Identifier: MIT

import { BridgeServer } from './BridgeServer.js';
import { FoundryRequest } from './FoundryRequest.js';

export type AppSchema = {
  FoundryRequest: FoundryRequest;
  BridgeServer: BridgeServer;
};

export const schema = [FoundryRequest, BridgeServer];
