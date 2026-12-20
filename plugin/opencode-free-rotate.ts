import { execFile } from "node:child_process"
import { appendFileSync, mkdirSync } from "node:fs"
import { homedir } from "node:os"
import { join } from "node:path"

// OpenCode V2 retry hook:
// - free-limit error -> rotate WARP egress (new public IP) and retry
// - connection/tunnel error -> ensure local WARP proxy is up and retry
// Only active when launched via `opencode-free`.

const ROOT = process.env.OPENCODE_FREE_HOME || join(homedir(), ".local", "share", "opencode-free")
const ROTATOR = join(ROOT, "rotate.sh")
const LOG = join(ROOT, "logs", "plugin.log")
const LIMIT = /free usage limit|freeusagelimit|usage limit reached|go usage limit|budget limit/i
const TRANSPORT = /ECONNREFUSED|ECONNRESET|ECONNABORTED|ERR_PROXY_TUNNEL|proxy refused to open a tunnel|socket connection was closed|unable to connect/i

type Mode = "rotate" | "ensure"
type Job = { mode: Mode; promise: Promise<boolean> }

const recent = new Map<string, number[]>()
const globalRecent: number[] = []
const transportRecent = new Map<string, number[]>()
const jobs: Job[] = []
let tail: Promise<unknown> = Promise.resolve()

function log(line: string) {
  try {
    mkdirSync(join(ROOT, "logs"), { recursive: true })
    appendFileSync(LOG, `${new Date().toISOString()} ${line}\n`)
  } catch {
    // diagnostics must never break retries
  }
}

function within(map: Map<string, number[]>, sessionID: string, windowMs: number, max: number): boolean {
  const now = Date.now()
  const list = (map.get(sessionID) ?? []).filter((t) => t > now - windowMs)
  if (list.length) map.set(sessionID, list)
  else map.delete(sessionID)
  return list.length < max
}

function note(map: Map<string, number[]>, sessionID: string) {
  const list = map.get(sessionID) ?? []
  list.push(Date.now())
  map.set(sessionID, list)
}

function rotationAllowed(sessionID: string): boolean {
  const now = Date.now()
  while (globalRecent.length && globalRecent[0] < now - 3_600_000) globalRecent.shift()
  return within(recent, sessionID, 90_000, 2) && globalRecent.length < 20
}

function recoveryAllowed(sessionID: string): boolean {
  return within(transportRecent, sessionID, 60_000, 3)
}

function executeRotator(mode: Mode, sessionID: string): Promise<boolean> {
  return new Promise<boolean>((resolve) => {
    execFile(
      "/bin/bash",
      [ROTATOR, mode, "--quiet"],
      { timeout: 240_000, env: process.env },
      (err) => {
        if (err) log(`${mode} failed session=${sessionID}: ${err.killed ? "timeout" : err.message}`)
        else log(`${mode} ok session=${sessionID}`)
        resolve(!err)
      },
    )
  })
}

// Serialize rotator runs (rotate and ensure must never overlap) and share the
// in-flight promise when the same mode is already queued/running (two sessions
// hitting the limit at once should trigger a single rotation).
function runRotator(mode: Mode, sessionID: string): Promise<boolean> {
  const existing = jobs.find((j) => j.mode === mode)
  if (existing) {
    log(`${mode} already pending; joining session=${sessionID}`)
    return existing.promise
  }
  const job = { mode } as Job
  const run = () => executeRotator(mode, sessionID)
  const promise = tail.then(run, run)
  job.promise = promise
  jobs.push(job)
  const cleanup = () => {
    const index = jobs.indexOf(job)
    if (index >= 0) jobs.splice(index, 1)
  }
  tail = promise.then(cleanup, cleanup)
  return promise
}

export default {
  id: "opencode-free.rotate",
  async setup(ctx: any) {
    if (process.env.OPENCODE_FREE_ROTATE !== "1") return
    log("plugin loaded")

    await ctx.session.hook("retry", async (event: any) => {
      const model = event?.model
      if (typeof model?.providerID !== "string" || !model.providerID.startsWith("opencode")) return

      const err = event?.error
      const text = `${err?.message ?? ""} ${err?.type ?? ""} ${err?.code ?? ""} ${err?.response?.body ?? ""}`
      const sessionID = String(event.sessionID ?? "unknown")

      if (LIMIT.test(text)) {
        if (!rotationAllowed(sessionID)) {
          log(`limit hit but rotation capped session=${sessionID} model=${model.providerID}/${model.id}`)
          return
        }
        note(recent, sessionID)
        globalRecent.push(Date.now())
        log(`limit hit session=${sessionID} model=${model.providerID}/${model.id} attempt=${event.attempt} -> rotating`)
        const ok = await runRotator("rotate", sessionID)
        event.decision = ok ? { retry: true, delay: 300 } : { retry: false }
        return
      }

      if (TRANSPORT.test(text)) {
        if (!recoveryAllowed(sessionID)) {
          // the SDK retries network errors by default; stop that once our
          // recovery budget is spent instead of letting it loop for minutes
          log(`transport error but recovery capped session=${sessionID} -> giving up`)
          event.decision = { retry: false }
          return
        }
        note(transportRecent, sessionID)
        log(`transport error session=${sessionID} attempt=${event.attempt} -> ensuring proxy`)
        const ok = await runRotator("ensure", sessionID)
        event.decision = ok ? { retry: true, delay: 300 } : { retry: false }
      }
    })
  },
}
