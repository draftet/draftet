import React from "react";
import { useAppStore } from "../appStore";
import {
  agentService,
  errorMessage,
  type Agent,
  type AgentAccessMode,
  type OAuthAuthorization,
  type OAuthClientInfo,
} from "../services";

/** `/oauth/authorize`: a program asks to act as an agent of the workspace. */
export const OAUTH_AUTHORIZE_PATH = "/oauth/authorize";

type Request = {
  clientId: string;
  redirectUri: string;
  codeChallenge: string;
  codeChallengeMethod: string;
  state: string | null;
};

type Props = {
  onSwitchAccount?: (userId: string) => Promise<void> | void;
  onAddAccount?: () => void;
};

const ACCESS_MODES: Array<{ value: AgentAccessMode; label: string; copy: string }> = [
  {
    value: "owner_edit",
    label: "Personal — read & edit",
    copy: "Acts with your access in this workspace. Edits are still recorded under this agent's name.",
  },
  {
    value: "owner_suggest",
    label: "Personal — read & suggest only",
    copy: "Reads anything you can see and proposes reviewable page suggestions, never editing directly.",
  },
  {
    value: "owner_read",
    label: "Personal — read-only",
    copy: "Reads pages and tables you can see, never making changes.",
  },
  {
    value: "shared",
    label: "Shared team agent — explicit shares only",
    copy: "Starts with access to nothing until you share pages, tables, spaces, or groups with it.",
  },
];

function accessModeBadge(mode?: AgentAccessMode): string {
  switch (mode) {
    case "owner_edit":
      return "Personal · Edit";
    case "owner_suggest":
      return "Personal · Suggest";
    case "owner_read":
      return "Personal · Read";
    default:
      return "Shared";
  }
}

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

/**
 * Where the code goes: a program on this computer (a loopback address), or a site, which the
 * person must recognize since any program can register under any name.
 */
function destination(redirectUri: string): { host: string; local: boolean } {
  const url = new URL(redirectUri);
  return { host: url.host, local: ["127.0.0.1", "localhost", "[::1]"].includes(url.hostname) };
}

/** Sends the browser back to the program, with an error instead of a code: once n knows the address is the program's. */
function deny(request: Request) {
  const url = new URL(request.redirectUri);
  url.searchParams.set("error", "access_denied");
  if (request.state) url.searchParams.set("state", request.state);
  window.location.assign(url.toString());
}

