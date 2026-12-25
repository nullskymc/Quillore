import type { JSX } from "preact"

type IconProps = { size?: number; className?: string }

const SVG_ATTRS = 'viewBox="0 0 18 18" fill="none" stroke="currentColor" stroke-width="1.45" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"'

export function svgIconHtml(body: string, size = 13, className = "icon"): string {
  return `<svg class="${className}" width="${size}" height="${size}" ${SVG_ATTRS}>${body}</svg>`
}

export const COPY_ICON_BODY =
  '<rect x="6" y="5.5" width="8.75" height="10" rx="1.6" />' +
  '<path d="M11.75 5.5 V4.1 C11.75 3.22 11.03 2.5 10.15 2.5 H4.85 C3.97 2.5 3.25 3.22 3.25 4.1 V11.4 C3.25 12.28 3.97 13 4.85 13 H6" />'

export const CHECK_ICON_BODY = '<path d="M3.75 9.5 L7.25 13 L14.25 5.25" />'

function Svg({ size = 16, className, children }: IconProps & { children: JSX.Element | JSX.Element[] }) {
  return (
    <svg
      className={className ? `icon ${className}` : "icon"}
      width={size}
      height={size}
      viewBox="0 0 18 18"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.45"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      {children}
    </svg>
  )
}

export function BooksIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <rect x="2.25" y="3.2" width="3.4" height="11.6" rx="0.8" />
      <path d="M2.25 5.5 H5.65" />
      <rect x="6.55" y="2.4" width="3.4" height="12.4" rx="0.8" />
      <path d="M6.55 4.8 H9.95" />
      <g transform="rotate(-11 13 14.5)">
        <rect x="11.15" y="3.1" width="3.3" height="11.7" rx="0.8" />
        <path d="M11.15 5.4 H14.45" />
      </g>
    </Svg>
  )
}

export function TrayIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M2.5 10.2 L4.3 4.1 C4.45 3.55 4.95 3.2 5.5 3.2 H12.5 C13.05 3.2 13.55 3.55 13.7 4.1 L15.5 10.2" />
      <path d="M2.5 10.2 V13.3 C2.5 14.13 3.17 14.8 4 14.8 H14 C14.83 14.8 15.5 14.13 15.5 13.3 V10.2 H11.6 C11.3 10.2 11.05 10.38 10.9 10.65 L10.55 11.35 C10.35 11.75 9.95 12 9.5 12 H8.5 C8.05 12 7.65 11.75 7.45 11.35 L7.1 10.65 C6.95 10.38 6.7 10.2 6.4 10.2 Z" />
    </Svg>
  )
}

export function FolderIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M2.25 5.1 C2.25 4.22 2.97 3.5 3.85 3.5 H6.85 C7.3 3.5 7.72 3.7 8 4.04 L8.85 5.1 H14.15 C15.03 5.1 15.75 5.82 15.75 6.7 V13.1 C15.75 13.98 15.03 14.7 14.15 14.7 H3.85 C2.97 14.7 2.25 13.98 2.25 13.1 Z" />
    </Svg>
  )
}

export function SubcollectionsIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M4.25 3.25 V11.75 C4.25 12.3 4.7 12.75 5.25 12.75 H8" />
      <path d="M4.25 7 H8" />
      <rect x="8.25" y="5" width="6.75" height="4" rx="1" />
      <rect x="8.25" y="10.75" width="6.75" height="4" rx="1" />
    </Svg>
  )
}

export function ChevronIcon({ open, ...props }: IconProps & { open: boolean }) {
  return (
    <Svg {...props} className={open ? "chev open" : "chev"}>
      <path d="M6.75 4.5 L11.25 9 L6.75 13.5" />
    </Svg>
  )
}

export function ChevronLeftIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M11 4.5 L6.5 9 L11 13.5" />
    </Svg>
  )
}

export function ChevronRightIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M7 4.5 L11.5 9 L7 13.5" />
    </Svg>
  )
}

