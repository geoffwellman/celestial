// The colour scheme: dark unless the owner picks light in the top bar. The choice is kept on this
// browser, and the browser's own light or dark preference does not change it.
export type Scheme = "dark" | "light"

export const SCHEME_KEY = "cel-dash-scheme"

export function readScheme(): Scheme {
  return localStorage.getItem(SCHEME_KEY) === "light" ? "light" : "dark"
}

export function applyScheme(scheme: Scheme): void {
  document.documentElement.dataset.scheme = scheme
}

export function chooseScheme(scheme: Scheme): void {
  localStorage.setItem(SCHEME_KEY, scheme)
  applyScheme(scheme)
}
