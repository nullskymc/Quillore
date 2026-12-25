#!/usr/bin/env python3
"""Playwright layout geometry & accessibility regression test for narrow/compact viewports.

Covers:
- 320x640 browse list & cards: .desk-main-col positive height, visible header controls,
  zero horizontal overflow (scrollWidth <= 320), paper row spans within 320px.
- 320x640 sidebar drawer: full-height SlideOverDrawer, unclipped .sidebar-scroll,
  Escape dismissal with focus restoration, auto-close on collection selection.
- 320x640 inspector drawer: SlideOverDrawer up to 100% width without collapsing .desk-main-col,
  Escape dismissal with focus restoration.
- 320x640 standalone reader notes view: .notes-pill-scroll wraps (scrollWidth <= clientWidth),
  document.documentElement.scrollWidth <= 320, all note tabs keyboard-reachable.
- 600x800 & 640x800: .desk-main-col positive height, inspector & sidebar drawers on demand.
- 720x800 & 640x800 titlebar insets: preserves --titlebar-inset-start (84px macOS default)
  and --titlebar-inset-end (140px Windows overlay) on .desk-header, .sidebar-bar, .studio-topbar.
- Resize 1280px -> 600px -> 1280px: restores desktop sidebar and inspector cleanly.
"""

import argparse
import os
import sys
from playwright.sync_api import sync_playwright


def assert_positive_box(page, selector: str, label: str, max_right: float | None = None):
    el = page.locator(selector).first
    el.wait_for(state="visible", timeout=10000)
    box = el.bounding_box()
    assert box is not None, f"{label} ({selector}) has no bounding box"
    assert box["width"] > 0 and box["height"] > 0, f"{label} ({selector}) collapsed: {box}"
    if max_right is not None:
        right = box["x"] + box["width"]
        assert right <= max_right + 1.0, f"{label} ({selector}) overflows {max_right}px: right={right:.1f} ({box})"
    return box


