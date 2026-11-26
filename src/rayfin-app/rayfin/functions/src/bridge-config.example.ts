// Copy to bridge-config.ts, or let scripts/Deploy-RayfinApp.ps1 generate it from the deployment state.
// None of these values are secrets; they identify the bridge workspace items and the private gateway.
export const bridgeConfig = {
  /** Fabric workspace that holds the bridge notebook, lakehouse, and managed private endpoint. */
  workspaceId: '00000000-0000-0000-0000-000000000000',
  /** Lakehouse that receives the notebook results (Files/rayfin-bridge/results). */
  lakehouseId: '00000000-0000-0000-0000-000000000000',
  /** PySpark notebook that calls the private APIM Foundry gateway. */
  notebookId: '00000000-0000-0000-0000-000000000000',
  /** Base URL of the APIM Foundry gateway API (reachable only through private endpoints). */
  apimFoundryBaseUrl: 'https://<apim-name>.azure-api.net/foundry',
  /** OneLake folder (abfss) where the notebook writes results. */
  resultRoot: 'abfss://<workspace-id>@onelake.dfs.fabric.microsoft.com/<lakehouse-id>/Files/rayfin-bridge/results',
  /** Private IP of the APIM inbound private endpoint in the customer VNet (used only by the direct probe). */
  apimPrivateIp: '10.70.1.18',
} as const;
