import React from "react";
import { useAppStore } from "../appStore";
import type { AppOAuthConsentClient } from "../client/Tables";
import { errorMessage, tableService } from "../services";

/** `/oauth/app/authorize`: an external frontend (e.g. Next.js) asks to call an app's public functions as the signed-in user. */
export const APP_OAUTH_AUTHORIZE_PATH = "/oauth/app/authorize";

type Request = {
  clientId: string;
  redirectUri: string;
  codeChallenge: string;
  codeChallengeMethod: string;
  state: string | null;
};

function requestFromUrl(): Request | null {
  const params = new URLSearchParams(window.location.search);
  const clientId = params.get("client_id");
  const redirectUri = params.get("redirect_uri");
  const codeChallenge = params.get("code_challenge");
  if (params.get("response_type") !== "code" || !clientId || !redirectUri || !codeChallenge) return null;
  return {
    clientId,
    redirectUri,
    codeChallenge,
    codeChallengeMethod: params.get("code_challenge_method") ?? "plain",
    state: params.get("state"),
  };
}

function destination(redirectUri: string): { host: string; local: boolean } {
  const url = new URL(redirectUri);
  return { host: url.host, local: ["127.0.0.1", "localhost", "[::1]"].includes(url.hostname) };
}

function deny(request: Request) {
  const url = new URL(request.redirectUri);
  url.searchParams.set("error", "access_denied");
  if (request.state) url.searchParams.set("state", request.state);
  window.location.assign(url.toString());
}

export function AppOAuthAuthorize() {
  const request = React.useMemo(requestFromUrl, []);
  const workspaceName = useAppStore((state) => {
    const id = state.auth.workspaceId;
    return state.auth.workspaces.find((workspace) => workspace.id === id)?.name ?? null;
  });
  const activeAccount = useAppStore((state) =>
    state.auth.accounts.find((account) => account.id === state.auth.activeWorkspaceUserId) ?? null,
  );
  const [client, setClient] = React.useState<AppOAuthConsentClient | null>(null);
  const [error, setError] = React.useState<string | null>(null);
  const [busy, setBusy] = React.useState(false);

  React.useEffect(() => {
    if (!request) return;
    tableService
      .appOAuthClient(request.clientId, request.redirectUri)
      .then(setClient)
      .catch((err) => setError(errorMessage(err)));
  }, [request]);

  if (!request) {
    return (
      <main className="auth-shell">
        <div className="auth-panel">
          <h1 className="oauth-title">Authorize external app</h1>
          <p className="auth-error error">This link is missing required OAuth parameters.</p>
        </div>
      </main>
    );
  }

  function allow(req: Request) {
    setBusy(true);
    setError(null);
    tableService
      .appOAuthAuthorize({
        client_id: req.clientId,
        redirect_uri: req.redirectUri,
        code_challenge: req.codeChallenge,
        code_challenge_method: req.codeChallengeMethod,
        ...(req.state ? { state: req.state } : {}),
      })
      .then((redirectTo) => window.location.assign(redirectTo))
      .catch((err) => {
        setError(errorMessage(err));
        setBusy(false);
      });
  }

  const dest = client ? destination(request.redirectUri) : null;

  return (
    <main className="auth-shell">
      <form
        className="auth-panel oauth-panel"
        onSubmit={(event) => {
          event.preventDefault();
          allow(request);
        }}
      >
        <h1 className="oauth-title">Authorize external app</h1>
        {client ? (
          <p className="oauth-copy">
            <strong>{client.name}</strong> wants to connect to <strong>{client.appName}</strong>
            {workspaceName ? <> in <strong>{workspaceName}</strong></> : null} as{" "}
            <strong>{activeAccount?.name || activeAccount?.email || "you"}</strong>. It will be able
            to call this app&apos;s <code>public</code> functions with your identity.
          </p>
        ) : (
          !error && <p className="oauth-copy">Loading…</p>
        )}
        {dest && (
          dest.local ? (
            <p className="oauth-copy">
              Allowing it redirects back to the app running on this computer (<strong>{dest.host}</strong>).
            </p>
          ) : (
            <p className="oauth-copy oauth-warning">
              Allowing it sends your authorization code to <strong>{dest.host}</strong>. Make sure you trust this site.
            </p>
          )
        )}
        {error && <p className="auth-error error">{error}</p>}
        <div className="oauth-actions">
          <button type="button" className="agent-button" onClick={() => deny(request)} disabled={busy || !client}>
            Deny
          </button>
          <button type="submit" className="agent-button agent-button-primary" disabled={busy || !client}>
            Allow
          </button>
        </div>
      </form>
    </main>
  );
}
