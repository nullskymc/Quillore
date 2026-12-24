import "@radix-ui/themes/tokens/colors/gray.css"
import "@radix-ui/themes/tokens/colors/slate.css"
import "@radix-ui/themes/tokens/colors/indigo.css"
import "@radix-ui/themes/tokens/colors/amber.css"
import "@radix-ui/themes/tokens/colors/red.css"
import "@radix-ui/themes/tokens/base.css"
import "@radix-ui/themes/components.css"
import { Theme } from "@radix-ui/themes"
import { render } from "preact"
import { useEffect, useState } from "preact/hooks"
import { App } from "./app"
import { initPlatformAttributes } from "./lib/platform"
import { loadShellVersion, setOpenSettingsHandler } from "./bridge"
import { copyToClipboard } from "./components/Annotations"
import { PaneErrorBoundary } from "./components/PaneErrorBoundary"
import { initLanguageFromBridge } from "./i18n"
import "./tokens.css"
import { openSettings } from "./state"
import "./styles.css"
import "./ui/radix-theme.css"

function AppTheme() {
  const [isDark, setIsDark] = useState(() =>
    typeof window !== "undefined" ? window.matchMedia("(prefers-color-scheme: dark)").matches : false,
  )

  useEffect(() => {
    const mq = window.matchMedia("(prefers-color-scheme: dark)")
    const onChange = (event: MediaQueryListEvent) => setIsDark(event.matches)
    setIsDark(mq.matches)
    mq.addEventListener("change", onChange)
    return () => mq.removeEventListener("change", onChange)
  }, [])

  return (
    <Theme
      appearance={isDark ? "dark" : "light"}
      accentColor="indigo"
      grayColor="slate"
      radius="medium"
      scaling="100%"
      hasBackground={false}
    >
      <PaneErrorBoundary paneName="App" variant="root" showReload>
        <App />
      </PaneErrorBoundary>
    </Theme>
  )
}

initPlatformAttributes()
setOpenSettingsHandler(openSettings)

document.addEventListener("click", (event) => {
  const target = event.target
  if (!(target instanceof HTMLElement)) return
  const copy = target.closest<HTMLButtonElement>(".code-copy, .math-copy")
  if (!copy) return
  event.preventDefault()
  const isMath = copy.classList.contains("math-copy")
  const text = isMath
    ? (copy.getAttribute("data-copy") ?? "")
    : (copy.closest(".code-block")?.querySelector("code")?.textContent ?? "")
  void copyToClipboard(text)
  copy.classList.add("done")
  window.setTimeout(() => {
    copy.classList.remove("done")
  }, 1400)
})

const root = document.getElementById("app")
if (!root) throw new Error("missing #app")

render(<AppTheme />, root)
void initLanguageFromBridge()
void loadShellVersion()
