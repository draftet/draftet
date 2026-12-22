import { Context, Effect, Layer, Schema } from "effect";
import { Api } from "./Api";
import { AppState } from "./AppState";
import { NotConnected, ServerError, type ClientError } from "./errors";
import {
  CustomEmoji,
  CustomEmojiList,
  FileAsset,
  FileDownloadInfo,
  FileUploadInstruction,
  PersonCard,
} from "./schema";
import { serverUrl } from "./server";

export type UploadFileOptions = {
  kind?: "any" | "image";
  onProgress?: (loaded: number, total: number) => void;
};

export type AppUploadOptions = UploadFileOptions & {
  embedBlockId?: string;
  uploadToken?: string;
};

export type FileUrlOptions = {
  embedBlockId?: string;
  download?: boolean;
  forceRefresh?: boolean;
};

const UploadInitResponse = Schema.Struct({
  file: FileAsset,
  upload: FileUploadInstruction,
});

const FileUrlResponse = Schema.Struct({
  file: FileDownloadInfo,
});

const FileCompleteResponse = Schema.Struct({
  file: FileAsset,
});

const URL_CACHE_BUFFER_MS = 60_000;
const STRICT_IMAGE_TYPES = new Set(["image/png", "image/jpeg", "image/gif", "image/webp"]);

function normalizeMime(raw: string | null | undefined): string {
  return (raw ?? "").split(";", 1)[0].trim().toLowerCase();
}

