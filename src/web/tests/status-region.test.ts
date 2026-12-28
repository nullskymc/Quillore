import assert from "node:assert/strict"
import fs from "node:fs"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"
import { h, render, type ComponentType } from "preact"

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const WEB_SRC_DIR = path.resolve(__dirname, "../src")

const g = globalThis as Record<string, unknown>
g.__QUILLORE_DEV_PDF__ = false
if (typeof g.window === "undefined") {
  g.window = {
    localStorage: {
      getItem: () => null,
      setItem: () => undefined,
    },
    setTimeout: globalThis.setTimeout.bind(globalThis),
    clearTimeout: globalThis.clearTimeout.bind(globalThis),
    addEventListener: () => undefined,
    removeEventListener: () => undefined,
  }
}
if (typeof g.requestAnimationFrame === "undefined") {
  g.requestAnimationFrame = (cb: () => void) => setTimeout(cb, 0)
  g.cancelAnimationFrame = (id: ReturnType<typeof setTimeout>) => clearTimeout(id)
}

class MiniNode {
  nodeType: number
  parentNode: MiniElement | null = null
  childNodes: MiniNode[] = []

  constructor(nodeType: number) {
    this.nodeType = nodeType
  }

  get parentElement(): MiniElement | null {
    return this.parentNode
  }

  get firstChild(): MiniNode | null {
    return this.childNodes[0] ?? null
  }

  get nextSibling(): MiniNode | null {
    if (!this.parentNode) return null
    const idx = this.parentNode.childNodes.indexOf(this)
    return idx >= 0 ? (this.parentNode.childNodes[idx + 1] ?? null) : null
  }

  get textContent(): string {
    if (this instanceof MiniText) return this.data
    return this.childNodes.map((child) => child.textContent).join("")
  }

  set textContent(value: string) {
    for (const child of this.childNodes) child.parentNode = null
    this.childNodes = value ? [new MiniText(value)] : []
    if (this.childNodes[0] && this instanceof MiniElement) {
      this.childNodes[0].parentNode = this
    }
  }
}

class MiniText extends MiniNode {
  data: string

  constructor(data: string) {
    super(3)
    this.data = String(data)
  }
}

class MiniElement extends MiniNode {
  localName: string
  attrs = new Map<string, string>()
  listeners = new Map<string, Set<(event: unknown) => void>>()
  style: Record<string, unknown> = {
    setProperty: (k: string, v: string) => {
      this.style[k] = v
    },
    removeProperty: (k: string) => {
      delete this.style[k]
    },
  }
  isConnected = true
  inert = false
  disabled = false
  tabIndex?: number
  onclick: ((event: unknown) => void) | null = null
  onmousedown: ((event: unknown) => void) | null = null

  constructor(tagName: string) {
    super(1)
    this.localName = tagName.toLowerCase()
  }

  get tagName(): string {
    return this.localName.toUpperCase()
  }

  get children(): MiniElement[] {
    return this.childNodes.filter((n): n is MiniElement => n instanceof MiniElement)
  }

  get className(): string {
    return this.attrs.get("class") ?? ""
  }

  set className(value: string) {
    if (value) this.attrs.set("class", value)
    else this.attrs.delete("class")
  }

  setAttribute(name: string, value: string): void {
    this.attrs.set(name.toLowerCase(), String(value))
  }

  removeAttribute(name: string): void {
    this.attrs.delete(name.toLowerCase())
  }

  getAttribute(name: string): string | null {
    return this.attrs.get(name.toLowerCase()) ?? null
  }

  hasAttribute(name: string): boolean {
    return this.attrs.has(name.toLowerCase())
  }

  appendChild<T extends MiniNode>(node: T): T {
    if (node.parentNode) node.parentNode.removeChild(node)
    node.parentNode = this
    this.childNodes.push(node)
    return node
  }

  insertBefore<T extends MiniNode>(node: T, ref: MiniNode | null): T {
    if (!ref) return this.appendChild(node)
    if (node.parentNode) node.parentNode.removeChild(node)
    const idx = this.childNodes.indexOf(ref)
    if (idx < 0) return this.appendChild(node)
    node.parentNode = this
    this.childNodes.splice(idx, 0, node)
    return node
  }

  removeChild<T extends MiniNode>(node: T): T {
    const idx = this.childNodes.indexOf(node)
    if (idx >= 0) {
      this.childNodes.splice(idx, 1)
      node.parentNode = null
    }
    return node
  }

