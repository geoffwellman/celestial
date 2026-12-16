// The colour scheme: dark unless the owner picks light in the top bar. The choice is kept on this
// browser, and the browser's own light or dark preference does not change it.
export type Scheme = "dark" | "light"

export const SCHEME_KEY = "cel-dash-scheme"

// A browser that blocks storage throws on any localStorage access; the page then stays dark and a
// choice lasts until the page is reloaded.
export function readScheme(): Scheme {
  try {
    return localStorage.getItem(SCHEME_KEY) === "light" ? "light" : "dark"
  } catch {
    return "dark"
  }
}

export function applyScheme(scheme: Scheme): void {
  document.documentElement.dataset.scheme = scheme
}

export function chooseScheme(scheme: Scheme): void {
  try {
    localStorage.setItem(SCHEME_KEY, scheme)
  } catch {
    // kept for this page only
  }
  applyScheme(scheme)
}
