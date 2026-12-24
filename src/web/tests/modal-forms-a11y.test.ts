import assert from "node:assert/strict"
import test from "node:test"
import { h, render } from "preact"

if (typeof globalThis.window === "undefined") {
  Object.defineProperty(globalThis, "window", {
    configurable: true,
    value: {
      localStorage: {
        getItem: () => null,
        setItem: () => undefined,
      },
      addEventListener: () => undefined,
      removeEventListener: () => undefined,
    },
  })
}

if (typeof globalThis.requestAnimationFrame === "undefined") {
  ;(globalThis as Record<string, unknown>).requestAnimationFrame = (cb: (t: number) => void) => {
    queueMicrotask(() => cb(0))
    return 1
  }
}
if (typeof globalThis.cancelAnimationFrame === "undefined") {
  ;(globalThis as Record<string, unknown>).cancelAnimationFrame = () => undefined
}

if (typeof (globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ === "undefined") {
  ;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = false
}

const editState = await import("../src/edit-state.ts")
const { itemsSignal } = await import("../src/library-data.ts")
const { BatchTagModal } = await import("../src/components/BatchTagModal.tsx")
const { AddItemModal, CollectionModal, EditItemModal, TagModal } = await import(
  "../src/components/ItemModals.tsx"
)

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
    return this.childNodes.map((n) => n.textContent).join("")
  }
}

class MiniText extends MiniNode {
  data: string
  constructor(data: string) {
    super(3)
    this.data = data
  }
}

class MiniElement extends MiniNode {
  localName: string
  attrs = new Map<string, string>()
  listeners = new Map<string, Set<(ev: unknown) => void>>()
  style: Record<string, unknown> = {
    setProperty: (k: string, v: string) => {
      this.style[k] = v
    },
    removeProperty: (k: string) => {
      delete this.style[k]
    },
  }
  className = ""
  id = ""
  htmlFor = ""
  type = ""
  value = ""
  disabled = false
  isConnected = true
  tabIndex?: number
  onclick: unknown = null
  onsubmit: unknown = null

  constructor(tag: string) {
    super(1)
    this.localName = tag.toLowerCase()
  }

  get tagName(): string {
    return this.localName.toUpperCase()
  }

  get children(): MiniElement[] {
    return this.childNodes.filter((n): n is MiniElement => n instanceof MiniElement)
  }

  appendChild<T extends MiniNode>(node: T): T {
    if (node.parentNode) node.parentNode.removeChild(node)
    node.parentNode = this
    this.childNodes.push(node)
    return node
  }

  insertBefore<T extends MiniNode>(node: T, ref: MiniNode | null): T {
    if (node.parentNode) node.parentNode.removeChild(node)
    node.parentNode = this
    if (!ref) {
      this.childNodes.push(node)
      return node
    }
    const idx = this.childNodes.indexOf(ref)
    if (idx < 0) this.childNodes.push(node)
    else this.childNodes.splice(idx, 0, node)
    return node
  }

  removeChild<T extends MiniNode>(node: T): T {
    const idx = this.childNodes.indexOf(node)
    if (idx >= 0) this.childNodes.splice(idx, 1)
    node.parentNode = null
    return node
  }

  setAttribute(name: string, value: string): void {
    const key = name.toLowerCase()
    this.attrs.set(key, String(value))
    if (key === "id") this.id = String(value)
    if (key === "for") this.htmlFor = String(value)
    if (key === "class") this.className = String(value)
    if (key === "type") this.type = String(value)
    if (key === "value") this.value = String(value)
  }

  getAttribute(name: string): string | null {
    const key = name.toLowerCase()
    if (key === "id" && this.id) return this.id
    if (key === "for" && this.htmlFor) return this.htmlFor
    if (key === "class" && this.className) return this.className
    if (key === "type" && this.type) return this.type
    return this.attrs.get(key) ?? null
  }

  hasAttribute(name: string): boolean {
    return this.getAttribute(name) !== null
  }

  removeAttribute(name: string): void {
    const key = name.toLowerCase()
    this.attrs.delete(key)
    if (key === "id") this.id = ""
    if (key === "for") this.htmlFor = ""
    if (key === "class") this.className = ""
    if (key === "type") this.type = ""
  }

  focus(): void {}
  select(): void {}

  contains(node: unknown): boolean {
    if (node === this) return true
    for (const child of this.children) {
      if (child.contains(node)) return true
    }
    return false
  }

  closest(_selector: string): MiniElement | null {
    return null
  }

  querySelectorAll(_selector: string): MiniElement[] {
    return findAll(this, (el) =>
      ["button", "input", "select", "textarea"].includes(el.localName),
    )
  }

