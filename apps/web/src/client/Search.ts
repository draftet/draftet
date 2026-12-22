import { Context, Effect, Layer } from "effect";
import { Api } from "./Api";
import type { ClientError } from "./errors";
import { SearchResponse, type SearchKind } from "./schema";

export type SearchQueryOptions = {
  kinds?: readonly SearchKind[];
  spaceId?: string;
  limit?: number;
};

/** Global workspace search across pages, blocks, tables, rows, and messages (`Backend.Search`). */
export class Search extends Context.Service<
  Search,
  {
    search(workspaceId: string, q: string, opts?: SearchQueryOptions): Effect.Effect<SearchResponse, ClientError>;
  }
>()("web/client/Search") {
  static readonly layer = Layer.effect(
    Search,
    Effect.gen(function* () {
      const api = yield* Api;

      return Search.of({
        search: (workspaceId, q, opts) => {
          const query: Record<string, string> = { q };
          if (opts?.kinds && opts.kinds.length > 0) query.kinds = opts.kinds.join(",");
          if (opts?.spaceId) query.spaceId = opts.spaceId;
          if (opts?.limit) query.limit = String(opts.limit);

          return api.json("GET", `/api/workspaces/${encodeURIComponent(workspaceId)}/search`, SearchResponse, {
            query,
            failure: "Search failed",
          });
        },
      });
    }),
  );
}
