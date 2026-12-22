import assert from "node:assert/strict"
import test from "node:test"
import { resolveCopyableHeadingAttrs } from "../src/components/a11y/copyable-heading.ts"
import { clampPaneValue, computePaneResizerKeyAction } from "../src/components/a11y/pane-resizer-math.ts"

test("clampPaneValue clamps values within [min, max] and handles inverted bounds", () => {
  assert.equal(clampPaneValue(250, 200, 380), 250)
  assert.equal(clampPaneValue(120, 200, 380), 200)
  assert.equal(clampPaneValue(500, 200, 380), 380)
  assert.equal(clampPaneValue(Number.NaN, 200, 380), 200)
  assert.equal(clampPaneValue(250, 300, 200), 300)
})

test("computePaneResizerKeyAction steps, clamps, and resets for left-edge pane (sidebar)", () => {
  const base = { value: 256, min: 200, max: 380, step: 16, largeStep: 64, invertHorizontal: false }

  assert.deepEqual(computePaneResizerKeyAction({ ...base, key: "ArrowRight" }), { kind: "change", value: 272 })
  assert.deepEqual(computePaneResizerKeyAction({ ...base, key: "ArrowLeft" }), { kind: "change", value: 240 })
  assert.deepEqual(computePaneResizerKeyAction({ ...base, key: "ArrowRight", shiftKey: true }), {
    kind: "change",
    value: 320,
  })
  assert.deepEqual(computePaneResizerKeyAction({ ...base, key: "ArrowLeft", shiftKey: true }), {
    kind: "change",
    value: 200,
  })
  assert.deepEqual(computePaneResizerKeyAction({ ...base, value: 372, key: "ArrowRight" }), {
    kind: "change",
    value: 380,
  })
  assert.deepEqual(computePaneResizerKeyAction({ ...base, key: "Home" }), { kind: "change", value: 200 })
  assert.deepEqual(computePaneResizerKeyAction({ ...base, key: "End" }), { kind: "change", value: 380 })
  assert.deepEqual(computePaneResizerKeyAction({ ...base, key: "Enter" }), { kind: "reset" })
  assert.equal(computePaneResizerKeyAction({ ...base, key: "Tab" }), null)
})

test("computePaneResizerKeyAction inverts horizontal arrows for right-edge panes (inspector/companion)", () => {
  const inspector = { value: 50, min: 28, max: 68, step: 2, largeStep: 8, invertHorizontal: true }

  // Moving separator left widens the right-hand pane; moving right narrows it.
  assert.deepEqual(computePaneResizerKeyAction({ ...inspector, key: "ArrowLeft" }), { kind: "change", value: 52 })
  assert.deepEqual(computePaneResizerKeyAction({ ...inspector, key: "ArrowRight" }), { kind: "change", value: 48 })
  assert.deepEqual(computePaneResizerKeyAction({ ...inspector, key: "ArrowLeft", shiftKey: true }), {
    kind: "change",
    value: 58,
  })
  assert.deepEqual(computePaneResizerKeyAction({ ...inspector, value: 66, key: "ArrowLeft", shiftKey: true }), {
    kind: "change",
    value: 68,
  })
  assert.deepEqual(computePaneResizerKeyAction({ ...inspector, key: "Home" }), { kind: "change", value: 28 })
  assert.deepEqual(computePaneResizerKeyAction({ ...inspector, key: "End" }), { kind: "change", value: 68 })
  assert.deepEqual(computePaneResizerKeyAction({ ...inspector, key: "Enter" }), { kind: "reset" })
})

test("resolveCopyableHeadingAttrs builds heading classes, default labels, and custom overrides", () => {
  const defaultAttrs = resolveCopyableHeadingAttrs({
    text: "Attention Is All You Need",
    className: "desk-insp-title",
    defaultTitle: "Copy",
    defaultAriaLabel: "Copy title: Attention Is All You Need",
  })
  assert.equal(defaultAttrs.headingClassName, "copyable-heading desk-insp-title")
  assert.equal(defaultAttrs.buttonClassName, "copyable-heading-btn")
  assert.equal(defaultAttrs.buttonTitle, "Copy")
  assert.equal(defaultAttrs.buttonAriaLabel, "Copy title: Attention Is All You Need")

  const zhAttrs = resolveCopyableHeadingAttrs({
    text: "Attention Is All You Need",
    className: "overview-title",
    defaultTitle: "复制",
    defaultAriaLabel: "复制标题：Attention Is All You Need",
  })
  assert.equal(zhAttrs.headingClassName, "copyable-heading overview-title")
  assert.equal(zhAttrs.buttonTitle, "复制")
  assert.equal(zhAttrs.buttonAriaLabel, "复制标题：Attention Is All You Need")

  const customAttrs = resolveCopyableHeadingAttrs({
    text: "Custom",
    title: "Copy custom",
    ariaLabel: "Custom ARIA label",
    defaultTitle: "Copy",
    defaultAriaLabel: "Copy title: Custom",
  })
  assert.equal(customAttrs.headingClassName, "copyable-heading")
  assert.equal(customAttrs.buttonTitle, "Copy custom")
  assert.equal(customAttrs.buttonAriaLabel, "Custom ARIA label")
})
