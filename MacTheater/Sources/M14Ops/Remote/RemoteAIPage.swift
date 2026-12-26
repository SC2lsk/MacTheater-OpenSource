// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

enum RemoteAIPage {
    static func remoteHTML(allowed: Bool) -> String {
        guard allowed else { return CinemaRemotePage.html }
        return CinemaRemotePage.html.replacingOccurrences(of: "<section id=\"remote\" class=\"screen hidden\">", with: """
        <section id="remote" class="screen hidden">
        <a href="/ai" style="position:fixed;top:max(10px,env(safe-area-inset-top));right:12px;z-index:39;padding:8px 14px;border-radius:20px;background:#82f6d2;color:#091722;text-decoration:none;font-weight:600">AI</a>
        """)
    }
    static let html = #"""
<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>影院助手 · MacTheater</title>
<style>
*{box-sizing:border-box}body{margin:0;background:#0a141e;color:#f3f7fc;font:16px/1.55 system-ui,sans-serif}main{max-width:660px;margin:auto;padding:max(20px,env(safe-area-inset-top)) 18px 36px}header,.actions{display:flex;align-items:center;gap:12px}header{justify-content:space-between}a{color:#85f6d5}h1{font-size:24px}h2{font-size:15px;color:#9fd8ee}p,pre{white-space:pre-wrap;overflow-wrap:anywhere;font:inherit}section,form{padding:16px;background:#152635;border:1px solid #304658;border-radius:16px;margin:14px 0}button,textarea,input{font:inherit}textarea,input[type=url]{width:100%;padding:10px;border-radius:9px;border:1px solid #527089;background:#091722;color:white;margin:6px 0}label{display:block;padding:7px 0}button{min-height:44px;border:0;border-radius:10px;background:#82f6d2;color:#091722;padding:8px 18px;font-weight:600}button.secondary{background:#345069;color:white}button:disabled{opacity:.45}#approval{border-color:#ffbf60}#status,small{color:#b3cce1}#results{color:#87f0cc}input[type=checkbox]{width:18px;height:18px;vertical-align:middle}#voiceStatus{color:#b3cce1;min-height:1.55em;margin:6px 0 0}
</style></head><body><main>
<header><h1>影院助手</h1><a href="/remote">返回遥控</a></header>
<div id="status" role="status">正在连接…</div>
<section><h2>模型回复</h2><p id="answer">请先输入问题。</p><h2>本机回读</h2><pre id="results">暂无操作</pre></section>
<section hidden id="approval"><h2>影院请求打开以下网址</h2><p id="target"></p><small>仅此一次，签发后 60 秒失效。</small><div class="actions"><button id="deny" class="secondary">拒绝</button><button id="allow">允许一次</button></div></section>
<form id="ask"><textarea id="query" rows="3" maxlength="2048" placeholder="例如：现在下载到哪了？" required></textarea>
<div class="actions" style="margin:8px 0"><button id="voiceButton" type="button" aria-label="语音指令">🎤 语音指令</button><button id="continuousButton" class="secondary" type="button" aria-label="持续语音输入">🎧 持续语音</button><button id="voiceCancel" class="secondary" type="button" hidden>取消录音</button></div>
<p id="voiceStatus" role="status">点一下开始说话（说完自动停）；音频只在本机转写，识别文字交给 AI。打开「持续语音」后每轮回答完会自动继续听下一句；处理中会暂时停止收音。</p>
<label><input type="checkbox" checked id="voiceDuck"> 收音时自动静音 Mac（避免录到影片/播放声音；停止收音后恢复）。浏览器自带回声消除和降噪也保持开启。</label>
<details><summary>可选操作</summary><label><input type="checkbox" id="pause"> 本轮允许暂停或继续播放</label><label>待打开的 HTTPS 网址（需审批权限和影院首页）<input id="site" type="url" autocomplete="off" maxlength="2048"></label></details>
<label><input type="checkbox" required checked id="consent"> 允许把输入（含语音转写文字）、Mac 已启用的提示词及必要的影院状态、进度和脱敏下载信息发送至 Mac 已配置的模型服务。这个发送开关会被记住：不需要每次重新勾选，关闭后停止发送；语音识别仍在本机离线完成。</label>
<div class="actions"><button id="send" disabled>发送</button><button id="cancel" class="secondary" type="button" disabled>取消任务</button></div></form>
</main><script>
'use strict';
const el=id=>document.getElementById(id);
let ws, active=false, request=null, seq=0, approval=null, retry=0, expiry;
let voiceBusy=false, voiceRun=0, voiceStream=null, voiceCtx=null, voiceGraph=null, voiceChunks=[], voiceRate=0, voiceHeard=false, voiceSilentMs=0, voiceStarted=0, voiceFinishing=false;
let sendAllowed=true;try{sendAllowed=localStorage.getItem('mt.ai.sendAllowed')!=='0'}catch{}
let continuous=false, continuousTimer=null, voiceContinuousTurn=false, voicePreroll=[], voiceDucked=false, voiceHeardAt=0;
let voiceAutoMute=true;try{voiceAutoMute=localStorage.getItem('mt.ai.voiceDuck')!=='0'}catch{}
let voiceDuckBlocked='游戏模式中已关闭语音模型，暂时不能使用语音。';
const voiceHTTPSRequired='手机语音需要 HTTPS 安全连接：请在 Mac 管理页「手机遥控」勾选「使用 HTTPS 证书」，用新地址重新配对后再试；文字输入仍可用。';
function status(text){el('status').textContent=text}
function voiceSay(text){el('voiceStatus').textContent=text}
function voiceMode(){if(!el('voiceButton'))return;if(el('continuousButton'))el('continuousButton').textContent=continuous?'⏹ 结束持续语音':'🎧 持续语音';el('voiceButton').textContent=voiceBusy?(voiceCtx?(continuous?'持续聆听中…（说完停顿执行）':'正在聆听…（点此结束）'):(voiceChunks.length?'正在转写…':'正在准备麦克风…')):'🎤 语音指令';el('voiceCancel').hidden=!voiceBusy||!voiceCtx||continuous;buttons()}
function buttons(){const online=ws?.readyState===1,allowed=el('consent').checked;el('send').disabled=!online||active||voiceBusy||!allowed;el('cancel').disabled=!online||!active;el('allow').disabled=el('deny').disabled=!online||!approval;if(el('voiceButton'))el('voiceButton').disabled=!online||active||!allowed||continuous||(voiceBusy&&!voiceCtx);if(el('continuousButton'))el('continuousButton').disabled=!online||!allowed||(!continuous&&(active||voiceBusy||voiceFinishing))}
function write(data){if(ws?.readyState!==1)return false;ws.send(JSON.stringify(data));return true}
function hide(){approval=null;clearTimeout(expiry);el('approval').hidden=true}
function render(event){
 if(event.kind==='error'){status(event.text);hide();active=false;buttons();if(continuous)scheduleContinuous(700);return}
 if(event.request?.toLowerCase()!==request||event.seq<=seq)return;
 if(event.seq!==seq+1){write({op:'resume',request,after:seq});return}
 seq=event.seq;
 switch(event.kind){
 case 'accepted':status('正在处理…');break;
 case 'delta':el('answer').textContent+=event.text;break;
 case 'result':el('results').textContent+=event.text+'\n';break;
 case 'approval':approval=event.approval;el('target').textContent=event.text;el('approval').hidden=false;expiry=setTimeout(()=>{hide();buttons()},60000);break;
 case 'failed':case 'done':active=false;hide();status(event.text);break;
 }
 buttons();
 if((event.kind==='failed'||event.kind==='done')&&continuous)scheduleContinuous(700);
}
function connect(){
 ws=new WebSocket((location.protocol==='https:'?'wss://':'ws://')+location.host+'/api/ai/ws');
 ws.onopen=()=>{retry=0;status('已连接');buttons();if(active)write({op:'resume',request,after:seq})};
 ws.onmessage=e=>{try{render(JSON.parse(e.data))}catch{status('响应格式异常')}};
 ws.onclose=e=>{buttons();if([4401,4403].includes(e.code)||retry>=5){hide();status('请在 Mac 核对配对与 AI 权限后刷新');if(continuous)stopContinuous('连接已断开，持续语音已停止。');return}status('连接中断，正在恢复…');setTimeout(connect,1000*2**retry++)};
}
function sendQuestion(text){
 text=(text||'').trim();if(!text||active||voiceBusy||!el('consent').checked)return false;
 const site=el('site').value.trim(),id=crypto.randomUUID();
 if(!write({op:'send',request:id,text,site:site||undefined,consent:true,pause:el('pause').checked}))return false;
 request=id;active=true;seq=0;hide();el('answer').textContent='';el('results').textContent='';el('pause').checked=false;el('site').value='';status('发送中…');buttons();return true;
}
el('consent').checked=sendAllowed;
el('consent').onchange=()=>{sendAllowed=el('consent').checked;try{localStorage.setItem('mt.ai.sendAllowed',sendAllowed?'1':'0')}catch{};if(!sendAllowed&&continuous)stopContinuous('发送已关闭，持续语音已停止。');buttons()};
el('ask').onsubmit=e=>{e.preventDefault();if(!el('consent').checked){status('输入发送已关闭；打开下方「允许」后再发送。');return}sendQuestion(el('query').value)};
el('cancel').onclick=()=>{if(active&&write({op:'cancel',request})){hide();status('正在取消…')}};
function decide(allow){if(approval&&write({op:'decide',request,approval,allow})){hide();buttons()}}
el('allow').onclick=()=>decide(true);el('deny').onclick=()=>decide(false);
function voiceDisconnect(){
 if(voiceGraph){try{voiceGraph.source.disconnect()}catch{}try{voiceGraph.processor.onaudioprocess=null;voiceGraph.processor.disconnect()}catch{}try{voiceGraph.sink.disconnect()}catch{}}
 if(voiceStream){try{voiceStream.getTracks().forEach(t=>t.stop())}catch{}}
 if(voiceCtx){try{voiceCtx.close()}catch{}}
 voiceStream=null;voiceCtx=null;voiceGraph=null;
}
function wav16k(chunks,rate){
 let total=0;for(const c of chunks)total+=c.length;
 const all=new Float32Array(total);let off=0;for(const c of chunks){all.set(c,off);off+=c.length}
 const ratio=rate/16000,n=Math.max(0,Math.floor(total/ratio)),out=new Int16Array(n);
 for(let i=0;i<n;i++){let a=Math.floor(i*ratio),b=Math.min(total,Math.floor((i+1)*ratio));if(b<=a)b=Math.min(total,a+1);let sum=0,count=0;for(let j=a;j<b;j++){sum+=all[j];count++}let v=sum/Math.max(1,count);v=Math.max(-1,Math.min(1,v));out[i]=Math.round(v<0?v*32768:v*32767)}
 const buffer=new ArrayBuffer(44+out.byteLength),dv=new DataView(buffer),write=(o,s)=>{for(let i=0;i<s.length;i++)dv.setUint8(o+i,s.charCodeAt(i))};
 write(0,'RIFF');dv.setUint32(4,36+out.byteLength,true);write(8,'WAVE');write(12,'fmt ');dv.setUint32(16,16,true);dv.setUint16(20,1,true);dv.setUint16(22,1,true);dv.setUint32(24,16000,true);dv.setUint32(28,32000,true);dv.setUint16(32,2,true);dv.setUint16(34,16,true);write(36,'data');dv.setUint32(40,out.byteLength,true);new Int16Array(buffer,44).set(out);return new Blob([buffer],{type:'audio/wav'})
}
async function voiceDuck(active){
 if(active&&!voiceAutoMute)return true;
 if(active===voiceDucked)return true;
 voiceDucked=active;
 try{
  const r=await fetch('/api/ai/listening',{method:'POST',credentials:'same-origin',cache:'no-store',keepalive:true,headers:{'Content-Type':'application/json'},body:JSON.stringify({active})});
  if(active){
   if(r&&(r.status===409||r.status===423)){voiceDucked=false;voiceDuckBlocked='游戏模式中已关闭语音模型，暂时不能使用语音。';return false}
   if(!r||!r.ok){voiceDucked=false;voiceDuckBlocked='无法自动静音 Mac，已停止语音以免录到外放声；可在下方关闭「收音时自动静音 Mac」后用文字输入或重试。';return false}
   let data={};try{data=await r.json()}catch{}
   if(!data||data.muted!==true){voiceDucked=false;voiceDuckBlocked='Mac 未能静音，已停止语音以免录到外放声；可在下方关闭「收音时自动静音 Mac」后用文字输入或重试。';return false}
  }
 }catch{if(active){voiceDucked=false;voiceDuckBlocked='无法连接 Mac 请求自动静音，已停止语音以免录到外放声。';return false}}
 return true;
}
function clearContinuousTimer(){if(continuousTimer){clearTimeout(continuousTimer);continuousTimer=null}}
function scheduleContinuous(delay){
 if(!continuous)return;
 clearContinuousTimer();
 if(active||voiceBusy||voiceFinishing)return;
 continuousTimer=setTimeout(()=>{continuousTimer=null;if(continuous&&!active&&!voiceBusy&&!voiceFinishing)startVoice(true)},delay||600);
}
function startContinuous(){
 if(continuous)return;
 if(!el('consent').checked){voiceSay('请先打开下方「允许发送输入…」。');return}
 if(window.isSecureContext===false){voiceSay(voiceHTTPSRequired);return}
 if(active||voiceBusy||voiceFinishing){voiceSay('AI 正在处理，稍候再开启持续语音。');return}
 continuous=true;voiceContinuousTurn=false;voiceMode();voiceSay('持续语音已开启：请说话，停顿后自动执行；再点按钮结束。');startVoice(true);
}
function stopContinuous(message){
 const was=continuous;continuous=false;clearContinuousTimer();
 if(voiceBusy){voiceRun++;voiceDisconnect();voiceChunks=[];voicePreroll=[];voiceFinishing=false;voiceBusy=false;}
 voiceDuck(false);voiceMode();if(was)voiceSay(message||'持续语音已关闭。');
}
function cancelVoice(){
 if(continuous){stopContinuous('已取消录音，持续语音已关闭。');return}
 if(!voiceBusy)return;voiceRun++;voiceDisconnect();voiceChunks=[];voicePreroll=[];voiceFinishing=false;voiceBusy=false;voiceDuck(false);voiceMode();voiceSay('已取消录音。');
}
async function startVoice(continuousTurn=false){
 if(voiceBusy||active||voiceFinishing)return;
 if(!el('consent').checked){voiceSay('请先勾选下方「允许发送输入…」，再点语音按钮。');return}
 if(window.isSecureContext===false){voiceSay(voiceHTTPSRequired);return}
 if(!navigator.mediaDevices?.getUserMedia||!(window.AudioContext||window.webkitAudioContext)){voiceSay('这个浏览器不支持网页录音，请改用文字输入。');return}
 const run=++voiceRun;voiceContinuousTurn=!!continuousTurn;voiceBusy=true;voiceHeard=false;voiceHeardAt=0;voiceSilentMs=0;voiceChunks=[];voicePreroll=[];voiceStarted=Date.now();
 voiceSay('正在请求麦克风…');voiceMode();
 try{
  const stream=await navigator.mediaDevices.getUserMedia({audio:{channelCount:1,echoCancellation:true,noiseSuppression:true,autoGainControl:true}});
  if(run!==voiceRun){stream.getTracks().forEach(t=>t.stop());return}
  voiceStream=stream;
  // Ask Mac to mute only after the microphone grant has returned, just before we hook up the
  // audio graph: avoids muting during a permission prompt. Capture is capped at ~32s wall
  // time (20s silent wait + 12s speech), inside the service's 45s listening lease.
  const ducked=await voiceDuck(true);
  if(run!==voiceRun)return;
  if(!ducked){stream.getTracks().forEach(t=>t.stop());voiceStream=null;voiceRun++;voiceDisconnect();voiceBusy=false;voiceFinishing=false;voiceMode();const blocked=voiceDuckBlocked;if(voiceContinuousTurn&&continuous)stopContinuous('持续语音已停止：'+blocked);else voiceSay(blocked);return}
  const AC=window.AudioContext||window.webkitAudioContext,ctx=new AC();voiceCtx=ctx;await ctx.resume();voiceRate=ctx.sampleRate;
  const source=ctx.createMediaStreamSource(stream),processor=ctx.createScriptProcessor(4096,1,1);
  processor.onaudioprocess=e=>{
   if(run!==voiceRun||voiceFinishing)return;
   const frame=e.inputBuffer.getChannelData(0);
   let sum=0;for(let i=0;i<frame.length;i++)sum+=frame[i]*frame[i];
   const rms=Math.sqrt(sum/Math.max(1,frame.length));
   if(rms>0.015){
    if(!voiceHeard){voiceHeard=true;voiceHeardAt=Date.now();voiceChunks=voicePreroll.slice();voicePreroll=[]}
    voiceChunks.push(new Float32Array(frame));voiceSilentMs=0;
   }else if(voiceHeard){voiceChunks.push(new Float32Array(frame));voiceSilentMs+=frame.length/ctx.sampleRate*1000}
   else{voicePreroll.push(new Float32Array(frame));if(voicePreroll.length>8)voicePreroll.shift()}
   if(voiceHeard&&voiceSilentMs>=900)finishVoice(run,false);
   else if(!voiceHeard&&Date.now()-voiceStarted>=(voiceContinuousTurn?20000:6000))finishVoice(run,true);
   else if(voiceHeard&&Date.now()-voiceHeardAt>=12000)finishVoice(run,false);
  };
  const sink=ctx.createGain();sink.gain.value=0;source.connect(processor);processor.connect(sink);sink.connect(ctx.destination);voiceGraph={source,processor,sink};
  voiceSay(voiceContinuousTurn?'持续聆听中…说完停顿后自动执行；点「结束持续语音」停止。':'正在聆听… 说完会自动停下；再点「语音指令」也可结束。');voiceMode();
 }catch(err){if(run===voiceRun){voiceRun++;voiceDisconnect();voiceBusy=false;voiceFinishing=false;voiceDuck(false);voiceMode();const msg=err?.name==='NotAllowedError'?'没有麦克风权限。请在浏览器设置里允许本页使用麦克风。':'无法使用麦克风：'+(err?.message||err);if(voiceContinuousTurn&&continuous)stopContinuous('持续语音已停止：'+msg);else voiceSay(msg);}}
}
async function finishVoice(run,quiet){
 if(voiceFinishing||run!==voiceRun)return;
 voiceFinishing=true;const chunks=voiceChunks,rate=voiceRate,heard=voiceHeard;
 voiceRun++;const token=voiceRun;voiceDisconnect();voiceChunks=[];voicePreroll=[];voiceDuck(false);
 if(quiet||!heard||chunks.length===0){
  voiceFinishing=false;voiceBusy=false;voiceMode();
  if(voiceContinuousTurn&&continuous){voiceSay('没有听到语音，继续聆听…');scheduleContinuous(400)}else voiceSay('没有听到语音，请重试。');
  return;
 }
 voiceSay('正在本机转写…');el('voiceButton').textContent='正在转写…';buttons();
 try{
  const wav=wav16k(chunks,rate),res=await fetch('/api/ai/voice',{method:'POST',credentials:'same-origin',cache:'no-store',headers:{'Content-Type':'audio/wav'},body:wav});
  if(token!==voiceRun)return;
  const data=await res.json().catch(()=>({}));
  if(token!==voiceRun)return;
  if(!res.ok){const e=Error((data&&data.error&&data.error.message)||'本地转写失败');e.status=res.status;throw e}
  const text=(data.text||'').trim();if(!text)throw Error('没有听清，请重试');
  el('query').value=text;voiceSay('识别：'+text);
  voiceFinishing=false;voiceBusy=false;voiceMode();
  if(!sendQuestion(text)){
   if(voiceContinuousTurn&&continuous)stopContinuous('持续语音已停止：当前无法发送输入。');
   else voiceSay('已转成文字。请打开下方「允许发送」后再点「发送」。');
  }
  return;
 }catch(err){
  if(token!==voiceRun)return;
  const msg=err&&err.message?err.message:(''+err);voiceSay('语音转写失败：'+msg);
  voiceFinishing=false;voiceBusy=false;voiceMode();
  if(voiceContinuousTurn&&continuous){
   if(err&&(err.status===403||err.status===409||err.status===423))stopContinuous('持续语音已停止：'+msg);
   else scheduleContinuous(1200);
  }
 }
}
el('voiceButton').onclick=()=>{if(voiceBusy){if(voiceCtx)finishVoice(voiceRun,false);return}if(continuous)return;startVoice(false)};
el('continuousButton').onclick=()=>{if(continuous)stopContinuous();else startContinuous()};
el('voiceCancel').onclick=cancelVoice;
el('voiceDuck').checked=voiceAutoMute;
el('voiceDuck').onchange=()=>{voiceAutoMute=el('voiceDuck').checked;try{localStorage.setItem('mt.ai.voiceDuck',voiceAutoMute?'1':'0')}catch{};if(!voiceAutoMute)voiceDuck(false);else if(voiceBusy&&voiceCtx)voiceDuck(true)};
window.addEventListener('pagehide',()=>{continuous=false;clearContinuousTimer();if(voiceBusy){voiceRun++;voiceDisconnect();voiceChunks=[];voicePreroll=[]};voiceBusy=false;voiceFinishing=false;voiceDuck(false);voiceMode()});
if(document.addEventListener)document.addEventListener('visibilitychange',()=>{if(document.hidden&&continuous)stopContinuous('页面进入后台，持续语音已停止。')});
if(window.isSecureContext===false)voiceSay(voiceHTTPSRequired);
connect();
</script></body></html>
"""#
}
