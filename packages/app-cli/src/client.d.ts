export interface OAuthClientOptions {
  url: string;
  appId: string;
  /** OAuth 2.1 access token (or async getter returning the latest token). Calls `public` functions only. */
  accessToken: string | (() => string | Promise<string>);
}

export interface ServerClientOptions {
  url: string;
  appId: string;
  /** Full-access server key (`dk_server_...`). Keep secret on backend servers only. */
  key: string;
}

export interface ExternalAppClient {
  query<Res = unknown>(name: string, args?: Record<string, unknown>): Promise<Res>;
  mutation<Res = unknown>(name: string, args?: Record<string, unknown>, opts?: { requestId?: string }): Promise<Res>;
  action<Res = unknown>(name: string, args?: Record<string, unknown>): Promise<Res>;
}

export interface OAuthTokenResponse {
  access_token: string;
  token_type: "Bearer";
  expires_in: number;
  refresh_token: string;
  app_id: string;
}

export interface EmbeddedAppUser {
  readonly id: string;
  readonly name: string;
  readonly email?: string;
  readonly avatar?: string | null;
  readonly canEdit?: boolean;
  readonly canManage?: boolean;
  readonly groups?: ReadonlyArray<{ readonly id: string; readonly name: string }>;
}

export interface EmbeddedAppPerson {
  readonly id: string;
  readonly name: string;
  readonly avatar?: string | null;
  readonly agent?: boolean;
  readonly app?: boolean;
}

export interface EmbeddedAppFile {
  readonly id: string;
  readonly url: string;
  readonly filename: string;
  readonly contentType: string;
  readonly byteSize: number;
}

/** What a mutation called with `offline` resolves with when it's sent later. */
export interface QueuedMutation {
  readonly queued: true;
}

export interface EmbeddedAppClient {
  readonly user: EmbeddedAppUser | null;
  readonly props: Readonly<Record<string, unknown>>;
  readonly entry: string;
  readonly theme?: "light" | "dark";
  onThemeChange?(cb: (mode: "light" | "dark") => void): () => void;
  query<Res = unknown>(name: string, args?: Record<string, unknown>): Promise<Res>;
  mutation<Res = unknown>(name: string, args?: Record<string, unknown>, options?: { offline?: false }): Promise<Res>;
  /** With `offline`, a call made without a connection is stored on the device and sent once it's back. */
  mutation<Res = unknown>(name: string, args: Record<string, unknown>, options: { offline?: boolean }): Promise<Res | QueuedMutation>;
  action<Res = unknown>(name: string, args?: Record<string, unknown>): Promise<Res>;
  subscribe<Res = unknown>(
    name: string,
    argsOrOnResult: Record<string, unknown> | ((result: Res) => void),
    onResultOrError?: ((result: Res) => void) | ((error: Error) => void),
    onError?: (error: Error) => void,
  ): () => void;
  openRow(rowId: string): void;
  listUsers?(query?: string): Promise<EmbeddedAppPerson[]>;
  resolveFile?(fileId: string): Promise<string | null>;
  uploadFile?(file: File | Blob, opts?: string | { uploadToken: string }): Promise<EmbeddedAppFile>;
}

export function createClient(options: OAuthClientOptions): ExternalAppClient;
export function createServerClient(options: ServerClientOptions): ExternalAppClient;
export function createPkceChallenge(): Promise<{ verifier: string; challenge: string; method: "S256" }>;
export function buildAppAuthorizeUrl(options: {
  url: string;
  clientId: string;
  redirectUri: string;
  codeChallenge: string;
  state?: string;
}): string;
export function exchangeAppCode(options: {
  url: string;
  clientId: string;
  redirectUri: string;
  code: string;
  codeVerifier: string;
}): Promise<OAuthTokenResponse>;
export function refreshAppToken(options: {
  url: string;
  clientId: string;
  refreshToken: string;
}): Promise<OAuthTokenResponse>;
export function revokeAppToken(options: { url: string; token: string }): Promise<void>;
export function getEmbeddedApp(): EmbeddedAppClient;