export function SortArrowIcon({ dir, ...props }: IconProps & { dir: "asc" | "desc" }) {
  return (
    <Svg {...props}>
      {dir === "asc" ? (
        <>
          <path d="M9 14.25 V3.75" />
          <path d="M5 7.5 L9 3.5 L13 7.5" />
        </>
      ) : (
        <>
          <path d="M9 3.75 V14.25" />
          <path d="M5 10.5 L9 14.5 L13 10.5" />
        </>
      )}
    </Svg>
  )
}

export function SearchIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <circle cx="7.9" cy="7.9" r="4.9" />
      <path d="M11.5 11.5 L15.25 15.25" />
    </Svg>
  )
}

export function SidebarIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <rect x="2.25" y="3.25" width="13.5" height="11.5" rx="2.2" />
      <path d="M6.75 3.25 V14.75" />
      <path d="M4.1 6 H4.9 M4.1 8 H4.9 M4.1 10 H4.9" />
    </Svg>
  )
}

export function OutlineIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <circle cx="3.5" cy="4.75" r="0.7" fill="currentColor" stroke="none" />
      <path d="M6.25 4.75 H14.75" />
      <circle cx="5.5" cy="9" r="0.7" fill="currentColor" stroke="none" />
      <path d="M8.25 9 H14.75" />
      <circle cx="5.5" cy="13.25" r="0.7" fill="currentColor" stroke="none" />
      <path d="M8.25 13.25 H14.75" />
    </Svg>
  )
}

export function CloudIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M5.1 13.75 H13.1 C14.7 13.75 16 12.45 16 10.85 C16 9.35 14.85 8.1 13.38 7.98 C12.95 5.72 10.97 4 8.6 4 C6.1 4 4.05 5.88 3.78 8.32 C2.65 8.68 1.85 9.73 1.85 10.98 C1.85 12.51 3.09 13.75 5.1 13.75 Z" />
    </Svg>
  )
}

export function CheckIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M3.75 9.5 L7.25 13 L14.25 5.25" />
    </Svg>
  )
}

export function CopyIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <rect x="6" y="5.5" width="8.75" height="10" rx="1.6" />
      <path d="M11.75 5.5 V4.1 C11.75 3.22 11.03 2.5 10.15 2.5 H4.85 C3.97 2.5 3.25 3.22 3.25 4.1 V11.4 C3.25 12.28 3.97 13 4.85 13 H6" />
    </Svg>
  )
}

export function ExternalIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M10.5 3.25 H14.75 V7.5" />
      <path d="M14.75 3.25 L8.25 9.75" />
      <path d="M13.5 10.75 V13.25 C13.5 14.08 12.83 14.75 12 14.75 H4.75 C3.92 14.75 3.25 14.08 3.25 13.25 V6 C3.25 5.17 3.92 4.5 4.75 4.5 H7.25" />
    </Svg>
  )
}

export function GearIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <circle cx="9" cy="9" r="2.25" />
      <path d="M7.6 2.4 H10.4 L10.91 4.38 L12.68 3.34 L14.66 5.32 L13.62 7.09 L15.6 7.6 V10.4 L13.62 10.91 L14.66 12.68 L12.68 14.66 L10.91 13.62 L10.4 15.6 H7.6 L7.09 13.62 L5.32 14.66 L3.34 12.68 L4.38 10.91 L2.4 10.4 V7.6 L4.38 7.09 L3.34 5.32 L5.32 3.34 L7.09 4.38 Z" />
    </Svg>
  )
}

export function SyncIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M14.75 7.75 A6 6 0 0 0 4.35 5.25" />
      <path d="M3.25 10.25 A6 6 0 0 0 13.65 12.75" />
      <path d="M15.1 4.25 V7.9 H11.45" />
      <path d="M2.9 13.75 V10.1 H6.55" />
    </Svg>
  )
}

