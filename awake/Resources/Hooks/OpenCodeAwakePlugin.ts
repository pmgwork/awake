// Awake session-lifecycle reporter (pmgwork.awake).
//
// Dependency-free because this plugin is installed outside the config directory.
// V1 (1.18.29+) calls server(); V2 calls setup(). Both loaders accept this object.

const bridge = "__AWAKE_BRIDGE_PATH__"

function createReporter() {
  // Track parallel calls separately. The 15-minute fallback only starts
  // after the last outstanding tool returns.
  const active = new Map()

  const send = async (sessionID, state, reason, created) => {
    if (!sessionID) return
    if (state === "active") {
      if (!active.has(sessionID)) active.set(sessionID, new Set())
    } else active.delete(sessionID)
    const timestamp = Number.isSafeInteger(created) && created >= 1e12 && created < 1e13
      ? created : Date.now()
    try {
      const child = Bun.spawn(
        [bridge, "--provider", "opencode", "--session-id", sessionID, "--state", state,
          "--reason", reason, "--occurred-at", new Date(timestamp).toISOString()],
        { stdin: "ignore", stdout: "ignore", stderr: "ignore" },
      )
      await child.exited
    } catch (_) {
      // Awake integration must never affect an OpenCode session.
    }
  }

  const handle = async (event) => {
    // V2 uses data; V1 uses properties.
    const properties = event.data ?? event.properties ?? {}
    const part = properties.part
    const sessionID = properties.sessionID ?? properties.session_id
      ?? properties.session?.id ?? properties.info?.sessionID ?? properties.info?.id ?? part?.sessionID ?? ""
    if (!sessionID) return
    const report = (state, reason = event.type) => send(sessionID, state, reason, event.created)
    // Current V2 publishes execution lifecycle events instead of session.status.
    // A step ending only ends one model call, not the whole execution.
    if (event.type === "session.execution.started") {
      active.delete(sessionID)
      await report("active")
      return
    }
    if (event.type === "session.execution.succeeded"
      || event.type === "session.execution.failed"
      || event.type === "session.execution.interrupted") {
      await report("idle")
      return
    }
    if (event.type === "session.error" || event.type === "session.idle" || event.type === "session.deleted") {
      await report("idle")
      return
    }
    const pending = active.get(sessionID)
    const legacyTool = event.type === "message.part.updated" && part?.type === "tool"
    const toolID = legacyTool ? part.callID ?? part.id : properties.id
    if (pending && toolID) {
      if (event.type === "session.tool.called" || (legacyTool && part.state?.status === "running")) {
        if (pending.has(toolID)) return
        pending.add(toolID)
        if (pending.size === 1) await report("active", "PreToolUse")
        return
      }
      if (event.type === "session.tool.success" || event.type === "session.tool.failed"
        || (legacyTool && ["completed", "error"].includes(part.state?.status))) {
        if (pending.delete(toolID) && pending.size === 0) await report("active", "PostToolUse")
        return
      }
    }
    if (event.type !== "session.status") return
    const statusValue = properties.status
    const status = typeof statusValue === "string"
      ? statusValue
      : statusValue?.type ?? statusValue?.status ?? ""
    if (status === "busy" || status === "retry") await report("active", `session.status:${status}`)
    if (status === "idle") await report("idle", "session.status:idle")
  }
  return {
    handle,
    cleanup: (reason = "plugin.unload") => Promise.all([...active.keys()].map(sessionID => send(sessionID, "idle", reason))),
  }
}

const AwakePlugin = {
  id: "pmgwork.awake",
  async server() {
    const reporter = createReporter()
    return { event: ({ event }) => reporter.handle(event) }
  },
  setup(ctx) {
    const controller = new AbortController()
    const reporter = createReporter()
    void (async () => {
      let retryDelay = 1000
      while (!controller.signal.aborted) {
        try {
          for await (const event of ctx.event.subscribe({ signal: controller.signal })) {
            if (controller.signal.aborted) break
            await reporter.handle(event)
            retryDelay = 1000
          }
        } catch (_) {
          // A failed stream must release its sessions and retry independently
          // of plugin teardown. Normal stream EOF uses the same recovery path.
        }
        if (controller.signal.aborted) break
        await reporter.cleanup("subscription.disconnected")
        await new Promise(resolve => {
          const finish = () => {
            clearTimeout(timer)
            controller.signal.removeEventListener("abort", finish)
            resolve()
          }
          const timer = setTimeout(finish, retryDelay)
          controller.signal.addEventListener("abort", finish, { once: true })
          if (controller.signal.aborted) finish()
        })
        retryDelay = Math.min(retryDelay * 2, 30000)
      }
    })()

    return () => {
      controller.abort()
      return reporter.cleanup()
    }
  },
}

export default AwakePlugin