  focus(): void {}

  contains(node: unknown): boolean {
    if (node === this) return true
    return this.children.some((child) => child.contains(node))
  }

  closest(_selector: string): MiniElement | null {
    return null
  }

  querySelectorAll(selector: string): MiniElement[] {
    if (selector === "button" || selector === "aside") {
      return this.findAll((el) => el.localName === selector)
    }
    return this.findAll((el) => ["button", "input", "select", "textarea"].includes(el.localName))
  }

  addEventListener(type: string, listener: (event: unknown) => void): void {
    let set = this.listeners.get(type)
    if (!set) {
      set = new Set()
      this.listeners.set(type, set)
    }
    set.add(listener)
  }

  removeEventListener(type: string, listener: (event: unknown) => void): void {
    this.listeners.get(type)?.delete(listener)
  }

  findAll(predicate: (el: MiniElement) => boolean, out: MiniElement[] = []): MiniElement[] {
    if (predicate(this)) out.push(this)
    for (const child of this.childNodes) {
      if (child instanceof MiniElement) child.findAll(predicate, out)
    }
    return out
  }
}

function createMiniDocument() {
  return {
    activeElement: null as MiniElement | null,
    defaultView: null,
    documentElement: { lang: "en", style: {} },
    createElement: (tag: string) => new MiniElement(tag),
    createElementNS: (_ns: string, tag: string) => new MiniElement(tag),
    createTextNode: (data: string) => new MiniText(data),
    createComment: (data: string) => new MiniText(data),
  }
}

async function withDom(run: (root: MiniElement) => Promise<void> | void): Promise<void> {
  const prevDoc = g.document
  g.document = createMiniDocument()
  const root = new MiniElement("div")
  try {
    await run(root)
  } finally {
    render(null, root as unknown as Element)
    g.document = prevDoc
  }
}

async function waitMs(ms: number): Promise<void> {
  await new Promise((resolve) => setTimeout(resolve, ms))
}

const { StatusRegion } = await import("../src/components/a11y/StatusRegion.tsx")
const { DEFAULT_LAZY_OVERLAY_LOADING_DELAY_MS, LazyOverlay } = await import("../src/components/LazyOverlay.tsx")
const { ConflictsModal } = await import("../src/components/ConflictsModal.tsx")
const { getBridgeTransport, setBridgeTransport } = await import("../src/bridge.ts")
const { languagePref, t } = await import("../src/i18n.ts")
const { clearAnnouncements, politeAnnouncement } = await import("../src/live-announcer.ts")
const { conflictsModalOpen } = await import("../src/state.ts")

test("StatusRegion renders an always-mounted polite ARIA22 status node across updates", async () => {
  await withDom((root) => {
    render(h(StatusRegion, { as: "span", className: "notion-save-state", visuallyHidden: true }, ""), root as unknown as Element)
    const statusEl = root.findAll((el) => el.getAttribute("role") === "status")[0]
    assert.ok(statusEl, "Expected StatusRegion to stay mounted even when empty")
    assert.equal(statusEl.tagName, "SPAN")
    assert.equal(statusEl.getAttribute("aria-live"), "polite")
    assert.equal(statusEl.getAttribute("aria-atomic"), "true")
    assert.equal(statusEl.className, "sr-only notion-save-state")
    assert.equal(statusEl.textContent, "")

    render(h(StatusRegion, { as: "span", className: "notion-save-state saved" }, "Auto-saved"), root as unknown as Element)
    const updatedEl = root.findAll((el) => el.getAttribute("role") === "status")[0]
    assert.equal(updatedEl, statusEl, "Expected StatusRegion to preserve the same DOM node on text update")
    assert.equal(updatedEl.textContent, "Auto-saved")
    assert.equal(updatedEl.className, "notion-save-state saved")

    render(h(StatusRegion, { as: "p", id: "status-p" }, "Loading"), root as unknown as Element)
    const pEl = root.findAll((el) => el.getAttribute("role") === "status")[0]
    assert.ok(pEl)
    assert.equal(pEl.tagName, "P")
    assert.equal(pEl.getAttribute("id"), "status-p")
    assert.equal(pEl.textContent, "Loading")
  })
})

