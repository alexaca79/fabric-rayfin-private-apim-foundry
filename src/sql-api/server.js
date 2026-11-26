// Copyright (c) Microsoft Corporation.
// SPDX-License-Identifier: MIT
//
// Private SQL API for the Rayfin Fabric private link test.
// Runs on App Service with outbound VNet integration and queries the Fabric lakehouse SQL analytics endpoint
// over TDS. The SQL host resolves to the Fabric workspace private endpoint through the VNet's private DNS zone.
// APIM calls this app through the app's private endpoint and sends the shared x-sqlapi-key header.

'use strict';

const http = require('node:http');
const dns = require('node:dns').promises;
const crypto = require('node:crypto');
const { Connection, Request } = require('tedious');

const PORT = Number(process.env.PORT || 8080);
const SQL_SERVER = process.env.FABRIC_SQL_SERVER || '';
const SQL_DATABASE = process.env.FABRIC_SQL_DATABASE || '';
const API_KEY = process.env.SQLAPI_KEY || '';
const CLIENT_ID = process.env.AZURE_CLIENT_ID || '';
const DNS_PROBE_HOSTS = (process.env.FABRIC_DNS_PROBE_HOSTS || '')
  .split(',')
  .map((h) => h.trim())
  .filter(Boolean);

// Fixed, read-only queries. CASTs keep the queries correct whether the lakehouse inferred numeric or string columns.
const QUERIES = {
  products: `SELECT CAST(product_id AS INT) AS product_id, product_name, category,
                    CAST(unit_price AS DECIMAL(10,2)) AS unit_price
             FROM dbo.products
             ORDER BY CAST(product_id AS INT)`,
  'sales-by-category': `SELECT p.category,
                               SUM(CAST(s.quantity AS INT)) AS units,
                               CAST(SUM(CAST(s.quantity AS INT) * CAST(p.unit_price AS DECIMAL(10,2))) AS DECIMAL(12,2)) AS revenue
                        FROM dbo.sales AS s
                        JOIN dbo.products AS p ON CAST(p.product_id AS INT) = CAST(s.product_id AS INT)
                        GROUP BY p.category
                        ORDER BY revenue DESC`,
  canary: 'SELECT TOP 1 check_id, code, created_utc FROM dbo.canary',
};

let cachedToken = null;

async function getSqlToken() {
  if (cachedToken && cachedToken.expiresOn - Date.now() > 5 * 60 * 1000) {
    return cachedToken.token;
  }
  const endpoint = process.env.IDENTITY_ENDPOINT;
  const header = process.env.IDENTITY_HEADER;
  if (!endpoint || !header) {
    throw new Error('Managed identity endpoint is unavailable (IDENTITY_ENDPOINT or IDENTITY_HEADER is missing).');
  }
  const url = new URL(endpoint);
  url.searchParams.set('resource', 'https://database.windows.net/');
  url.searchParams.set('api-version', '2019-08-01');
  if (CLIENT_ID) {
    url.searchParams.set('client_id', CLIENT_ID);
  }
  const res = await fetch(url, { headers: { 'X-IDENTITY-HEADER': header } });
  if (!res.ok) {
    throw new Error(`Managed identity token request failed: ${res.status} ${await res.text()}`);
  }
  const body = await res.json();
  cachedToken = { token: body.access_token, expiresOn: Number(body.expires_on) * 1000 };
  return cachedToken.token;
}

function runQuery(sql, token) {
  return new Promise((resolve, reject) => {
    const connection = new Connection({
      server: SQL_SERVER,
      authentication: {
        type: 'azure-active-directory-access-token',
        options: { token },
      },
      options: {
        database: SQL_DATABASE,
        encrypt: true,
        port: 1433,
        connectTimeout: 45000,
        requestTimeout: 90000,
        useColumnNames: true,
      },
    });

    connection.connect((connectError) => {
      if (connectError) {
        reject(connectError);
        return;
      }
      const rows = [];
      const request = new Request(sql, (requestError) => {
        connection.close();
        if (requestError) {
          reject(requestError);
        } else {
          resolve(rows);
        }
      });
      request.on('row', (columns) => {
        const row = {};
        for (const [name, column] of Object.entries(columns)) {
          row[name] = column.value;
        }
        rows.push(row);
      });
      connection.execSql(request);
    });
  });
}

function isPrivateIPv4(address) {
  const parts = address.split('.').map(Number);
  return parts.length === 4 && (parts[0] === 10 || (parts[0] === 172 && parts[1] >= 16 && parts[1] <= 31) || (parts[0] === 192 && parts[1] === 168));
}

async function resolveHosts(hosts) {
  const results = [];
  for (const host of hosts) {
    try {
      const addresses = await dns.lookup(host, { all: true, family: 4 });
      const ips = addresses.map((a) => a.address);
      results.push({ host, addresses: ips, private: ips.length > 0 && ips.every(isPrivateIPv4) });
    } catch (error) {
      results.push({ host, error: error.code || error.message });
    }
  }
  return results;
}

function sendJson(res, status, payload) {
  const body = JSON.stringify(payload, null, 2);
  res.writeHead(status, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
  res.end(body);
}

function hasValidKey(req) {
  const provided = req.headers['x-sqlapi-key'];
  if (!API_KEY || typeof provided !== 'string') {
    return false;
  }
  const a = Buffer.from(provided);
  const b = Buffer.from(API_KEY);
  return a.length === b.length && crypto.timingSafeEqual(a, b);
}

async function handle(req, res) {
  const url = new URL(req.url, 'http://localhost');
  if (req.method !== 'GET') {
    sendJson(res, 405, { error: 'Only GET is supported.' });
    return;
  }
  if (url.pathname === '/api/health') {
    sendJson(res, 200, { status: 'ok' });
    return;
  }
  if (!hasValidKey(req)) {
    sendJson(res, 401, { error: 'Missing or invalid x-sqlapi-key header.' });
    return;
  }
  if (url.pathname === '/api/diag') {
    sendJson(res, 200, {
      sqlServer: SQL_SERVER,
      database: SQL_DATABASE,
      resolution: await resolveHosts([SQL_SERVER, ...DNS_PROBE_HOSTS]),
    });
    return;
  }

  const queryName = url.pathname.replace(/^\/api\//, '');
  const sql = QUERIES[queryName];
  if (!sql) {
    sendJson(res, 404, { error: `Unknown query '${queryName}'.` });
    return;
  }

  const started = Date.now();
  try {
    const token = await getSqlToken();
    const rows = await runQuery(sql, token);
    sendJson(res, 200, {
      query: queryName,
      server: SQL_SERVER,
      database: SQL_DATABASE,
      rowCount: rows.length,
      elapsedMs: Date.now() - started,
      rows,
    });
  } catch (error) {
    sendJson(res, 502, {
      query: queryName,
      server: SQL_SERVER,
      error: error.message,
      code: error.code || null,
      elapsedMs: Date.now() - started,
    });
  }
}

http
  .createServer((req, res) => {
    handle(req, res).catch((error) => sendJson(res, 500, { error: error.message }));
  })
  .listen(PORT, () => {
    console.log(`Rayfin SQL API listening on ${PORT}; SQL server ${SQL_SERVER}, database ${SQL_DATABASE}`);
  });
