import React from "react";
import { appIcons } from "../icons";
import { AppIcon } from "./AppIcon";
import { Button } from "./Button";
import { authService, type AuthMethod, type PasswordLoginPolicy } from "../services";
import { isApp, serverUrl, setServerUrl } from "../client/server";

type AuthScreenProps = {
  initialError?: string | null;
  onDone?: () => void;
  onSubmit: (
    mode: "login" | "register",
    values: {
      name: string;
      workspace: string;
      workspaceName: string;
      workspaceSlug: string;
      email: string;
      password: string;
    },
  ) => Promise<void>;
};

export function AuthScreen({ initialError = null, onDone, onSubmit }: AuthScreenProps) {
  const [mode, setMode] = React.useState<"login" | "register">("login");
  const [registrationAllowed, setRegistrationAllowed] = React.useState(true);
  const [setupRequired, setSetupRequired] = React.useState(false);
  // The app isn't served by a server, so it asks which one.
  const [server, setServer] = React.useState(() => (isApp ? serverUrl() : ""));
  const [name, setName] = React.useState("");
  const [workspace, setWorkspace] = React.useState("");
  const [workspaceName, setWorkspaceName] = React.useState("");
  const [workspaceSlug, setWorkspaceSlug] = React.useState("");
  const [email, setEmail] = React.useState("");
  const [password, setPassword] = React.useState("");
  const [error, setError] = React.useState<string | null>(initialError);
  const [pending, setPending] = React.useState(false);
  const [methods, setMethods] = React.useState<AuthMethod[]>([]);
  const [passwordLogin, setPasswordLogin] = React.useState<PasswordLoginPolicy>("allowed");

  React.useEffect(() => {
    if (isApp) return;
    let cancelled = false;
    void authService
      .config()
      .then((cfg) => {
        if (cancelled) return;
        setRegistrationAllowed(cfg.registrationAllowed);
        setSetupRequired(cfg.setupRequired);
        if (cfg.setupRequired) {
          setMode("register");
        } else if (!cfg.registrationAllowed) {
          setMode("login");
        }
      })
      .catch(() => {
        // Leave defaults if config cannot be fetched.
      });
    return () => {
      cancelled = true;
    };
  }, []);

  async function submit(event: React.FormEvent) {
    event.preventDefault();
    setError(null);
    setPending(true);

    try {
      if (isApp) setServerUrl(server);
      await onSubmit(mode, { name, workspace, workspaceName, workspaceSlug, email, password });
      onDone?.();
    } catch (err) {
      setError(err instanceof Error ? err.message : "Request failed");
    } finally {
      setPending(false);
    }
  }

  async function findSso() {
    if (isApp && !server.trim()) {
      setError("Enter the server's address first");
      return;
    }
    if (!workspace.trim()) {
      setError("Enter your workspace first");
      return;
    }

    setError(null);
    setPending(true);
    try {
      if (isApp) setServerUrl(server);
      const available = await authService.methods(workspace.trim());
      setMethods(available.methods);
      setPasswordLogin(available.passwordLogin);
      if (available.methods.length === 0) setError("This workspace has no enabled single sign-on provider");
      if (available.methods.length === 1) authService.startSso(workspace.trim(), available.methods[0]);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Single sign-on is unavailable");
    } finally {
      setPending(false);
    }
  }

  const showTabs = registrationAllowed && !setupRequired;

  return (
    <main className="auth-shell">
      <form className="auth-panel" onSubmit={submit}>
        <div className="brand">Draftet</div>
        {setupRequired && (
          <p className="auth-policy-note">Create your first workspace to finish setting up this server.</p>
        )}
        {showTabs && (
          <div className="auth-tabs">
            <button type="button" data-active={mode === "login"} onClick={() => setMode("login")}>
              Log in
            </button>
            <button type="button" data-active={mode === "register"} onClick={() => setMode("register")}>
              Register
            </button>
          </div>
        )}
        {isApp && (
          <input
            value={server}
            onChange={(event) => setServer(event.currentTarget.value)}
            placeholder="Server address"
            inputMode="url"
            autoCapitalize="none"
            autoCorrect="off"
            required
          />
        )}
        {mode === "register" && (
          <>
            <input value={name} onChange={(event) => setName(event.currentTarget.value)} placeholder="Name" />
            <input
              value={workspaceName}
              onChange={(event) => {
                const value = event.currentTarget.value;
                setWorkspaceName(value);
                setWorkspaceSlug(slugify(value));
              }}
              placeholder="Workspace name"
              required
            />
            <input
              value={workspaceSlug}
              onChange={(event) => setWorkspaceSlug(slugify(event.currentTarget.value))}
              placeholder="Workspace URL"
              minLength={2}
              required
            />
          </>
        )}
        {mode === "login" && (
          <input
            value={workspace}
            onChange={(event) => setWorkspace(event.currentTarget.value)}
            placeholder="Workspace slug or ID"
            required
          />
        )}
        <input value={email} onChange={(event) => setEmail(event.currentTarget.value)} placeholder="Email" type="email" />
        <input
          value={password}
          onChange={(event) => setPassword(event.currentTarget.value)}
          placeholder="Password"
          type="password"
        />
        {error && <div className="error auth-error">{error}</div>}
        <Button type="submit" variant="primary" disabled={pending}>
          <AppIcon icon={mode === "login" ? appIcons.login : appIcons.userAdd} />
          {pending ? "Please wait..." : mode === "login" ? "Log in" : "Create account"}
        </Button>
        {mode === "login" && passwordLogin === "owner_recovery" && (
          <p className="auth-policy-note">Password login is available only to workspace owners for account recovery.</p>
        )}
        {mode === "login" && (
          <>
            <div className="auth-divider"><span>or</span></div>
            <Button type="button" disabled={pending} onClick={() => void findSso()}>Continue with SSO</Button>
            {methods.length > 1 && <div className="auth-methods">{methods.map((method) => (
              <button type="button" key={method.id} onClick={() => authService.startSso(workspace.trim(), method)}>{method.name}</button>
            ))}</div>}
          </>
        )}
      </form>
    </main>
  );
}

function slugify(value: string): string {
  return value.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "").slice(0, 80);
}
