export const FRAME_POLICY: string;
export const FRAME_POLICY_EXTERNAL_IMAGES: string;
export const MIN_FRAME_HEIGHT: number;
export const MAX_FRAME_HEIGHT: number;
export function themeCss(token: (name: string) => string, text?: { fontSize?: string; lineHeight?: string; mode?: "light" | "dark" }): string;
export function frameDocument(html: string, options?: { theme?: string; head?: string; allowExternalImages?: boolean }): string;
export function cageFrameDocument(innerDoc: string, modeOrOptions?: "light" | "dark" | { mode?: "light" | "dark"; allowExternalImages?: boolean }): string;
export function frameRequest(data: unknown): { height: number } | { link: string } | null;
