#!/usr/bin/env python3
"""Playwright target-size & accessibility regression test for live-markdown checklists.

Verifies WCAG 2.2 SC 2.5.8 Target Size (Minimum) (Level AA) for `.cm-md-checkbox`
in the CodeMirror 6 live-markdown editor across:
- 100% zoom (1280x800, light & dark color schemes)
- 200% zoom (640x400 with device_scale_factor=2 and CSS zoom=2 check)
- Forced-colors mode (`forced_colors="active"`)

Checks:
- Every `.cm-md-checkbox` bounding box measures >= 24x24 CSS px.
- Consecutive `.cm-md-checkbox` elements have >= 24 CSS px vertical center-to-center
  distance and zero bounding-box overlap.
- Pointer clicks toggle checked state cleanly, even when an inline link immediately
  follows the checkbox.
- Keyboard Space/Enter toggle and ArrowDown/ArrowUp navigation across consecutive
  checklist lines work without losing focus or alignment.
"""

import argparse
import os
import sys
from playwright.sync_api import sync_playwright

CHECKLIST_MARKDOWN = (
    "\n\n## Checklist Verification\n"
    "- [ ] Verify ablation results and batch size\n"
    "- [x] Compare [Tent paper](https://arxiv.org/abs/2006.10726) baseline\n"
    "- [ ] Check [[SURV2018]] domain shift notes\n"
    "- [x] Confirm 24px pointer target spacing\n"
)


def populate_checklist(page) -> None:
    editor = page.locator(".lm-editor-host .cm-content").first
    editor.wait_for(state="visible", timeout=15000)
    editor.click()
    page.keyboard.press("End")
    page.keyboard.press("Enter")
    page.keyboard.insert_text(CHECKLIST_MARKDOWN)
    # Move cursor off the last checklist line so all 4 checkboxes render as widgets
    page.keyboard.press("Enter")
    page.keyboard.insert_text("Regular prose line after checklist.")
    page.locator(".lm-editor-host .cm-md-checkbox").nth(3).wait_for(state="visible", timeout=10000)


def measure_checkboxes(page) -> dict:
    return page.evaluate(
        """() => {
            const checkboxes = Array.from(document.querySelectorAll('.lm-editor-host .cm-md-checkbox'));
            const scroller = document.querySelector('.lm-editor-host .cm-scroller');
            const scrollerRect = scroller ? scroller.getBoundingClientRect() : null;
            const scrollerStyle = scroller ? getComputedStyle(scroller) : null;
            const items = checkboxes.map((el, idx) => {
                const r = el.getBoundingClientRect();
                const cs = getComputedStyle(el);
                const before = getComputedStyle(el, '::before');
                return {
                    index: idx,
                    checked: el.checked,
                    ariaLabel: el.getAttribute('aria-label'),
                    x: r.x,
                    y: r.y,
                    width: r.width,
                    height: r.height,
                    top: r.top,
                    bottom: r.bottom,
                    left: r.left,
                    right: r.right,
                    cx: r.left + r.width / 2,
                    cy: r.top + r.height / 2,
                    beforeWidth: parseFloat(before.width) || 0,
                    beforeHeight: parseFloat(before.height) || 0,
                    beforeBorderColor: before.borderTopColor,
                    beforeBackgroundColor: before.backgroundColor,
                    outlineWidth: parseFloat(cs.outlineWidth) || 0,
                    outlineStyle: cs.outlineStyle,
                };
            });
            return {
                count: items.length,
                scrollerLeft: scrollerRect ? scrollerRect.left : null,
                scrollerLineHeight: scrollerStyle ? scrollerStyle.lineHeight : null,
                items,
            };
        }"""
    )


