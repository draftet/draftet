import type { EmbeddedAppClient, EmbeddedAppFile, EmbeddedAppPerson, EmbeddedAppUser, QueuedMutation } from "./client.js";

export type QueryRef<Args = Record<string, unknown>, Res = unknown> = string & {
  readonly __kind?: "query";
  readonly __args?: Args;
  readonly __return?: Res;
};

export type MutationRef<Args = Record<string, unknown>, Res = unknown> = string & {
  readonly __kind?: "mutation";
  readonly __args?: Args;
  readonly __return?: Res;
};

export type ActionRef<Args = Record<string, unknown>, Res = unknown> = string & {
  readonly __kind?: "action";
  readonly __args?: Args;
  readonly __return?: Res;
};

export interface UseQueryResult<Res> {
  data: Res | undefined;
  loading: boolean;
  error: Error | null;
}

export interface UseMutationResult<Res, Args> {
  mutate: (args?: Args) => Promise<Res>;
  pending: boolean;
  error: Error | null;
  reset: () => void;
}

export interface UseActionResult<Res, Args> {
  run: (args?: Args) => Promise<Res>;
  pending: boolean;
  error: Error | null;
  reset: () => void;
}

export function getApp(): EmbeddedAppClient;
export function useUser(): EmbeddedAppUser | null;
export function useProps<P extends Record<string, unknown> = Record<string, unknown>>(): Readonly<P>;
export function useEntry(): string;
export function useTheme(): "light" | "dark";
export function useQuery<Args, Res>(
  name: QueryRef<Args, Res>,
  args?: Args | "skip",
): UseQueryResult<Res>;
export function useQuery<Res = unknown>(
  name: string | null | undefined,
  args?: Record<string, unknown> | "skip",
): UseQueryResult<Res>;
export function useMutation<Args, Res>(
  name: MutationRef<Args, Res>,
  options: { offline: true },
): UseMutationResult<Res | QueuedMutation, Args>;
export function useMutation<Args, Res>(
  name: MutationRef<Args, Res>,
  options?: { offline?: false },
): UseMutationResult<Res, Args>;
export function useMutation<Res = unknown, Args extends Record<string, unknown> = Record<string, unknown>>(
  name: string,
  options: { offline: true },
): UseMutationResult<Res | QueuedMutation, Args>;
export function useMutation<Res = unknown, Args extends Record<string, unknown> = Record<string, unknown>>(
  name: string,
  options?: { offline?: false },
): UseMutationResult<Res, Args>;
export function useAction<Args, Res>(
  name: ActionRef<Args, Res>,
): UseActionResult<Res, Args>;
export function useAction<Res = unknown, Args extends Record<string, unknown> = Record<string, unknown>>(
  name: string,
): UseActionResult<Res, Args>;
export function useUsers(query?: string): UseQueryResult<EmbeddedAppPerson[]>;
export function useFileUrl(fileId: string | null | undefined): string | null;
export function openRow(rowId: string): void;
export type { EmbeddedAppFile, EmbeddedAppPerson, QueuedMutation };