test("LazyOverlay delays its default visually hidden StatusRegion and does not clobber LiveAnnouncer", async () => {
  const prevLang = languagePref.value
  try {
    languagePref.value = "en"
    clearAnnouncements()
    politeAnnouncement.value = "Existing polite message"
    assert.equal(DEFAULT_LAZY_OVERLAY_LOADING_DELAY_MS, 150)

    await withDom(async (root) => {
      let resolveChunk!: (comp: ComponentType<Record<string, never>>) => void
      const load = () =>
        new Promise<ComponentType<Record<string, never>>>((resolve) => {
          resolveChunk = resolve
        })

      render(
        h(LazyOverlay, {
          active: true,
          load,
          paneName: "CommandPalette",
          variant: "pane",
          loadingDelayMs: 35,
        }),
        root as unknown as Element,
      )

      // Mounted immediately as empty sr-only status container before delay expires
      const statusBeforeDelay = root.findAll((el) => el.getAttribute("role") === "status")[0]
      assert.ok(statusBeforeDelay, "Expected default StatusRegion to mount immediately")
      assert.equal(statusBeforeDelay.getAttribute("aria-live"), "polite")
      assert.equal(statusBeforeDelay.getAttribute("aria-atomic"), "true")
      assert.ok(statusBeforeDelay.className.split(/\s+/).includes("sr-only"))
      assert.equal(statusBeforeDelay.textContent, "")

      // After delay, the same container announces localized loadingStatus
      await waitMs(60)
      const statusAfterDelay = root.findAll((el) => el.getAttribute("role") === "status")[0]
      assert.equal(statusAfterDelay, statusBeforeDelay, "Expected StatusRegion DOM node to persist across delay")
      assert.equal(statusAfterDelay.textContent, t("loadingStatus"))
      assert.equal(
        politeAnnouncement.value,
        "Existing polite message",
        "LazyOverlay must not overwrite the root LiveAnnouncer polite channel",
      )

      // Resolving chunk replaces fallback with loaded overlay
      function LoadedPalette() {
        return h("div", { className: "palette-ready" }, "Palette Ready")
      }
      resolveChunk(LoadedPalette as ComponentType<Record<string, never>>)
      await waitMs(20)
      assert.equal(root.textContent, "Palette Ready")
    })
  } finally {
    clearAnnouncements()
    languagePref.value = prevLang
  }
})

test("LazyOverlay stays silent when chunk resolves before loadingDelayMs", async () => {
  await withDom(async (root) => {
    function FastModal() {
      return h("div", null, "Fast")
    }
    const load = () => Promise.resolve(FastModal as ComponentType<Record<string, never>>)

    render(
      h(LazyOverlay, {
        active: true,
        load,
        paneName: "FastModal",
        variant: "pane",
        loadingDelayMs: 80,
      }),
      root as unknown as Element,
    )

    const initialStatus = root.findAll((el) => el.getAttribute("role") === "status")[0]
    assert.ok(initialStatus)
    assert.equal(initialStatus.textContent, "")

    await waitMs(20)
    assert.equal(root.textContent, "Fast")
    assert.equal(root.findAll((el) => el.getAttribute("role") === "status").length, 0)
  })
})

test("ConflictsModal keeps one persistent StatusRegion across loading, conflicts, and synced-empty transitions", async () => {
  const prevLang = languagePref.value
  const prevOpen = conflictsModalOpen.value
  const prevTransport = getBridgeTransport()

  try {
    languagePref.value = "en"
    let inboundListener: ((msg: unknown) => void) | null = null
    let pendingListReply: ((conflicts: unknown[]) => void) | null = null

    setBridgeTransport({
      kind: "mock",
      isAvailable: () => true,
      post: (request) => {
        const req = request as { id: string; method: string }
        if (req.method === "sync.listConflicts") {
          pendingListReply = (conflicts: unknown[]) => {
            inboundListener?.({
              kind: "reply",
              response: { id: req.id, ok: true, result: { conflicts } },
            })
          }
        }
      },
      onMessage: (listener) => {
        inboundListener = listener
        return () => {
          inboundListener = null
        }
      },
    })

    await withDom(async (root) => {
      conflictsModalOpen.value = true
      render(h(ConflictsModal, null), root as unknown as Element)
      await waitMs(15)

      const loadingStatus = root.findAll((el) => el.getAttribute("role") === "status")[0]
      assert.ok(loadingStatus, "Expected persistent StatusRegion inside ConflictsModal")
      assert.equal(loadingStatus.tagName, "P")
      assert.equal(loadingStatus.getAttribute("aria-live"), "polite")
      assert.equal(loadingStatus.getAttribute("aria-atomic"), "true")
      assert.equal(loadingStatus.className, "conflicts-empty")
      assert.equal(loadingStatus.textContent, t("loadingSettings"))

      // Resolve with empty conflicts -> same DOM node transitions to syncedJustNow
      assert.ok(pendingListReply, "Expected sync.listConflicts request")
      pendingListReply([])
      await waitMs(20)

      const emptyStatus = root.findAll((el) => el.getAttribute("role") === "status")[0]
      assert.equal(emptyStatus, loadingStatus, "Expected ConflictsModal StatusRegion node to remain mounted")
      assert.equal(emptyStatus.className, "conflicts-empty")
      assert.equal(emptyStatus.textContent, t("syncedJustNow"))
    })
  } finally {
    conflictsModalOpen.value = prevOpen
    languagePref.value = prevLang
    setBridgeTransport(prevTransport)
  }
})

