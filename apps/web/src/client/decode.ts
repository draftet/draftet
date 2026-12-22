import { Effect, Exit, Schema } from "effect";
import type { Wire } from "protocol-js";
import { InvalidResponse } from "./errors";

/** Decodes what the server sent (`what`, for the error) with its schema. */
export const decode =
  <S extends Schema.Decoder<unknown>>(schema: S, what: string) =>
  (input: unknown): Effect.Effect<Wire<S>, InvalidResponse> =>
    Schema.decodeUnknownEffect(schema)(input).pipe(
      Effect.map((value) => value as unknown as Wire<S>),
      Effect.mapError((error) => new InvalidResponse({ message: `Unexpected ${what} from the server: ${error.message}` })),
      Effect.tapError((error) => Effect.logError(error.message, input)),
    );

/** `decode` for callbacks: `null`, logged, when `input` doesn't fit. */
export function decodeNow<S extends Schema.Decoder<unknown>>(schema: S, what: string, input: unknown): Wire<S> | null {
  const exit = Schema.decodeUnknownExit(schema)(input);
  if (Exit.isSuccess(exit)) return exit.value as unknown as Wire<S>;
  console.error(`Unexpected ${what} from the server`, exit.cause, input);
  return null;
}
