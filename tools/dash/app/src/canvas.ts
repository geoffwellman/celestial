import { createRovingFocus, definePrimitive } from "@ui-sdk/core"

// The Canvas view's surface: its steps and end nodes, and each step's moves,
// as one tab stop. Up and Down go from step to step (the end nodes last);
// Right and Left go along the focused step's moves and back to the step;
// Enter or Space opens the focused item, Delete or Backspace removes it.

export interface CanvasItem {
  value: string
  label: string
}

type CanvasOptions = {
  items?: CanvasItem[]
  onOpen?: (key: string) => void
  // the key to focus once the item is gone
  onRemove?: (key: string) => string | undefined
}

type ItemProps = { value: string; owner: string; edge?: boolean; problem?: string }

const pipelineCanvas = definePrimitive({
  name: "pipeline-canvas",
  options: { items: "value", onOpen: "callback", onRemove: "action" },
  state: (_options: CanvasOptions) => ({ focused: null as string | null }),
  api: (context) => {
    const roving = createRovingFocus<{ focused: string | null }, ItemProps>(context, {
      slot: "item",
      key: "focused",
      move: (event, { from, items, rtl }) => {
        const nodes = items.filter((i) => !i.props.edge)
        const n = nodes.findIndex((i) => i.key === from.props.owner)
        const own = items.filter((i) => i.props.edge && i.props.owner === from.props.owner)
        const e = own.findIndex((i) => i.key === from.key)
        const ahead = rtl ? "ArrowLeft" : "ArrowRight"
        const behind = rtl ? "ArrowRight" : "ArrowLeft"
        if (event.key === "ArrowDown") return (nodes[n + 1] ?? from).key
        if (event.key === "ArrowUp") return (from.props.edge ? nodes[n] : (nodes[n - 1] ?? from)).key
        if (event.key === ahead) return (own[e + 1] ?? from).key
        if (event.key === behind) return (e > 0 ? own[e - 1] : e === 0 ? nodes[n] : from).key
        if (event.key === "Home") return nodes[0]?.key
        if (event.key === "End") return nodes[nodes.length - 1]?.key
        return undefined
      },
    })
    const known = (key: string) => {
      const items = context.options().items ?? []
      if (!items.some((i) => i.value === key)) throw new Error(`No "${key}" on the canvas. Its items: ${items.map((i) => i.value).join(", ")}.`)
    }
    return {
      roving,
      open(key: string) {
        known(key)
        context.options().onOpen?.(key)
      },
      remove(key: string) {
        known(key)
        const next = context.options().onRemove?.(key)
        if (next) roving.focus(next)
      },
      list: () => context.options().items ?? [],
    }
  },
  slots: (slot) => ({
    root: slot({ role: "group" }),
    item: slot<ItemProps>({
      role: "button",
      focus: "roving",
      props: { value: "string", owner: "string", edge: "boolean", problem: "string" },
      attrs: (state, part) => ({
        type: "button",
        tabindex: part.api.roving.tabIndex(state, part),
        "data-invalid": part.props.problem ? "" : undefined,
      }),
      press: ({ api, key }) => api.open(key),
      on: {
        keydown: (event, { el, key, api }) => {
          const k = event as KeyboardEvent
          if (k.key === "Delete" || k.key === "Backspace") {
            k.preventDefault()
            api.remove(key)
          } else if (el) api.roving.keydown(k, el)
        },
      },
      bind: (el, part) => part.api.roving.bind(el, part),
    }),
  }),
  agent: { actions: ["open", "remove"], items: (api) => api.list() },
})

export { pipelineCanvas }