  addEventListener(type: string, listener: (ev: unknown) => void): void {
    let set = this.listeners.get(type)
    if (!set) {
      set = new Set()
      this.listeners.set(type, set)
    }
    set.add(listener)
  }

  removeEventListener(type: string, listener: (ev: unknown) => void): void {
    this.listeners.get(type)?.delete(listener)
  }

  dispatch(type: string, event: Record<string, unknown> = {}): void {
    const set = this.listeners.get(type)
    if (!set) return
    event.type = type
    event.currentTarget = this
    event.preventDefault = event.preventDefault ?? (() => undefined)
    for (const listener of [...set]) listener.call(this, event)
  }
}

function findAll(
  root: MiniElement,
  predicate: (el: MiniElement) => boolean,
  out: MiniElement[] = [],
): MiniElement[] {
  if (predicate(root)) out.push(root)
  for (const child of root.children) findAll(child, predicate, out)
  return out
}

async function withMiniDocument<T>(fn: (root: MiniElement) => Promise<T> | T): Promise<T> {
  const prevDoc = (globalThis as Record<string, unknown>).document
  const miniDoc = {
    activeElement: null,
    defaultView: null,
    createElement: (tag: string) => new MiniElement(tag),
    createElementNS: (_ns: string, tag: string) => new MiniElement(tag),
    createTextNode: (text: string) => new MiniText(text),
  }
  ;(globalThis as Record<string, unknown>).document = miniDoc
  const root = new MiniElement("div")
  try {
    return await fn(root)
  } finally {
    render(null, root as unknown as Element)
    await flushMicrotasks()
    ;(globalThis as Record<string, unknown>).document = prevDoc
  }
}

async function flushMicrotasks(): Promise<void> {
  await new Promise((resolve) => setTimeout(resolve, 10))
}

function assertRequiredFormField(root: MiniElement, input: MiniElement, contextName: string): void {
  const inputId = input.getAttribute("id")
  assert.ok(inputId && inputId.length > 0, `${contextName}: expected non-empty input id`)
  assert.notEqual(input.getAttribute("required"), null, `${contextName}: expected required attribute`)
  assert.equal(input.getAttribute("aria-required"), "true", `${contextName}: expected aria-required="true"`)

  const labels = findAll(root, (el) => el.localName === "label" && el.getAttribute("for") === inputId)
  assert.equal(labels.length, 1, `${contextName}: expected explicit <label for="${inputId}">`)
  const label = labels[0]!
  assert.equal(label.getAttribute("class"), "modal-label")

  const reqSpans = findAll(label, (el) => el.getAttribute("class") === "modal-label-req")
  assert.equal(reqSpans.length, 1, `${contextName}: expected single decorative asterisk span`)
  assert.equal(reqSpans[0]!.getAttribute("aria-hidden"), "true", `${contextName}: asterisk must have aria-hidden="true"`)
  assert.equal(reqSpans[0]!.textContent, "*")
}

test("BatchTagModal exposes required semantics, conditional aria-controls, and error linkage", async () => {
  const prevItems = itemsSignal.value
  try {
    await withMiniDocument(async (root) => {
      // 1. Empty suggestions: aria-controls omitted, aria-expanded="false"
      itemsSignal.value = []
      editState.lastEditError.value = null
      editState.openBatchTagModal(["ITEM1"])

      render(h(BatchTagModal, null), root as unknown as Element)
      await flushMicrotasks()

      const form = findAll(root, (el) => el.localName === "form")[0]!
      assert.notEqual(form.getAttribute("novalidate"), null)

      const combobox = findAll(root, (el) => el.getAttribute("role") === "combobox")[0]!
      assertRequiredFormField(root, combobox, "BatchTagModal")
      assert.equal(combobox.getAttribute("aria-expanded"), "false")
      assert.equal(combobox.getAttribute("aria-controls"), null)
      assert.equal(combobox.getAttribute("aria-invalid"), null)
      assert.equal(combobox.getAttribute("aria-describedby"), null)
      assert.equal(findAll(root, (el) => el.getAttribute("role") === "listbox").length, 0)

      // 2. Empty submit triggers localError -> ModalAlert with role="alert" linked via aria-describedby + aria-invalid="true"
      form.dispatch("submit")
      await flushMicrotasks()

      const alert = findAll(root, (el) => el.getAttribute("role") === "alert")[0]
      assert.ok(alert, "Expected ModalAlert with role='alert' after empty submit")
      const alertId = alert.getAttribute("id")
      assert.ok(alertId && alertId.length > 0, "Expected stable id on ModalAlert")
      assert.equal(combobox.getAttribute("aria-invalid"), "true")
      assert.equal(combobox.getAttribute("aria-describedby"), alertId)

      // 3. With suggestions present: aria-controls="batch-tag-suggestions" and aria-expanded="true"
      itemsSignal.value = [
        {
          key: "ITEM1",
          kind: "journalArticle",
          title: "Test",
          authors: [],
          year: 2025,
          tags: ["ml", "nlp"],
          collections: [],
          hasPdf: false,
          hasNotes: false,
          addedAt: 0,
        },
      ] as unknown as typeof itemsSignal.value
      render(h(BatchTagModal, null), root as unknown as Element)
      await flushMicrotasks()

      const listbox = findAll(root, (el) => el.getAttribute("role") === "listbox")[0]
      assert.ok(listbox, "Expected suggestions listbox when tags exist")
      assert.equal(listbox.getAttribute("id"), "batch-tag-suggestions")
      assert.equal(combobox.getAttribute("aria-expanded"), "true")
      assert.equal(combobox.getAttribute("aria-controls"), "batch-tag-suggestions")
    })
  } finally {
    editState.closeBatchTagModal()
    editState.lastEditError.value = null
    itemsSignal.value = prevItems
  }
})

