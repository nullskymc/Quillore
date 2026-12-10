import { render } from "preact"
import { App } from "./app"
import { loadShellVersion, setOpenSettingsHandler } from "./bridge"
import { openSettings } from "./state"
import "./styles.css"

setOpenSettingsHandler(openSettings)

const root = document.getElementById("app")
if (!root) throw new Error("missing #app")

render(<App />, root)
void loadShellVersion()
