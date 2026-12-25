import { Button } from "@ui-sdk/react/button"
import { Popover, PopoverContent, PopoverDescription, PopoverTitle, PopoverTrigger } from "@ui-sdk/react/popover"
import { useState, type ReactNode } from "react"

// How the owner opens an agent's terminal himself: the command, the app whose client runs it, and the terminal it names.
export interface Open {
  app: string
  command: string
  target?: string
}

// The command as it stands, on the clipboard in one click: never retyped.
export function CopyCommand({ command, label = "Copy command" }: { command: string; label?: string }) {
  const [said, setSaid] = useState("")
  return (
    <p>
      <Button
        onClick={async () => {
          try {
            await navigator.clipboard.writeText(command)
            setSaid("Copied.")
          } catch {
            setSaid("Could not copy here: select the command and copy it.")
          }
        }}
      >
        {label}
      </Button>{" "}
      <span role="status" className="meta">
        {said}
      </span>
    </p>
  )
}

// ATTACH: the command that opens an agent's terminal, where to run it, and where the agent is. The dashboard never
// opens or types into a terminal; the owner runs the command in his own client. `where` names the agent's place.
export function Attach({ agent, open, where }: { agent: string | null; open: Open; where: ReactNode }) {
  return (
    <Popover>
      <PopoverTrigger>Attach</PopoverTrigger>
      <PopoverContent className="run-open" keepMounted>
        <PopoverTitle>Attach to {agent}</PopoverTitle>
        <PopoverDescription>
          Run this where your {open.app} client is attached: on your Mac, or over ssh to the box. The dashboard never opens or types into a
          terminal.
        </PopoverDescription>
        <p className="meta">{where}</p>
        <code>{open.command}</code>
        <CopyCommand command={open.command} />
      </PopoverContent>
    </Popover>
  )
}
