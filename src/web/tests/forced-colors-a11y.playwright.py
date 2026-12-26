#!/usr/bin/env python3
"""Playwright forced-colors accessibility verification suite at 1280x800.

Verifies WCAG 2.2 SC 1.4.11 (Non-text Contrast), SC 1.4.1 (Use of Color), and
SC 2.4.7 (Focus Visible) under forced_colors="active" across:
- Library (List & Cards): .paper-row.focused, .paper-row.selected,
  .minimal-card.focused, .minimal-card.selected, .rt-SegmentedControlRoot,
  .rt-SegmentedControlItem[data-state="on"], .desk-tag-chip, .paper-row-open-btn,
  .sync-dot, and keyboard :focus-visible outline distinction.
- Inspector: .rt-SegmentedControlRoot, .rt-SegmentedControlItem[data-state="on"],
  .chip, .tool-btn.
- Reader: CompanionPane .rt-SegmentedControlRoot, .rt-SegmentedControlItem[data-state="on"],
  and note tabs ([role="tab"][aria-selected="true"]).
- Settings: .settings-nav-btn.active ([aria-current="page"]), .s-pill,
  .segmented, .segment.active, .tool-btn, and status dots (.settings-nav-dot,
  .s-pill-dot, .s-subtab-dot).
"""

import argparse
import os
import sys
from playwright.sync_api import sync_playwright


def get_box_style(page, selector: str) -> dict:
    return page.evaluate(
        """(sel) => {
            const el = document.querySelector(sel);
            if (!el) return { found: false };
            const cs = getComputedStyle(el);
            const r = el.getBoundingClientRect();
            return {
                found: true,
                visible: r.width > 0 && r.height > 0,
                borderTopWidth: parseFloat(cs.borderTopWidth) || 0,
                borderLeftWidth: parseFloat(cs.borderLeftWidth) || 0,
                borderTopStyle: cs.borderTopStyle,
                borderTopColor: cs.borderTopColor,
                borderLeftColor: cs.borderLeftColor,
                outlineWidth: parseFloat(cs.outlineWidth) || 0,
                outlineStyle: cs.outlineStyle,
                outlineColor: cs.outlineColor,
                outlineOffset: parseFloat(cs.outlineOffset) || 0,
                backgroundColor: cs.backgroundColor,
            };
        }""",
        selector,
    )


def assert_visible_boundary(page, selector: str, label: str, min_px: float = 1.0) -> dict:
    style = get_box_style(page, selector)
    assert style["found"], f"{label} ({selector}) not found in DOM"
    assert style["visible"], f"{label} ({selector}) is not visible"
    has_border = style["borderTopWidth"] >= min_px and style["borderTopStyle"] not in ("none", "hidden")
    has_outline = style["outlineWidth"] >= min_px and style["outlineStyle"] not in ("none", "hidden")
    assert has_border or has_outline, (
        f"{label} ({selector}) lacks visible >= {min_px}px border or outline in forced-colors mode: {style}"
    )
    return style


