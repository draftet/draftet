import React from "react";
import { appIcons } from "../../icons";
import type { ActiveSession, PermissionMember } from "../../services";
import { AppIcon } from "../AppIcon";

export function SettingsPageHeader({
  title,
  description,
  actions,
}: {
  title: string;
  description?: string;
  actions?: React.ReactNode;
}) {
  return (
    <div className="settings-page-title">
      <div>
        <h2>{title}</h2>
        {description && <p>{description}</p>}
      </div>
      {actions && <div className="settings-header-actions">{actions}</div>}
    </div>
  );
}

export function SettingsSubpageHeader({
  backLabel,
  title,
  subtitle,
  badge,
  actions,
  onBack,
}: {
  backLabel: string;
  title: string;
  subtitle?: string;
  badge?: React.ReactNode;
  actions?: React.ReactNode;
  onBack: () => void;
}) {
  return (
    <div className="settings-subpage-header">
      <button type="button" className="settings-back-link" onClick={onBack}>
        <AppIcon icon={appIcons.chevronLeft} size={14} />
        <span>{backLabel}</span>
      </button>
      <div className="settings-page-title">
        <div>
          <div className="settings-title-with-badge">
            <h2>{title}</h2>
            {badge}
          </div>
          {subtitle && <p>{subtitle}</p>}
        </div>
        {actions && <div className="settings-header-actions">{actions}</div>}
      </div>
    </div>
  );
}

export function accountTypeLabel(value: PermissionMember["accountType"]): string {
  return value === "owner"
    ? "Owner"
    : value === "guest"
      ? "Guest"
      : value === "agent"
        ? "Agent"
        : value === "app"
          ? "App"
          : "Member";
}

export function accountTypeDescription(value: PermissionMember["accountType"]): string {
  switch (value) {
    case "owner":
      return "Full administrative control over the workspace, billing, security, and all spaces.";
    case "member":
      return "Standard workspace member with a personal private space and access to shared spaces.";
    case "guest":
      return "External collaborator restricted to explicitly shared spaces, pages, or tables.";
    default:
      return "";
  }
}

export function statusLabel(value: PermissionMember["status"]): string {
  return value[0].toUpperCase() + value.slice(1);
}

export function authMethodsLabel(methods?: readonly ("password" | "oidc")[]): string {
  if (!methods || methods.length === 0) return "None";
  const hasPassword = methods.includes("password");
  const hasOidc = methods.includes("oidc");
  if (hasPassword && hasOidc) return "Password + SSO";
  if (hasOidc) return "SSO";
  return "Password";
}

export function sessionMethodLabel(session: ActiveSession): string {
  if (session.authMethod === "oidc") {
    return session.connectionName ? `SSO · ${session.connectionName}` : "SSO";
  }
  if (session.authMethod === "password") return "Password";
  return "Session";
}

export function describeUserAgent(userAgent: string | null): string {
  if (!userAgent) return "Unknown browser";
  const ua = userAgent;
  const browser = /Edg\//.test(ua)
    ? "Edge"
    : /Chrome\//.test(ua) && !/Chromium\//.test(ua)
      ? "Chrome"
      : /Firefox\//.test(ua)
        ? "Firefox"
        : /Safari\//.test(ua) && !/Chrome\//.test(ua)
          ? "Safari"
          : /curl\//.test(ua)
            ? "curl"
            : null;
  const os = /iPhone|iPad|iPod/.test(ua)
    ? "iOS"
    : /Android/.test(ua)
      ? "Android"
      : /Mac OS X|Macintosh/.test(ua)
        ? "macOS"
        : /Windows/.test(ua)
          ? "Windows"
          : /Linux/.test(ua)
            ? "Linux"
            : null;
  if (browser && os) return `${browser} on ${os}`;
  if (browser) return browser;
  if (os) return os;
  return ua.length > 48 ? `${ua.slice(0, 48)}…` : ua;
}

export function formatSessionTime(iso: string): string {
  const then = Date.parse(iso);
  if (Number.isNaN(then)) return "—";
  const diffSec = Math.max(0, Math.floor((Date.now() - then) / 1000));
  if (diffSec < 60) return "Just now";
  const diffMin = Math.floor(diffSec / 60);
  if (diffMin < 60) return `${diffMin}m ago`;
  const diffHr = Math.floor(diffMin / 60);
  if (diffHr < 24) return `${diffHr}h ago`;
  const diffDay = Math.floor(diffHr / 24);
  if (diffDay < 30) return `${diffDay}d ago`;
  return new Date(then).toLocaleDateString();
}

export function membershipStatusDescription(
  status: PermissionMember["status"],
  privatePageCount: number,
): string {
  const privateCopy =
    privatePageCount > 0
      ? ` Their personal space (${privatePageCount} ${privatePageCount === 1 ? "page" : "pages"}) stays preserved and only becomes accessible again if they are restored.`
      : "";
  if (status === "active") {
    return `Active users can sign in and access their granted spaces.${privateCopy}`;
  }
  if (status === "invited") {
    return "Invited users cannot sign in until activated or completing SSO sign-in.";
  }
  if (status === "suspended") {
    return `Suspended users cannot sign in or access workspace data, but their profile and group links remain intact.${privateCopy}`;
  }
  return `Removed users cannot sign in and no longer appear in member pickers. You can restore their membership later.${privateCopy}`;
}

export function message(reason: unknown): string {
  return reason instanceof Error ? reason.message : "The change could not be saved";
}
