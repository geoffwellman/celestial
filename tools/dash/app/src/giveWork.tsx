import { Button } from "@ui-sdk/react/button"
import { Input } from "@ui-sdk/react/input"
import { Select, SelectContent, SelectItem, SelectLabel, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { useState, type FormEvent, type ReactNode, type RefObject } from "react"
import { sendControl } from "./api"
import { productKey } from "./backlog"
import { runKey } from "./runs"
import { productsOf, startRun, usePipelines, type Started } from "./pipelines"
import { Link, hrefFor } from "./router"

// Give work: one box on every screen. Its destination is core, which routes an ask
// to the right place (the same `message` to root the Classic composer sent to its
// orchestrator), or a product's pipeline (the same run Pipelines' Start run made).
const CORE = "core"

export function GiveWork({ ws, input }: { ws: string; input: RefObject<HTMLInputElement | null> }) {
  const pipelines = usePipelines(ws)
  const products = productsOf(pipelines.data).filter((p) => p.pipeline === "valid")
  const destinations = [
    { value: CORE, label: "Core routes it" },
    ...products.map((p) => ({ value: productKey(p), label: `${p.name} pipeline${ws === "all" ? ` (${p.ws})` : ""}` })),
  ]
  const [picked, setPicked] = useState(CORE)
  const to = destinations.some((d) => d.value === picked) ? picked : CORE
  const [text, setText] = useState("")
  const [busy, setBusy] = useState(false)
  const [said, setSaid] = useState<ReactNode>(null)

  const send = async (event: FormEvent) => {
    event.preventDefault()
    const words = text.trim()
    if (!words || busy) return
    setBusy(true)
    if (to === CORE) {
      const sent = await sendControl("/api/v2/act", JSON.stringify({ action: "message", target: "root", args: { ...(ws === "all" ? {} : { ws }), text: words } }))
      setBusy(false)
      if (sent.ok) {
        setText("")
        setSaid("Sent to core, which routes it.")
      } else setSaid(`Not sent: ${sent.text}`)
      return
    }
    const product = products.find((p) => productKey(p) === to)
    if (!product) return
    const r = await startRun(product.ws, product.name, words)
    setBusy(false)
    if (r.ok) {
      setText("")
      setSaid(<RunSaid run={r.run} ws={ws} />)
    } else setSaid(`Not started: ${r.text}`)
  }

  return (
    <section className="give" aria-label="Give work">
      <form className="give-form" onSubmit={send}>
        <span className="give-title">Give work</span>
        <Select
          items={destinations}
          value={to}
          onValueChange={(value) => {
            if (value) setPicked(value)
          }}
        >
          <SelectLabel className="vh">Where it goes</SelectLabel>
          <SelectTrigger>
            <SelectValue />
          </SelectTrigger>
          <SelectContent>
            {destinations.map((d) => (
              <SelectItem key={d.value} value={d.value}>
                {d.label}
              </SelectItem>
            ))}
          </SelectContent>
        </Select>
        <Input
          ref={input}
          aria-label="What you want built or fixed"
          placeholder="Describe what you want built or fixed… (Enter to send)"
          value={text}
          onValueChange={setText}
        />
        <Button type="submit" className="primary" disabled={busy || !text.trim()}>
          Send
        </Button>
      </form>
      <p aria-live="polite" className="meta">
        {said}
      </p>
    </section>
  )
}

function RunSaid({ run, ws }: { run: Started; ws: string }) {
  return (
    <>
      Started run <Link href={hrefFor("/runs", ws, { run: runKey(run) })}>{run.id}</Link>
      {run.at ? ` at ${run.at}` : ""}: the steward's next pass starts it.
    </>
  )
}
