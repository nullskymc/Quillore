const UNICODE_MATH_MAP: Record<string, string> = {
  // Lowercase Greek
  α: "\\alpha ",
  β: "\\beta ",
  γ: "\\gamma ",
  δ: "\\delta ",
  ε: "\\varepsilon ",
  ϵ: "\\epsilon ",
  ζ: "\\zeta ",
  η: "\\eta ",
  θ: "\\theta ",
  ϑ: "\\vartheta ",
  ι: "\\iota ",
  κ: "\\kappa ",
  λ: "\\lambda ",
  μ: "\\mu ",
  ν: "\\nu ",
  ξ: "\\xi ",
  π: "\\pi ",
  ρ: "\\rho ",
  σ: "\\sigma ",
  ς: "\\varsigma ",
  τ: "\\tau ",
  υ: "\\upsilon ",
  φ: "\\varphi ",
  ϕ: "\\phi ",
  χ: "\\chi ",
  ψ: "\\psi ",
  ω: "\\omega ",
  // Uppercase Greek
  Γ: "\\Gamma ",
  Δ: "\\Delta ",
  Θ: "\\Theta ",
  Λ: "\\Lambda ",
  Ξ: "\\Xi ",
  Π: "\\Pi ",
  Σ: "\\Sigma ",
  Υ: "\\Upsilon ",
  Φ: "\\Phi ",
  Ψ: "\\Psi ",
  Ω: "\\Omega ",
  // Operators & symbols
  "∑": "\\sum ",
  "∏": "\\prod ",
  "∫": "\\int ",
  "∬": "\\iint ",
  "∮": "\\oint ",
  "√": "\\sqrt{}",
  "≤": "\\leq ",
  "≥": "\\geq ",
  "≠": "\\neq ",
  "≈": "\\approx ",
  "≡": "\\equiv ",
  "∼": "\\sim ",
  "∝": "\\propto ",
  "∈": "\\in ",
  "∉": "\\notin ",
  "⊂": "\\subset ",
  "⊆": "\\subseteq ",
  "⊃": "\\supset ",
  "⊇": "\\supseteq ",
  "∪": "\\cup ",
  "∩": "\\cap ",
  "∅": "\\emptyset ",
  "∀": "\\forall ",
  "∃": "\\exists ",
  "¬": "\\neg ",
  "∧": "\\land ",
  "∨": "\\lor ",
  "∞": "\\infty ",
  "×": "\\times ",
  "÷": "\\div ",
  "·": "\\cdot ",
  "⋅": "\\cdot ",
  "∘": "\\circ ",
  "⊗": "\\otimes ",
  "⊕": "\\oplus ",
  "±": "\\pm ",
  "∓": "\\mp ",
  "→": "\\to ",
  "←": "\\leftarrow ",
  "↔": "\\leftrightarrow ",
  "⇒": "\\Rightarrow ",
  "⇐": "\\Leftarrow ",
  "⇔": "\\Leftrightarrow ",
  "↦": "\\mapsto ",
  "∂": "\\partial ",
  "∇": "\\nabla ",
  "⊤": "^\\top ",
  "⊥": "\\perp ",
  "‖": "\\| ",
  "ℓ": "\\ell ",
  "−": "-",
  "–": "-",
  // Blackboard bold
  "ℝ": "\\mathbb{R}",
  "𝔼": "\\mathbb{E}",
  "ℕ": "\\mathbb{N}",
  "ℤ": "\\mathbb{Z}",
  "ℚ": "\\mathbb{Q}",
  "ℂ": "\\mathbb{C}",
  "ℙ": "\\mathbb{P}",
  // Ligatures
  "\uFB00": "ff",
  "\uFB01": "fi",
  "\uFB02": "fl",
  "\uFB03": "ffi",
  "\uFB04": "ffl",
}

const UNICODE_MATH_RE = new RegExp(
  Object.keys(UNICODE_MATH_MAP)
    .map((k) => k.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"))
    .join("|"),
  "gu",
)

/**
 * Best-effort conversion of PDF-selected Unicode math text into clean LaTeX.
 * Leaves existing LaTeX backslashes intact.
 */
export function unicodeMathToLatex(raw: string): string {
  let text = raw.replace(/\r\n?/g, "\n").trim()
  if (!text) return ""
  // Collapse PDF line breaks inside one equation
  text = text.replace(/\s*\n\s*/g, " ")
  // Replace common Unicode math symbols with LaTeX commands
  text = text.replace(UNICODE_MATH_RE, (ch) => UNICODE_MATH_MAP[ch] ?? ch)
  // Tidy whitespace around punctuation / operators while preserving command boundaries
  text = text
    .replace(/[ \t]{2,}/g, " ")
    .replace(/ ([.,;:)_^])/g, "$1")
    .replace(/([(\[]) /g, "$1")
    .trim()
  return text
}
