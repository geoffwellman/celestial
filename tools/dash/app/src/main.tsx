import "./styles.css"
import "./agent"
import { StrictMode } from "react"
import { createRoot } from "react-dom/client"
import { App } from "./App"

// The classic page's room links were #room=<name> on /; they still open there.
if (location.pathname === "/" && location.hash.startsWith("#room=")) {
  location.replace(`/classic${location.search}${location.hash}`)
} else {
  createRoot(document.getElementById("root")!).render(
    <StrictMode>
      <App />
    </StrictMode>
  )
}
