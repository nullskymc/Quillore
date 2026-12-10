import type { JSX } from "preact"

type IconProps = { size?: number; className?: string }

function Svg({ size = 16, className, children }: IconProps & { children: JSX.Element | JSX.Element[] }) {
  return (
    <svg
      className={className ? `icon ${className}` : "icon"}
      width={size}
      height={size}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.35"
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
      <rect x="2.5" y="2.5" width="3" height="11" rx="0.8" />
      <rect x="6.5" y="2.5" width="3" height="11" rx="0.8" />
      <path d="M10.6 3.4 L13.3 2.8 L15 12.9 L12.3 13.5 Z" transform="translate(-1.2 0)" />
    </Svg>
  )
}

export function ClockIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <circle cx="8" cy="8" r="5.75" />
      <path d="M8 4.9 V8 L10.1 9.4" />
    </Svg>
  )
}

export function TrayIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M2.5 9.2 L4.2 3.6 C4.35 3.1 4.8 2.75 5.3 2.75 H10.7 C11.2 2.75 11.65 3.1 11.8 3.6 L13.5 9.2" />
      <path d="M2.5 9.2 V12 C2.5 12.7 3.05 13.25 3.75 13.25 H12.25 C12.95 13.25 13.5 12.7 13.5 12 V9.2 H10.3 L9.4 10.6 H6.6 L5.7 9.2 Z" />
    </Svg>
  )
}

export function FolderIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M2.25 4.6 C2.25 3.9 2.8 3.35 3.5 3.35 H6.2 L7.6 4.85 H12.5 C13.2 4.85 13.75 5.4 13.75 6.1 V11.4 C13.75 12.1 13.2 12.65 12.5 12.65 H3.5 C2.8 12.65 2.25 12.1 2.25 11.4 Z" />
    </Svg>
  )
}

export function ChevronIcon({ open, ...props }: IconProps & { open: boolean }) {
  return (
    <Svg {...props} className={open ? "chev open" : "chev"}>
      <path d="M6.2 4 L10 8 L6.2 12" />
    </Svg>
  )
}

export function SearchIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <circle cx="7" cy="7" r="4.25" />
      <path d="M10.2 10.2 L13.4 13.4" />
    </Svg>
  )
}

export function SidebarIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <rect x="2" y="3" width="12" height="10" rx="2" />
      <path d="M6.2 3 V13" />
    </Svg>
  )
}

export function CloudIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M4.6 12 H11.4 C12.85 12 14 10.9 14 9.5 C14 8.15 12.95 7.05 11.6 7 C11.2 5.25 9.75 4 8 4 C6.1 4 4.55 5.45 4.4 7.3 C3.05 7.5 2 8.6 2 9.9 C2 11.05 3.15 12 4.6 12 Z" />
    </Svg>
  )
}

export function CheckCircleIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <circle cx="8" cy="8" r="5.75" />
      <path d="M5.6 8.2 L7.3 9.8 L10.4 6.4" />
    </Svg>
  )
}

export function CopyIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <rect x="5.25" y="5.25" width="8" height="8" rx="1.6" />
      <path d="M10.5 5.25 V4.1 C10.5 3.35 9.9 2.75 9.15 2.75 H4.1 C3.35 2.75 2.75 3.35 2.75 4.1 V9.15 C2.75 9.9 3.35 10.5 4.1 10.5 H5.25" />
    </Svg>
  )
}

export function ExternalIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M9.5 2.75 H13.25 V6.5" />
      <path d="M13.25 2.75 L7.5 8.5" />
      <path d="M11.75 9.5 V12 C11.75 12.7 11.2 13.25 10.5 13.25 H4 C3.3 13.25 2.75 12.7 2.75 12 V5.5 C2.75 4.8 3.3 4.25 4 4.25 H6.5" />
    </Svg>
  )
}

export function GearIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <circle cx="8" cy="8" r="2.15" />
      <path d="M8 1.85 V3.35 M8 12.65 V14.15 M1.85 8 H3.35 M12.65 8 H14.15 M3.65 3.65 L4.7 4.7 M11.3 11.3 L12.35 12.35 M12.35 3.65 L11.3 4.7 M4.7 11.3 L3.65 12.35" />
    </Svg>
  )
}

export function SyncIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M13.1 6.6 A5.25 5.25 0 0 0 3.3 5.2" />
      <path d="M2.9 9.4 A5.25 5.25 0 0 0 12.7 10.8" />
      <path d="M13.35 3.2 V6.75 H9.8" />
      <path d="M2.65 12.8 V9.25 H6.2" />
    </Svg>
  )
}

export function GlobeIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <circle cx="8" cy="8" r="5.75" />
      <path d="M2.25 8 H13.75" />
      <path d="M8 2.25 C9.6 3.9 10.4 5.85 10.4 8 C10.4 10.15 9.6 12.1 8 13.75 C6.4 12.1 5.6 10.15 5.6 8 C5.6 5.85 6.4 3.9 8 2.25 Z" />
    </Svg>
  )
}

export function LinkIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M6.9 9.1 L9.1 6.9" />
      <path d="M7.6 4.6 L8.6 3.6 C9.75 2.45 11.6 2.45 12.75 3.6 C13.9 4.75 13.9 6.6 12.75 7.75 L11.75 8.75" />
      <path d="M8.4 11.4 L7.4 12.4 C6.25 13.55 4.4 13.55 3.25 12.4 C2.1 11.25 2.1 9.4 3.25 8.25 L4.25 7.25" />
    </Svg>
  )
}

export function NoteIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M3.5 2.75 H12.5 C12.9 2.75 13.25 3.1 13.25 3.5 V9.6 L9.6 13.25 H3.5 C3.1 13.25 2.75 12.9 2.75 12.5 V3.5 C2.75 3.1 3.1 2.75 3.5 2.75 Z" />
      <path d="M9.5 13.1 V10.2 C9.5 9.8 9.8 9.5 10.2 9.5 H13.1" />
      <path d="M5.25 5.75 H10.75 M5.25 8 H8.5" />
    </Svg>
  )
}

export function AlertIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M8 2.6 L14 13 H2 Z" />
      <path d="M8 6.6 V9.2" />
      <path d="M8 11.1 V11.2" />
    </Svg>
  )
}

export function PenIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M10.6 2.9 L13.1 5.4 L6 12.5 L2.9 13.1 L3.5 10 Z" />
      <path d="M9.3 4.2 L11.8 6.7" />
    </Svg>
  )
}

export function DocIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M4 2.75 H9.2 L12 5.55 V12.6 C12 13 11.7 13.25 11.35 13.25 H4 C3.65 13.25 3.35 13 3.35 12.6 V3.4 C3.35 3 3.65 2.75 4 2.75 Z" />
      <path d="M9 2.9 V5.75 H11.85" />
    </Svg>
  )
}

export function PlusIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M8 3.25 V12.75" />
      <path d="M3.25 8 H12.75" />
    </Svg>
  )
}

export function CloseIcon(props: IconProps) {
  return (
    <Svg {...props}>
      <path d="M4.2 4.2 L11.8 11.8" />
      <path d="M11.8 4.2 L4.2 11.8" />
    </Svg>
  )
}
