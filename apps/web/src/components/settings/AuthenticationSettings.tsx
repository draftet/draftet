import React from "react";
import { appIcons } from "../../icons";
import {
  authConnectionService,
  type OidcConnection,
  type OidcConnectionInput,
  type OidcGroupMappingPreview,
  type PermissionGroup,
  type ScimTokenSummary,
  type SsoRolloutSummary,
  type WorkspaceAuthenticationPolicy,
} from "../../services";
import { AppIcon } from "../AppIcon";
import { DetailDialog } from "../DetailDialog";
import {
  accountTypeLabel,
  formatSessionTime,
  message,
  SettingsPageHeader,
  SettingsSubpageHeader,
} from "./shared";

export function AuthenticationSettings({
  workspaceId,
  groups,
}: {
  workspaceId: string;
  groups: readonly PermissionGroup[];
}) {
  const [connections, setConnections] = React.useState<OidcConnection[]>([]);
  const [policy, setPolicy] = React.useState<WorkspaceAuthenticationPolicy>("password_or_sso");
  const [rolloutSummary, setRolloutSummary] = React.useState<SsoRolloutSummary | null>(null);
  const [scimBaseUrl, setScimBaseUrl] = React.useState<string>("");
  const [scimTokens, setScimTokens] = React.useState<readonly ScimTokenSummary[]>([]);
  const [scimTokenName, setScimTokenName] = React.useState("");
  const [createdScimSecret, setCreatedScimSecret] = React.useState<string | null>(null);
  const [scimError, setScimError] = React.useState<string | null>(null);
  const [confirmingSsoRequired, setConfirmingSsoRequired] = React.useState(false);
  const [editing, setEditing] = React.useState<OidcConnection | null>(null);
  const [creating, setCreating] = React.useState(false);
  const [clientSecret, setClientSecret] = React.useState("");
  const [copiedValue, setCopiedValue] = React.useState<string | null>(null);
  const [newExtGroup, setNewExtGroup] = React.useState("");
  const [newGroupId, setNewGroupId] = React.useState("");
  const [previewInput, setPreviewInput] = React.useState("");
  const [previewResult, setPreviewResult] = React.useState<OidcGroupMappingPreview | null>(null);
  const [pending, setPending] = React.useState(true);
  const [error, setError] = React.useState<string | null>(null);

  React.useEffect(() => {
    if (!groups.some((g) => g.id === newGroupId)) {
      setNewGroupId(groups[0]?.id ?? "");
    }
  }, [groups, newGroupId]);

  const load = React.useCallback(async () => {
    setPending(true);
    setError(null);
    try {
      const settings = await authConnectionService.list(workspaceId);
      setConnections(settings.connections);
      setPolicy(settings.authenticationPolicy);
      setRolloutSummary(settings.rolloutSummary ?? null);
      setScimBaseUrl(settings.scimBaseUrl ?? "");
      setScimTokens(settings.scimTokens ?? []);
      setEditing((current) => {
        if (!current || current.id === "new") return current;
        const refreshed = settings.connections.find((connection) => connection.id === current.id);
        return refreshed ? cloneConnection(refreshed) : current;
      });
    } catch (reason) {
      setError(message(reason));
    } finally {
      setPending(false);
    }
  }, [workspaceId]);

  React.useEffect(() => {
    void load();
  }, [load]);

  React.useEffect(() => {
    function tested(event: MessageEvent) {
      if (event.data?.type === "authentication_connection_test_completed") void load();
    }
    window.addEventListener("message", tested);
    window.addEventListener("focus", load);
    return () => {
      window.removeEventListener("message", tested);
      window.removeEventListener("focus", load);
    };
  }, [load]);

  async function applyPolicy(authenticationPolicy: WorkspaceAuthenticationPolicy) {
    const previous = policy;
    setPolicy(authenticationPolicy);
    setPending(true);
    setError(null);
    try {
      setPolicy(await authConnectionService.updatePolicy(workspaceId, authenticationPolicy));
      setConfirmingSsoRequired(false);
      await load();
    } catch (reason) {
      setPolicy(previous);
      setError(message(reason));
    } finally {
      setPending(false);
    }
  }

  function requestPolicyChange(authenticationPolicy: WorkspaceAuthenticationPolicy) {
    if (authenticationPolicy === "sso_required" && policy !== "sso_required") {
      if (rolloutSummary && rolloutSummary.activeConnectionCount > 0) {
        setError(null);
        setConfirmingSsoRequired(true);
        return;
      }
    }
    void applyPolicy(authenticationPolicy);
  }

  function closeEditor() {
    setEditing(null);
    setCreating(false);
    setClientSecret("");
    setCopiedValue(null);
    setNewExtGroup("");
    setPreviewInput("");
    setPreviewResult(null);
    setError(null);
  }

  async function copy(value: string) {
    await navigator.clipboard.writeText(value);
    setCopiedValue(value);
  }

  async function save(event: React.FormEvent) {
    event.preventDefault();
    if (!editing) return;
    setPending(true);
    setError(null);
    if (creating) {
      try {
        const created = await authConnectionService.create(workspaceId, { name: editing.name.trim() });
        setEditing(cloneConnection(created));
        setCreating(false);
        await load();
      } catch (reason) {
        setError(message(reason));
      } finally {
        setPending(false);
      }
      return;
    }
    try {
      const updated = await authConnectionService.update(workspaceId, editing.id, connectionInput(editing, clientSecret));
      setEditing(cloneConnection(updated));
      setClientSecret("");
      await load();
    } catch (reason) {
      setError(message(reason));
    } finally {
      setPending(false);
    }
  }

  async function runConnectionAction(action: "activate" | "disable") {
    if (!editing || creating) return;
    setPending(true);
    setError(null);
    try {
      if (action === "activate") {
        await authConnectionService.update(workspaceId, editing.id, connectionInput(editing, clientSecret));
      }
      const updated =
        action === "activate"
          ? await authConnectionService.activate(workspaceId, editing.id)
          : await authConnectionService.disable(workspaceId, editing.id);
      setEditing(cloneConnection(updated));
      setClientSecret("");
      await load();
    } catch (reason) {
      setError(message(reason));
    } finally {
      setPending(false);
    }
  }

  async function testConnection() {
    if (!editing || creating) return;
    const popup = window.open("about:blank", "sso-connection-test", "popup,width=720,height=760");
    setPending(true);
    setError(null);
    try {
      const updated = await authConnectionService.update(workspaceId, editing.id, connectionInput(editing, clientSecret));
      setEditing(cloneConnection(updated));
      setClientSecret("");
      const url = await authConnectionService.test(workspaceId, editing.id);
      if (popup) popup.location.href = url;
      else window.location.assign(url);
    } catch (reason) {
      popup?.close();
      setError(message(reason));
    } finally {
      setPending(false);
    }
  }

  async function remove() {
    if (!editing || creating) return;
    setPending(true);
    setError(null);
    try {
      await authConnectionService.delete(workspaceId, editing.id);
      closeEditor();
      await load();
    } catch (reason) {
      setError(message(reason));
      setPending(false);
    }
  }

  async function addGroupMapping(event: React.FormEvent) {
    event.preventDefault();
    if (!editing || creating || !newExtGroup.trim() || !newGroupId) return;
    setPending(true);
    setError(null);
    try {
      await authConnectionService.createGroupMapping(workspaceId, editing.id, {
        externalGroup: newExtGroup.trim(),
        groupId: newGroupId,
      });
      setNewExtGroup("");
      setPreviewResult(null);
      await load();
    } catch (reason) {
      setError(message(reason));
    } finally {
      setPending(false);
    }
  }

  async function removeGroupMapping(mappingId: string) {
    if (!editing || creating) return;
    setPending(true);
    setError(null);
    try {
      await authConnectionService.deleteGroupMapping(workspaceId, editing.id, mappingId);
      setPreviewResult(null);
      await load();
    } catch (reason) {
      setError(message(reason));
    } finally {
      setPending(false);
    }
  }

  async function runGroupPreview(event: React.FormEvent) {
    event.preventDefault();
    if (!editing || creating) return;
    const sample = previewInput
      .split(/[\n,]+/)
      .map((item) => item.trim())
      .filter(Boolean);
    setPending(true);
    setError(null);
    try {
      setPreviewResult(await authConnectionService.previewGroupMappings(workspaceId, editing.id, sample));
    } catch (reason) {
      setError(message(reason));
    } finally {
      setPending(false);
    }
  }

  async function generateScimToken(event: React.FormEvent) {
    event.preventDefault();
    if (!scimTokenName.trim()) return;
    setPending(true);
    setScimError(null);
    try {
      const created = await authConnectionService.createScimToken(workspaceId, scimTokenName.trim());
      setCreatedScimSecret(created.secret);
      setScimTokenName("");
      await load();
    } catch (reason) {
      setScimError(message(reason));
    } finally {
      setPending(false);
    }
  }

  async function revokeScimToken(tokenId: string) {
    setPending(true);
    setScimError(null);
    try {
      await authConnectionService.revokeScimToken(workspaceId, tokenId);
      await load();
    } catch (reason) {
      setScimError(message(reason));
    } finally {
      setPending(false);
    }
  }

  function setClaimMapping(key: string, value: string) {
    if (!editing) return;
    const next = { ...(editing.claimMappings ?? {}) };
    if (value.trim()) next[key] = value;
    else delete next[key];
    setEditing({ ...editing, claimMappings: next });
  }

  function setAuthParam(key: string, value: string) {
    if (!editing) return;
    const next = { ...(editing.authParams ?? {}) };
    if (value.trim()) next[key] = value;
    else delete next[key];
    setEditing({ ...editing, authParams: next });
  }

  if (editing) {
    return (
      <div className="settings-page">
        <SettingsSubpageHeader
          backLabel="Authentication"
          title={creating ? "New SSO connection" : editing.name}
          subtitle="Authorization Code flow with PKCE and OpenID Connect discovery."
          badge={!creating ? <span className="settings-pill">{editing.status[0].toUpperCase() + editing.status.slice(1)}</span> : undefined}
          onBack={closeEditor}
        />
        {error && <div className="settings-error">{error}</div>}
        <form className="settings-detail-section role-editor auth-connection-form" onSubmit={(event) => void save(event)}>
          <label>
            <span>Name</span>
            <input
              required
              autoFocus={creating}
              value={editing.name}
              onChange={(event) => setEditing({ ...editing, name: event.currentTarget.value })}
              placeholder="Company SSO"
            />
          </label>
          {!creating && (
            <>
              {editing.redirectUri && (
                <ReadonlyAuthUrl label="Redirect URI" value={editing.redirectUri} copied={copiedValue === editing.redirectUri} copy={copy} />
              )}
              <label>
                <span>Issuer URL</span>
                <input
                  required
                  type="url"
                  value={editing.issuer}
                  onChange={(event) => setEditing({ ...editing, issuer: event.currentTarget.value })}
                  placeholder="https://id.example.com"
                />
              </label>
              <label>
                <span>Client ID</span>
                <input required value={editing.clientId} onChange={(event) => setEditing({ ...editing, clientId: event.currentTarget.value })} />
              </label>
              <label>
                <span>Client secret</span>
                <input
                  required={creating}
                  type="password"
                  value={clientSecret}
                  onChange={(event) => setClientSecret(event.currentTarget.value)}
                  placeholder={editing.hasClientSecret ? "Leave blank to keep the current secret" : "Client secret"}
                />
              </label>
              <label>
                <span>Scopes</span>
                <input
                  value={editing.scopes.join(" ")}
                  onChange={(event) => setEditing({ ...editing, scopes: event.currentTarget.value.split(/\s+/).filter(Boolean) })}
                />
              </label>
              <label className="settings-check">
                <input
                  type="checkbox"
                  checked={editing.jitProvisioning}
                  onChange={(event) => setEditing({ ...editing, jitProvisioning: event.currentTarget.checked })}
                />
                <span>Create members on their first successful sign-in</span>
              </label>
              <label className="settings-check">
                <input
                  type="checkbox"
                  checked={editing.syncProfileOnLogin !== false}
                  onChange={(event) => setEditing({ ...editing, syncProfileOnLogin: event.currentTarget.checked })}
                />
                <span>Sync name, avatar, and verified email from provider on sign-in</span>
              </label>
              <details className="oidc-advanced-details">
                <summary>Advanced OIDC options (claims, auth params, logout)</summary>
                <div className="oidc-advanced-body">
                  <div className="oidc-advanced-grid">
                    <label>
                      <span>Email claim</span>
                      <input value={editing.claimMappings?.email ?? ""} onChange={(event) => setClaimMapping("email", event.currentTarget.value)} placeholder="email" />
                    </label>
                    <label>
                      <span>Email verified claim</span>
                      <input value={editing.claimMappings?.email_verified ?? ""} onChange={(event) => setClaimMapping("email_verified", event.currentTarget.value)} placeholder="email_verified" />
                    </label>
                    <label>
                      <span>Name claim</span>
                      <input value={editing.claimMappings?.name ?? ""} onChange={(event) => setClaimMapping("name", event.currentTarget.value)} placeholder="name" />
                    </label>
                    <label>
                      <span>Picture claim</span>
                      <input value={editing.claimMappings?.picture ?? ""} onChange={(event) => setClaimMapping("picture", event.currentTarget.value)} placeholder="picture" />
                    </label>
                    <label>
                      <span>Groups claim</span>
                      <input value={editing.claimMappings?.groups ?? ""} onChange={(event) => setClaimMapping("groups", event.currentTarget.value)} placeholder="groups" />
                    </label>
                    <label>
                      <span>Prompt</span>
                      <select value={editing.authParams?.prompt ?? ""} onChange={(event) => setAuthParam("prompt", event.currentTarget.value)}>
                        <option value="">Provider default</option>
                        <option value="login">login (always re-authenticate)</option>
                        <option value="select_account">select_account</option>
                        <option value="consent">consent</option>
                        <option value="none">none</option>
                      </select>
                    </label>
                    <label>
                      <span>Max age (seconds)</span>
                      <input type="number" min={0} value={editing.authParams?.max_age ?? ""} onChange={(event) => setAuthParam("max_age", event.currentTarget.value)} placeholder="Optional" />
                    </label>
                    <label>
                      <span>ACR values</span>
                      <input value={editing.authParams?.acr_values ?? ""} onChange={(event) => setAuthParam("acr_values", event.currentTarget.value)} placeholder="Optional" />
                    </label>
                  </div>
                  <label className="settings-check">
                    <input
                      type="checkbox"
                      checked={editing.rpInitiatedLogout === true}
                      onChange={(event) => setEditing({ ...editing, rpInitiatedLogout: event.currentTarget.checked })}
                    />
                    <span>Also sign out of the identity provider (RP-initiated logout)</span>
                  </label>
                  {editing.rpInitiatedLogout && (
                    <label>
                      <span>End session endpoint override</span>
                      <input
                        type="url"
                        value={editing.endSessionEndpoint ?? ""}
                        onChange={(event) => setEditing({ ...editing, endSessionEndpoint: event.currentTarget.value })}
                        placeholder="Leave blank to use discovery end_session_endpoint"
                      />
                    </label>
                  )}
                  {editing.backchannelLogoutUri && (
                    <ReadonlyAuthUrl label="Back-channel logout URI" value={editing.backchannelLogoutUri} copied={copiedValue === editing.backchannelLogoutUri} copy={copy} />
                  )}
                </div>
              </details>
              <div className="auth-connection-test-state">
                {editing.lastTestedAt
                  ? `Provider test passed ${new Date(editing.lastTestedAt).toLocaleString()}`
                  : editing.lastTestError
                    ? `Last provider test failed: ${editing.lastTestError}`
                    : "Provider test has not passed yet."}
              </div>
            </>
          )}
          <div className="settings-footer-actions">
            <div>
              {!creating && (
                <button className="danger" type="button" disabled={pending} onClick={() => void remove()}>
                  Delete connection
                </button>
              )}
            </div>
            <div className="settings-header-actions">
              {!creating && (
                <button type="button" disabled={pending} onClick={() => void testConnection()}>
                  Test connection
                </button>
              )}
              {!creating && editing.status === "active" && (
                <button type="button" disabled={pending} onClick={() => void runConnectionAction("disable")}>
                  Disable
                </button>
              )}
              {!creating && editing.status !== "active" && (
                <button
                  type="button"
                  disabled={pending || !editing.lastTestedAt || !!editing.lastTestError}
                  onClick={() => void runConnectionAction("activate")}
                >
                  Activate
                </button>
              )}
              <button className="primary" type="submit" disabled={pending}>
                {creating ? "Create draft" : "Save changes"}
              </button>
            </div>
          </div>
        </form>

        {!creating && (
          <section className="settings-detail-section oidc-group-mappings-section">
            <h4>Group claim mappings</h4>
            <p>
              Sync memberships from the provider's <code>{editing.claimMappings?.groups || "groups"}</code> claim on each SSO sign-in. Manual group memberships are preserved.
            </p>
            {(editing.groupMappings?.length ?? 0) === 0 ? (
              <div className="settings-empty">No group mappings configured.</div>
            ) : (
              <div className="identities-list">
                {(editing.groupMappings ?? []).map((mapping) => (
                  <div key={mapping.id} className="identity-row">
                    <div className="identity-copy">
                      <strong><code>{mapping.externalGroup}</code> → {mapping.groupName || mapping.groupId}</strong>
                    </div>
                    <button type="button" className="danger" disabled={pending} onClick={() => void removeGroupMapping(mapping.id)}>
                      Remove
                    </button>
                  </div>
                ))}
              </div>
            )}
            {groups.length > 0 ? (
              <form className="oidc-group-mapping-form" onSubmit={(event) => void addGroupMapping(event)}>
                <input value={newExtGroup} onChange={(event) => setNewExtGroup(event.currentTarget.value)} placeholder="IdP group name (e.g. engineering)" />
                <select value={newGroupId} onChange={(event) => setNewGroupId(event.currentTarget.value)}>
                  {groups.map((group) => (
                    <option key={group.id} value={group.id}>{group.name}</option>
                  ))}
                </select>
                <button className="primary" type="submit" disabled={pending || !newExtGroup.trim() || !newGroupId}>
                  Add
                </button>
              </form>
            ) : (
              <p className="settings-empty">Create a workspace group in Groups before mapping IdP groups.</p>
            )}
            {(editing.groupMappings?.length ?? 0) > 0 && (
              <form className="oidc-group-preview-form" onSubmit={(event) => void runGroupPreview(event)}>
                <input value={previewInput} onChange={(event) => setPreviewInput(event.currentTarget.value)} placeholder="Test groups (comma-separated, e.g. engineering, ops)" />
                <button type="submit" disabled={pending || !previewInput.trim()}>Preview</button>
              </form>
            )}
            {previewResult && (
              <div className="auth-rollout-summary">
                <div>
                  <strong>Matched workspace groups:</strong>{" "}
                  {previewResult.matchedGroups.length === 0
                    ? "None"
                    : previewResult.matchedGroups.map((item) => item.groupName).join(", ")}
                </div>
                {previewResult.unmatchedExternalGroups.length > 0 && (
                  <div>
                    <strong>Unmatched IdP groups:</strong> {previewResult.unmatchedExternalGroups.join(", ")}
                  </div>
                )}
              </div>
            )}
          </section>
        )}
      </div>
    );
  }

  return (
    <div className="settings-page">
      <SettingsPageHeader
        title="Authentication"
        description="Configure sign-in policy, OpenID Connect SSO providers, and SCIM 2.0 user/group provisioning."
        actions={
          <button
            className="primary"
            type="button"
            onClick={() => {
              setCreating(true);
              setEditing(emptyOidcConnection());
            }}
          >
            New connection
          </button>
        }
      />
      {error && !confirmingSsoRequired && <div className="settings-error">{error}</div>}

      <section className="settings-detail-section authentication-policy">
        <h4>Sign-in policy</h4>
        <div className="settings-field-row">
          <div className="settings-field-copy">
            <label htmlFor="auth-sign-in-policy">Allowed methods</label>
            <p>
              When SSO is required, members and guests must use an identity provider. Workspace owners keep password access for emergency recovery.
            </p>
          </div>
          <select
            id="auth-sign-in-policy"
            className="settings-policy-select"
            value={policy}
            disabled={pending}
            onChange={(event) => requestPolicyChange(event.currentTarget.value as WorkspaceAuthenticationPolicy)}
          >
            <option value="password_or_sso">Password or SSO</option>
            <option value="sso_required">Require SSO</option>
          </select>
        </div>
        {rolloutSummary && rolloutSummary.totalActiveMembers > 0 && (
          <div className="auth-rollout-summary">
            <span>
              <strong>{rolloutSummary.linkedSsoMembers} of {rolloutSummary.totalActiveMembers}</strong> active non-owner{" "}
              {rolloutSummary.totalActiveMembers === 1 ? "member has" : "members have"} linked SSO
            </span>
            {policy === "password_or_sso" && rolloutSummary.activePasswordSessions > 0 && (
              <span>
                {" · "}
                <strong>{rolloutSummary.activePasswordSessions}</strong> active password{" "}
                {rolloutSummary.activePasswordSessions === 1 ? "session" : "sessions"}
              </span>
            )}
          </div>
        )}
      </section>

      <section className="settings-detail-section">
        <h4>Identity providers (OIDC)</h4>
        {pending && connections.length === 0 && !error && <p className="settings-muted-copy">Loading identity providers…</p>}
        {!pending && connections.length === 0 && !error && (
          <div className="settings-empty">No identity providers configured yet.</div>
        )}
        {connections.length > 0 && (
          <div className="settings-data-table-wrap">
            <div className="settings-data-table oidc-connections-table-v2" role="table">
              <div className="settings-data-table-header" role="row">
                <span role="columnheader">Name</span>
                <span role="columnheader">Provider</span>
                <span role="columnheader">Linked</span>
                <span role="columnheader">Status</span>
                <span role="columnheader" aria-hidden="true" />
              </div>
              <div role="rowgroup">
                {connections.map((connection) => (
                  <button
                    className="settings-data-table-row settings-clickable-row"
                    type="button"
                    role="row"
                    key={connection.id}
                    onClick={() => {
                      setCreating(false);
                      setEditing(cloneConnection(connection));
                      setPreviewResult(null);
                    }}
                  >
                    <span className="settings-data-table-name" role="cell">
                      <AppIcon icon={appIcons.lock} size={15} />
                      <strong>{connection.name}</strong>
                    </span>
                    <span role="cell" className="settings-summary-cell">{connection.issuer || "Not configured"}</span>
                    <span role="cell">{connection.linkedUserCount ?? 0}</span>
                    <span role="cell">{connection.status[0].toUpperCase() + connection.status.slice(1)}</span>
                    <span role="cell" className="settings-row-chevron" aria-hidden="true">
                      <AppIcon icon={appIcons.chevronRight} size={14} />
                    </span>
                  </button>
                ))}
              </div>
            </div>
          </div>
        )}
      </section>

      <section className="settings-detail-section">
        <h4>SCIM 2.0 provisioning</h4>
        <p>Automatically provision, update, and deactivate workspace users and groups from Okta, Microsoft Entra ID, or Authentik.</p>
        {scimError && <div className="settings-error">{scimError}</div>}
        {scimBaseUrl && <ReadonlyAuthUrl label="SCIM base URL" value={scimBaseUrl} copied={copiedValue === scimBaseUrl} copy={copy} />}
        {createdScimSecret && (
          <div className="settings-notice scim-secret-banner">
            <p><strong>Copy this SCIM bearer token now</strong> — it will not be shown again.</p>
            <ReadonlyAuthUrl label="Bearer token" value={createdScimSecret} copied={copiedValue === createdScimSecret} copy={copy} />
            <button type="button" onClick={() => setCreatedScimSecret(null)}>Dismiss</button>
          </div>
        )}
        <form className="scim-token-create-form" onSubmit={(event) => void generateScimToken(event)}>
          <input
            value={scimTokenName}
            onChange={(event) => setScimTokenName(event.currentTarget.value)}
            placeholder="Token label (e.g. Okta Production)"
            maxLength={80}
          />
          <button className="primary" type="submit" disabled={pending || !scimTokenName.trim()}>
            Generate token
          </button>
        </form>
        {scimTokens.length > 0 && (
          <div className="settings-data-table-wrap">
            <div className="settings-data-table cli-tokens-grid" role="table">
              <div className="settings-data-table-header" role="row">
                <span role="columnheader">Label</span>
                <span role="columnheader">Token</span>
                <span role="columnheader">Last used</span>
                <span role="columnheader">Action</span>
              </div>
              <div role="rowgroup">
                {scimTokens.map((token) => (
                  <div key={token.id} className="settings-data-table-row cli-token-row" role="row">
                    <span className="settings-data-table-name" role="cell"><strong>{token.name}</strong></span>
                    <span role="cell"><code>{token.prefix}…</code></span>
                    <span role="cell">{token.lastUsedAt ? formatSessionTime(token.lastUsedAt) : "Never"}</span>
                    <span role="cell">
                      <button type="button" className="danger" disabled={pending} onClick={() => void revokeScimToken(token.id)}>
                        Revoke
                      </button>
                    </span>
                  </div>
                ))}
              </div>
            </div>
          </div>
        )}
      </section>

      {confirmingSsoRequired && rolloutSummary && (
        <DetailDialog
          title="Require SSO for this workspace?"
          copy="Review the impact on existing members before enforcing SSO."
          onClose={() => {
            setConfirmingSsoRequired(false);
            setError(null);
          }}
        >
          {error && <div className="settings-error">{error}</div>}
          <div className="settings-detail-section">
            <p>
              {rolloutSummary.activePasswordSessions === 0
                ? "No active non-owner password sessions will be signed out right now."
                : `${rolloutSummary.activePasswordSessions} active non-owner password ${rolloutSummary.activePasswordSessions === 1 ? "session" : "sessions"} will be signed out immediately.`}
            </p>
            {rolloutSummary.unlinkedMemberCount > 0 ? (
              <>
                <p>
                  <strong>{rolloutSummary.unlinkedMemberCount}</strong> active non-owner{" "}
                  {rolloutSummary.unlinkedMemberCount === 1 ? "member has" : "members have"} not signed in through an active SSO connection yet. They will need to sign in via SSO with a verified matching email address.
                </p>
                <div className="auth-rollout-members">
                  {rolloutSummary.unlinkedMembers.map((member) => (
                    <div key={member.id} className="auth-rollout-member-row">
                      <span>
                        <strong>{member.name || member.email || member.id}</strong>
                        {member.email && member.name && <small> ({member.email})</small>}
                      </span>
                      <small>{accountTypeLabel(member.accountType)}</small>
                    </div>
                  ))}
                  {rolloutSummary.unlinkedMemberCount > rolloutSummary.unlinkedMembers.length && (
                    <small className="auth-rollout-more">
                      and {rolloutSummary.unlinkedMemberCount - rolloutSummary.unlinkedMembers.length} more…
                    </small>
                  )}
                </div>
              </>
            ) : (
              <p>All active non-owner members already have a linked SSO identity.</p>
            )}
            <p>
              Workspace {rolloutSummary.ownerCount === 1 ? "owner" : `owners (${rolloutSummary.ownerCount})`} will keep password sign-in for emergency recovery.
            </p>
            <div className="settings-footer-actions">
              <button
                type="button"
                disabled={pending}
                onClick={() => {
                  setConfirmingSsoRequired(false);
                  setError(null);
                }}
              >
                Cancel
              </button>
              <button className="primary" type="button" disabled={pending} onClick={() => void applyPolicy("sso_required")}>
                {pending ? "Enforcing…" : "Require SSO"}
              </button>
            </div>
          </div>
        </DetailDialog>
      )}
    </div>
  );
}