test("app.tsx onboarding fallback uses StatusRegion, modal LazyOverlays omit loadingFallback, and PdfView .pdf-find-count omits live-region attrs", () => {
  const appSrc = fs.readFileSync(path.join(WEB_SRC_DIR, "app.tsx"), "utf8")
  const pdfViewSrc = fs.readFileSync(path.join(WEB_SRC_DIR, "components/PdfView.tsx"), "utf8")
  const noteEditorSrc = fs.readFileSync(path.join(WEB_SRC_DIR, "components/NotionNoteEditor.tsx"), "utf8")

  // Onboarding LazyOverlay uses OnboardingSkeleton backed by StatusRegion
  const skeletonsSrc = fs.readFileSync(path.join(WEB_SRC_DIR, "components/LoadingSkeletons.tsx"), "utf8")
  const onboardingBlock = appSrc.slice(appSrc.indexOf('paneName="Onboarding"'), appSrc.indexOf('else if (gate === "boot")'))
  assert.ok(onboardingBlock.includes("<OnboardingSkeleton"), "Expected onboarding fallback to render OnboardingSkeleton")
  const onboardingSkeletonBlock = skeletonsSrc.slice(
    skeletonsSrc.indexOf("export function OnboardingSkeleton"),
    skeletonsSrc.indexOf("export function ModalOverlaySkeleton"),
  )
  assert.ok(onboardingSkeletonBlock.includes("<StatusRegion"), "Expected OnboardingSkeleton to wrap loading label in StatusRegion")

  // All 10 modal LazyOverlay instances omit loadingFallback so they use the default delayed StatusRegion
  const overlayMatches = [...appSrc.matchAll(/<LazyOverlay[\s\S]*?\/>/g)].map((m) => m[0])
  const modalOverlays = overlayMatches.filter((block) => !block.includes('paneName="Onboarding"'))
  assert.equal(modalOverlays.length, 10, `Expected 10 modal LazyOverlay instances, found ${modalOverlays.length}`)
  for (const block of modalOverlays) {
    assert.equal(block.includes("loadingFallback"), false, `Expected modal LazyOverlay to omit loadingFallback:\n${block}`)
  }

  // .pdf-find-count remains free of role="status" and aria-live to avoid duplicate announcements
  const findCountMatch = pdfViewSrc.match(/<span[^>]*className="pdf-find-count"[^>]*>/)
  assert.ok(findCountMatch, "Expected .pdf-find-count span in PdfView.tsx")
  assert.equal(findCountMatch[0].includes("role="), false, ".pdf-find-count must not declare role")
  assert.equal(findCountMatch[0].includes("aria-live"), false, ".pdf-find-count must not declare aria-live")

  // NotionNoteEditor keeps notes word count outside StatusRegion and uses StatusRegion for annotations count and save completion
  const footerSrc = noteEditorSrc.slice(noteEditorSrc.indexOf('<footer className="notion-footer">'))
  assert.ok(footerSrc.includes('<StatusRegion as="span" className={viewingAnnotations ? "notion-stat" : "sr-only"}>'))
  assert.ok(footerSrc.includes('<span className="notion-stat">\n                {stats.minutes > 0'))
  assert.ok(footerSrc.includes('autoSaveState === "saved" ? "notion-save-state saved" : "notion-save-state sr-only"'))
})