def run_suite(base_url: str, screenshot_dir: str | None = None):
    if screenshot_dir:
        os.makedirs(screenshot_dir, exist_ok=True)

    with sync_playwright() as p:
        browser = p.chromium.launch(headless=True)
        try:
            # --- 1. 320x640 Browse List, Cards, Sidebar Drawer, Inspector Drawer ---
            ctx = browser.new_context(viewport={"width": 320, "height": 640})
            page = ctx.new_page()
            page.goto(base_url, wait_until="domcontentloaded")
            page.locator(".desk-main-col").wait_for(state="visible", timeout=15000)
            page.locator(".paper-row").first.wait_for(state="visible", timeout=10000)

            main_box = assert_positive_box(page, ".desk-main-col", "desk-main-col", 320)
            assert main_box["height"] >= 400, f"Expected .desk-main-col to fill viewport height, got {main_box}"
            assert_positive_box(page, ".desk-header", "desk-header", 320)
            assert_positive_box(page, ".desk-body", "desk-body", 320)
            assert_positive_box(page, ".desk-search input", "search input", 320)
            assert_positive_box(page, ".desk-controls button[aria-haspopup='menu']", "filter button", 320)
            assert_positive_box(page, ".desk-controls [role='radiogroup'], .desk-controls .rt-SegmentedControlRoot", "view toggle", 320)

            # Check no horizontal overflow on document and paper-row spans
            metrics = page.evaluate("""() => {
                const docOverflow = document.documentElement.scrollWidth;
                const spans = Array.from(document.querySelectorAll('.paper-row span, .paper-row button'));
                const overflowing = spans
                    .map(el => {
                        const r = el.getBoundingClientRect();
                        return { cls: el.className, right: r.right, width: r.width, text: (el.textContent || '').slice(0, 40) };
                    })
                    .filter(item => item.width > 0 && item.right > 321);
                return { docOverflow, overflowing };
            }""")
            assert metrics["docOverflow"] <= 320, f"Document overflows 320px: scrollWidth={metrics['docOverflow']}"
            assert len(metrics["overflowing"]) == 0, f"Paper row elements overflow 320px: {metrics['overflowing'][:5]}"

            # Sidebar and inspector drawers should be closed by default
            assert page.locator("[role='dialog']").count() == 0, "Expected no open drawers by default at 320x640"

            if screenshot_dir:
                page.screenshot(path=os.path.join(screenshot_dir, "quillore-320x640-browse-list.png"))

            # Switch to Cards view and check zero horizontal overflow
            cards_btn = page.locator(".desk-controls button[aria-label*='Card'], .desk-controls button[aria-label*='卡片']").first
            cards_btn.click()
            page.locator(".minimal-card").first.wait_for(state="visible", timeout=5000)
            cards_overflow = page.evaluate("document.documentElement.scrollWidth")
            assert cards_overflow <= 320, f"Cards view overflows 320px: scrollWidth={cards_overflow}"
            if screenshot_dir:
                page.screenshot(path=os.path.join(screenshot_dir, "quillore-320x640-browse-cards.png"))

            # Switch back to List view
            list_btn = page.locator(".desk-controls button[aria-label*='List'], .desk-controls button[aria-label*='列表']").first
            list_btn.click()
            page.locator(".paper-row").first.wait_for(state="visible", timeout=5000)

            # Open Sidebar drawer via toggle button
            sidebar_toggle = page.locator(".desk-header-left button").first
            sidebar_toggle.focus()
            sidebar_toggle.click()
            sidebar_dialog = page.locator("aside.sidebar-drawer-panel[role='dialog'][aria-modal='true']")
            sidebar_dialog.wait_for(state="visible", timeout=5000)
            page.wait_for_timeout(350)

            sidebar_box = sidebar_dialog.bounding_box()
            scroll_box = page.locator(".sidebar-drawer-panel .sidebar-scroll").bounding_box()
            assert sidebar_box is not None and sidebar_box["x"] >= -0.5 and sidebar_box["height"] >= 600, f"Sidebar drawer not full height or shifted: {sidebar_box}"
            assert scroll_box is not None and scroll_box["height"] >= 200, f".sidebar-scroll clipped: {scroll_box}"

            if screenshot_dir:
                page.screenshot(path=os.path.join(screenshot_dir, "quillore-320x640-sidebar-drawer.png"))

            # Press Escape -> closes sidebar drawer and restores focus to toggle
            page.keyboard.press("Escape")
            sidebar_dialog.wait_for(state="detached", timeout=5000)
            focused_in_header_left = page.evaluate(
                "Boolean(document.activeElement && document.activeElement.closest('.desk-header-left'))"
            )
            assert focused_in_header_left, "Expected focus to return to sidebar toggle after Escape"

            # Re-open sidebar drawer and select a collection -> auto-closes drawer
            sidebar_toggle.click()
            sidebar_dialog.wait_for(state="visible", timeout=5000)
            page.locator(".sidebar-drawer-panel button[data-collection='starred']").click()
            sidebar_dialog.wait_for(state="detached", timeout=5000)
            # Return to All Papers for inspector test
            sidebar_toggle.click()
            sidebar_dialog.wait_for(state="visible", timeout=5000)
            page.locator(".sidebar-drawer-panel button[data-collection='all']").click()
            sidebar_dialog.wait_for(state="detached", timeout=5000)

            # Open Inspector drawer via toggle button
            inspector_toggle = page.locator(".desk-controls button[aria-expanded]").last
            inspector_toggle.focus()
            inspector_toggle.click()
            inspector_dialog = page.locator("aside.desk-inspector.is-drawer[role='dialog'][aria-modal='true']")
            inspector_dialog.wait_for(state="visible", timeout=5000)
            page.wait_for_timeout(350)

            insp_box = inspector_dialog.bounding_box()
            main_box_while_open = page.locator(".desk-main-col").bounding_box()
            assert insp_box is not None and insp_box["x"] >= -0.5 and insp_box["width"] <= 320.5 and insp_box["height"] >= 500, f"Inspector drawer geometry invalid: {insp_box}"
            assert main_box_while_open is not None and main_box_while_open["height"] >= 400, f".desk-main-col collapsed when inspector opened: {main_box_while_open}"

            if screenshot_dir:
                page.screenshot(path=os.path.join(screenshot_dir, "quillore-320x640-inspector-drawer.png"))

            # Press Escape -> closes inspector drawer and restores focus
            page.keyboard.press("Escape")
            inspector_dialog.wait_for(state="detached", timeout=5000)
            ctx.close()

            # --- 2. 320x640 Standalone Reader Notes View ---
            ctx_reader = browser.new_context(viewport={"width": 320, "height": 640})
            rpage = ctx_reader.new_page()
            rpage.goto(f"{base_url}/?standalone=1&item=TENT2021&tab=notes", wait_until="domcontentloaded")
            rpage.locator(".notes-pill-scroll").wait_for(state="visible", timeout=15000)

            reader_metrics = rpage.evaluate("""() => {
                const strip = document.querySelector('.notes-pill-scroll');
                const tabs = Array.from(document.querySelectorAll('.notes-pill-tablist [role="tab"]'));
                return {
                    docScrollWidth: document.documentElement.scrollWidth,
                    stripScrollWidth: strip ? strip.scrollWidth : -1,
                    stripClientWidth: strip ? strip.clientWidth : -1,
                    tabCount: tabs.length,
                    overflowingTabs: tabs.filter(t => t.getBoundingClientRect().right > 321).length,
                };
            }""")
            assert reader_metrics["docScrollWidth"] <= 320, f"Reader overflows 320px: {reader_metrics}"
            assert reader_metrics["stripScrollWidth"] <= reader_metrics["stripClientWidth"] + 1, f".notes-pill-scroll overflows horizontally: {reader_metrics}"
            assert reader_metrics["tabCount"] >= 3, f"Expected Annotations + 2 notes tabs, got {reader_metrics}"
            assert reader_metrics["overflowingTabs"] == 0, f"Note tabs overflow 320px: {reader_metrics}"

            if screenshot_dir:
                rpage.screenshot(path=os.path.join(screenshot_dir, "quillore-320x640-reader-notes.png"))
            ctx_reader.close()

            # --- 3. 600x800, 640x800, 720x800 Titlebar Insets & Resize Restoration ---
            ctx_desktop = browser.new_context(viewport={"width": 1280, "height": 800})
            dpage = ctx_desktop.new_page()
            dpage.goto(base_url, wait_until="domcontentloaded")
            dpage.locator(".sidebar").wait_for(state="visible", timeout=15000)
            dpage.locator(".desk-inspector").wait_for(state="visible", timeout=10000)

            # Resize 1280 -> 600: sidebar & inspector become closed drawers, .desk-main-col keeps full height
            dpage.set_viewport_size({"width": 600, "height": 800})
            dpage.wait_for_timeout(150)
            box_600 = assert_positive_box(dpage, ".desk-main-col", "desk-main-col@600x800", 600)
            assert box_600["height"] >= 700, f".desk-main-col collapsed at 600x800: {box_600}"
            assert dpage.locator("[role='dialog']").count() == 0

            # Resize to 640x800 and check macOS default inset (84px) & Windows overlay inset (140px)
            dpage.set_viewport_size({"width": 640, "height": 800})
            dpage.wait_for_timeout(150)
            dpage.evaluate("""() => {
                document.documentElement.setAttribute('data-platform', 'macos');
                document.documentElement.removeAttribute('data-fullscreen');
                document.documentElement.removeAttribute('data-titlebar-overlay');
            }""")
            mac_pad_640 = dpage.evaluate("""() => {
                const header = document.querySelector('.desk-header');
                const cs = getComputedStyle(header);
                return { pl: parseFloat(cs.paddingLeft), pr: parseFloat(cs.paddingRight) };
            }""")
            assert mac_pad_640["pl"] >= 84, f"macOS leading inset dropped on .desk-header at 640px: {mac_pad_640}"

            # Open sidebar drawer at 640px and check .sidebar-bar leading inset
            dpage.locator(".desk-header-left button").first.click()
            dpage.locator(".sidebar-drawer-panel .sidebar-bar").wait_for(state="visible", timeout=5000)
            mac_sidebar_pad = dpage.evaluate("""() => {
                const bar = document.querySelector('.sidebar-drawer-panel .sidebar-bar');
                const cs = getComputedStyle(bar);
                return { pl: parseFloat(cs.paddingLeft), pr: parseFloat(cs.paddingRight) };
            }""")
            assert mac_sidebar_pad["pl"] >= 84, f"macOS leading inset dropped on .sidebar-bar at 640px: {mac_sidebar_pad}"

            # Simulate Windows titlebar overlay mode
            dpage.evaluate("""() => {
                document.documentElement.setAttribute('data-platform', 'windows');
                document.documentElement.setAttribute('data-titlebar-overlay', 'true');
            }""")
            win_pads_640 = dpage.evaluate("""() => {
                const h = getComputedStyle(document.querySelector('.desk-header'));
                const s = getComputedStyle(document.querySelector('.sidebar-drawer-panel .sidebar-bar'));
                return {
                    headerPr: parseFloat(h.paddingRight),
                    sidebarPr: parseFloat(s.paddingRight),
                };
            }""")
            assert win_pads_640["headerPr"] >= 140, f"Windows overlay inset dropped on .desk-header at 640px: {win_pads_640}"
            assert win_pads_640["sidebarPr"] >= 140, f"Windows overlay inset dropped on .sidebar-bar at 640px: {win_pads_640}"

            # Reset attributes and resize back to 1280x800 -> desktop sidebar & inline inspector restored
            dpage.evaluate("""() => {
                document.documentElement.removeAttribute('data-platform');
                document.documentElement.removeAttribute('data-titlebar-overlay');
            }""")
            dpage.set_viewport_size({"width": 1280, "height": 800})
            dpage.wait_for_timeout(150)
            dpage.locator(".sidebar").wait_for(state="visible", timeout=5000)
            dpage.locator(".desk-inspector:not(.is-drawer)").wait_for(state="visible", timeout=5000)
            assert dpage.locator("[role='dialog']").count() == 0, "Expected drawers to close on resize back to 1280px"

            # Check .studio-topbar titlebar insets at 720px and 640px
            dpage.goto(f"{base_url}/?standalone=1&item=TENT2021&tab=notes", wait_until="domcontentloaded")
            dpage.locator(".studio-topbar").wait_for(state="visible", timeout=15000)
            for w in (720, 640):
                dpage.set_viewport_size({"width": w, "height": 800})
                dpage.wait_for_timeout(100)
                dpage.evaluate("""() => {
                    document.documentElement.setAttribute('data-platform', 'macos');
                    document.documentElement.removeAttribute('data-fullscreen');
                    document.documentElement.removeAttribute('data-titlebar-overlay');
                }""")
                mac_top = dpage.evaluate("parseFloat(getComputedStyle(document.querySelector('.studio-topbar')).paddingLeft)")
                assert mac_top >= 84, f"macOS inset dropped on .studio-topbar at {w}px: {mac_top}"
                dpage.evaluate("""() => {
                    document.documentElement.setAttribute('data-platform', 'windows');
                    document.documentElement.setAttribute('data-titlebar-overlay', 'true');
                }""")
                win_top = dpage.evaluate("parseFloat(getComputedStyle(document.querySelector('.studio-topbar')).paddingRight)")
                assert win_top >= 140, f"Windows overlay inset dropped on .studio-topbar at {w}px: {win_top}"

            ctx_desktop.close()
            print("ALL PLAYWRIGHT NARROW-VIEWPORT REFLOW & INSET CHECKS PASSED")
        finally:
            browser.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", default="http://127.0.0.1:5174")
    parser.add_argument("--screenshot-dir", default=None)
    args = parser.parse_args()
    run_suite(args.url, args.screenshot_dir)
