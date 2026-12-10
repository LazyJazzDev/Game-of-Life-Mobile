const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const ts = require('/Applications/DevEco-Studio.app/Contents/tools/hvigor/hvigor-ohos-plugin/node_modules/typescript');
let trace = 'loc=CN\nip=192.0.2.1\n', status = 200, fail = false, calls = 0, destroyed = 0;
const api = {};
vm.runInNewContext(ts.transpileModule(fs.readFileSync('harmonyos/entry/src/main/ets/agent/AgentNetwork.ets','utf8'), {compilerOptions:{module:ts.ModuleKind.CommonJS}}).outputText, {exports:api,require:()=>({http:{RequestMethod:{GET:'GET'},HttpDataType:{STRING:0},createHttp:()=>({request:async(url,options)=>{
  calls++; assert.equal(url,'https://www.cloudflare.com/cdn-cgi/trace');
  assert.equal(options.header,undefined); assert.equal(options.extraData,undefined);
  assert.equal(options.usingCache,false); assert.equal(options.readTimeout,3000);
  if(fail) throw new Error('network'); return {responseCode:status,result:trace};
},destroy:()=>destroyed++})}})});
(async()=>{
  for (const code of [401,403,429,500,503]) { assert.notEqual(api.agentServiceErrorMessage('HTTP '+code,true),'HTTP '+code); assert.notEqual(api.agentServiceErrorMessage('HTTP '+code,false),'HTTP '+code); }
  assert.equal(api.agentServiceErrorMessage('custom error',true),'custom error');
  for(const code of [401,403,429,500,503]) assert.equal(api.isAgentNetworkError(new Error(`HTTP ${code}`)),false);
  assert.equal(api.isAgentNetworkError(Object.assign(new Error('failed'),{code:2300006})),true);
  assert.equal(api.isAgentNetworkError(new Error('Secure credential storage failed')),false);
  assert.match(await api.agentConnectionMessage('openai',true),/中国大陆/);
  assert.equal(api.AgentNetworkState.openAIUnavailable,true);
  for(const country of ['US','HK','MO','TW','']) {trace=`loc=${country}\n`; assert.match(await api.agentConnectionMessage('openai',true),/网络无法连接/);}
  assert.equal(api.AgentNetworkState.openAIUnavailable,false);
  trace='loc=CN\nloc=US\n'; assert.match(await api.agentConnectionMessage('openai',true),/网络无法连接/);
  trace='loc=CN\n';status=500;assert.match(await api.agentConnectionMessage('openai',true),/网络无法连接/);
  status=200;fail=true;assert.match(await api.agentConnectionMessage('openai',false),/Unable to connect/);
  const before=calls;assert.match(await api.agentConnectionMessage('deepseek',true),/网络无法连接/);assert.equal(calls,before);
  assert.equal(destroyed,calls);
  console.log('PASS network classification, CN-only region, unknown/failure fallback, no key/data leakage, no cache, cleanup');
})().catch(e=>{console.error(e);process.exitCode=1});