function resolveTransferUrl(url: string): string {
  if (/^https?:\/\//i.test(url)) return url;
  return `${serverUrl()}${url}`;
}

function putFileBytes(
  upload: FileUploadInstruction,
  file: File,
  onProgress?: (loaded: number, total: number) => void,
): Effect.Effect<void, ClientError> {
  return Effect.callback<void, ClientError>((resume) => {
    const targetUrl = resolveTransferUrl(upload.url);
    const xhr = new XMLHttpRequest();
    xhr.open(upload.method, targetUrl, true);
    for (const [key, value] of Object.entries(upload.headers)) {
      xhr.setRequestHeader(key, value);
    }
    if (onProgress) {
      xhr.upload.onprogress = (event) => {
        if (event.lengthComputable) onProgress(event.loaded, event.total);
      };
    }
    xhr.onload = () => {
      if (xhr.status >= 200 && xhr.status < 300) {
        onProgress?.(file.size, file.size);
        resume(Effect.void);
      } else {
        let message = "Failed to upload file data";
        let body: unknown = xhr.responseText;
        try {
          const parsed = JSON.parse(xhr.responseText) as { error?: string };
          body = parsed;
          if (typeof parsed.error === "string" && parsed.error) message = parsed.error;
        } catch {
          // S3 XML error or empty body
        }
        resume(Effect.fail(new ServerError({ status: xhr.status, message, body })));
      }
    };
    xhr.onerror = () => {
      resume(Effect.fail(new NotConnected({ message: "File upload connection failed" })));
    };
    xhr.onabort = () => {
      resume(Effect.fail(new NotConnected({ message: "File upload was aborted" })));
    };
    xhr.send(file);
    return Effect.sync(() => xhr.abort());
  });
}

/** Uploaded files (general files and images), using direct S3 presigned URLs or zero-copy local streaming. */
export class Files extends Context.Service<Files, {
  uploadFile(workspaceId: string, resourceId: string, file: File, options?: UploadFileOptions): Effect.Effect<FileAsset, ClientError>;
  uploadImage(workspaceId: string, resourceId: string, file: File, options?: Omit<UploadFileOptions, "kind">): Effect.Effect<FileAsset, ClientError>;
  uploadAppFile(appId: string, file: File, options?: AppUploadOptions): Effect.Effect<FileAsset, ClientError>;
  uploadAppImage(appId: string, file: File, embedBlockId?: string, uploadToken?: string): Effect.Effect<FileAsset, ClientError>;
  getFileUrl(fileAssetId: string, options?: FileUrlOptions): Effect.Effect<FileDownloadInfo, ClientError>;
  loadImage(fileAssetId: string, embedBlockId?: string): Effect.Effect<Blob, ClientError>;
}>()("web/client/Files") {
  static readonly layer = Layer.effect(
    Files,
    Effect.gen(function* () {
      const api = yield* Api;
      const { app } = yield* AppState;
      const urlCache = new Map<string, { info: FileDownloadInfo; expiresAtMs: number }>();
      let cachedSessionKey: string | null = null;

      function currentSessionKey(): string {
        const auth = app.getState().auth;
        const key = `${auth.workspaceId ?? ""}:${auth.token ?? ""}`;
        if (cachedSessionKey !== key) {
          urlCache.clear();
          cachedSessionKey = key;
        }
        return key;
      }

      const abortPending = (abortPath: string, uploadToken: string) =>
        api
          .send("DELETE", abortPath, {
            body: { uploadToken },
            failure: "Failed to abort upload",
          })
          .pipe(Effect.catch(() => Effect.void));

      const getFileUrl = (
        fileAssetId: string,
        options: FileUrlOptions = {},
      ): Effect.Effect<FileDownloadInfo, ClientError> =>
        Effect.gen(function* () {
          const sessionKey = currentSessionKey();
          const cacheKey = `${sessionKey}|${fileAssetId}|${options.embedBlockId ?? ""}|${options.download ? "1" : "0"}`;
          if (!options.forceRefresh) {
            const cached = urlCache.get(cacheKey);
            if (cached && cached.expiresAtMs - Date.now() > URL_CACHE_BUFFER_MS) {
              return cached.info;
            }
          }

          const answer = yield* api.json(
            "GET",
            `/api/files/${encodeURIComponent(fileAssetId)}/url`,
            FileUrlResponse,
            {
              query: {
                embedBlockId: options.embedBlockId,
                download: options.download ? "1" : undefined,
              },
              failure: "Failed to resolve file URL",
            },
          );

          const resolved: FileDownloadInfo = {
            ...answer.file,
            url: resolveTransferUrl(answer.file.url),
          };
          const expiresAtMs = Date.parse(resolved.expiresAt);
          if (Number.isFinite(expiresAtMs)) {
            urlCache.set(cacheKey, { info: resolved, expiresAtMs });
          }
          return resolved;
        });

      const uploadFile = (
        workspaceId: string,
        resourceId: string,
        file: File,
        options: UploadFileOptions = {},
      ): Effect.Effect<FileAsset, ClientError> =>
        Effect.gen(function* () {
          const kind = options.kind ?? "any";
          const initiated = yield* api.json("POST", "/api/files/uploads", UploadInitResponse, {
            body: {
              workspaceId,
              resourceId,
              filename: file.name || "file",
              byteSize: file.size,
              kind,
            },
            failure: kind === "image" ? "Failed to upload image" : "Failed to upload file",
          });

          const abortPath = `/api/files/uploads/${encodeURIComponent(initiated.file.id)}`;
          yield* putFileBytes(initiated.upload, file, options.onProgress).pipe(
            Effect.onError(() => abortPending(abortPath, initiated.upload.uploadToken)),
            Effect.onInterrupt(() => abortPending(abortPath, initiated.upload.uploadToken)),
          );

          const completed = yield* api.json(
            "POST",
            `/api/files/uploads/${encodeURIComponent(initiated.file.id)}/complete`,
            FileCompleteResponse,
            {
              body: { uploadToken: initiated.upload.uploadToken },
              failure: "Failed to finalize file upload",
            },
          );
          return completed.file;
        });

      const uploadAppFile = (
        appId: string,
        file: File,
        options: AppUploadOptions = {},
      ): Effect.Effect<FileAsset, ClientError> =>
        Effect.gen(function* () {
          const kind = options.kind ?? "any";
          const initiated = yield* api.json(
            "POST",
            `/api/apps/${encodeURIComponent(appId)}/files/uploads`,
            UploadInitResponse,
            {
              body: {
                filename: file.name || "file",
                byteSize: file.size,
                kind,
                ...(options.embedBlockId ? { embedBlockId: options.embedBlockId } : {}),
                ...(options.uploadToken ? { uploadToken: options.uploadToken } : {}),
              },
              failure: kind === "image" ? "Failed to upload image" : "Failed to upload file",
            },
          );

          const abortPath = `/api/apps/${encodeURIComponent(appId)}/files/uploads/${encodeURIComponent(initiated.file.id)}`;
          yield* putFileBytes(initiated.upload, file, options.onProgress).pipe(
            Effect.onError(() => abortPending(abortPath, initiated.upload.uploadToken)),
            Effect.onInterrupt(() => abortPending(abortPath, initiated.upload.uploadToken)),
          );

          const completed = yield* api.json(
            "POST",
            `/api/apps/${encodeURIComponent(appId)}/files/uploads/${encodeURIComponent(initiated.file.id)}/complete`,
            FileCompleteResponse,
            {
              body: { uploadToken: initiated.upload.uploadToken },
              failure: "Failed to finalize file upload",
            },
          );
          return completed.file;
        });

      return Files.of({
        uploadFile,
        uploadImage: (workspaceId, resourceId, file, options = {}) =>
          uploadFile(workspaceId, resourceId, file, { ...options, kind: "image" }),
        uploadAppFile,
        uploadAppImage: (appId, file, embedBlockId, uploadToken) =>
          uploadAppFile(appId, file, { kind: "image", embedBlockId, uploadToken }),
        getFileUrl,
        loadImage: (fileAssetId, embedBlockId) =>
          Effect.gen(function* () {
            const info = yield* getFileUrl(fileAssetId, { embedBlockId });
            if (!STRICT_IMAGE_TYPES.has(normalizeMime(info.contentType))) {
              return yield* Effect.fail(
                new ServerError({ status: 415, message: "File is not a supported image", body: null }),
              );
            }
            return yield* Effect.tryPromise({
              try: async () => {
                const response = await fetch(info.url);
                if (!response.ok) {
                  throw new ServerError({ status: response.status, message: "Failed to load file", body: null });
                }
                const blob = await response.blob();
                const blobType = normalizeMime(blob.type || info.contentType);
                if (!STRICT_IMAGE_TYPES.has(blobType)) {
                  throw new ServerError({ status: 415, message: "File is not a supported image", body: null });
                }
                return blob.type === blobType ? blob : new Blob([blob], { type: blobType });
              },
              catch: (reason) =>
                reason instanceof ServerError
                  ? reason
                  : new NotConnected({ message: "The download broke off" }),
            });
          }),
      });
    }),
  );
}

/** The workspace's people, as the user may see them. */
export class People extends Context.Service<People, {
  /** People who can be mentioned on `resourceId`, matching `query`. */
  search(workspaceId: string, resourceId: string, query: string): Effect.Effect<PersonCard[], ClientError>;
  /** Workspace principals the caller can share `resourceId` with, matching `query`. */
  searchShareTargets(workspaceId: string, resourceId: string, query: string): Effect.Effect<PersonCard[], ClientError>;
}>()("web/client/People") {
  static readonly layer = Layer.effect(
    People,
    Effect.gen(function* () {
      const api = yield* Api;
      return People.of({
        search: (workspaceId, resourceId, query) =>
          api.json("GET", `/api/workspaces/${encodeURIComponent(workspaceId)}/people`, Schema.Struct({ people: Schema.Array(PersonCard) }), {
            query: { resourceId, query: query || undefined },
            failure: "Failed to search people",
          }).pipe(Effect.map((answer) => answer.people)),
        searchShareTargets: (workspaceId, resourceId, query) =>
          api.json("GET", `/api/workspaces/${encodeURIComponent(workspaceId)}/people`, Schema.Struct({ people: Schema.Array(PersonCard) }), {
            query: { resourceId, mode: "share", query: query || undefined, limit: "50" },
            failure: "Failed to search people",
          }).pipe(Effect.map((answer) => answer.people)),
      });
    }),
  );
}

/** The workspace's custom emoji (`Backend.Emojis`). */
export class Emojis extends Context.Service<Emojis, {
  list(): Effect.Effect<CustomEmojiList, ClientError>;
  add(name: string, file: File): Effect.Effect<CustomEmoji, ClientError>;
  remove(id: string): Effect.Effect<void, ClientError>;
}>()("web/client/Emojis") {
  static readonly layer = Layer.effect(
    Emojis,
    Effect.gen(function* () {
      const api = yield* Api;
      return Emojis.of({
        list: () => api.json("GET", "/api/emojis", CustomEmojiList, { failure: "Failed to load the workspace's emoji" }),
        add: (name, file) =>
          Effect.suspend(() => {
            const body = new FormData();
            body.set("name", name);
            body.set("file", file);
            return api.json("POST", "/api/emojis", Schema.Struct({ emoji: CustomEmoji }), { body, failure: "Failed to add the emoji" });
          }).pipe(Effect.map((answer) => answer.emoji)),
        remove: (id) => api.send("DELETE", `/api/emojis/${encodeURIComponent(id)}`, { failure: "Failed to delete the emoji" }),
      });
    }),
  );
}
