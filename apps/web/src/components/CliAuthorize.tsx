import React from "react";
import { useAppStore } from "../appStore";
import { errorMessage, tableService, type CliDeviceCodeInfo } from "../services";

/** `/cli/auth`: Device Authorization approval screen for `draftet-app login`. */
export const CLI_AUTHORIZE_PATH = "/cli/auth";

type Props = {
  onSwitchAccount?: (userId: string) => Promise<void> | void;
  onAddAccount?: () => void;
};

function initialCodeFromUrl(): string {
  const params = new URLSearchParams(window.location.search);
  return (params.get("code") ?? "").trim().toUpperCase();
}

export function CliAuthorize({ onSwitchAccount, onAddAccount }: Props = {}) {
  const accounts = useAppStore((state) => state.auth.accounts);
  const activeAccountId = useAppStore((state) => state.auth.activeWorkspaceUserId);
  const activeAccount = accounts.find((account) => account.id === activeAccountId) ?? null;

  const [codeInput, setCodeInput] = React.useState(initialCodeFromUrl);
  const [submittedCode, setSubmittedCode] = React.useState(initialCodeFromUrl);
  const [info, setInfo] = React.useState<CliDeviceCodeInfo | null>(null);
  const [loading, setLoading] = React.useState(false);
  const [busy, setBusy] = React.useState(false);
  const [done, setDone] = React.useState<"approved" | "denied" | null>(null);
  const [error, setError] = React.useState<string | null>(null);

  React.useEffect(() => {
    if (!submittedCode) {
      setInfo(null);
      return;
    }
    let active = true;
    setLoading(true);
    setError(null);
    tableService.cliDeviceCode(submittedCode).then(
      (loaded) => {
        if (!active) return;
        setInfo(loaded);
        setLoading(false);
      },
      (reason) => {
        if (!active) return;
        setInfo(null);
        setError(errorMessage(reason));
        setLoading(false);
      },
    );
    return () => { active = false; };
  }, [submittedCode, activeAccountId]);

  async function approve() {
    if (!info) return;
    setBusy(true);
    setError(null);
    try {
      await tableService.cliApproveDeviceCode(info.request.userCode);
      setDone("approved");
    } catch (reason) {
      setError(errorMessage(reason));
    } finally {
      setBusy(false);
    }
  }

  async function deny() {
    if (!info) return;
    setBusy(true);
    setError(null);
    try {
      await tableService.cliDenyDeviceCode(info.request.userCode);
      setDone("denied");
    } catch (reason) {
      setError(errorMessage(reason));
    } finally {
      setBusy(false);
    }
  }

  if (done) {
    return (
      <main className="auth-shell">
        <div className="auth-panel oauth-panel">
          <h1 className="oauth-title">
            {done === "approved" ? "CLI signed in" : "CLI login denied"}
          </h1>
          <p className="oauth-copy">
            {done === "approved" ? (
              <>
                <strong>{info?.request.label}</strong> is now signed in to{" "}
                <strong>{info?.workspace.name}</strong> as{" "}
                <strong>{info?.user.email}</strong>. You can return to your terminal and close this tab.
              </>
            ) : (
              "The CLI login request was denied. You can close this tab."
            )}
          </p>
          <div className="oauth-actions">
            <button
              type="button"
              className="agent-button agent-button-primary"
              onClick={() => window.location.assign("/")}
            >
              Back to workspace
            </button>
          </div>
        </div>
      </main>
    );
  }

  return (
    <main className="auth-shell">
      <div className="auth-panel oauth-panel">
        <h1 className="oauth-title">Authorize draftet-app CLI</h1>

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

        {!submittedCode ? (
          <form
            className="cli-code-form"
            onSubmit={(event) => {
              event.preventDefault();
              const clean = codeInput.trim().toUpperCase();
              if (clean) setSubmittedCode(clean);
            }}
          >
            <p className="oauth-copy">Enter the code printed by <code>draftet-app login</code>:</p>
            <input
              autoFocus
              aria-label="CLI login code"
              placeholder="ABCD-1234"
              value={codeInput}
              onChange={(event) => setCodeInput(event.currentTarget.value.toUpperCase())}
            />
            <div className="oauth-actions">
              <button type="submit" className="agent-button agent-button-primary" disabled={!codeInput.trim()}>
                Continue
              </button>
            </div>
          </form>
        ) : loading ? (
          <p className="oauth-copy">Checking login code…</p>
        ) : info ? (
          <>
            <p className="oauth-copy">
              <strong>{info.request.label}</strong> wants to sign in to{" "}
              <strong>{info.workspace.name}</strong> as <strong>{info.user.email}</strong>.
            </p>
            <div className="cli-device-code" aria-label="Confirmation code">
              {info.request.userCode}
            </div>
            <p className="oauth-copy">
              Confirm this code matches what your terminal printed. You can revoke CLI logins anytime in{" "}
              <strong>Settings &rarr; User</strong>.
            </p>
            {!info.canManageApps && (
              <p className="oauth-copy oauth-warning">
                Your account in <strong>{info.workspace.name}</strong> does not have the{" "}
                <code>manage_apps</code> permission, so creating or deploying apps will be blocked.
              </p>
            )}
            {error && <p className="auth-error error" role="alert">{error}</p>}
            <div className="oauth-actions">
              <button type="button" className="agent-button" disabled={busy} onClick={() => void deny()}>
                Deny
              </button>
              <button type="button" className="agent-button agent-button-primary" disabled={busy} onClick={() => void approve()}>
                {busy ? "Approving…" : "Approve"}
              </button>
            </div>
          </>
        ) : (
          <>
            {error && <p className="auth-error error" role="alert">{error}</p>}
            <div className="oauth-actions">
              <button
                type="button"
                className="agent-button"
                onClick={() => {
                  setSubmittedCode("");
                  setCodeInput("");
                  setError(null);
                }}
              >
                Enter another code
              </button>
            </div>
          </>
        )}
      </div>
    </main>
  );
}
