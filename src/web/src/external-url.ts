export function safeExternalUrl(url?: string | null): string | null {
  const trimmed = url?.trim()
  if (!trimmed) return null
  try {
    const parsed = new URL(trimmed)
    return (parsed.protocol === "http:" || parsed.protocol === "https:") && Boolean(parsed.host) ? trimmed : null
  } catch {
    return null
  }
}
