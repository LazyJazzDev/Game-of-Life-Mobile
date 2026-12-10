const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const ts = require('/Applications/DevEco-Studio.app/Contents/tools/hvigor/hvigor-ohos-plugin/node_modules/typescript');
const source = fs.readFileSync('harmonyos/entry/src/main/ets/pages/Index.ets', 'utf8');
const methods = source.slice(source.indexOf('  private checkPrivacy()'), source.indexOf('  private async showPrivacy()'));
const output = ts.transpileModule(`class Harness {
 pageAlive = true; privacyObserved = true; privacyRequested = false;
 privacyBusy = false; privacyAgreed = false; privacyError = ''; starts = 0; exits = 0;
 agent = {cancel() {}};
 privacy: any;
 text(key: string) { return key; }
 startGame() { this.starts++; }
 stopGame() { this.privacyAgreed = false; }
 context() { return {terminateSelf: async () => { this.exits++; }}; }
 ${methods}
} exports.Harness = Harness;`, {compilerOptions: {target: ts.ScriptTarget.ES2020}}).outputText;
const exportsObject = {};
vm.runInNewContext(output, {exports: exportsObject});
(async () => {
 let agreed = false, requests = 0;
 const h = new exportsObject.Harness();
 h.privacy = { isAgreed: () => agreed, request: async () => { requests++; } };
 h.checkPrivacy(); h.checkPrivacy();
 assert.equal(requests, 1, 'first unsigned startup requests once despite repeated events');
 assert.equal(h.starts, 0, 'no business initialization before authoritative consent');
 agreed = true; h.checkPrivacy();
 assert.equal(h.starts, 1); assert.equal(h.exits, 0);
 h.checkPrivacy(); assert.equal(requests, 1); assert.equal(h.starts, 1);
 await new Promise(r => setImmediate(r));
 agreed = false; h.checkPrivacy();
 assert.equal(h.privacyAgreed, false, 'revocation must stop the game');
 const fresh = new exportsObject.Harness();
 let metadataReady = false, freshRequests = 0;
 fresh.privacy = {
   isAgreed: () => { if (!metadataReady) throw Error('metadata unavailable'); return true; },
   request: async () => { freshRequests++; }
 };
 fresh.checkPrivacy();
 assert.equal(freshRequests, 0); assert.equal(fresh.starts, 0);
 metadataReady = true; fresh.checkPrivacy();
 assert.equal(fresh.starts, 1, 'a later authoritative event recovers without restart');
 assert.equal(fresh.privacyError, '');
 const unavailable = new exportsObject.Harness();
 let unavailableRequests = 0;
 unavailable.privacy = {
   isAgreed: () => { throw Error('metadata unavailable'); },
   request: async () => { unavailableRequests++; }
 };
 unavailable.checkPrivacy(); await new Promise(r => setImmediate(r));
 unavailable.checkPrivacy();
 assert.equal(unavailableRequests, 0, 'failed metadata reads must not launch unsolicited consent requests');
 await unavailable.requestPrivacy();
 assert.equal(unavailableRequests, 1, 'explicit retry invokes the system once');
 assert.equal(unavailable.starts, 0); assert.equal(unavailable.exits, 0);
 assert.equal(unavailable.privacyError, 'privacy_unavailable');
 const declined = new exportsObject.Harness();
 declined.privacy = {isAgreed: () => false, request: async () => {}};
 await declined.requestPrivacy(); assert.equal(declined.exits, 1); assert.equal(declined.starts, 0);
 const failed = new exportsObject.Harness();
 failed.privacy = {isAgreed: () => false, request: async () => {throw Error('unavailable');}};
 await failed.requestPrivacy(); assert.equal(failed.privacyError, 'privacy_unavailable'); assert.equal(failed.privacyBusy, false);
 const gone = new exportsObject.Harness();
 gone.privacy = {isAgreed: () => true, request: async () => {gone.pageAlive = false;}};
 await gone.requestPrivacy(); assert.equal(gone.starts, 0); assert.equal(gone.exits, 0);
 console.log('One-shot automatic privacy startup: authoritative consent, revocation, duplicate events, metadata recovery and manual retry passed.');
})().catch(e => {console.error(e); process.exitCode = 1;});
