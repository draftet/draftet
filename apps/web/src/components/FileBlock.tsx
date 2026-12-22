import React from "react";
import type { StoredBlock } from "db-js";
import { useAppStore } from "../appStore";
import { hasCapability } from "../authorization";
import { appIcons } from "../icons";
import { errorMessage, fileService, type FileDownloadInfo } from "../services";
import { AppIcon } from "./AppIcon";

export function formatFileSize(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes < 0) return "";
  if (bytes < 1024) return `${bytes} B`;
  const units = ["KB", "MB", "GB", "TB"];
  let value = bytes / 1024;
  let unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit += 1;
  }
  return `${value >= 10 ? value.toFixed(0) : value.toFixed(1)} ${units[unit]}`;
}

/**
 * General file attachment block (`type: "file"`): supports direct S3 / streaming local upload
 * with progress, inline preview for safe media (images, video, audio, PDF) with automatic URL
 * refresh on expiry, editable caption, and direct download without buffering files into JS RAM.
 */
export function FileBlock({
  block,
  pageId,
  workspaceId,
  pending,
  onUpdateProperties,
}: {
  block: StoredBlock;
  pageId: string;
  workspaceId: string;
  pending: boolean;
  onUpdateProperties: (properties: Record<string, unknown>) => Promise<void>;
}) {
  const editable = useAppStore((state) => hasCapability(state.authorization.access.resources[pageId], "edit_content"));
  const fileAssetId = typeof block.properties.fileAssetId === "string" ? block.properties.fileAssetId : null;
  const storedCaption = typeof block.properties.caption === "string" ? block.properties.caption : "";

  const inputRef = React.useRef<HTMLInputElement | null>(null);
  const refreshedForRef = React.useRef<string | null>(null);
  const [info, setInfo] = React.useState<FileDownloadInfo | null>(null);
  const [caption, setCaption] = React.useState(storedCaption);
  const [uploading, setUploading] = React.useState(false);
  const [progress, setProgress] = React.useState<number | null>(null);
  const [previewOpen, setPreviewOpen] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);

  React.useEffect(() => {
    setCaption(storedCaption);
  }, [storedCaption]);

  React.useEffect(() => {
    let active = true;
    refreshedForRef.current = null;
    setInfo(null);
    setPreviewOpen(false);
    setError(null);
    if (!fileAssetId) return;

    void fileService.getFileUrl(fileAssetId).then(
      (resolved) => {
        if (active) setInfo(resolved);
      },
      (reason) => {
        if (active) setError(errorMessage(reason));
      },
    );
    return () => {
      active = false;
    };
  }, [fileAssetId]);

  function handleMediaError() {
    if (!fileAssetId || refreshedForRef.current === fileAssetId) return;
    refreshedForRef.current = fileAssetId;
    void fileService.getFileUrl(fileAssetId, { forceRefresh: true }).then(
      (resolved) => setInfo(resolved),
      (reason) => setError(errorMessage(reason)),
    );
  }

  async function saveCaption(): Promise<void> {
    if (!editable || caption === storedCaption) return;
    await onUpdateProperties({ fileAssetId, caption });
  }

  async function handleUpload(file: File): Promise<void> {
    setUploading(true);
    setProgress(0);
    setError(null);
    try {
      const asset = await fileService.uploadFile(workspaceId, block.id, file, {
        kind: "any",
        onProgress: (loaded, total) => {
          if (total > 0) setProgress(Math.round((loaded / total) * 100));
        },
      });
      await onUpdateProperties({ fileAssetId: asset.id, caption });
    } catch (reason) {
      setError(errorMessage(reason));
    } finally {
      setUploading(false);
      setProgress(null);
    }
  }

  async function handleDownload(): Promise<void> {
    if (!fileAssetId) return;
    try {
      const downloadInfo = await fileService.getFileUrl(fileAssetId, { download: true, forceRefresh: true });
      const link = document.createElement("a");
      link.href = downloadInfo.url;
      link.download = downloadInfo.filename;
      link.rel = "noopener noreferrer";
      document.body.appendChild(link);
      link.click();
      link.remove();
    } catch (reason) {
      setError(errorMessage(reason));
    }
  }

  const isInlineSafe = Boolean(info?.inlineSafe);
  const isImage = Boolean(info && isInlineSafe && info.contentType.startsWith("image/"));
  const isVideo = Boolean(info && isInlineSafe && info.contentType.startsWith("video/"));
  const isAudio = Boolean(info && isInlineSafe && info.contentType.startsWith("audio/"));
  const isPdf = Boolean(info && isInlineSafe && info.contentType === "application/pdf");

  return (
    <div className="file-block">
      <input
        ref={inputRef}
        className="image-settings-file-input"
        type="file"
        disabled={pending || uploading}
        onChange={(event) => {
          const file = event.currentTarget.files?.[0];
          event.currentTarget.value = "";
          if (file) void handleUpload(file);
        }}
      />
      {!fileAssetId ? (
        <div className="file-block-empty">
          {editable ? (
            <button
              type="button"
              className="file-block-upload-btn"
              disabled={pending || uploading}
              onClick={() => inputRef.current?.click()}
            >
              <AppIcon icon={appIcons.upload} size={16} />
              <span>{uploading ? `Uploading${progress !== null ? ` (${progress}%)` : "…"}` : "Upload a file"}</span>
            </button>
          ) : (
            <span className="file-block-empty-label">No file attached</span>
          )}
        </div>
      ) : (
        <div className="file-block-card">
          <div className="file-block-row">
            <span className="file-block-icon" aria-hidden="true">
              <AppIcon icon={isImage ? appIcons.image : appIcons.page} size={18} />
            </span>
            <div className="file-block-meta">
              <span className="file-block-name">{info?.filename ?? "Loading file…"}</span>
              {info && (
                <span className="file-block-details">
                  {formatFileSize(info.byteSize)} · {info.contentType}
                </span>
              )}
            </div>
            <div className="file-block-actions">
              {isPdf && (
                <button
                  type="button"
                  className="file-block-action"
                  onClick={() => setPreviewOpen((open) => !open)}
                >
                  <AppIcon icon={previewOpen ? appIcons.eyeOff : appIcons.eye} size={14} />
                  <span>{previewOpen ? "Hide" : "Preview"}</span>
                </button>
              )}
              {info && (
                <button
                  type="button"
                  className="file-block-action"
                  onClick={() => void handleDownload()}
                >
                  <AppIcon icon={appIcons.arrowDown} size={14} />
                  <span>Download</span>
                </button>
              )}
              {editable && (
                <button
                  type="button"
                  className="file-block-action"
                  disabled={pending || uploading}
                  onClick={() => inputRef.current?.click()}
                >
                  <AppIcon icon={appIcons.upload} size={14} />
                  <span>{uploading ? `${progress ?? 0}%` : "Replace"}</span>
                </button>
              )}
            </div>
          </div>

          {info && isImage && (
            <div className="file-block-preview">
              <img src={info.url} alt={info.filename} loading="lazy" onError={handleMediaError} />
            </div>
          )}
          {info && isVideo && (
            <div className="file-block-preview">
              <video controls preload="metadata" src={info.url} onError={handleMediaError} />
            </div>
          )}
          {info && isAudio && (
            <div className="file-block-preview file-block-preview-audio">
              <audio controls preload="metadata" src={info.url} onError={handleMediaError} />
            </div>
          )}
          {info && isPdf && previewOpen && (
            <div className="file-block-preview file-block-preview-pdf">
              <iframe title={info.filename} src={info.url} />
            </div>
          )}
        </div>
      )}
      {fileAssetId && (editable || storedCaption) && (
        editable ? (
          <input
            type="text"
            className="file-block-caption"
            value={caption}
            disabled={pending}
            placeholder="Add a caption…"
            onChange={(event) => setCaption(event.currentTarget.value)}
            onBlur={() => void saveCaption()}
            onKeyDown={(event) => {
              if (event.key === "Enter") {
                event.preventDefault();
                event.currentTarget.blur();
              }
            }}
          />
        ) : (
          <p className="file-block-caption-text">{storedCaption}</p>
        )
      )}
      {error && <p className="file-block-error">{error}</p>}
    </div>
  );
}
