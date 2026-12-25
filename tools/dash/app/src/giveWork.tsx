import { Button } from "@ui-sdk/react/button"
import { Input } from "@ui-sdk/react/input"
import { Select, SelectContent, SelectItem, SelectLabel, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { useState, type FormEvent, type ReactNode, type RefObject } from "react"
import { sendControl } from "./api"
import { productKey } from "./backlog"
import { heldWhile } from "./copied"
import { runKey } from "./runs"
import { productsOf, usePipelines, type Started } from "./pipelines"
import { NOT_SURE_SENT, NOT_SURE_STARTED, failedWords, usePress } from "./press"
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
  // a run is not started from a copied list of pipelines; an ask to core needs no list
  const held = to === CORE ? null : heldWhile(pipelines.data)
  const [text, setText] = useState("")
  const { pressing, press } = usePress()
  const [said, setSaid] = useState<ReactNode>(null)

  // the words say at once what is on its way; cel's answer, or that it gave none, comes after
  const send = async (event: FormEvent) => {
    event.preventDefault()
    const words = text.trim()
    if (!words || held) return
    if (to === CORE) {
      const pressed = await press("Sending to core.", () => sendControl("/api/v2/act", JSON.stringify({ action: "message", target: "root", args: { ...(ws === "all" ? {} : { ws }), text: words } })))
      if (pressed.kind === "busy") return
      if (pressed.kind === "unknown") return setSaid(NOT_SURE_SENT)
      if (pressed.sent.ok) {
        setText("")
        setSaid("Sent to core, which routes it.")
      } else setSaid(pressed.sent.unknown ? NOT_SURE_SENT : `Not sent: ${failedWords(pressed.sent)}`)
      return
    }
    const product = products.find((p) => productKey(p) === to)
    if (!product) return
    const pressed = await press(`Starting ${product.name}'s run.`, () => sendControl("/api/v2/pipeline/start", JSON.stringify({ ws: product.ws, product: product.name, request: words })))
    if (pressed.kind === "busy") return
    if (pressed.kind === "unknown") return setSaid(NOT_SURE_STARTED)
    if (!pressed.sent.ok) return setSaid(pressed.sent.unknown ? NOT_SURE_STARTED : `Not started: ${failedWords(pressed.sent)}`)
    let run: Started | null = null
    try {
      const parsed = JSON.parse(pressed.sent.text) as Started
      if (typeof parsed?.id === "string") run = parsed
    } catch {
      // no run named below
    }
    if (!run) return setSaid(NOT_SURE_STARTED)
    setText("")
    setSaid(<RunSaid run={run} ws={ws} />)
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
        <Button type="submit" className="primary" disabled={!text.trim() || held !== null} aria-disabled={pressing !== null || undefined}>
          Send
        </Button>
      </form>
      <p aria-live="polite" className="meta">
        {pressing ?? held ?? said}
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
