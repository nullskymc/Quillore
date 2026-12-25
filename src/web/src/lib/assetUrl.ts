/**
 * Central helpers for quillore:// URLs.
 *
 * Links and figure sources keep the canonical quillore:// form by default, so
 * macOS output is unchanged and note text written to disk stays portable.
 * Rendered figure images go through figureUrl(), whose base a future host can
 * remap, for example to https://quillore.local on Windows WebView2.
 */

export const DEFAULT_ASSET_BASE = "quillore://"

let assetBase = DEFAULT_ASSET_BASE

declare global {
  interface Window {
    /** Injected by the Windows WebView2 shell, e.g. "https://quillore-asset.local". */
    __QUILLORE_ASSET_BASE__?: string
  }
}

/**
 * Base for PDF bytes. Hosts that inject window.__QUILLORE_ASSET_BASE__ (Windows
 * WebView2 serves PDFs from https://quillore-asset.local/pdf/<key>) win; otherwise
 * the configured asset base is used, so macOS keeps quillore://pdf/<key>.
 */
export function getPdfAssetBase(): string {
  if (typeof window !== "undefined") {
    const injected = window.__QUILLORE_ASSET_BASE__
    if (typeof injected === "string" && injected.trim()) {
      return injected.trim().replace(/\/+$/, "")
    }
  }
  return assetBase
}

export function getAssetBase(): string {
  return assetBase
}

/**
 * Overrides the base used for rendered asset URLs. A custom base is an origin
 * or scheme prefix without a trailing slash, e.g. "https://quillore.local".
 * Pass null to restore "quillore://".
 */
export function setAssetBase(base: string | null): void {
  if (base == null || !base.trim()) {
    assetBase = DEFAULT_ASSET_BASE
    return
  }
  assetBase = base.trim().replace(/\/+$/, "")
}

/** Canonical figure URL, as stored in note Markdown. */
export function canonicalFigureUrl(annotationKey: string): string {
  return DEFAULT_ASSET_BASE + "figure/" + annotationKey
}

const FIGURE_PREFIX = DEFAULT_ASSET_BASE + "figure/"

/** Image source for an annotation figure crop, using the active asset base (or host-injected __QUILLORE_ASSET_BASE__). */
export function figureUrl(annotationKey: string): string {
  const base = getPdfAssetBase()
  if (base === DEFAULT_ASSET_BASE) return canonicalFigureUrl(annotationKey)
  return base + "/figure/" + annotationKey
}

/**
 * Remaps a canonical quillore://figure/<key> image source to the active asset base.
 * External, data:, relative, and non-figure URLs are returned unchanged.
 */
export function resolveFigureSrc(src: string): string {
  if (!src.startsWith(FIGURE_PREFIX)) return src
  return figureUrl(src.slice(FIGURE_PREFIX.length))
}

/** Wiki-link target for [[citeKey]]. */
export function citeUrl(citeKey: string): string {
  return DEFAULT_ASSET_BASE + "cite/" + encodeURIComponent(citeKey)
}

/** Deep link that opens an item, optionally at a page and annotation. */
export function openItemUrl(params: { item: string; page?: string | number; annotation?: string }): string {
  let url = DEFAULT_ASSET_BASE + "open?item=" + params.item
  if (params.page !== undefined) url += "&page=" + encodeURIComponent(String(params.page))
  if (params.annotation !== undefined) url += "&annotation=" + params.annotation
  return url
}

export function isOpenItemUrl(href: string): boolean {
  return href.startsWith(DEFAULT_ASSET_BASE + "open")
}

export function isCiteUrl(href: string): boolean {
  return href.startsWith(DEFAULT_ASSET_BASE + "cite/")
}

export function citeKeyFromUrl(href: string): string {
  return decodeURIComponent(href.slice((DEFAULT_ASSET_BASE + "cite/").length))
}