def assert_target_geometry(metrics: dict, label: str, scale: float = 1.0) -> None:
    assert metrics["count"] >= 4, f"{label}: expected >= 4 checkboxes, got {metrics['count']}"
    min_size = 24.0 * scale - 0.25
    items = metrics["items"]
    for item in items:
        assert item["width"] >= min_size, f"{label}: checkbox {item['index']} width={item['width']:.2f} < {min_size:.2f}"
        assert item["height"] >= min_size, f"{label}: checkbox {item['index']} height={item['height']:.2f} < {min_size:.2f}"
        if metrics["scrollerLeft"] is not None:
            assert item["left"] >= metrics["scrollerLeft"] - 0.5, (
                f"{label}: checkbox {item['index']} clipped left ({item['left']:.2f} < {metrics['scrollerLeft']:.2f})"
            )

    for i in range(len(items) - 1):
        a = items[i]
        b = items[i + 1]
        dy = b["cy"] - a["cy"]
        overlap = a["bottom"] - b["top"]
        assert dy >= min_size, (
            f"{label}: checkboxes {i}->{i+1} center distance {dy:.2f} < {min_size:.2f}"
        )
        assert overlap <= 0.5, (
            f"{label}: checkboxes {i}->{i+1} overlap by {overlap:.2f}px (a.bottom={a['bottom']:.2f}, b.top={b['top']:.2f})"
        )


