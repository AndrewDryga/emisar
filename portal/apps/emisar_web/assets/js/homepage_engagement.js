// The server opts in only paid homepage sessions. Send one fixed label per
// milestone per document. Never read form values or send a URL or click ID.
export function initHomepageEngagement() {
  const endpoint = document.querySelector('meta[name="homepage-engagement"]')?.content
  const csrf = document.querySelector('meta[name="csrf-token"]')?.content
  if (!endpoint || !csrf) return

  const sent = new Set()
  function record(milestone) {
    if (sent.has(milestone)) return
    sent.add(milestone)
    fetch(endpoint, {
      method: "POST",
      mode: "same-origin",
      referrerPolicy: "no-referrer",
      headers: {"x-csrf-token": csrf},
      body: new URLSearchParams({milestone}),
      keepalive: true,
    }).catch(() => {}) // Analytics must never interrupt navigation.
  }

  let remaining = 10000
  let started = null
  let timer
  function visibilityChanged() {
    if (document.visibilityState === "visible") {
      record("visible")
      if (started !== null || sent.has("visible_10s")) return
      started = performance.now()
      timer = setTimeout(() => {
        if (document.visibilityState === "visible") record("visible_10s")
      }, remaining)
    } else if (started !== null) {
      clearTimeout(timer)
      remaining -= performance.now() - started
      started = null
      if (remaining <= 0) record("visible_10s")
    }
  }
  document.addEventListener("visibilitychange", visibilityChanged)
  visibilityChanged()

  window.addEventListener("scroll", () => {
    if (document.visibilityState !== "visible" || window.scrollY <= 0) return
    const distance = document.documentElement.scrollHeight - window.innerHeight
    if (distance <= 0) return
    for (const depth of [25, 50, 75, 100]) {
      if (window.scrollY + 1 >= distance * depth / 100) record(`scroll_${depth}`)
    }
  }, {passive: true})

  function linkClicked(event) {
    if (document.visibilityState !== "visible" || event.button > 1) return
    const link = event.target.closest("a[href]")
    if (!link) return
    if (link.matches('a[href="/sign_up"]')) record("cta_signup")
    if (link.matches('a[href="/docs/quickstart"]')) record("cta_quickstart")
    if (link.matches('a[href="https://cal.com/andrew-dryga/emisar"]')) record("cta_demo")
    if (link.matches('a[href^="mailto:sales@emisar.dev?"]')) record("cta_sales")
  }
  document.addEventListener("click", linkClicked)
  document.addEventListener("auxclick", linkClicked)
  document.addEventListener("submit", event => {
    if (document.visibilityState === "visible" && event.target.matches('form[action="/sign_up"]')) {
      record("cta_signup_form")
    }
  })
}
