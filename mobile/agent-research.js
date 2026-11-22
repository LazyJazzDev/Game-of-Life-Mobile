globalThis.agentResearchRuns ??= new Set();
globalThis.cancelResearchRuns = () => { for(const cancel of [...globalThis.agentResearchRuns]) cancel(); };
// Shared disposable research worker. No patterns, credentials or construction recipes.
async function runResearch(code, documents, engine, language, onPreview) {
return await new Promise((resolve,reject)=>{
  const visual = typeof agentPreviewFrame === 'function' && onPreview ? agentPreviewFrame.toString() : '';
  const source = engine + '\n' + visual + `\nconst originalFetch=self.fetch, originalImport=self.importScripts; self.fetch=undefined; self.XMLHttpRequest=undefined; self.WebSocket=undefined; self.importScripts=undefined;
  let previewAt=0;
  if(typeof agentPreviewFrame==='function') {
    const encode=life.encodeRLE.bind(life);
    const emit=(cells,generation,phase)=>{const now=Date.now();if(phase==='structure'&&now-previewAt<180)return;previewAt=now;
      const frame=agentPreviewFrame(cells,generation,phase,encode);if(frame)self.postMessage({preview:frame});};
    life.preview=emit;
    for(const name of ['parseRLE','encodeRLE']) {const original=life[name];life[name]=function(value){const result=original.call(life,value);emit(name==='parseRLE'?result:value,0,'structure');return result;};}
  }
  const emitLog=text=>self.postMessage({log:String(text)});
  console.log=(...parts)=>emitLog(parts.map(String).join(' '));
  self.onmessage=async e=>{try {
    let result;
    if(e.data.language==='python') {
      self.postMessage({phase:'runtime_initialization'});
      self.fetch=originalFetch; self.importScripts=originalImport;
      importScripts(e.data.runtimeURL+'pyodide.js');
      const py=await loadPyodide({indexURL:e.data.runtimeURL});
      self.fetch=undefined; self.importScripts=undefined;
      py.setStdout({batched:emitLog});py.setStderr({batched:emitLog});
      py.globals.set('documents',py.toPy(e.data.documents));
      py.globals.set('_evolve', (cells,n)=>JSON.stringify(life.evolve(cells.toJs ? cells.toJs() : cells,n)));
      py.globals.set('_parse_rle', text=>JSON.stringify(life.parseRLE(text)));
      py.globals.set('_encode_rle', cells=>JSON.stringify(life.encodeRLE(cells.toJs ? cells.toJs() : cells)));
      py.runPython([
        'def _make_life_helpers(_e, _p, _c):',
        '    import json as _json',
        '    from builtins import list as _list',
        '    def evolve(cells, generations):',
        '        return _json.loads(_e([_list(p) for p in cells], generations))',
        '    def parse(text):',
        '        return _json.loads(_p(text))',
        '    def encode(cells):',
        '        return _json.loads(_c([_list(p) for p in cells]))',
        '    return evolve, parse, encode',
        'life_evolve, life_parse_rle, life_encode_rle = _make_life_helpers(_evolve, _parse_rle, _encode_rle)',
        'del _make_life_helpers'
      ].join(String.fromCharCode(10)));
      self.postMessage({phase:'execution'});
      await py.runPythonAsync(e.data.code);
      const value=py.globals.get('result');
      result=value && value.toJs ? value.toJs({dict_converter:Object.fromEntries}) : value;
      if(value && value.destroy)value.destroy();
    } else { self.postMessage({phase:'execution'});result=new Function('documents','life',e.data.code)(e.data.documents,life); }
    const serialized=JSON.stringify(result,(_key,value)=>{
      if(value===undefined || ['function','symbol','bigint'].includes(typeof value) ||
        (typeof value==='number'&&!Number.isFinite(value)) ||
        (value!==null&&typeof value==='object'&&!Array.isArray(value)&&Object.prototype.toString.call(value)!=='[object Object]'))
        throw Error('invalid_script_result: return JSON-compatible values with finite numbers, arrays and plain objects');
      return value;
    });
    if(serialized===undefined)throw Error('invalid_script_result: no result was returned');
    self.postMessage({ok:true,value:JSON.parse(serialized)});
  } catch(err){const error=String(err).slice(0,8000),failure={ok:false,error};
    if(!error.startsWith('PythonError:'))failure.stack=String(err.stack||'').split(String.fromCharCode(10)).slice(0,8).join(String.fromCharCode(10));
    self.postMessage(failure);}}`;
  // Only initialization can be retried: user code has not started yet. Use a
  // fresh worker so a partially loaded interpreter cannot leak across sources.
  const runtimeURLs=['https://cdn.jsdelivr.net/pyodide/v0.27.7/full/','https://unpkg.com/pyodide@0.27.7/'];
  let runtimeIndex=0,url,worker;
  const stop=()=>{worker.terminate();URL.revokeObjectURL(url);};
  let output='',settled=false,result=null,playbackTimer=null;
  let phase=language==='python'?'runtime_initialization':'execution';
  const frames=[];let queuedBytes=0;
  const finish=value=>{
    if(settled)return;settled=true;clearTimeout(timer);clearTimeout(playbackTimer);
    frames.length=0;stop();globalThis.agentResearchRuns.delete(cancel);resolve({...value,output,...(language==='python'?{runtime_sources_tried:runtimeIndex+1}:{})});
  };
  const cancel=()=>finish({ok:false,error:'cancelled'});
  globalThis.agentResearchRuns.add(cancel);
  const retryInitialization=()=>{
    if(settled || phase!=='runtime_initialization' || runtimeIndex+1>=runtimeURLs.length)return false;
    clearTimeout(timer);stop();runtimeIndex++;timer=setTimeout(timeout,60000);startWorker();return true;
  };
  const timeout=()=>{
    if(retryInitialization())return;
    finish({ok:false,error:phase==='runtime_initialization'?'runtime_initialization_timeout':'execution_timeout',phase,
    next_action:phase==='runtime_initialization'?'The Python runtime did not finish loading; your code has not started. Retry later or use JavaScript for a small independent check, rather than rewriting correct Python code.':'Split the computation into smaller measured steps and inspect partial output.',
    runtime_sources_tried:language==='python'?runtimeIndex+1:0});
  };
  let timer=setTimeout(timeout,60000);
  // The worker may finish in milliseconds. Drain exact snapshots at a visible
  // cadence before returning its result, so the next tool cannot erase them.
  const play=()=>{
    playbackTimer=null;
    if(settled)return;
    if(frames.length){
      const frame=frames.shift();queuedBytes-=frame.rle.length;
      try{onPreview?.(frame);}catch(_){}
      playbackTimer=setTimeout(play,300);
    }else if(result)finish(result);
  };
  const startWorker=()=>{
  url=URL.createObjectURL(new Blob([source],{type:'text/javascript'}));
  worker=new Worker(url);
  const activeWorker=worker;
  worker.onmessage=e=>{
    if(activeWorker!==worker)return;
    if(settled)return;
    if(e.data.phase){
      if(phase==='runtime_initialization' && e.data.phase==='execution'){clearTimeout(timer);timer=setTimeout(timeout,60000);}
      phase=e.data.phase;return;
    }
    if(e.data.preview){
      const frame=e.data.preview;
      frames.push(frame);queuedBytes+=frame.rle.length;
      // Coalesce older queued work, but retain the newest exact state. Bound
      // retained RLE strings as well as frame count for large research scenes.
      while(frames.length>12 || (queuedBytes>8*1024*1024 && frames.length>1))queuedBytes-=frames.shift().rle.length;
      if(playbackTimer===null)play();
      return;
    }
    if(typeof e.data.log==='string'){output=(output+e.data.log+String.fromCharCode(10)).slice(-16000);return;}
    if(!e.data.ok && retryInitialization())return;
    clearTimeout(timer);stop();result=e.data;
    if(!result.ok){finish(result);return;}
    if(playbackTimer===null)play();
  };
  worker.onerror=e=>{if(activeWorker!==worker || retryInitialization())return;finish({ok:false,error:String(e.message||'research_worker_failed'),phase,
    next_action:'The disposable worker failed. Retry a small script to check runtime health before changing the algorithm.'});};
  worker.postMessage({code,documents,language,runtimeURL:runtimeURLs[runtimeIndex]});
  };
  startWorker();
});
}
