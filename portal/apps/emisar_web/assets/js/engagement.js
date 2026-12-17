// A public page has a signed context. The console and credential pages do not.
// Only fixed event fields are sent. Never serialize DOM text, form or copy data.
export function initEngagement() {
  const meta = document.querySelector('meta[name="page-engagement"]')
  const csrf = document.querySelector('meta[name="csrf-token"]')?.content
  if (!meta || !csrf || !window.IntersectionObserver) return

  const queue = []
  let flushTimer
  function flush() {
    clearTimeout(flushTimer)
    flushTimer = null
    if (!queue.length) return
    const events = queue.splice(0)
    fetch(meta.dataset.endpoint, {
      method: "POST", mode: "same-origin", referrerPolicy: "no-referrer",
      headers: {"x-csrf-token": csrf, "content-type": "application/json"},
      body: JSON.stringify({page: meta.content, events}), keepalive: true,
    }).catch(() => {}) // No retry or persistent queue for analytics.
  }

  function record(event, fields = {}, immediate = false) {
    queue.push({event, ...fields})
    if (immediate || queue.length >= 16) flush()
    else if (!flushTimer) flushTimer = setTimeout(flush, 300)
  }

  function section(target) {
    const region = target.closest("[data-track-view], [data-track-region]")
    return region?.dataset.trackRegion || region?.dataset.trackView || region?.id || "page"
  }

  function describe(target) {
    const fields = {section: section(target)}
    if (target.matches("[data-track-view]")) return {...fields, element: "section"}
    const dest = target.matches("a[href]") ? destination(target) : null
    const label = target.dataset.track || target.closest("form")?.dataset.trackForm ||
      (dest === "/sign_up" ? "start_free" : dest === "/docs/quickstart" ? "quickstart" :
        target.hasAttribute("data-cta") ? "cta" : "link")
    return dest ? {...fields, element: label, destination: dest} : {...fields, element: label}
  }

  // Observe only marked elements. A section taller than the screen must fill
  // half the viewport. A small CTA must show at least half its own height.
  const drawer = document.getElementById("marketing-mobile-nav")
  const nearby = new Set()
  const states = new WeakMap()
  const observer = new IntersectionObserver(entries => {
    for (const {target, isIntersecting} of entries) {
      if (isIntersecting) nearby.add(target)
      else {
        nearby.delete(target)
        update(target, false)
      }
    }
    measure()
  })
  document.querySelectorAll("[data-track-view], [data-cta], [data-track]").forEach(target => {
    states.set(target, {since: null, total: 0, reported: 0, viewed: false, engaged: false})
    observer.observe(target)
  })

  function update(target, showing) {
    const state = states.get(target)
    const now = performance.now()
    if (!showing && state.since === null) return
    if (state.since === null) state.since = now
    const total = state.total + now - state.since
    const isSection = target.hasAttribute("data-track-view")
    if (!state.viewed && now - state.since >= 1000) {
      record("element_viewed", describe(target))
      state.viewed = true
    }
    if (isSection && !state.engaged && total >= 5000 && state.viewed) {
      record("element_engaged", describe(target))
      state.engaged = true
    }
    if (!showing) {
      state.since = null
      state.total = total
      const seconds = Math.min(3600, Math.floor(total / 1000))
      if (isSection && state.viewed && seconds > state.reported) {
        record("element_time", {section: section(target), seconds: seconds - state.reported})
        state.reported = seconds
      }
    }
  }

  let visibleSince = null
  let visibleMs = 0
  const thresholds = [10, 30, 60]
  function measure() {
    if (visibleSince === null) return
    const elapsed = visibleMs + performance.now() - visibleSince
    while (thresholds.length && elapsed >= thresholds[0] * 1000) {
      record("page_engaged", {seconds: thresholds.shift()})
    }
    const covered = drawer && !drawer.classList.contains("hidden")
    for (const target of nearby) {
      if (covered && !drawer.contains(target)) {
        update(target, false)
        continue
      }
      const rect = target.getBoundingClientRect()
      const height = Math.min(rect.bottom, innerHeight) - Math.max(rect.top, 0)
      const width = Math.min(rect.right, innerWidth) - Math.max(rect.left, 0)
      update(target, rect.height > 0 && rect.width > 0 &&
        height >= Math.min(rect.height, innerHeight) / 2 && width >= Math.min(rect.width, innerWidth) / 2)
    }
  }

  let interval
  let viewed = false
  function resume() {
    if (visibleSince !== null || document.visibilityState !== "visible") return
    visibleSince = performance.now()
    if (!viewed) record("page_visible")
    viewed = true
    measure()
    interval = setInterval(measure, 250)
  }
  function pause() {
    if (visibleSince !== null) {
      measure()
      for (const target of nearby) update(target, false)
      visibleMs += performance.now() - visibleSince
      visibleSince = null
      clearInterval(interval)
    }
    flush()
  }
  document.addEventListener("visibilitychange", () => document.visibilityState === "visible" ? resume() : pause())
  window.addEventListener("pagehide", pause)
  window.addEventListener("pageshow", resume)
  resume()

  function click(e) {
    if (visibleSince === null || e.button > 1) return
    const link = e.target.closest("a[href]")
    if (link) record("link_clicked", describe(link), true)
    const demo = e.target.closest("[data-demo-tab], [data-demo-replay]")
    if (demo && e.button === 0) record("demo_interacted", {control: demo.dataset.demoTab || "replay"})
  }
  document.addEventListener("click", click, true)
  document.addEventListener("auxclick", click, true)

  const started = new Set()
  const submitted = new Set()
  function formEvent(e) {
    const form = e.target.closest("form[data-track-form]")?.dataset.trackForm
    const submit = e.type === "submit"
    const seen = submit ? submitted : started
    if (!form || seen.has(form) || visibleSince === null) return
    seen.add(form)
    record(submit ? "form_submitted" : "form_started", {form, section: section(e.target)}, submit)
  }
  document.addEventListener("input", formEvent, true)
  document.addEventListener("submit", formEvent, true)

  function position(event, target, selector) {
    const index = [...document.querySelectorAll(selector)].indexOf(target)
    if (visibleSince !== null && index >= 0 && index < 500) {
      record(event, {section: section(target), position: index + 1})
    }
  }
  document.addEventListener("toggle", e => {
    if (e.target.open && e.target.closest("#faq")) position("faq_opened", e.target, "#faq details")
  }, true)
  document.addEventListener("emisar:copied", e => position("code_copied", e.target, "[data-copy],[data-copy-text]"))
}

// Only public route names reach the backend. Strip queries, fragments, private
// paths, checkout tokens, usernames, email addresses and external URLs here.
function destination(link) {
  if (link.getAttribute("href")?.startsWith("#")) return "anchor"
  if (link.protocol === "mailto:") return link.pathname === "sales@emisar.dev" ? "sales" : "email"
  if (link.origin !== location.origin) {
    if (link.hostname === "github.com") return "github"
    if (link.hostname === "cal.com") return "booking"
    return "external"
  }
  const path = link.pathname
  if (path.startsWith("/start/team/")) return "team"
  if (path === "/app" || path.startsWith("/app/")) return "console"
  if (/^\/(?:pricing|security|sign_up|how-it-works|about|support|changelog|trust|zero-trust|privacy|terms|dpa|refund-policy)?$/.test(path)) return path
  if (path.length <= 120 && /^\/(?:docs|packs|compare|use-cases|guides)(?:\/[a-z0-9_-]+)*$/.test(path)) return path
  return "internal"
}
