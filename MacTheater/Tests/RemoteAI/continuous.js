// Exercises the /ai page's persistent voice loop with fake mic, fetch, timers and AI WS.
// Run with macOS jsc from MacTheater.
const page = readFile('Sources/M14Ops/Remote/RemoteAIPage.swift').split('<script>')[1].split('</script>')[0];
const elements = {}, sent = [], sockets = [], requests = [];
const timers = new Map(); let timerID = 0;
const document = {getElementById(id){return elements[id] ||= {value:'',textContent:'',checked:false,hidden:true,disabled:false}}};
const location = {protocol:'https:',host:'test.invalid:48808'};
let uuid = 0; const crypto = {randomUUID(){return 'cont-' + (++uuid)}};
const window = {addEventListener(){},isSecureContext:true};
function setTimeout(fn){const id=++timerID;timers.set(id,fn);return id}
function clearTimeout(id){timers.delete(id)}
function runNextTimer(){const [id,fn]=timers.entries().next().value;timers.delete(id);fn()}
class WebSocket {
  constructor(url){this.url=url;this.readyState=1;sockets.push(this)}
  send(text){sent.push(JSON.parse(text))}
}
let processor = null;
class FakeAudioContext {
  constructor(){this.sampleRate=16000;this.state='suspended';this.destination={};processor=null;window.ctx=this}
  resume(){this.state='running';return Promise.resolve()}
  createMediaStreamSource(){return {connect(){},disconnect(){}}}
  createScriptProcessor(){return processor={onaudioprocess:null,connect(){},disconnect(){}}}
  createGain(){return {gain:{value:1},connect(){},disconnect(){}}}
  close(){this.state='closed'}
}
window.AudioContext = FakeAudioContext;
const stream = {getTracks(){return [{stop(){}}]}};
const navigator = {mediaDevices:{getUserMedia(){return Promise.resolve(stream)}}};
class FakeBlob { constructor(parts, opts){this.parts=parts;this.type=opts.type;this.size=parts[0].byteLength} }
let gameBlocked = false, muteFailed = false;
const fetch = (url, options) => {
  requests.push({url, options});
  if (gameBlocked && url === '/api/ai/listening') return Promise.resolve({ok:false,status:409,json:()=>Promise.resolve({ok:false,error:{message:'游戏模式中已关闭语音模型'}})});
  if (url === '/api/ai/listening' && muteFailed) return Promise.resolve({ok:true,status:200,json:()=>Promise.resolve({ok:true,muted:false})});
  if (url === '/api/ai/listening') return Promise.resolve({ok:true,status:200,json:()=>Promise.resolve({ok:true,muted:true})});
  if (url === '/api/ai/voice') return Promise.resolve({ok:true,status:200,json:()=>Promise.resolve({text:'暂停播放'})});
  return Promise.resolve({ok:true,status:200,json:()=>Promise.resolve({})});
};
function check(ok, label){if(!ok)throw Error(label);print('PASS '+label)}
const tick = async (n=8) => { for(let i=0;i<n;i++) await Promise.resolve(); };
new Function('document','location','crypto','window','navigator','fetch','Blob','setTimeout','clearTimeout','WebSocket',page)(
  document,location,crypto,window,navigator,fetch,FakeBlob,setTimeout,clearTimeout,WebSocket);
const e = id => document.getElementById(id);
const socket = sockets[0]; socket.onopen();
function serverEvent(kind, seq, text) {
  const request = sent.filter(x => x.op === 'send').slice(-1)[0].request;
  socket.onmessage({data: JSON.stringify({request, kind, seq, text})});
}
async function speakAndSilence() {
  const loud = new Float32Array(4096); loud.fill(0.2);
  processor.onaudioprocess({inputBuffer:{getChannelData(){return loud}}});
  const silence = new Float32Array(4096);
  for (let i=0;i<5;i++) {
    if (!processor.onaudioprocess) break;
    processor.onaudioprocess({inputBuffer:{getChannelData(){return silence}}});
  }
  await tick(25);
}
(async () => {
  await tick();
  check(e('voiceDuck').checked === true, 'Mac auto-mute during listening defaults on');
  e('continuousButton').onclick();
  await tick(20);
  check(processor && typeof processor.onaudioprocess === 'function', 'continuous mode starts microphone capture');
  check(e('continuousButton').textContent.includes('结束持续语音'), 'continuous button shows its stop action');
  check(e('voiceButton').disabled === true, 'one-shot microphone button is disabled while continuous');
  const firstProcessor = processor;
  await speakAndSilence();
  check(sent.filter(x => x.op === 'send').length === 1, 'first utterance is automatically transcribed and sent');
  check(requests.some(r => r.url === '/api/ai/listening' && JSON.parse(r.options.body).active === true), 'listening asks Mac to mute for echo avoidance');
  check(requests.some(r => r.url === '/api/ai/listening' && JSON.parse(r.options.body).active === false), 'capture end asks Mac to unmute');
  serverEvent('accepted', 1, ''); serverEvent('done', 2, 'done');
  await tick(5);
  check(timers.size === 1, 'AI completion schedules the next continuous listen');
  runNextTimer();
  await tick(25);
  check(processor && processor !== firstProcessor, 'next continuous capture starts automatically');
  check(e('voiceStatus').textContent.includes('持续聆听'), 'continuous listening status is visible again');
  await speakAndSilence();
  check(sent.filter(x => x.op === 'send').length === 2, 'second utterance is sent without another tap');
  serverEvent('accepted', 1, ''); serverEvent('done', 2, 'done');
  await tick(5);
  e('continuousButton').onclick();
  check(e('voiceStatus').textContent.includes('持续语音已关闭'), 'stop button ends continuous mode');
  check(!e('continuousButton').textContent.includes('结束持续语音'), 'continuous button returns to its start label');
  check(timers.size === 0, 'stopping continuous mode cancels the pending auto-restart');
  gameBlocked = true; processor = null;
  e('continuousButton').onclick();
  await tick(20);
  check(e('voiceStatus').textContent.includes('游戏模式中已关闭语音模型'), 'game mode refuses continuous voice before the microphone starts');
  check(processor === null && !e('continuousButton').textContent.includes('结束持续语音'), 'game mode leaves continuous mode off');
  e('voiceButton').onclick();
  await tick(20);
  check(e('voiceStatus').textContent.includes('游戏模式中已关闭语音模型'), 'game mode refuses one-shot voice before the microphone starts');
  gameBlocked = false; muteFailed = true; processor = null;
  e('voiceButton').onclick();
  await tick(20);
  check(e('voiceStatus').textContent.includes('已停止语音以免录到外放声'), 'failed Mac auto-mute fails closed instead of recording un-muted audio');
  check(processor === null, 'failed auto-mute never starts the microphone graph');
  print('CONTINUOUS-JS-PASS');
})().catch(error => { print('FAIL '+error.stack); throw error; });
