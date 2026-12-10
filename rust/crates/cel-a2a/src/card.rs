//! Core's Agent Card (A2A v1.0, /.well-known/agent-card.json). Public: it
//! says who core is and how to authenticate, never a token.

use serde_json::{json, Value};

/// The card served on `url` (the address the request came in on).
pub fn card(url: &str) -> Value {
    json!({
        "name": "Celestial core",
        "description": "The coordinator of this Celestial box: the one agent the owner talks to about every \
            product on it. It takes a chat message, or a task handed off with a brief, works it through the box's \
            product agents and answers - or asks for input. It answers on its own turn, minutes or hours later: \
            follow a task by streaming it, or with GetTask. A message from a peer is the owner speaking through it, \
            with no more authority than his own ask.",
        "supportedInterfaces": [{"url": url, "protocolBinding": "JSONRPC", "protocolVersion": "1.0"}],
        "version": format!("1.0.0+{}", &cel_format::build::COMMIT[..cel_format::build::COMMIT.len().min(12)]),
        "capabilities": {"streaming": true, "pushNotifications": false, "extendedAgentCard": false},
        "securitySchemes": {"bearer": {"httpAuthSecurityScheme": {
            "scheme": "Bearer",
            "description": "One token per peer, minted by the owner with cel a2a peer add <name>.",
        }}},
        "securityRequirements": [{"schemes": {"bearer": {"list": []}}}],
        "defaultInputModes": ["text/plain"],
        "defaultOutputModes": ["text/plain"],
        "skills": [
            {
                "id": "chat",
                "name": "Chat",
                "description": "Talk to core about the box: what each product is doing, what is stuck, what waits on \
                    the owner. A message in a contextId is one turn of one conversation; core answers in the same \
                    context.",
                "tags": ["chat", "coordination", "status"],
                "examples": ["What is stuck across the products right now?"],
                "inputModes": ["text/plain"],
                "outputModes": ["text/plain"],
            },
            {
                "id": "handoff",
                "name": "Hand-off with a brief",
                "description": "Hand core a task with a brief: what to do and how far to take it. Core moves it \
                    forward through the product agents and hands back what was done, what is left and what it \
                    needs. It returns INPUT_REQUIRED with its question when it needs the owner; answer in the same \
                    task to resume it. Name a product of the box in metadata.product and the task is a run of that \
                    product's pipeline instead, the brief its ask: its state is the run's, INPUT_REQUIRED while the \
                    run waits on the owner's decision card (only his answer moves it on, in the same task), and once \
                    it is done its artifacts are the run's output and verdicts.",
                "tags": ["handoff", "task", "brief"],
                "examples": ["Get the release notes for the next version started; hand back what you need from me."],
                "inputModes": ["text/plain"],
                "outputModes": ["text/plain"],
            },
        ],
    })
}
