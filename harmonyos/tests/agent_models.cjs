const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const ts = require('/Applications/DevEco-Studio.app/Contents/tools/hvigor/hvigor-ohos-plugin/node_modules/typescript');
const networkAPI = {};
vm.runInNewContext(ts.transpileModule(fs.readFileSync('harmonyos/entry/src/main/ets/agent/AgentNetwork.ets','utf8'), {compilerOptions:{module:ts.ModuleKind.CommonJS}}).outputText, {exports:networkAPI,require:()=>({http:{}})});
const source = fs.readFileSync('harmonyos/entry/src/main/ets/agent/AgentProvider.ets','utf8');
const output = ts.transpileModule(source,{compilerOptions:{module:ts.ModuleKind.CommonJS,target:ts.ScriptTarget.ES2020}}).outputText;
let ids = [], destroyed = 0;
const api = {};
vm.runInNewContext(output,{exports:api,require(name) {if(name === './AgentNetwork') return networkAPI;
  if(name !== '@kit.NetworkKit') return {};
  return {http:{RequestMethod:{GET:'GET'},createHttp:()=>({
    request:async()=>({responseCode:200,result:JSON.stringify({data:ids.map(id=>({id}))})}),
    destroy:()=>destroyed++
  })}};
}});
(async()=>{
  const provider=api.AGENT_PROVIDERS.find(p=>p.id==='openai');
  ids=['gpt-4.1','gpt-6.2-astra-2026-11-01','gpt-5.4-mini','gpt-6.2-sol','gpt-6.2-astra','gpt-6.2-astra','gpt-realtime','o3'];
  assert.equal(JSON.stringify(await api.agentModels(provider,'test')),JSON.stringify(['gpt-6.2-astra','gpt-6.2-sol','gpt-5.4-mini']));
  ids=['gpt-4.1'];assert.equal((await api.agentModels(provider,'test')).length,0);
  ids=['gpt-5.4-mini'];assert.equal(JSON.stringify(await api.agentModels(provider,'test')),'["gpt-5.4-mini"]');
  assert.equal(destroyed,3);
  console.log('PASS eligible models, order, deduplication, account intersection and no legacy fallback');
})().catch(error=>{console.error(error);process.exitCode=1;});
