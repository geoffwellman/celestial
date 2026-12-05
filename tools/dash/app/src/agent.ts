import { createAgent, registerTools } from "@ui-sdk/react/agent"

// Nothing on these screens asks a person to confirm yet, so a step marked
// data-agent-confirm is refused until one does.
const agent = createAgent({ allow: (step) => !step.confirm })

registerTools(agent, { allow: () => true })

export { agent }
