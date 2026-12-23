export function deriveCheckboxAriaLabel(taskText: string): string {
  const cleaned = taskText
    .replace(/\[\[([^\]\n]+)\]\]/g, "$1")
    .replace(/\[([^\]]+)\]\([^)]+\)/g, "$1")
    .replace(/`([^`]+)`/g, "$1")
    .replace(/(\*\*|__|~~|\*|_)/g, "")
    .replace(/\s+/g, " ")
    .trim()
  return cleaned || "Task item"
}

export function shouldCheckboxIgnoreEvent(event: Pick<Event, "type"> & { key?: string }): boolean {
  if (event.type === "keydown") {
    const key = event.key
    return key === " " || key === "Spacebar" || key === "Enter" || key === "Tab"
  }
  return (
    event.type === "mousedown" ||
    event.type === "click" ||
    event.type === "change" ||
    event.type === "focus" ||
    event.type === "blur"
  )
}
