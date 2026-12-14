// js_dom_unlisten — Js.Dom.unlisten must detach what Js.Dom.listen attached.
// The runtime wraps the March closure in a JS function; removeEventListener only
// removes the exact function that was added, so the wrapper has to be remembered.
// EventTarget stands in for a DOM element: the listener calls are the same.
import { march_dom_add_event_listener, march_dom_remove_event_listener } from "../march_dom.mjs";

const el = new EventTarget();
const other = new EventTarget();
let calls = 0;
const handler = { _0: (_self, _ev) => { calls += 1; } };   // a March closure
const fire = (t, name) => { t.dispatchEvent(new Event(name)); return calls; };

march_dom_add_event_listener(el, "click", handler);
march_dom_add_event_listener(el, "keydown", handler);
march_dom_add_event_listener(other, "click", handler);
console.log("attached, one click:", fire(el, "click"));

march_dom_remove_event_listener(el, "click", handler);
console.log("removed, one click:", fire(el, "click"));
console.log("other event still attached:", fire(el, "keydown"));
console.log("other element still attached:", fire(other, "click"));

// Removing twice, or removing a closure that was never attached, does nothing.
march_dom_remove_event_listener(el, "click", handler);
march_dom_remove_event_listener(el, "click", { _0: () => {} });
console.log("after no-op removals:", fire(el, "keydown"));

// The same closure attached twice is one listener (as in the DOM), and one
// unlisten removes it.
march_dom_add_event_listener(el, "click", handler);
march_dom_add_event_listener(el, "click", handler);
console.log("attached twice, one click:", fire(el, "click"));
march_dom_remove_event_listener(el, "click", handler);
console.log("removed again, one click:", fire(el, "click"));
