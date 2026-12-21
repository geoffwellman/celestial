import "./styles.css"
import "./agent"
import { StrictMode } from "react"
import { createRoot } from "react-dom/client"
import { App } from "./App"
import { applyScheme, readScheme } from "./scheme"

applyScheme(readScheme())

// The classic page's room links were /#room=<name>; they open there, whether
// the link is loaded fresh or typed over a page already open.
const toRoom = () => {
  if (location.pathname !== "/" || !location.hash.startsWith("#room=")) return false
  location.replace(`/classic${location.search}${location.hash}`)
  return true
}

if (!toRoom()) {
  window.addEventListener("hashchange", toRoom)
  createRoot(document.getElementById("root")!).render(
    <StrictMode>
      <App />
    </StrictMode>
  )
}
