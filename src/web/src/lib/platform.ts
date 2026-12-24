/**
 * Platform attributes on <html>.
 *
 * data-platform          "macos" | "windows" | "linux"
 * data-native-vibrancy   "true" | "false" (left untouched on macOS until the shell sets it)
 * data-titlebar-overlay  "true" | "false" (optional host-owned flag when caption buttons overlay web headers)
 *
 * Native hosts own data-native-vibrancy and data-titlebar-overlay, so this
 * initializer never overwrites an attribute that is already present.
 */

export type PlatformName = "macos" | "windows" | "linux"

export type PlatformHints = {
  userAgentDataPlatform?: string
  platform?: string
  userAgent?: string
}

export function detectPlatform(hints: PlatformHints = readNavigatorHints()): PlatformName {
  const candidates = [hints.userAgentDataPlatform, hints.platform, hints.userAgent]
  for (const raw of candidates) {
    const value = (raw ?? "").toLowerCase()
    if (!value) continue
    if (value.includes("win")) return "windows"
    if (value.includes("android")) continue
    if (value.includes("linux") || value.includes("x11")) return "linux"
    if (value.includes("mac")) return "macos"
  }
  return "macos"
}

function readNavigatorHints(): PlatformHints {
  if (typeof navigator === "undefined") return {}
  const nav = navigator as Navigator & { userAgentData?: { platform?: string } }
  return {
    userAgentDataPlatform: nav.userAgentData?.platform,
    platform: nav.platform,
    userAgent: nav.userAgent,
  }
}

export function initPlatformAttributes(
  root: HTMLElement | undefined = typeof document !== "undefined" ? document.documentElement : undefined,
  hints?: PlatformHints,
): PlatformName {
  const platform = detectPlatform(hints)
  if (!root) return platform
  if (!root.dataset.platform) root.dataset.platform = platform
  // Only non-macOS hosts get a default here; the macOS shell sets it via window.state.
  if (!root.dataset.nativeVibrancy && root.dataset.platform !== "macos") {
    root.dataset.nativeVibrancy = "false"
  }
  return (root.dataset.platform as PlatformName) ?? platform
}

export type ShortcutToken = "mod" | "shift" | "alt" | "enter" | (string & {})

export function resolveCurrentPlatform(platform?: PlatformName): PlatformName {
  if (platform) return platform
  if (typeof document !== "undefined") {
    const attr = document.documentElement?.dataset?.platform
    if (attr === "macos" || attr === "windows" || attr === "linux") {
      return attr
    }
  }
  return detectPlatform()
}

export function formatShortcutKeys(
  tokens: readonly ShortcutToken[],
  platform?: PlatformName,
): string[] {
  const host = resolveCurrentPlatform(platform)
  const isMac = host === "macos"
  return tokens.map((token) => {
    switch (token.toLowerCase()) {
      case "mod":
      case "cmd":
      case "meta":
      case "primary":
        return isMac ? "⌘" : "Ctrl"
      case "alt":
      case "opt":
      case "option":
        return isMac ? "⌥" : "Alt"
      case "shift":
        return isMac ? "⇧" : "Shift"
      case "enter":
      case "return":
        return isMac ? "↩" : "Enter"
      default:
        return token
    }
  })
}

export function formatShortcut(
  tokens: readonly ShortcutToken[],
  platform?: PlatformName,
): string {
  const host = resolveCurrentPlatform(platform)
  const keys = formatShortcutKeys(tokens, host)
  return host === "macos" ? keys.join("") : keys.join("+")
}
