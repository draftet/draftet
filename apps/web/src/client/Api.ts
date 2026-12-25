import { Context, Effect, Layer, Schema } from "effect";
import { FetchHttpClient, HttpClient, HttpClientRequest, type HttpClientResponse } from "effect/http";
import type { Wire } from "protocol-js";
import { AppState } from "./AppState";
import { decode } from "./decode";
import { InvalidResponse, NotConnected, ServerError, withRequestId, type RequestFailure } from "./errors";
import { Realtime } from "./Realtime";
import { serverUrl } from "./server";
import { Session } from "./Session";

type Method = "GET" | "POST" | "PUT" | "PATCH" | "DELETE";

export type RequestOptions = {
  /** Search parameters; `undefined` ones are left out. */
  query?: Record<string, string | undefined>;
  /** A JSON body, or form data. */
  body?: unknown;
  /** What failed, for the error when the server's answer doesn't say. */
  failure: string;
  /** Sends the session's token, and treats a 401 as the session ending. Default `true`. */
  authenticated?: boolean;
};

/**
 * The server's HTTP API. A request that doesn't get through fails with `NotConnected` (and makes
 * the socket check whether the server is reachable); an error status with `ServerError`, its
 * message taken from the answer.
 */
export class Api extends Context.Service<Api, {
  /** Sends a request and decodes the JSON answer with `schema`. */
  json<S extends Schema.Decoder<unknown>>(method: Method, path: string, schema: S, options: RequestOptions): Effect.Effect<Wire<S>, RequestFailure>;
  /** Sends a request whose answer has nothing the client needs. */
  send(method: Method, path: string, options: RequestOptions): Effect.Effect<void, RequestFailure>;
  /** Fetches a file. */
  blob(path: string, options: RequestOptions): Effect.Effect<Blob, RequestFailure>;
}>()("web/client/Api") {
  static readonly layer = Layer.effect(
    Api,
    Effect.gen(function* () {
      const client = yield* HttpClient.HttpClient;
      const { app } = yield* AppState;
      const realtime = yield* Realtime;
      const session = yield* Session;

      const execute = (method: Method, path: string, { query, body, failure, authenticated = true }: RequestOptions) =>
        Effect.gen(function* () {
          const token = authenticated ? app.getState().auth.token : null;
          let request = HttpClientRequest.make(method)(`${serverUrl()}${path}`);
          for (const [key, value] of Object.entries(query ?? {})) {
            if (value !== undefined) request = HttpClientRequest.setUrlParam(request, key, value);
          }
          if (token) request = HttpClientRequest.bearerToken(request, token);
          if (body instanceof FormData) request = HttpClientRequest.bodyFormData(request, body);
          else if (body !== undefined) request = HttpClientRequest.bodyJsonUnsafe(request, body);

          const response = yield* client.execute(request).pipe(
            // E.g. "NetworkError when attempting to fetch resource.": the socket says whether the
            // server is reachable.
            Effect.catchTag("HttpClientError", () =>
              realtime.checkConnection().pipe(Effect.andThen(Effect.fail(new NotConnected({ message: "Not available offline" })))),
            ),
          );
          if (response.status === 401 && token) yield* session.expire(token);
          if (response.status >= 400) return yield* statusError(response, failure);
          return response;
        });

      const statusError = (response: HttpClientResponse.HttpClientResponse, failure: string) =>
        readJson(response).pipe(
          Effect.catch((error) => Effect.succeed({ error: error.message } as unknown)),
          Effect.flatMap((body) => {
            const error = serverError(response.status, body, failure);
            if (error.status === 403 && error.code === "forbidden") {
              const workspaceId = app.getState().auth.workspaceId;
              if (workspaceId) app.getState().invalidateAuthorization(workspaceId);
            }
            return Effect.fail(error);
          }),
        );

      return Api.of({
        json: (method, path, schema, options) =>
          execute(method, path, options).pipe(
            Effect.flatMap(readJson),
            Effect.flatMap(decode(schema, `answer to ${method} ${path.split("?")[0]}`)),
          ),
        send: (method, path, options) => Effect.asVoid(execute(method, path, options)),
        blob: (path, options) =>
          execute("GET", path, options).pipe(
            Effect.flatMap((response) =>
              response.arrayBuffer.pipe(
                Effect.map((bytes) => new Blob([bytes], { type: response.headers["content-type"] ?? "" })),
                Effect.mapError(() => new NotConnected({ message: "The download broke off" })),
              ),
            ),
          ),
      });
    }),
  ).pipe(Layer.provide(FetchHttpClient.layer));
}

/** The answer's JSON; `null` when it's empty. */
const readJson = (response: HttpClientResponse.HttpClientResponse): Effect.Effect<unknown, RequestFailure> =>
  response.text.pipe(
    Effect.mapError(() => new NotConnected({ message: "The answer broke off" })),
    Effect.flatMap((text) => {
      if (!text) return Effect.succeed(null);
      try {
        return Effect.succeed(JSON.parse(text) as unknown);
      } catch {
        const contentType = response.headers["content-type"] ?? "unknown content type";
        const prefix = response.status < 400 ? "Expected JSON response" : `HTTP ${response.status}`;
        return Effect.fail(new InvalidResponse({ message: `${prefix}, got ${contentType}: ${text.slice(0, 200)}` }));
      }
    }),
  );

type ErrorBody = {
  code?: unknown;
  error?: unknown;
  errors?: unknown;
  requestId?: unknown;
  requirements?: Array<{ capability?: unknown; scopeType?: unknown; scopeId?: unknown }>;
};

/** The server's error answer, with the message it gives, else `failure`. */
export function serverError(status: number, answer: unknown, failure: string): ServerError {
  const body = (typeof answer === "object" && answer !== null ? answer : {}) as ErrorBody;
  const requirement = body.requirements?.[0];
  const capability = typeof requirement?.capability === "string" ? requirement.capability : null;
  // Validation errors come as `{field: [messages]}`, e.g. "password should be at least 12 character(s)".
  const fieldErrors = typeof body.errors === "object" && body.errors !== null
    ? Object.entries(body.errors).flatMap(([field, messages]) =>
      Array.isArray(messages) ? messages.map((text) => `${field.replaceAll("_", " ")} ${String(text)}`) : [])
    : [];
  const message = capability
    ? `You need the ${capability.replaceAll("_", " ")} capability for this action.`
    : typeof body.error === "string" ? body.error : fieldErrors.length > 0 ? fieldErrors.join(", ") : failure;
  return new ServerError({
    status,
    message: withRequestId(message, body.requestId),
    code: typeof body.code === "string" ? body.code : undefined,
    body: answer,
  });
}
