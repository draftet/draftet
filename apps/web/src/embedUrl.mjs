// Validates and normalizes external `https://` URLs for `<EmbedBlock>` (`type: "embed"`).
// Rewrites common share/watch links (YouTube, Vimeo, Loom, Figma) to their official embed URLs
// while strictly rejecting non-HTTPS schemes and URLs containing credentials.

const MAX_URL_LENGTH = 2048;

function parseStartSeconds(raw) {
  if (!raw) return null;
  if (/^\d+$/.test(raw)) return Number(raw);
  const match = raw.match(/^(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s?)?$/i);
  if (!match) return null;
  const seconds = Number(match[1] || 0) * 3600 + Number(match[2] || 0) * 60 + Number(match[3] || 0);
  return seconds > 0 ? seconds : null;
}

/**
 * Validates `rawUrl` and returns `{ embedUrl, originalUrl, provider, host }` or `{ error }`.
 */
export function resolveEmbedUrl(rawUrl) {
  const trimmed = String(rawUrl ?? "").trim();
  if (!trimmed) return { error: "Enter an https:// URL to embed" };
  if (trimmed.length > MAX_URL_LENGTH) return { error: "URL is too long" };

  let parsed;
  try {
    parsed = new URL(trimmed);
  } catch {
    return { error: "Enter a valid https:// URL" };
  }

  if (parsed.protocol !== "https:") {
    return { error: "Only https:// URLs can be embedded" };
  }
  if (!parsed.hostname) {
    return { error: "URL must include a hostname" };
  }
  if (parsed.username || parsed.password) {
    return { error: "Embedded URLs cannot include credentials" };
  }

  const originalUrl = parsed.href;
  const host = parsed.hostname.toLowerCase();

  // YouTube (youtube.com/watch?v=..., youtu.be/..., youtube.com/shorts/...)
  if (host === "youtube.com" || host === "www.youtube.com" || host === "m.youtube.com" || host === "youtu.be") {
    let videoId = null;
    if (host === "youtu.be") {
      videoId = parsed.pathname.split("/").filter(Boolean)[0] ?? null;
    } else if (parsed.pathname === "/watch") {
      videoId = parsed.searchParams.get("v");
    } else {
      const shorts = parsed.pathname.match(/^\/(?:shorts|embed|live)\/([A-Za-z0-9_-]{6,})/);
      if (shorts) videoId = shorts[1];
    }
    if (videoId && /^[A-Za-z0-9_-]{6,}$/.test(videoId)) {
      const start = parseStartSeconds(parsed.searchParams.get("t") || parsed.searchParams.get("start"));
      const qs = start ? `?start=${start}` : "";
      return {
        embedUrl: `https://www.youtube-nocookie.com/embed/${videoId}${qs}`,
        originalUrl,
        provider: "YouTube",
        host,
        isVideo: true,
      };
    }
  }

  // Vimeo (vimeo.com/123456)
  if (host === "vimeo.com" || host === "www.vimeo.com") {
    const match = parsed.pathname.match(/^\/(\d+)(?:\/([a-zA-Z0-9]+))?/);
    if (match) {
      const qs = match[2] ? `?h=${encodeURIComponent(match[2])}` : "";
      return {
        embedUrl: `https://player.vimeo.com/video/${match[1]}${qs}`,
        originalUrl,
        provider: "Vimeo",
        host,
        isVideo: true,
      };
    }
  }

  // Loom (loom.com/share/ID)
  if (host === "loom.com" || host === "www.loom.com") {
    const match = parsed.pathname.match(/^\/share\/([a-zA-Z0-9]+)/);
    if (match) {
      return {
        embedUrl: `https://www.loom.com/embed/${match[1]}`,
        originalUrl,
        provider: "Loom",
        host,
        isVideo: true,
      };
    }
  }

  // Figma (figma.com/file|design|proto|board|slides/...)
  if ((host === "figma.com" || host === "www.figma.com") && /^\/(file|design|proto|board|slides)\//.test(parsed.pathname)) {
    return {
      embedUrl: `https://www.figma.com/embed?embed_host=n&url=${encodeURIComponent(originalUrl)}`,
      originalUrl,
      provider: "Figma",
      host,
      isVideo: false,
    };
  }

  return {
    embedUrl: originalUrl,
    originalUrl,
    provider: host,
    host,
    isVideo: false,
  };
}
