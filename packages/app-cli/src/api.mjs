async function requestJson(url, options) {
  const response = await fetch(url, options);
  const text = await response.text();
  let body;
  try {
    body = text ? JSON.parse(text) : {};
  } catch {
    body = { error: text };
  }
  if (!response.ok) {
    const err = new Error(body?.error || `HTTP ${response.status} from ${url}`);
    err.status = response.status;
    err.code = body?.code;
    err.body = body;
    throw err;
  }
  return body;
}

export function createDeployApi({ url, appId, deployKey, token }) {
  const bearer = String(token || deployKey || "").trim();
  if (!bearer) {
    throw new Error(
      "Missing deploy credentials: run `draftet-app login` or set DRAFTET_DEPLOY_KEY=dk_deploy_... (create a Deploy key in App -> Settings)",
    );
  }
  if (!bearer.startsWith("dk_deploy_") && !bearer.startsWith("dk_cli_")) {
    const hint = bearer.startsWith("dk_server_")
      ? " (received a server key `dk_server_...`, which only works with `draftet-app call`, not `deploy`)"
      : "";
    throw new Error(
      `Invalid DRAFTET_DEPLOY_KEY: deploy and codegen require a deploy key starting with "dk_deploy_" (or a CLI login via \`draftet-app login\`)${hint}. Create a Deploy key in App -> Settings.`,
    );
  }
  const base = `${url.replace(/\/+$/, "")}/api/app/v1/${encodeURIComponent(appId)}`;
  const headers = {
    Authorization: `Bearer ${bearer}`,
    "Content-Type": "application/json",
  };

  return {
    fetchSchema: (extraTableIds = []) => {
      const clean = (extraTableIds ?? []).filter(Boolean);
      const query = clean.length > 0 ? `?tableIds=${encodeURIComponent(clean.join(","))}` : "";
      return requestJson(`${base}/schema${query}`, { method: "GET", headers });
    },
    deploy: (payload) => requestJson(`${base}/deploy`, { method: "POST", headers, body: JSON.stringify(payload) }),
    listDeployments: () => requestJson(`${base}/deployments`, { method: "GET", headers }),
    getDeployment: (deploymentId) =>
      requestJson(`${base}/deployments/${encodeURIComponent(deploymentId)}`, { method: "GET", headers }),
  };
}

export function createCliApi({ url, token = null }) {
  const origin = String(url || "").replace(/\/+$/, "");
  const authHeaders = () => ({
    "Content-Type": "application/json",
    ...(token ? { Authorization: `Bearer ${token}` } : {}),
  });

  return {
    createDeviceCode: (label) =>
      requestJson(`${origin}/api/cli/device-code`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(label ? { label } : {}),
      }),
    pollDeviceToken: async (deviceCode) => {
      const response = await fetch(`${origin}/api/cli/device-token`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ deviceCode }),
      });
      const text = await response.text();
      let body;
      try {
        body = text ? JSON.parse(text) : {};
      } catch {
        body = { error: text };
      }
      if (response.status === 202 || body?.status === "pending") {
        return { status: "pending" };
      }
      if (response.ok && body?.status === "approved") {
        return body;
      }
      if (response.status === 403 || body?.status === "denied") {
        return { status: "denied", error: body?.error || "Login request was denied." };
      }
      if (response.status === 410 || body?.status === "expired") {
        return { status: "expired", error: body?.error || "Login code expired." };
      }
      throw new Error(body?.error || `HTTP ${response.status} polling login status`);
    },
    whoami: () => requestJson(`${origin}/api/cli/v1/whoami`, { method: "GET", headers: authHeaders() }),
    logout: () => requestJson(`${origin}/api/cli/v1/logout`, { method: "POST", headers: authHeaders() }),
    listSpaces: () => requestJson(`${origin}/api/cli/v1/spaces`, { method: "GET", headers: authHeaders() }),
    listApps: () => requestJson(`${origin}/api/cli/v1/apps`, { method: "GET", headers: authHeaders() }),
    createApp: (payload) =>
      requestJson(`${origin}/api/cli/v1/apps`, {
        method: "POST",
        headers: authHeaders(),
        body: JSON.stringify(payload),
      }),
    listShareableTables: (appId) =>
      requestJson(`${origin}/api/cli/v1/apps/${encodeURIComponent(appId)}/tables`, {
        method: "GET",
        headers: authHeaders(),
      }),
    shareTable: (appId, tableId, access = "write") =>
      requestJson(
        `${origin}/api/cli/v1/apps/${encodeURIComponent(appId)}/tables/${encodeURIComponent(tableId)}/share`,
        {
          method: "POST",
          headers: authHeaders(),
          body: JSON.stringify({ access }),
        },
      ),
  };
}