export function GlobeIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <circle cx="9" cy="9" r="6.5" />
      <path d="M2.5 9 H15.5" />
      <ellipse cx="9" cy="9" rx="2.9" ry="6.5" />
    </Svg>
  )
}

export function NoteIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M4 2.75 H14 C14.55 2.75 15 3.2 15 3.75 V11.2 L11.2 15 H4 C3.45 15 3 14.55 3 14 V3.75 C3 3.2 3.45 2.75 4 2.75 Z" />
      <path d="M11 14.9 V11.75 C11 11.34 11.34 11 11.75 11 H14.9" />
      <path d="M5.75 6.25 H12.25 M5.75 9 H10" />
    </Svg>
  )
}

export function AlertIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M8.15 3.35 L2.4 13.4 C2.02 14.07 2.5 14.9 3.27 14.9 H14.73 C15.5 14.9 15.98 14.07 15.6 13.4 L9.85 3.35 C9.47 2.68 8.53 2.68 8.15 3.35 Z" />
      <path d="M9 7 V10.25" />
      <circle cx="9" cy="12.5" r="0.65" fill="currentColor" stroke="none" />
    </Svg>
  )
}

export function InfoIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <circle cx="9" cy="9" r="6.5" />
      <path d="M9 8.25 V12.25" />
      <circle cx="9" cy="5.75" r="0.65" fill="currentColor" stroke="none" />
    </Svg>
  )
}

export function PenIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M10.5 3.25 H4.75 C3.65 3.25 2.75 4.15 2.75 5.25 V13.25 C2.75 14.35 3.65 15.25 4.75 15.25 H12.75 C13.85 15.25 14.75 14.35 14.75 13.25 V7.5" />
      <path d="M13.35 2.65 L15.35 4.65 L9.25 10.75 L6.75 11.25 L7.25 8.75 Z" />
    </Svg>
  )
}

export function DocIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M4.5 2.75 H10.5 L13.75 6 V14.25 C13.75 14.8 13.3 15.25 12.75 15.25 H4.5 C3.95 15.25 3.5 14.8 3.5 14.25 V3.75 C3.5 3.2 3.95 2.75 4.5 2.75 Z" />
      <path d="M10.25 2.85 V6.25 H13.65" />
      <path d="M6 9 H11.25 M6 11.75 H9.75" />
    </Svg>
  )
}

export function PlusIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M9 3.75 V14.25" />
      <path d="M3.75 9 H14.25" />
    </Svg>
  )
}

export function CloseIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M4.5 4.5 L13.5 13.5" />
      <path d="M13.5 4.5 L4.5 13.5" />
    </Svg>
  )
}

export function ListCompactIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <circle cx="3.75" cy="5" r="0.7" fill="currentColor" stroke="none" />
      <path d="M6.5 5 H14.75" />
      <circle cx="3.75" cy="9" r="0.7" fill="currentColor" stroke="none" />
      <path d="M6.5 9 H14.75" />
      <circle cx="3.75" cy="13" r="0.7" fill="currentColor" stroke="none" />
      <path d="M6.5 13 H14.75" />
    </Svg>
  )
}

export function HighlighterIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M11.75 2.75 L15.25 6.25 L8.25 13.25 L4.75 9.75 Z" />
      <path d="M4.75 9.75 L3.25 12.25 L5.75 14.75 L8.25 13.25" />
      <path d="M2.75 15.25 H7.25" />
    </Svg>
  )
}

export function AnnotationsIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M3.25 4.25 C3.25 3.42 3.92 2.75 4.75 2.75 H13.25 C14.08 2.75 14.75 3.42 14.75 4.25 V10.75 C14.75 11.58 14.08 12.25 13.25 12.25 H7.5 L4.5 14.75 V12.25 H4.75 C3.92 12.25 3.25 11.58 3.25 10.75 Z" />
      <path d="M6.25 6.5 H11.75 M6.25 9 H9.75" />
    </Svg>
  )
}

