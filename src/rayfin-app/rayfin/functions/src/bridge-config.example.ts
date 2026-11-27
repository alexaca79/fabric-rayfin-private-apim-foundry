// Copy to bridge-config.ts, or let scripts/Deploy-RayfinApp.ps1 generate it from the deployment state.
// None of these values are secrets; they identify the bridge workspace items and the private gateway.
export const bridgeConfig = {
  /** Fabric workspace that holds the bridge notebook, lakehouse, and managed private endpoint. */
  workspaceId: '00000000-0000-0000-0000-000000000000',
  /** Lakehouse that receives the notebook results (Files/rayfin-bridge/results). */
  lakehouseId: '00000000-0000-0000-0000-000000000000',
  /** PySpark notebook that calls the private APIM Foundry gateway (one notebook run per request). */
  notebookId: '00000000-0000-0000-0000-000000000000',
  /** Base URL of the APIM Foundry gateway API (reachable only through private endpoints). */
  apimFoundryBaseUrl: 'https://<apim-name>.azure-api.net/foundry',
  /** OneLake folder (abfss) where the notebook writes results. */
  resultRoot: 'abfss://<workspace-id>@onelake.dfs.fabric.microsoft.com/<lakehouse-id>/Files/rayfin-bridge/results',
  /** Private IP of the APIM inbound private endpoint in the customer VNet (used only by the direct probe). */
  apimPrivateIp: '10.70.1.18',
  /** Python notebook that runs the always-on warm SQL bridge server. */
  serverNotebookId: '00000000-0000-0000-0000-000000000000',
  /** Display name of the app's SQL database item (created by `rayfin up`; same as the Rayfin item name). */
  sqlDatabaseName: 'rayfin-apim-foundry-bridge',
  /** Minutes without requests before the bridge server stops itself (0 keeps it running until serverMaxMinutes). */
  serverIdleExitMinutes: 15,
  /** Maximum minutes per server run; Fabric notebook jobs can run at most 7 days. */
  serverMaxMinutes: 1440,
  /** Prompts the server processes in parallel. */
  serverMaxWorkers: 4,
} as const;
