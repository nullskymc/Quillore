import { useEffect, useState } from "preact/hooks"
import { bridgeAvailable, vaultRevision } from "./bridge"
import { Collections } from "./components/Collections"
import { ConflictsPanel } from "./components/Conflicts"
import { ItemList, searchInput } from "./components/ItemList"
import { Onboarding } from "./components/Onboarding"
import { Reader } from "./components/Reader"
import { SettingsPanel } from "./components/Settings"
import { libraryPhase } from "./library-data"
import { refreshLibrary } from "./load-library"
import { conflictsOpen, focusMode, moveSelection, openSettings, query, readerTab, settingsOpen } from "./state"
import type { ReaderTab } from "./state"

const tabKeys: Record<string, ReaderTab> = { "1": "read", "2": "overview", "3": "notes", "4": "cite" }

function typingIn(target: EventTarget | null): boolean {
  return target instanceof HTMLElement && (target.isContentEditable || target.tagName === "TEXTAREA" || target.tagName === "INPUT")
}

function onKeyDown(event: KeyboardEvent): void {
  const mod = event.metaKey || event.ctrlKey
  if (mod && event.key === "," && !event.altKey && !event.shiftKey) {
    event.preventDefault()
    openSettings()
    return
  }
  if (conflictsOpen.value || settingsOpen.value) return
  if (mod && event.key.toLowerCase() === "k") {
    event.preventDefault()
    focusMode.value = false
    requestAnimationFrame(() => searchInput.current?.select())
    return
  }
  if (mod && event.key === "\\") {
    event.preventDefault()
    focusMode.value = !focusMode.value
    return
  }
  if (mod && tabKeys[event.key]) {
    event.preventDefault()
    readerTab.value = tabKeys[event.key] as ReaderTab
    return
  }
  const inSearch = event.target === searchInput.current
  if (event.key === "Escape" && inSearch) {
    if (query.value) query.value = ""
    else searchInput.current?.blur()
    return
  }
  if ((event.key === "ArrowDown" || event.key === "ArrowUp") && (inSearch || !typingIn(event.target))) {
    event.preventDefault()
    moveSelection(event.key === "ArrowDown" ? 1 : -1)
  }
}

function onboardingPreview(): string | null {
  const value = new URLSearchParams(window.location.search).get("onboarding")
  return value && value.trim() ? value : null
}

export function App() {
  useEffect(() => {
    window.addEventListener("keydown", onKeyDown)
    return () => window.removeEventListener("keydown", onKeyDown)
  }, [])

  const revision = vaultRevision.value
  useEffect(() => {
    if (!bridgeAvailable() && !__QUILLORE_DEV_PDF__) return
    void refreshLibrary()
  }, [revision])

  const preview = onboardingPreview()
  const phase = libraryPhase.value
  const [gate, setGate] = useState<"boot" | "onboarding" | "main">(() => {
    if (preview) return "onboarding"
    if (libraryPhase.value === "loading") return "boot"
    if (libraryPhase.value === "unconfigured") return "onboarding"
    return "main"
  })

  useEffect(() => {
    if (preview || gate !== "boot") return
    if (phase === "loading") return
    setGate(phase === "unconfigured" ? "onboarding" : "main")
  }, [phase, gate, preview])

  if (gate === "onboarding") {
    return <Onboarding preview={preview} onDone={() => setGate("main")} />
  }

  const settingsVisible = settingsOpen.value
  if (gate === "boot") {
    return (
      <div className="library-gate">
        <p className="reader-empty-title">正在打开文献库</p>
      </div>
    )
  }

  return (
    <>
      <div className={focusMode.value ? "app focus" : "app"} data-vault-revision={vaultRevision.value}>
        <Collections />
        <ItemList />
        <Reader />
      </div>
      {settingsVisible ? <SettingsPanel /> : null}
      {conflictsOpen.value ? <ConflictsPanel /> : null}
    </>
  )
}
