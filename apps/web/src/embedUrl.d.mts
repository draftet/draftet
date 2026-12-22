export type ResolvedEmbedUrl =
  | { embedUrl: string; originalUrl: string; provider: string; host: string; isVideo: boolean; error?: undefined }
  | { error: string; embedUrl?: undefined; originalUrl?: undefined; provider?: undefined; host?: undefined; isVideo?: undefined };

export function resolveEmbedUrl(rawUrl: unknown): ResolvedEmbedUrl;
