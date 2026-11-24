const assert=require('node:assert/strict'),fs=require('node:fs'),vm=require('node:vm');
const ts=require('/Applications/DevEco-Studio.app/Contents/tools/hvigor/hvigor-ohos-plugin/node_modules/typescript');
const source=fs.readFileSync('harmonyos/entry/src/main/ets/pages/Index.ets','utf8');
const start=source.indexOf('  private lastConfirmationRevision:');
const end=source.indexOf('  private open():',start);
assert.ok(start>=0 && end>start);
const output=ts.transpileModule('class Fixture { '+source.slice(start,end)+' } globalThis.Fixture=Fixture;', {compilerOptions:{target:ts.ScriptTarget.ES2020}}).outputText;
const context={DESTRUCTIVE:'#f00',$r:x=>x};vm.createContext(context);vm.runInContext(output,context);
const ui=new context.Fixture(),dialogs=[],commands=[];
ui.agent={text:(_,en)=>en};ui.text=x=>x;ui.getUIContext=()=>({showAlertDialog:dialog=>dialogs.push(dialog)});ui.send=command=>commands.push(command);
ui.updateConfirmation({confirmationRequest:1,confirmationRevision:1});
ui.updateConfirmation({confirmationRequest:1,confirmationRevision:1});
assert.equal(dialogs.length,1);
dialogs[0].secondaryButton.action();dialogs[0].cancel();
assert.equal(commands.length,1);assert.equal(commands[0].request,1);assert.equal(commands[0].value,true);
// Agent issues another reset before the 4 Hz poll ever observes request=0.
ui.updateConfirmation({confirmationRequest:1,confirmationRevision:2});
assert.equal(dialogs.length,2);dialogs[1].primaryButton.action();
assert.equal(commands[1].request,2);assert.equal(commands[1].value,false);
ui.updateConfirmation({confirmationRequest:3,confirmationRevision:3});
assert.equal(dialogs[2].title,'Load a random built-in pattern?');
console.log('PASS consecutive requests without an idle poll, one-shot callbacks, cancellation and random-pattern prompt');

// Exercise the shipped key-confirmation and deletion methods with secure storage
// substituted, so a cancellation can be checked without erasing a real credential.
const keyStart=source.indexOf('  private confirmDeleteAgentKey():');
const keyEnd=source.indexOf('  private agentVisibilityChanged():',keyStart);
assert.ok(keyStart>=0 && keyEnd>keyStart);
const keyOutput=ts.transpileModule('class KeyFixture { '+source.slice(keyStart,keyEnd)+' } globalThis.KeyFixture=KeyFixture;', {compilerOptions:{target:ts.ScriptTarget.ES2020}}).outputText;
const removed=[],selected=[];
context.AGENT_PROVIDERS=[{title:'DeepSeek'},{title:'OpenAI'}];
context.AgentKeyStore={remove:async provider=>removed.push(provider.title)};
vm.runInContext(keyOutput,context);
(async()=>{
  const keys=new context.KeyFixture();
  keys.agent=ui.agent; keys.getUIContext=ui.getUIContext; keys.agentProviderIndex=0;
  keys.selectAgentProvider=async index=>selected.push(index);
  keys.confirmDeleteAgentKey();
  assert.equal(removed.length,0,'Opening the dialog must not remove a key');
  dialogs.at(-1).primaryButton.action();
  assert.equal(removed.length,0,'Cancel must preserve the key');
  keys.confirmDeleteAgentKey();
  assert.match(dialogs.at(-1).message,/DeepSeek/);
  dialogs.at(-1).secondaryButton.action();
  await new Promise(resolve=>setImmediate(resolve));
  assert.deepEqual(removed,['DeepSeek']);
  assert.deepEqual(selected,[0]);
  keys.confirmDeleteAgentKey();
  keys.agentProviderIndex=1;
  dialogs.at(-1).secondaryButton.action();
  await new Promise(resolve=>setImmediate(resolve));
  assert.deepEqual(removed,['DeepSeek'],'A stale dialog must not remove another provider key');
  context.AgentKeyStore.remove=async()=>{throw new Error('storage failure');};
  await keys.deleteAgentKey();
  assert.equal(keys.agentConfigurationError,'Could not delete the key. Please retry.');
  assert.deepEqual(selected,[0],'Storage failure must not publish a successful deletion');
  console.log('PASS key confirmation, cancellation, selected-provider deletion, stale dialog and storage failure');
})().catch(error=>{console.error(error);process.exitCode=1;});