def run_suite(base_url: str, screenshot_dir: str | None = None):
    if screenshot_dir:
        os.makedirs(screenshot_dir, exist_ok=True)

    with sync_playwright() as p:
        browser = p.chromium.launch(headless=True)
        try:
            ctx = browser.new_context(
                viewport={"width": 1280, "height": 800},
                forced_colors="active",
            )
            page = ctx.new_page()

            # --- 1. Library (List) & Inspector ---
            page.goto(base_url, wait_until="domcontentloaded")
            page.locator(".paper-row").first.wait_for(state="visible", timeout=15000)
            page.locator(".desk-inspector").wait_for(state="visible", timeout=10000)

            # Click first row to ensure focused state
            page.locator(".paper-row").first.click()
            page.locator(".paper-row.focused").first.wait_for(state="visible", timeout=5000)

            focused_row = assert_visible_boundary(page, ".paper-row.focused", "focused paper row")
            assert_visible_boundary(page, ".paper-row.focused .paper-row-open-btn", "inline Read button")
            assert_visible_boundary(page, ".sync-dot", "sidebar sync dot")
            assert_visible_boundary(page, ".desk-controls .rt-SegmentedControlRoot", "TopicDesk segmented control root")
            assert_visible_boundary(
                page,
                '.desk-controls .rt-SegmentedControlItem[data-state="on"]',
                "TopicDesk active segmented item",
            )
            assert_visible_boundary(page, ".desk-inspector .rt-SegmentedControlRoot", "DeskInspector segmented control root")
            assert_visible_boundary(
                page,
                '.desk-inspector .rt-SegmentedControlItem[data-state="on"]',
                "DeskInspector active segmented item",
            )
            if page.locator(".chip").count() > 0:
                assert_visible_boundary(page, ".chip", "inspector metadata chip")

            # Multi-select second row via checkbox and verify .selected is visually distinct from .focused
            second_row = page.locator(".paper-row").nth(1)
            second_row.hover()
            second_row.locator(".digest-select-box").click(force=True)
            page.locator(".paper-row.selected").first.wait_for(state="visible", timeout=5000)
            selected_row = assert_visible_boundary(page, ".paper-row.selected", "multi-selected paper row")
            assert selected_row["borderLeftWidth"] > focused_row["borderLeftWidth"], (
                f"Expected .paper-row.selected left border ({selected_row['borderLeftWidth']}px) "
                f"to be distinct from .paper-row.focused ({focused_row['borderLeftWidth']}px)"
            )

            # Verify keyboard :focus-visible outline is distinct (2px outline with 2px offset)
            page.keyboard.press("Tab")
            focus_style = page.evaluate(
                """() => {
                    const el = document.activeElement;
                    if (!el) return null;
                    const cs = getComputedStyle(el);
                    return {
                        tag: el.tagName,
                        cls: el.className,
                        outlineWidth: parseFloat(cs.outlineWidth) || 0,
                        outlineStyle: cs.outlineStyle,
                        outlineOffset: parseFloat(cs.outlineOffset) || 0,
                    };
                }"""
            )
            assert focus_style is not None and focus_style["outlineWidth"] >= 2.0, (
                f"Expected keyboard :focus-visible outline >= 2px, got {focus_style}"
            )
            assert focus_style["outlineOffset"] >= 2.0, (
                f"Expected keyboard :focus-visible outline-offset >= 2px, got {focus_style}"
            )

            # Activate a tag filter if available to verify .desk-tag-chip
            sidebar_tag = page.locator(".sidebar .tag-row, .sidebar button.tag").first
            if sidebar_tag.count() > 0:
                sidebar_tag.click()
                if page.locator(".desk-tag-chip").count() > 0:
                    assert_visible_boundary(page, ".desk-tag-chip", "active desk tag filter chip")
                    page.locator(".desk-clear-tags").first.click()

            if screenshot_dir:
                page.screenshot(path=os.path.join(screenshot_dir, "forced-colors-library-list.png"))

            # --- 2. Library (Cards view) ---
            if page.locator(".paper-row.selected").count() > 0:
                page.keyboard.press("Escape")
                page.wait_for_timeout(150)
            cards_btn = page.locator(".desk-controls button[aria-label*='Card'], .desk-controls button[aria-label*='卡片']").first
            cards_btn.click()
            page.locator(".minimal-card").first.wait_for(state="visible", timeout=5000)
            page.locator(".minimal-card .minimal-card-title-btn").first.click()
            page.locator(".minimal-card.focused:not(.selected)").first.wait_for(state="visible", timeout=5000)
            focused_card = assert_visible_boundary(
                page,
                ".minimal-card.focused:not(.selected)",
                "focused minimal card",
            )
            second_card = page.locator(".minimal-card").nth(1)
            second_card.hover()
            second_card.locator(".digest-select-box").click(force=True)
            page.locator(".minimal-card.selected").first.wait_for(state="visible", timeout=5000)
            selected_card = assert_visible_boundary(
                page,
                ".minimal-card.selected",
                "selected minimal card",
            )
            assert selected_card["borderLeftWidth"] > focused_card["borderLeftWidth"], (
                f"Expected .minimal-card.selected left border ({selected_card['borderLeftWidth']}px) "
                f"to be distinct from .minimal-card.focused ({focused_card['borderLeftWidth']}px)"
            )

            if screenshot_dir:
                page.screenshot(path=os.path.join(screenshot_dir, "forced-colors-library-cards.png"))

            # --- 3. Settings modal ---
            settings_btn = page.locator("button[aria-label*='Settings'], button[aria-label*='设置'], .sidebar-account").first
            settings_btn.click()
            page.locator(".settings-window").wait_for(state="visible", timeout=5000)
            assert_visible_boundary(page, ".settings-nav-btn.active", "active settings nav item")
            assert_visible_boundary(page, '.settings-nav-btn[aria-current="page"]', "aria-current=page settings nav item")
            if page.locator(".settings-window .segmented").count() > 0:
                assert_visible_boundary(page, ".settings-window .segmented", "settings segmented control")
                assert_visible_boundary(page, ".settings-window .segment.active", "active settings segment")
            if page.locator(".settings-window .tool-btn").count() > 0:
                assert_visible_boundary(page, ".settings-window .tool-btn", "settings tool button")
            if page.locator(".settings-nav-dot").count() > 0:
                assert_visible_boundary(page, ".settings-nav-dot", "settings nav status dot")
            if page.locator(".s-pill").count() > 0:
                assert_visible_boundary(page, ".s-pill", "settings status pill")
            if page.locator(".s-pill-dot").count() > 0:
                assert_visible_boundary(page, ".s-pill-dot", "settings pill status dot")

            # Switch to Search section to check .s-subtabs / .s-subtab.active
            search_nav = page.locator('.settings-nav-btn[data-settings-nav="search"]')
            if search_nav.count() > 0:
                search_nav.click()
                page.wait_for_timeout(150)
                if page.locator(".s-subtabs").count() > 0:
                    assert_visible_boundary(page, ".s-subtabs", "settings search subtabs")
                    assert_visible_boundary(page, ".s-subtab.active", "active settings search subtab")

            if screenshot_dir:
                page.screenshot(path=os.path.join(screenshot_dir, "forced-colors-settings.png"))

            page.keyboard.press("Escape")
            page.locator(".settings-window").wait_for(state="detached", timeout=5000)

            # --- 4. Reader (Standalone with CompanionPane) ---
            page.goto(f"{base_url}/?standalone=1&item=TENT2021&tab=notes", wait_until="domcontentloaded")
            page.locator(".companion-pane").wait_for(state="visible", timeout=15000)
            page.locator(".notes-pill-tablist").wait_for(state="visible", timeout=15000)
            assert_visible_boundary(page, ".companion-pane .rt-SegmentedControlRoot", "CompanionPane segmented root")
            assert_visible_boundary(
                page,
                '.companion-pane .rt-SegmentedControlItem[data-state="on"]',
                "CompanionPane active segmented item",
            )
            assert_visible_boundary(
                page,
                '.notes-pill-tablist [role="tab"][aria-selected="true"]',
                "active note tab",
            )

            if screenshot_dir:
                page.screenshot(path=os.path.join(screenshot_dir, "forced-colors-reader.png"))

            ctx.close()
            print("ALL FORCED-COLORS A11Y PLAYWRIGHT CHECKS PASSED")
        finally:
            browser.close()


def main():
    parser = argparse.ArgumentParser(description="Run forced-colors accessibility Playwright suite.")
    parser.add_argument("--url", default="http://127.0.0.1:5174", help="Base URL of running Quillore web app")
    parser.add_argument("--screenshot-dir", default=None, help="Optional directory to save verification screenshots")
    args = parser.parse_args()
    run_suite(args.url, args.screenshot_dir)


if __name__ == "__main__":
    main()