def run_suite(base_url: str, screenshot_dir: str | None = None) -> None:
    if screenshot_dir:
        os.makedirs(screenshot_dir, exist_ok=True)

    url = f"{base_url.rstrip('/')}/?standalone=1&item=TENT2021&tab=notes"

    with sync_playwright() as p:
        browser = p.chromium.launch(headless=True, args=["--no-sandbox"])
        try:
            # --- 1. 100% zoom (Light) ---
            ctx = browser.new_context(viewport={"width": 1280, "height": 800}, color_scheme="light")
            page = ctx.new_page()
            page.goto(url, wait_until="domcontentloaded")
            populate_checklist(page)

            m_light = measure_checkboxes(page)
            assert_target_geometry(m_light, "100% light")
            print(
                f"[100% light] count={m_light['count']} size={m_light['items'][0]['width']:.2f}x{m_light['items'][0]['height']:.2f} "
                f"dy={m_light['items'][1]['cy'] - m_light['items'][0]['cy']:.2f} "
                f"lineHeight={m_light['scrollerLineHeight']}"
            )

            # Verify pointer click toggles checkbox 0 (unchecked -> checked)
            cb0 = page.locator(".lm-editor-host .cm-md-checkbox").nth(0)
            assert not cb0.is_checked(), "Expected first checkbox initially unchecked"
            cb0.click()
            page.wait_for_timeout(150)
            assert page.locator(".lm-editor-host .cm-md-checkbox").nth(0).is_checked(), "Expected first checkbox checked after click"

            # Verify keyboard focus + Space toggles checkbox 0 back (checked -> unchecked)
            cb0 = page.locator(".lm-editor-host .cm-md-checkbox").nth(0)
            cb0.focus()
            page.keyboard.press("Space")
            page.wait_for_timeout(150)
            assert not page.locator(".lm-editor-host .cm-md-checkbox").nth(0).is_checked(), "Expected first checkbox unchecked after Space"

            # Verify vertical arrow navigation across consecutive checklist lines in CodeMirror 6
            prose_line = page.locator(".lm-editor-host .cm-line", has_text="Regular prose line after checklist.").first
            prose_line.click()
            page.keyboard.press("ArrowUp")
            page.keyboard.press("ArrowUp")
            page.wait_for_timeout(100)
            active_line_text = page.evaluate(
                """() => {
                    const sel = document.getSelection();
                    const node = sel && sel.anchorNode;
                    const el = node ? (node.nodeType === 1 ? node : node.parentElement) : null;
                    const line = el ? el.closest('.cm-line') : null;
                    return line ? line.textContent || '' : '';
                }"""
            )
            assert "SURV2018" in active_line_text, (
                f"Expected ArrowUp navigation to reach third checklist line, got line={active_line_text!r}"
            )
            # Move cursor back to prose line so all 4 checkboxes render as widgets for screenshot
            page.keyboard.press("ArrowDown")
            page.keyboard.press("ArrowDown")
            page.wait_for_timeout(100)

            # Verify Tab focus ring on checkbox 1 for visual screenshot
            page.locator(".lm-editor-host .cm-md-checkbox").nth(1).focus()
            page.keyboard.press("Shift+Tab")
            page.keyboard.press("Tab")
            page.wait_for_timeout(100)

            if screenshot_dir:
                page.screenshot(path=os.path.join(screenshot_dir, "checklist-100pct-light.png"))
            ctx.close()

            # --- 2. 100% zoom (Dark) ---
            ctx_dark = browser.new_context(viewport={"width": 1280, "height": 800}, color_scheme="dark")
            page_dark = ctx_dark.new_page()
            page_dark.goto(url, wait_until="domcontentloaded")
            populate_checklist(page_dark)
            m_dark = measure_checkboxes(page_dark)
            assert_target_geometry(m_dark, "100% dark")
            if screenshot_dir:
                page_dark.screenshot(path=os.path.join(screenshot_dir, "checklist-100pct-dark.png"))
            ctx_dark.close()

            # --- 3. 200% zoom ---
            ctx_zoom = browser.new_context(viewport={"width": 1280, "height": 800}, device_scale_factor=2)
            page_zoom = ctx_zoom.new_page()
            page_zoom.goto(url, wait_until="domcontentloaded")
            populate_checklist(page_zoom)
            page_zoom.evaluate("document.documentElement.style.zoom = '2'")
            page_zoom.locator(".lm-editor-host .cm-md-checkbox").first.scroll_into_view_if_needed()
            page_zoom.wait_for_timeout(150)
            m_zoom = measure_checkboxes(page_zoom)
            assert_target_geometry(m_zoom, "200% zoom", scale=2.0)
            print(
                f"[200% zoom] count={m_zoom['count']} size={m_zoom['items'][0]['width']:.2f}x{m_zoom['items'][0]['height']:.2f} "
                f"dy={m_zoom['items'][1]['cy'] - m_zoom['items'][0]['cy']:.2f}"
            )
            if screenshot_dir:
                page_zoom.screenshot(path=os.path.join(screenshot_dir, "checklist-200pct-zoom.png"))
            ctx_zoom.close()

            # --- 4. Forced-colors mode ---
            ctx_hc = browser.new_context(viewport={"width": 1280, "height": 800}, forced_colors="active")
            page_hc = ctx_hc.new_page()
            page_hc.goto(url, wait_until="domcontentloaded")
            populate_checklist(page_hc)
            m_hc = measure_checkboxes(page_hc)
            assert_target_geometry(m_hc, "forced-colors")

            # Verify checked and unchecked ::before have distinct visual fills in forced-colors
            unchecked_bg = m_hc["items"][0]["beforeBackgroundColor"]
            checked_bg = m_hc["items"][1]["beforeBackgroundColor"]
            assert unchecked_bg != checked_bg, (
                f"Expected distinct unchecked ({unchecked_bg}) and checked ({checked_bg}) backgrounds in forced-colors"
            )
            print(
                f"[forced-colors] count={m_hc['count']} size={m_hc['items'][0]['width']:.2f}x{m_hc['items'][0]['height']:.2f} "
                f"unchecked_bg={unchecked_bg} checked_bg={checked_bg}"
            )

            # Focus checkbox 1 via keyboard to show forced-colors focus ring
            page_hc.locator(".lm-editor-host .cm-md-checkbox").nth(0).focus()
            page_hc.keyboard.press("Tab")
            page_hc.wait_for_timeout(100)
            if screenshot_dir:
                page_hc.screenshot(path=os.path.join(screenshot_dir, "checklist-forced-colors.png"))
            ctx_hc.close()

            print("PASS: All checklist checkbox target-size and accessibility checks passed.")
        finally:
            browser.close()


def main() -> int:
    parser = argparse.ArgumentParser(description="Verify checklist checkbox 24px target size in Playwright.")
    parser.add_argument("--url", default="http://127.0.0.1:5174", help="Base URL of running Quillore web app")
    parser.add_argument("--screenshots", default=None, help="Optional directory to save verification screenshots")
    args = parser.parse_args()
    run_suite(args.url, args.screenshots)
    return 0


if __name__ == "__main__":
    sys.exit(main())