function emptyOidcConnection(name = ""): OidcConnection {
  return {
    id: "new",
    name,
    status: "draft",
    jitProvisioning: false,
    syncProfileOnLogin: true,
    issuer: "",
    clientId: "",
    scopes: ["openid", "email", "profile"],
    claimMappings: {},
    authParams: {},
    rpInitiatedLogout: false,
    endSessionEndpoint: "",
    hasClientSecret: false,
    groupMappings: [],
  };
}

function cloneConnection(connection: OidcConnection): OidcConnection {
  return {
    ...connection,
    scopes: [...connection.scopes],
    claimMappings: { ...(connection.claimMappings ?? {}) },
    authParams: { ...(connection.authParams ?? {}) },
    groupMappings: [...(connection.groupMappings ?? [])],
  };
}

function connectionInput(connection: OidcConnection, clientSecret: string): OidcConnectionInput {
  return {
    name: connection.name.trim(),
    issuer: connection.issuer.trim(),
    clientId: connection.clientId.trim(),
    scopes: connection.scopes,
    jitProvisioning: connection.jitProvisioning,
    syncProfileOnLogin: connection.syncProfileOnLogin !== false,
    claimMappings: connection.claimMappings ?? {},
    authParams: connection.authParams ?? {},
    rpInitiatedLogout: connection.rpInitiatedLogout === true,
    endSessionEndpoint: (connection.endSessionEndpoint ?? "").trim(),
    ...(clientSecret ? { clientSecret } : {}),
  };
}

function ReadonlyAuthUrl({
  label,
  value,
  copied,
  copy,
}: {
  label: string;
  value: string;
  copied: boolean;
  copy: (value: string) => Promise<void>;
}) {
  return (
    <div className="oidc-redirect-uri">
      <span>{label}</span>
      <div>
        <input readOnly value={value} aria-label={label} />
        <div className="auth-url-actions">
          <button type="button" onClick={() => void copy(value)}>
            {copied ? "Copied" : "Copy"}
          </button>
        </div>
      </div>
    </div>
  );
}
