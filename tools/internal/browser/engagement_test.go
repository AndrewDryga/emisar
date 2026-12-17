//go:build !windows

package browser

import (
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"testing"
	"time"

	"github.com/chromedp/cdproto/runtime"
	"github.com/chromedp/chromedp"
)

// Exercise the real observer, DOM, clipboard adapter and browser events. Advance
// visible time deterministically, and intercept requests before they leave Chrome.
func TestPublicEngagement(t *testing.T) {
	if _, err := ResolveChrome(); err != nil {
		if os.Getenv("CI") != "" {
			t.Fatal(err)
		}
		t.Skip(err)
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/engagement.js", "/copy.js":
			http.ServeFile(w, r, "../../../portal/apps/emisar_web/assets/js"+r.URL.Path)
		case "/":
			w.Header().Set("Content-Type", "text/html")
			_, _ = w.Write([]byte(engagementFixture))
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	session, err := New(Config{InBox: testInBox()}).isolatedSessionWithOptions(ctx, server.URL)
	if err != nil {
		t.Fatal(err)
	}
	defer session.Close()
	if err := session.Navigate("/"); err != nil {
		t.Fatal(err)
	}
	if err := chromedp.Do(session.Context,
		chromedp.Poll[chromedp.Void]("window.measured === true"),
		chromedp.Evaluate[chromedp.Void](engagementChecks, func(p *runtime.EvaluateParams) { p.AwaitPromise = new(true) }),
	); err != nil {
		t.Fatal(err)
	}
}

const engagementFixture = `<!doctype html>
<meta name="csrf-token" content="csrf">
<meta name="page-engagement" content="signed" data-endpoint="/engagement">
<div id="marketing-mobile-nav" class="hidden"></div>
<section id="hero" data-track-view style="height:200vh">
<a data-cta id="start" href="/sign_up?email=PRIVATE#PRIVATE"><span>PRIVATE</span></a>
<div data-track-region="final-cta"><form data-track-form="signup_email"><input value="PRIVATE"><button>Go</button></form></div>
<button data-copy-text="PRIVATE">Copy</button><button data-demo-replay>Replay</button>
</section>
<section id="faq" data-track-view><details><summary>PRIVATE</summary></details></section>
<script type="module">
import {initEngagement} from '/engagement.js';
import {setupCopyToClipboardDelegation} from '/copy.js';
let now = 0, visible = true;
performance.now = () => now;
Object.defineProperty(document, 'visibilityState', {get: () => visible ? 'visible' : 'hidden'});
window.show = value => {visible = value; document.dispatchEvent(new Event('visibilitychange'))};
window.setInterval = fn => {window.tick = fn; return 1};
window.clearInterval = () => {window.tick = null};
window.advance = ms => { now += ms; window.tick?.() };
window.posts = [];
window.fetch = async (url, options) => { posts.push({url, ...options, body:JSON.parse(options.body)}) };
const a = document.querySelector('#start'), rect = a.getBoundingClientRect.bind(a);
a.getBoundingClientRect = () => { window.measured = true; return rect() };
a.onclick = e => e.preventDefault();
document.querySelector('form').onsubmit = e => e.preventDefault();
Object.defineProperty(navigator, 'clipboard', {value:{writeText: async () => {}}});
setupCopyToClipboardDelegation();
initEngagement();
</script>`

const engagementChecks = `(async () => {
const assert = (ok, msg) => { if (!ok) throw Error(msg + JSON.stringify(posts)) };
const events = name => posts.flatMap(p => p.body.events).filter(e => e.event === name);
const el = s => document.querySelector(s);
advance(500); show(false); advance(30000); show(true); advance(750);
window.dispatchEvent(new Event('pagehide'));
assert(!events('element_viewed').length && !events('page_engaged').length, 'hidden or interrupted exposure');
window.dispatchEvent(new Event('pageshow'));
advance(1000); advance(2750); show(false); show(false);
const views = events('element_viewed');
assert(views.length === 2 && views.every(v => v.section === 'hero') && views.some(v => v.element === 'start_free'), 'section and CTA');
assert(events('element_engaged').length === 1 && events('element_time')[0]?.seconds === 5, 'cumulative dwell');
show(true); advance(5000);
el('#start span').click();
assert(events('link_clicked')[0]?.destination === '/sign_up', 'nested click');
for (let i=0;i<2;i++) { el('input').dispatchEvent(new Event('input',{bubbles:true})); el('form').requestSubmit() }
assert(events('form_started').length === 1 && events('form_submitted').length === 1, 'form dedup');
assert(events('form_started')[0].section === 'final-cta', 'form placement');
el('[data-copy-text]').click();
for(let i = 0; i < 18; i++) el('[data-demo-replay]').click();
await new Promise(resolve => { el('details').addEventListener('toggle', resolve, {once:true}); el('summary').click() });
show(false);
for (const name of ['page_visible','code_copied','faq_opened']) assert(events(name).length === 1,name);
assert(events('demo_interacted').length === 18 && posts.some(p=>p.body.events.length===16), 'batch cap');
assert(events('page_engaged').map(e=>e.seconds).join() === '10' && events('element_viewed').length === 2,'milestones');
el('#marketing-mobile-nav').classList.remove('hidden');
show(true); advance(50000); show(false);
assert(events('page_engaged').map(e=>e.seconds).join() === '10,30,60', 'page visible thresholds');
assert(events('element_time').reduce((s,e)=>s+e.seconds,0) === 10, 'covered sections');
assert(!JSON.stringify(posts).includes('PRIVATE'),'sensitive data');
assert(posts.every(p => p.url === '/engagement' && p.keepalive && p.referrerPolicy === 'no-referrer' && p.headers['x-csrf-token'] === 'csrf' && p.body.page === 'signed' && p.body.events.length <= 16),'transport');
})()`
