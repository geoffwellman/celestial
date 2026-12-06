import { createAgent, registerTools } from "@ui-sdk/react/agent"

// Answering or withdrawing a decision is marked data-agent-confirm, and no
// screen asks a person to confirm an agent's step yet, so those are refused.
const agent = createAgent({ allow: (step) => !step.confirm })

registerTools(agent, { allow: () => true })

export { agent }
