import { Button } from "@ui-sdk/react/button"
import { useState } from "react"
import { sendControl, type Sent } from "../api"
import { age, dayTime } from "../format"
import { NO_ANSWER, usePress, type Pressed } from "../press"
import { usePoll } from "../runs"

type Service = {
  name: string
  ws: string
  state: string
  memory_mb?: number | null
  age_seconds?: number | null
  kind?: "preview" | "unledgered"
  owner?: string
  product?: string
  ref?: string
  url?: string
  port?: number
  last_request_at?: number
  started_at?: number
  permanent?: boolean
}

type Press = (words: string, send: () => Promise<Sent>) => Promise<Pressed>

function Stop({ server, press, working, reread }: { server: Service; press: Press; working: boolean; reread: () => void }) {
  const [state, setState] = useState<"ready" | "stopping" | "stopped">("ready")
  const [error, setError] = useState("")
  async function stop() {
    if (state !== "ready" || working) return
    if (server.permanent && !window.confirm(`Stop permanent server ${server.name}? It will no longer be available.`)) return
    setState("stopping")
    setError("")
    const pressed = await press(`Stopping ${server.name}.`, () =>
      sendControl("/api/v2/act", JSON.stringify({ action: "serve.stop", target: server.name, args: { started_at: server.started_at, permanent: server.permanent } })),
    )
    if (pressed.kind === "busy") return setState("ready")
    if (pressed.kind === "unknown" || pressed.sent.status >= 500) {
      setError(NO_ANSWER)
      setState("ready")
      reread()
      return
    }
    if (pressed.sent.ok) return setState("stopped")
    setError(pressed.sent.text || "Could not stop this server.")
    setState("ready")
  }
  return <>
    <Button data-agent-confirm={`Stops ${server.permanent ? "permanent server" : "server"} ${server.name}`} disabled={state === "stopped"} aria-disabled={state === "stopping" || working || undefined} onClick={() => void stop()} aria-label={`Stop ${server.name}`}>
      {state === "ready" ? "Stop" : state === "stopping" ? "Stopping…" : "Stopped"}
    </Button>
    {error && <p role="alert">{error}</p>}
  </>
}

function Address({ server }: { server: Service }) {
  const url = server.url || (server.port ? `http://${location.hostname}:${server.port}` : "")
  return /^https?:\/\//i.test(url) ? <a href={url} target="_blank" rel="noreferrer">{url}</a> : <>Unknown</>
}

export function Services() {
  const { data, error, refresh } = usePoll<{ items: Service[]; incomplete: boolean }>("/api/v2/services?ws=all", 15000)
  const { pressing, press } = usePress()
  const services = data?.items?.filter((s) => !s.kind) ?? []
  const servers = data?.items?.filter((s) => s.kind) ?? []
  return <section aria-labelledby="services-heading">
    <h2 id="services-heading">Services</h2>
    {pressing && <p role="status">{pressing}</p>}
    {error && <p role="alert">Could not refresh the services.</p>}
    {!data && !error && <p>Reading the services.</p>}
    {data && <>
      <div style={{ overflowX: "auto" }}>
        <table aria-label="Services">
          <thead><tr><th>Name</th><th>State</th><th>Running for</th><th>Memory</th></tr></thead>
          <tbody>{services.map((s) => <tr key={`${s.ws}/${s.name}`}>
            <th scope="row">{s.name}{s.ws !== "box" && ` · ${s.ws}`}</th><td>{s.state}</td>
            <td>{s.age_seconds == null ? <span title="Service did not report uptime">—</span> : age(s.age_seconds)}</td>
            <td>{s.memory_mb == null ? <span title="Service did not report memory usage">—</span> : `${s.memory_mb} MB`}</td>
          </tr>)}</tbody>
        </table>
      </div>
      <h2>Previews and dev servers</h2>
      {data.incomplete && <p>Some servers could not be read.</p>}
      {!servers.length && !data.incomplete && <p>None running.</p>}
      {!!servers.length && <div style={{ overflowX: "auto" }}>
        <table aria-label="Previews and dev servers">
          <thead><tr><th>Server</th><th>Product</th><th>PR or branch</th><th>Address</th><th>Last request</th><th>Owner</th><th>Action</th></tr></thead>
          <tbody>{servers.map((s) => <tr key={`${s.kind}/${s.name}/${s.started_at}`}>
            <th scope="row">{s.name}{s.permanent && " · permanent"}</th>
            <td>{s.product || "Unknown"}</td><td>{s.ref || "Unknown"}</td><td><Address server={s} /></td>
            <td>{s.last_request_at ? dayTime(s.last_request_at * 1000) : "Unknown"}</td>
            <td>{s.owner || "Unknown"}</td><td>{s.kind === "preview" ? <Stop server={s} press={press} working={pressing !== null} reread={refresh} /> : "Not registered"}</td>
          </tr>)}</tbody>
        </table>
      </div>}
    </>}
  </section>
}
