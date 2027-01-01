// Run the panel against a minimal DOM and a fake API. No browser or server needed.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const html = fs.readFileSync("lib/ui.html", "utf8");
const script = Array.from(html.matchAll(/<script>([\s\S]*?)<\/script>/g)).at(-1)[1];
const elements = {};
function element(id) {
  return elements[id] ??= {options: [], style: {}, closest: () => ({querySelector: () => null})};
}

const requests = [];
const state = {lang: "zh_Hant", items: [], groups: [], langs: [], sip: "", macos: "test"};
const context = {
  document: {documentElement: {dataset: {}}, getElementById: element,
             querySelectorAll: () => [], addEventListener: () => {}},
  localStorage: {getItem: () => null},
  restore: element("restore"), // a window named property in browsers
  fetch: async (url, options) => {
    requests.push([url, options.method]);
    return {json: async () => options.method ? {out: "done", state: {...state, macos: "restored"}} : state};
  }
};

(async () => {
  await vm.runInNewContext(script, context);
  assert.equal(typeof element("restore").onclick, "function");
  await element("restore").onclick();
  assert.deepEqual(requests, [["/api/state", undefined], ["/api/restore", "POST"]]);
  assert.equal(element("out").textContent, "done");
  assert.match(element("meta").textContent, /restored/);
  console.log("Panel restore test passed");
})().catch(error => { console.error(error); process.exitCode = 1; });