test("AddItemModal, EditItemModal, CollectionModal, and TagModal expose required FormField semantics", async () => {
  try {
    await withMiniDocument(async (root) => {
      // 1. AddItemModal (identifier tab)
      editState.openAddItemModal()
      render(h(AddItemModal, null), root as unknown as Element)
      await flushMicrotasks()

      const identifierForm = findAll(root, (el) => el.localName === "form")[0]!
      assert.notEqual(identifierForm.getAttribute("novalidate"), null)
      const identifierInput = findAll(
        root,
        (el) => el.localName === "input" && el.getAttribute("aria-required") === "true",
      )[0]!
      assertRequiredFormField(root, identifierInput, "AddItemModal(identifier)")

      const identifierHint = findAll(root, (el) => el.getAttribute("class") === "modal-hint")[0]!
      assert.equal(identifierInput.getAttribute("aria-describedby"), identifierHint.getAttribute("id"))

      // Switch to manual tab
      const tabs = findAll(root, (el) => el.getAttribute("role") === "tab")
      assert.equal(tabs.length, 3)
      tabs[2]!.dispatch("click")
      await flushMicrotasks()

      const manualForm = findAll(root, (el) => el.localName === "form")[0]!
      assert.notEqual(manualForm.getAttribute("novalidate"), null)
      const manualTitleInput = findAll(
        root,
        (el) => el.localName === "input" && el.getAttribute("aria-required") === "true",
      )[0]!
      assertRequiredFormField(root, manualTitleInput, "AddItemModal(manual)")
      editState.closeAddItemModal()

      // 2. EditItemModal
      editState.openEditItemModal({
        key: "ITEM1",
        kind: "journalArticle",
        title: "Sample Paper",
        authors: ["Ada Lovelace"],
        year: 2025,
        tags: [],
        collections: [],
        hasPdf: false,
        hasNotes: false,
        addedAt: 0,
      } as never)
      render(h(EditItemModal, null), root as unknown as Element)
      await flushMicrotasks()
      const editForm = findAll(root, (el) => el.localName === "form")[0]!
      assert.notEqual(editForm.getAttribute("novalidate"), null)
      const editTitleInput = findAll(
        root,
        (el) => el.localName === "input" && el.getAttribute("aria-required") === "true",
      )[0]!
      assertRequiredFormField(root, editTitleInput, "EditItemModal")
      editState.closeEditItemModal()

      // 3. CollectionModal
      editState.openCreateCollectionModal()
      render(h(CollectionModal, null), root as unknown as Element)
      await flushMicrotasks()
      const collForm = findAll(root, (el) => el.localName === "form")[0]!
      assert.notEqual(collForm.getAttribute("novalidate"), null)
      const collInput = findAll(root, (el) => el.localName === "input")[0]!
      assertRequiredFormField(root, collInput, "CollectionModal")
      editState.closeCollectionModal()

      // 4. TagModal
      editState.openTagModal("rename", "ml")
      render(h(TagModal, null), root as unknown as Element)
      await flushMicrotasks()
      const tagForm = findAll(root, (el) => el.localName === "form")[0]!
      assert.notEqual(tagForm.getAttribute("novalidate"), null)
      const tagInput = findAll(root, (el) => el.localName === "input")[0]!
      assertRequiredFormField(root, tagInput, "TagModal")
      editState.closeTagModal()
    })
  } finally {
    editState.closeAddItemModal()
    editState.closeEditItemModal()
    editState.closeCollectionModal()
    editState.closeTagModal()
    editState.lastEditError.value = null
  }
})