export function OAuthAuthorize({ onSwitchAccount, onAddAccount }: Props = {}) {
  const request = React.useMemo(requestFromUrl, []);
  const accounts = useAppStore((state) => state.auth.accounts);
  const activeAccountId = useAppStore((state) => state.auth.activeWorkspaceUserId);
  const activeAccount = accounts.find((account) => account.id === activeAccountId) ?? null;
  const workspaceName = useAppStore((state) => {
    const id = state.auth.workspaceId;
    return (
      state.auth.workspaces.find((workspace) => workspace.id === id)?.name ??
      state.auth.accounts.find((account) => account.id === state.auth.activeWorkspaceUserId)?.workspace.name ??
      null
    );
  });
  const [client, setClient] = React.useState<OAuthClientInfo | null>(null);
  const [agents, setAgents] = React.useState<Agent[]>([]);
  // An existing agent's id, or "new" for one made for the program.
  const [choice, setChoice] = React.useState("new");
  const [name, setName] = React.useState("");
  const [accessMode, setAccessMode] = React.useState<AgentAccessMode>("owner_edit");
  const [error, setError] = React.useState<string | null>(null);
  const [busy, setBusy] = React.useState(false);

  React.useEffect(() => {
    if (!request) return;
    agentService.oauthClient(request.clientId, request.redirectUri).then(setClient).catch((err) => setError(errorMessage(err)));
  }, [request]);

  React.useEffect(() => {
    if (!request) return;
    setChoice("new");
    // Those whose page the user manages; personal agents can only be connected by their owner.
    agentService
      .list()
      .then((list) =>
        setAgents(
          list.filter(
            (agent) =>
              agent.canManage &&
              (!agent.accessMode || agent.accessMode === "shared" || agent.ownerId === activeAccountId),
          ),
        ),
      )
      .catch(() => setAgents([]));
  }, [request, activeAccountId]);

  React.useEffect(() => {
    if (client && !name) setName(client.name);
  }, [client, name]);

  if (!request) {
    return (
      <main className="auth-shell">
        <div className="auth-panel">
          <h1 className="oauth-title">Connect an agent</h1>
          <p className="auth-error error">This link is missing what n needs to connect a program.</p>
        </div>
      </main>
    );
  }

  function allow(request: Request) {
    setBusy(true);
    setError(null);
    const base = {
      client_id: request.clientId,
      redirect_uri: request.redirectUri,
      code_challenge: request.codeChallenge,
      code_challenge_method: request.codeChallengeMethod,
      ...(request.state ? { state: request.state } : {}),
    };
    const values: OAuthAuthorization =
      choice === "new" ? { ...base, agentName: name.trim(), accessMode } : { ...base, agentId: choice };
    agentService
      .authorize(values)
      .then((redirectTo) => window.location.assign(redirectTo))
      .catch((err) => {
        setError(errorMessage(err));
        setBusy(false);
      });
  }

  return (
    <main className="auth-shell">
      <form
        className="auth-panel oauth-panel"
        onSubmit={(event) => {
          event.preventDefault();
          allow(request);
        }}
      >
        <h1 className="oauth-title">Connect an agent</h1>
        {client ? (
          <p className="oauth-copy">
            <strong>{client.name}</strong> asks to connect to{workspaceName ? <> <strong>{workspaceName}</strong></> : " this workspace"}.
          </p>
        ) : (
          !error && <p className="oauth-copy">Loading…</p>
        )}
        {(accounts.length > 1 || onAddAccount) && (
          <div className="oauth-workspace-bar">
            {accounts.length > 1 && onSwitchAccount ? (
              <label className="oauth-workspace-select">
                <span>Workspace</span>
                <select
                  value={activeAccountId ?? ""}
                  disabled={busy}
                  onChange={(event) => {
                    const nextId = event.currentTarget.value;
                    if (nextId && nextId !== activeAccountId) void onSwitchAccount(nextId);
                  }}
                >
                  {accounts.map((account) => (
                    <option key={account.id} value={account.id}>
                      {account.workspace.name} ({account.email})
                    </option>
                  ))}
                </select>
              </label>
            ) : (
              activeAccount && (
                <span className="oauth-copy">
                  Signed in as <strong>{activeAccount.email}</strong>
                </span>
              )
            )}
            {onAddAccount && (
              <button type="button" className="agent-link-button" onClick={onAddAccount} disabled={busy}>
                Switch account
              </button>
            )}
          </div>
        )}
        {client && <Destination redirectUri={request.redirectUri} />}
        {client && (
          <fieldset className="oauth-choice">
            <legend>Connect as</legend>
            <label>
              <input type="radio" name="agent" checked={choice === "new"} onChange={() => setChoice("new")} />
              <span>A new agent</span>
            </label>
            {choice === "new" && (
              <div className="oauth-new-agent">
                <input
                  aria-label="Name of the new agent"
                  placeholder="Agent name"
                  value={name}
                  onChange={(event) => setName(event.currentTarget.value)}
                  required
                />
                <label className="oauth-mode-field">
                  <span>Access level</span>
                  <select
                    value={accessMode}
                    onChange={(event) => setAccessMode(event.currentTarget.value as AgentAccessMode)}
                  >
                    {ACCESS_MODES.map((mode) => (
                      <option key={mode.value} value={mode.value}>
                        {mode.label}
                      </option>
                    ))}
                  </select>
                </label>
                <p className="oauth-mode-hint">{ACCESS_MODES.find((mode) => mode.value === accessMode)?.copy}</p>
              </div>
            )}
            {agents.map((agent) => (
              <label key={agent.id}>
                <input type="radio" name="agent" checked={choice === agent.id} onChange={() => setChoice(agent.id)} />
                <span>{agent.name}</span>
                <span className="agent-mode-pill">{accessModeBadge(agent.accessMode)}</span>
              </label>
            ))}
          </fieldset>
        )}
        {error && <p className="auth-error error">{error}</p>}
        <div className="oauth-actions">
          <button type="button" className="agent-button" onClick={() => deny(request)} disabled={busy || !client}>Deny</button>
          <button type="submit" className="agent-button agent-button-primary" disabled={busy || !client || (choice === "new" && !name.trim())}>
            Allow
          </button>
        </div>
      </form>
    </main>
  );
}

function Destination({ redirectUri }: { redirectUri: string }) {
  const { host, local } = destination(redirectUri);
  return local ? (
    <p className="oauth-copy">
      Allowing it connects the program running on this computer (<strong>{host}</strong>).
    </p>
  ) : (
    <p className="oauth-copy oauth-warning">
      Allowing it connects <strong>{host}</strong>. Allow it only if you know this address: any program can call itself{" "}
      anything.
    </p>
  );
}