export function PaperclipIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M12.75 7.5 L7.5 12.75 C6.26 13.99 4.24 13.99 3 12.75 C1.76 11.51 1.76 9.49 3 8.25 L9.1 2.15 C9.93 1.32 11.27 1.32 12.1 2.15 C12.93 2.98 12.93 4.32 12.1 5.15 L6.35 10.9 C5.94 11.31 5.26 11.31 4.85 10.9 C4.44 10.49 4.44 9.81 4.85 9.4 L9.75 4.5" />
    </Svg>
  )
}

export function TrashIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M3.5 5 H14.5" />
      <path d="M6.75 5 V3.5 C6.75 2.95 7.2 2.5 7.75 2.5 H10.25 C10.8 2.5 11.25 2.95 11.25 3.5 V5" />
      <path d="M4.75 5 L5.5 14 C5.58 14.72 6.18 15.25 6.9 15.25 H11.1 C11.82 15.25 12.42 14.72 12.5 14 L13.25 5" />
      <path d="M7.5 8 V12.25 M10.5 8 V12.25" />
    </Svg>
  )
}

export function EyeIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M2.25 9 C3.85 5.8 6.2 4.25 9 4.25 C11.8 4.25 14.15 5.8 15.75 9 C14.15 12.2 11.8 13.75 9 13.75 C6.2 13.75 3.85 12.2 2.25 9 Z" />
      <circle cx="9" cy="9" r="2.25" />
    </Svg>
  )
}

export function EyeSlashIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M2.25 9 C3.85 5.8 6.2 4.25 9 4.25 C10.35 4.25 11.58 4.61 12.68 5.3" />
      <path d="M14.75 7.3 C15.13 7.82 15.46 8.39 15.75 9 C14.15 12.2 11.8 13.75 9 13.75 C7.58 13.75 6.28 13.35 5.12 12.58" />
      <path d="M7.41 10.59 A2.25 2.25 0 0 1 10.59 7.41" />
      <path d="M3 15 L15 3" />
    </Svg>
  )
}

export function UndoIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M4.5 6.5 H10.75 C12.96 6.5 14.75 8.29 14.75 10.5 C14.75 12.71 12.96 14.5 10.75 14.5 H7.25" />
      <path d="M7 3.75 L4.25 6.5 L7 9.25" />
    </Svg>
  )
}

export function SlidersIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M3 5 H4.7 M7.7 5 H15" />
      <circle cx="6.2" cy="5" r="1.5" />
      <path d="M3 9 H10.3 M13.3 9 H15" />
      <circle cx="11.8" cy="9" r="1.5" />
      <path d="M3 13 H5.7 M8.7 13 H15" />
      <circle cx="7.2" cy="13" r="1.5" />
    </Svg>
  )
}

export function StorageIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <rect x="2.75" y="3.5" width="12.5" height="3.5" rx="1" />
      <path d="M3.75 7 V13.25 C3.75 14.08 4.42 14.75 5.25 14.75 H12.75 C13.58 14.75 14.25 14.08 14.25 13.25 V7" />
      <path d="M7.25 10 H10.75" />
    </Svg>
  )
}

export function SparklesIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M8.75 2.5 L9.95 6.05 L13.5 7.25 L9.95 8.45 L8.75 12 L7.55 8.45 L4 7.25 L7.55 6.05 Z" />
      <path d="M13.5 11.25 L14.05 12.95 L15.75 13.5 L14.05 14.05 L13.5 15.75 L12.95 14.05 L11.25 13.5 L12.95 12.95 Z" />
    </Svg>
  )
}

export function TerminalIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <rect x="2.5" y="3.25" width="13" height="11.5" rx="2" />
      <path d="M5.5 7 L8 9.25 L5.5 11.5" />
      <path d="M9.5 11.5 H12.5" />
    </Svg>
  )
}

