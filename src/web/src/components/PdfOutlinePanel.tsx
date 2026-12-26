import type { JSX } from "preact"
import { useEffect, useMemo, useState } from "preact/hooks"
import { t } from "../i18n"
import type { PdfOutlineNode } from "../types"
import { AccessibleIconButton } from "./a11y/AccessibleIconButton"
import { ChevronIcon, CloseIcon } from "./Icons"
import { SlideOverDrawer } from "./SlideOverDrawer"
import "./reader-inspector.css"

export interface PdfOutlinePanelProps {
  open: boolean
  asDrawer: boolean
  onClose: () => void
  attachmentKey: string
  items: PdfOutlineNode[]
  loading?: boolean
  currentPage: number
  onGoToPage: (page: number) => void
}

export function activeOutlinePath(nodes: PdfOutlineNode[], currentPage: number, prefix = ""): string | null {
  let active: string | null = null
  nodes.forEach((node, index) => {
    const path = prefix ? `${prefix}.${index}` : String(index)
    if (node.page !== null && node.page <= currentPage) active = path
    if (node.children.length > 0) {
      const childActive = activeOutlinePath(node.children, currentPage, path)
      if (childActive) active = childActive
    }
  })
  return active
}

function OutlineBranch({
  nodes,
  depth,
  prefix,
  activePath,
  collapsed,
  onToggle,
  onSelectPage,
}: {
  nodes: PdfOutlineNode[]
  depth: number
  prefix: string
  activePath: string | null
  collapsed: Set<string>
  onToggle: (path: string) => void
  onSelectPage: (page: number) => void
}): JSX.Element {
  const indent = Math.min(depth, 5) * 12
  return (
    <ul className="pdf-outline-list">
      {nodes.map((node, index) => {
        const path = prefix ? `${prefix}.${index}` : String(index)
        const hasChildren = node.children.length > 0
        const isCollapsed = collapsed.has(path)
        const isActive = activePath === path
        return (
          <li key={path}>
            <div className="pdf-outline-row" style={{ paddingLeft: `${indent}px` }}>
              {hasChildren ? (
                <button
                  type="button"
                  className="pdf-outline-toggle"
                  aria-label={isCollapsed ? t("expandSuboutline") : t("collapseSuboutline")}
                  aria-expanded={!isCollapsed}
                  onClick={() => onToggle(path)}
                >
                  <ChevronIcon open={!isCollapsed} size={11} />
                </button>
              ) : (
                <span className="pdf-outline-spacer" aria-hidden="true" />
              )}
              <button
                type="button"
                className={isActive ? "pdf-outline-btn active" : "pdf-outline-btn"}
                title={node.title}
                disabled={node.page === null}
                onClick={() => {
                  if (node.page !== null) onSelectPage(node.page)
                }}
              >
                <span className="pdf-outline-label">{node.title}</span>
                {node.page !== null ? <span className="pdf-outline-page">{node.page}</span> : null}
              </button>
            </div>
            {hasChildren && !isCollapsed ? (
              <OutlineBranch
                nodes={node.children}
                depth={depth + 1}
                prefix={path}
                activePath={activePath}
                collapsed={collapsed}
                onToggle={onToggle}
                onSelectPage={onSelectPage}
              />
            ) : null}
          </li>
        )
      })}
    </ul>
  )
}

export function PdfOutlinePanel({
  open,
  asDrawer,
  onClose,
  attachmentKey,
  items,
  loading = false,
  currentPage,
  onGoToPage,
}: PdfOutlinePanelProps): JSX.Element | null {
  const [collapsed, setCollapsed] = useState<Set<string>>(() => new Set())

  useEffect(() => {
    setCollapsed(new Set())
  }, [attachmentKey])

  const activePath = useMemo(() => activeOutlinePath(items, currentPage), [items, currentPage])

  const togglePath = (path: string) => {
    setCollapsed((previous) => {
      const next = new Set(previous)
      if (next.has(path)) next.delete(path)
      else next.add(path)
      return next
    })
  }

  const handleSelectPage = (page: number) => {
    onGoToPage(page)
    if (asDrawer) {
      onClose()
    }
  }

  return (
    <SlideOverDrawer
      open={open}
      asDrawer={asDrawer}
      onClose={onClose}
      backdropClassName="pdf-outline-drawer-backdrop"
      panelClassName="pdf-outline-sidebar is-drawer"
      inlinePanelClassName="pdf-outline-sidebar"
      ariaLabel={t("docOutlineAria")}
    >
      <div className="pdf-outline-head">
        <span className="pdf-outline-title">{t("outline")}</span>
        <AccessibleIconButton
          size="1"
          variant="ghost"
          color="gray"
          label={t("hideOutline")}
          onClick={onClose}
        >
          <CloseIcon size={12} />
        </AccessibleIconButton>
      </div>
      <div className="pdf-outline-scroll">
        {loading ? (
          <p className="pdf-outline-empty">{t("loadingOutline")}</p>
        ) : items.length === 0 ? (
          <p className="pdf-outline-empty">{t("noOutlineInPdf")}</p>
        ) : (
          <OutlineBranch
            nodes={items}
            depth={0}
            prefix=""
            activePath={activePath}
            collapsed={collapsed}
            onToggle={togglePath}
            onSelectPage={handleSelectPage}
          />
        )}
      </div>
    </SlideOverDrawer>
  )
}
