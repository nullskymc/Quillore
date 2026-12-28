#!/usr/bin/env python3
"""Playwright regression suite for the SkipLink accessibility primitive.

Verifies WCAG 2.2 SC 2.4.1 Bypass Blocks (Level A) via W3C Technique G1 across
both Browse/Desk mode and standalone Reader mode:
- `.skip-link` is visually hidden (1x1 clipped) before receiving focus.
- Pressing Tab once focuses `.skip-link`, revealing it visibly in the viewport
  and clearing the macOS titlebar inset (`--titlebar-inset-start`).
- Pressing Enter transfers keyboard focus to `main#main-content` without
  mutating `location.hash`.
"""

import argparse
import os
from playwright.sync_api import sync_playwright


def verify_skip_link_flow(
    page,
    view_name: str,
    url: str,
    ready_selector: str,
    screenshot_path: str | None = None,
) -> None:
    page.goto(url, wait_until="domcontentloaded")
    page.locator(ready_selector).first.wait_for(state="visible", timeout=15000)

    # Confirm skip link exists and is visually clipped before focus.
    initial_state = page.evaluate(
        """() => {
            const link = document.querySelector("a.skip-link");
            const main = document.querySelector("main#main-content");
            if (!link || !main) return { found: false, hasLink: Boolean(link), hasMain: Boolean(main) };
            const r = link.getBoundingClientRect();
            return {
                found: true,
                href: link.getAttribute("href"),
                text: (link.textContent || "").trim(),
                width: r.width,
                height: r.height,
                mainTabIndex: main.getAttribute("tabindex"),
                hash: window.location.hash,
            };
        }"""
    )
    assert initial_state["found"], f"[{view_name}] Missing .skip-link or main#main-content: {initial_state}"
    assert initial_state["href"] == "#main-content", f"[{view_name}] Unexpected href: {initial_state}"
    assert len(initial_state["text"]) > 0, f"[{view_name}] Empty skip link label"
    assert initial_state["width"] <= 2 and initial_state["height"] <= 2, (
        f"[{view_name}] Expected .skip-link to be visually hidden before focus, got {initial_state}"
    )
    assert initial_state["mainTabIndex"] == "-1", f"[{view_name}] Expected main#main-content tabindex=-1"

    # Tab 1: focuses .skip-link and makes it visible inside the viewport.
    page.keyboard.press("Tab")
    focused_state = page.evaluate(
        """() => {
            const el = document.activeElement;
            if (!el) return null;
            const r = el.getBoundingClientRect();
            const cs = getComputedStyle(el);
            return {
                tag: el.tagName,
                className: el.className,
                href: el.getAttribute("href"),
                left: r.left,
                top: r.top,
                width: r.width,
                height: r.height,
                position: cs.position,
                outlineWidth: parseFloat(cs.outlineWidth) || 0,
                zIndex: parseInt(cs.zIndex, 10) || 0,
            };
        }"""
    )
    assert focused_state is not None, f"[{view_name}] No activeElement after first Tab"
    assert focused_state["tag"] == "A" and "skip-link" in focused_state["className"], (
        f"[{view_name}] Expected first Tab to focus .skip-link, got {focused_state}"
    )
    assert focused_state["width"] > 40 and focused_state["height"] >= 20, (
        f"[{view_name}] Expected focused .skip-link to be visible, got {focused_state}"
    )
    assert focused_state["position"] == "fixed", f"[{view_name}] Expected fixed positioning: {focused_state}"
    assert focused_state["left"] >= 12 and focused_state["top"] >= 0, (
        f"[{view_name}] Expected focused .skip-link inside viewport: {focused_state}"
    )
    assert focused_state["outlineWidth"] >= 2, (
        f"[{view_name}] Expected visible focus ring on .skip-link: {focused_state}"
    )

    if screenshot_path:
        page.screenshot(path=screenshot_path)

    # Enter: activates skip link and transfers focus to main#main-content without mutating location.hash.
    page.keyboard.press("Enter")
    after_enter = page.evaluate(
        """() => {
            const el = document.activeElement;
            return {
                tag: el ? el.tagName : null,
                id: el ? el.id : null,
                hash: window.location.hash,
            };
        }"""
    )
    assert after_enter["tag"] == "MAIN" and after_enter["id"] == "main-content", (
        f"[{view_name}] Expected Enter on .skip-link to focus main#main-content, got {after_enter}"
    )
    assert after_enter["hash"] == initial_state["hash"], (
        f"[{view_name}] Expected location.hash to remain unchanged, got {after_enter}"
    )


def run_suite(base_url: str, screenshot_dir: str | None = None) -> None:
    if screenshot_dir:
        os.makedirs(screenshot_dir, exist_ok=True)

    with sync_playwright() as p:
        browser = p.chromium.launch(headless=True)
        try:
            ctx = browser.new_context(viewport={"width": 1280, "height": 800})
            page = ctx.new_page()

            verify_skip_link_flow(
                page,
                view_name="desk",
                url=base_url,
                ready_selector="[data-paper-key]",
                screenshot_path=os.path.join(screenshot_dir, "skip-link-desk-focused.png") if screenshot_dir else None,
            )

            verify_skip_link_flow(
                page,
                view_name="standalone-reader",
                url=f"{base_url}/?standalone=1&item=TENT2021&tab=overview",
                ready_selector=".studio-topbar",
                screenshot_path=os.path.join(screenshot_dir, "skip-link-reader-focused.png") if screenshot_dir else None,
            )

            ctx.close()
            print("ALL SKIP-LINK A11Y PLAYWRIGHT CHECKS PASSED")
        finally:
            browser.close()


def main() -> None:
    parser = argparse.ArgumentParser(description="Run SkipLink accessibility Playwright regression suite.")
    parser.add_argument("--url", default="http://127.0.0.1:5174", help="Base URL of running Quillore web app")
    parser.add_argument("--screenshot-dir", default=None, help="Optional directory to save verification screenshots")
    args = parser.parse_args()
    run_suite(args.url, args.screenshot_dir)


if __name__ == "__main__":
    main()
