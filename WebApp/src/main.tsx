import { render } from "preact"
import { App } from "./app"
import { loadShellVersion, setOpenSettingsHandler } from "./bridge"
import { copyToClipboard } from "./components/Annotations"
import { initLanguageFromBridge, t } from "./i18n"
import "./markdown/markdown.css"
import { openSettings } from "./state"
import "./styles.css"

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
  if (!isMath) copy.textContent = "✓"
  copy.classList.add("done")
  window.setTimeout(() => {
    if (!isMath) copy.textContent = t("copy")
    copy.classList.remove("done")
  }, 1400)
})

const root = document.getElementById("app")
if (!root) throw new Error("missing #app")

render(<App />, root)
void initLanguageFromBridge()
void loadShellVersion()
