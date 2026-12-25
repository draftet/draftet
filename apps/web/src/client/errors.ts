import { Schema } from "effect";

/** The request couldn't reach the server: no connection, the workspace channel isn't joined, or no answer came. */
export class NotConnected extends Schema.TaggedError<NotConnected>()("NotConnected", {
  message: Schema.String,
}) {}

/**
 * The server answered with an error; `status` is its HTTP status (or the one a channel reply
 * stands for), `body` what it sent.
 */
export class ServerError extends Schema.TaggedError<ServerError>()("ServerError", {
  status: Schema.Number,
  message: Schema.String,
  code: Schema.optional(Schema.String),
  body: Schema.Unknown,
}) {}

/** The server's answer isn't what the client expects (`schema.ts`). */
export class InvalidResponse extends Schema.TaggedError<InvalidResponse>()("InvalidResponse", {
  message: Schema.String,
}) {}

/** The local store (`localDb.worker.ts`) failed. */
export class LocalDbError extends Schema.TaggedError<LocalDbError>()("LocalDbError", {
  message: Schema.String,
}) {}

/** This device refuses the action before asking the server: a missing capability, or offline. */
export class Refused extends Schema.TaggedError<Refused>()("Refused", {
  message: Schema.String,
}) {}

/** A block's text couldn't be loaded or changed (`blockText.ts`). */
export class TextError extends Schema.TaggedError<TextError>()("TextError", {
  message: Schema.String,
}) {}

export type RequestFailure = NotConnected | ServerError | InvalidResponse;
export type ClientError = RequestFailure | LocalDbError | Refused | TextError;

/**
 * The request didn't reach the server: it isn't connected, or a gateway answered that the server
 * can't be reached.
 */
export function isConnectionError(err: unknown): boolean {
  if (err instanceof NotConnected) return true;
  return err instanceof ServerError && (err.status === 502 || err.status === 503 || err.status === 504);
}

/**
 * The server answered and refused; sending it again won't change that. A lost session (401), a
 * timeout (408) or rate limiting (429) is temporary instead.
 */
export function rejectedByServer(err: unknown): boolean {
  return err instanceof ServerError && err.status >= 400 && err.status < 500 && ![401, 408, 429].includes(err.status);
}

/** The server rejected a text update for building on history it trimmed. */
export function missingTextDependencies(err: unknown): boolean {
  if (!(err instanceof ServerError) || err.status !== 409 || err.code !== "text_update_rejected") return false;
  const body = err.body as { reason?: unknown } | null;
  return body?.reason === "missing_dependencies";
}

/** A page that's gone or no longer visible. */
export function isStaleRouteError(err: unknown): boolean {
  return err instanceof ServerError && (err.status === 403 || err.status === 404);
}

/** `message` with the id the server's logs have the failed request under, which it gives for unexpected errors. */
export function withRequestId(message: string, requestId: unknown): string {
  return typeof requestId === "string" ? `${message} (request ${requestId})` : message;
}

export function errorMessage(err: unknown): string {
  if (err instanceof Error) return err.message;
  return "Request failed";
}
