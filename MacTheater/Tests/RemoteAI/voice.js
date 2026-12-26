// Exercises the /ai page's voice path with a fake AudioContext and fetch. Run with macOS jsc.
const page = readFile('Sources/M14Ops/Remote/RemoteAIPage.swift').split('<script>')[1].split('</script>')[0];
const elements = {}, sent = [], sockets = [], timers = [];
const document = {getElementById(id){return elements[id] ||= {value:'',textContent:'',checked:false,hidden:true,disabled:false}}};
const location = {protocol:'https:',host:'test.invalid:48808'};
let uuid = 0; const crypto = {randomUUID(){return 'voice-' + (++uuid)}};
const window = {addEventListener(){},isSecureContext:true};
function setTimeout(fn){timers.push(fn);return timers.length}
function clearTimeout(){}
class WebSocket {
  constructor(url){this.url=url;this.readyState=1;sockets.push(this)}
  send(text){sent.push(JSON.parse(text))}
}
let processor = null, fetched = null; const requests = [];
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
const fetch = (url, options) => {
  fetched = {url, options};
  requests.push(fetched);
  if (url === '/api/ai/listening') return Promise.resolve({ok:true,status:200,json:()=>Promise.resolve({ok:true,muted:true})});
  return Promise.resolve({ok:true,status:200,json:()=>Promise.resolve({text:'暂停播放'})});
};
function check(ok, label){if(!ok)throw Error(label);print('PASS '+label)}
const tick = async (n=8) => { for(let i=0;i<n;i++) await Promise.resolve(); };
new Function('document','location','crypto','window','navigator','fetch','Blob','setTimeout','clearTimeout','WebSocket',page)(
  document,location,crypto,window,navigator,fetch,FakeBlob,setTimeout,clearTimeout,WebSocket);
const e=id=>document.getElementById(id);
const socket=sockets[0]; socket.onopen();

(async () => {
  await tick();
  check(e('consent').checked===true,'send consent defaults on without a click');
  check(e('voiceDuck').checked===true,'Mac echo-duck defaults on');
  e('voiceButton').onclick();
  await tick(12);
  check(processor && typeof processor.onaudioprocess==='function','fake microphone capture started');
  const loud = new Float32Array(4096); loud.fill(0.2);
  processor.onaudioprocess({inputBuffer:{getChannelData(){return loud}}});
  check(e('voiceStatus').textContent.includes('正在聆听'),'listening status is visible');
  const silence = new Float32Array(4096);
  for(let i=0;i<5;i++){
    if(!processor.onaudioprocess)break;
    processor.onaudioprocess({inputBuffer:{getChannelData(){return silence}}});
  }
  await tick(20);
  check(fetched && fetched.url==='/api/ai/voice' && fetched.options.method==='POST','silence ended the turn and uploaded to the local voice route');
  check(fetched.options.headers['Content-Type']==='audio/wav','upload is WAV');
  const body = fetched.options.body;
  const view = new DataView(body.parts[0]);
  check(String.fromCharCode(view.getUint8(0),view.getUint8(1),view.getUint8(2),view.getUint8(3))==='RIFF','x');
  check(view.getUint32(24,true)===16000 && view.getUint16(22,true)===1 && view.getUint16(34,true)===16,'WAV is 16kHz mono 16-bit PCM');
  check(e('query').value==='暂停播放','transcript is put into the command box');
  const last=sent[sent.length-1];
  check(last && last.op==='send' && last.text==='暂停播放' && last.consent===true,'transcript is sent to the existing AI turn protocol');
  check(e('consent').checked===true,'persistent consent stays on after sending');
  check(requests.some(r=>r.url==='/api/ai/listening'&&JSON.parse(r.options.body).active===true),'voice asks Mac to mute while listening');
  check(requests.some(r=>r.url==='/api/ai/listening'&&JSON.parse(r.options.body).active===false),'capture end asks Mac to unmute');
  print('VOICE-JS-PASS');
})().catch(error => { print('FAIL '+error.stack); throw error; });
