import { attachmentKind, availability, availabilityLabel } from "../library"
import type { Availability } from "../library"
import type { Attachment } from "../types"
import { AlertIcon, CheckCircleIcon, CloudIcon, DocIcon, GlobeIcon, LinkIcon } from "./Icons"

export function AttachmentIcon({ attachment, size = 16 }: { attachment: Attachment; size?: number }) {
  switch (attachmentKind(attachment)) {
    case "snapshot":
      return <GlobeIcon size={size} />
    case "link":
      return <LinkIcon size={size} />
    default:
      return <DocIcon size={size} />
  }
}

export function AvailabilityIcon({ state, size = 13 }: { state: Availability; size?: number }) {
  switch (state) {
    case "local":
      return <CheckCircleIcon size={size} />
    case "cloud":
    case "downloading":
      return <CloudIcon size={size} />
    case "missing":
      return <AlertIcon size={size} />
    case "link":
      return <LinkIcon size={size} />
  }
}

export function AvailabilityBadge({ attachment }: { attachment: Attachment }) {
  const state = availability(attachment)
  return (
    <span className={`avail avail-${state}`} title={availabilityLabel(state)}>
      <AvailabilityIcon state={state} size={12} />
      {availabilityLabel(state)}
    </span>
  )
}