export function ServerIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <rect x="2.75" y="3" width="12.5" height="4.75" rx="1.3" />
      <rect x="2.75" y="10.25" width="12.5" height="4.75" rx="1.3" />
      <circle cx="5.25" cy="5.38" r="0.65" fill="currentColor" stroke="none" />
      <circle cx="5.25" cy="12.62" r="0.65" fill="currentColor" stroke="none" />
      <path d="M8.5 5.38 H12.75 M8.5 12.62 H12.75" />
    </Svg>
  )
}

export function CpuIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <rect x="4.75" y="4.75" width="8.5" height="8.5" rx="1.6" />
      <rect x="7" y="7" width="4" height="4" rx="0.6" />
      <path d="M7 2.5 V4.75 M11 2.5 V4.75 M7 13.25 V15.5 M11 13.25 V15.5" />
      <path d="M2.5 7 H4.75 M2.5 11 H4.75 M13.25 7 H15.5 M13.25 11 H15.5" />
    </Svg>
  )
}

export function StarIcon({ filled = false, ...props }: IconProps & { filled?: boolean }) {
  return (
    <Svg {...props}>
      <path
        d="M9 2.6 L10.95 6.55 L15.3 7.18 L12.15 10.25 L12.9 14.58 L9 12.52 L5.1 14.58 L5.85 10.25 L2.7 7.18 L7.05 6.55 Z"
        fill={filled ? "currentColor" : "none"}
      />
    </Svg>
  )
}

export function BookOpenIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M2.75 4.25 C2.75 3.7 3.2 3.25 3.75 3.25 H6.5 C7.88 3.25 9 4.37 9 5.75 V14.75 C9 13.9 8.15 13.25 7.1 13.25 H3.75 C3.2 13.25 2.75 12.8 2.75 12.25 Z" />
      <path d="M15.25 4.25 C15.25 3.7 14.8 3.25 14.25 3.25 H11.5 C10.12 3.25 9 4.37 9 5.75 V14.75 C9 13.9 9.85 13.25 10.9 13.25 H14.25 C14.8 13.25 15.25 12.8 15.25 12.25 Z" />
    </Svg>
  )
}

export function GridIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <rect x="2.75" y="2.75" width="5.25" height="5.25" rx="1.2" />
      <rect x="10" y="2.75" width="5.25" height="5.25" rx="1.2" />
      <rect x="2.75" y="10" width="5.25" height="5.25" rx="1.2" />
      <rect x="10" y="10" width="5.25" height="5.25" rx="1.2" />
    </Svg>
  )
}

export function CropIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M5.5 2.5 V12.5 H15.5" />
      <path d="M2.5 5.5 H12.5 V15.5" />
    </Svg>
  )
}

export function RefreshIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M14.5 8.5 A5.5 5.5 0 1 1 12.9 4.7" />
      <path d="M14.5 2.75 V5.75 H11.5" />
    </Svg>
  )
}

export function RestoreIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M3.5 9 A5.5 5.5 0 1 0 5.1 5.1" />
      <path d="M3.25 3.25 V6.25 H6.25" />
    </Svg>
  )
}

export function PanelRightIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <rect x="2.5" y="3.25" width="13" height="11.5" rx="2" />
      <path d="M11 3.25 V14.75" />
    </Svg>
  )
}

export function UserIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <circle cx="9" cy="6.25" r="2.9" />
      <path d="M3.75 14.75 C4.25 11.75 6.35 10.25 9 10.25 C11.65 10.25 13.75 11.75 14.25 14.75" />
    </Svg>
  )
}

export function MoreHorizontalIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <circle cx="4.25" cy="9" r="1.2" fill="currentColor" stroke="none" />
      <circle cx="9" cy="9" r="1.2" fill="currentColor" stroke="none" />
      <circle cx="13.75" cy="9" r="1.2" fill="currentColor" stroke="none" />
    </Svg>
  )
}
