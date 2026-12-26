// Exercises the /ai page on a plaintext LAN origin (window.isSecureContext=false).
// Browsers do not expose microphone capture there; the page must say HTTPS is required
// instead of blaming an unsupported browser. Run with macOS jsc from MacTheater.
const page = readFile('Sources/M14Ops/Remote/RemoteAIPage.swift').split('<script>')[1].split('</script>')[0];
const elements = {}, timers = [];
const document = {getElementById(id){return elements[id] ||= {value:'',textContent:'',checked:false,hidden:true,disabled:false}}};
const location = {protocol:'http:',host:'192.0.2.110:48808'};
const window = {addEventListener(){},isSecureContext:false,AudioContext:function(){}};
const navigator = {mediaDevices:{getUserMedia(){micCalls++;return Promise.reject(new Error('must not ask for the microphone'))}}};
let micCalls = 0;
const localStorage = {getItem(){return null}, setItem(){}};
const crypto = {randomUUID(){return 'aabb'}};
function setTimeout(fn){timers.push(fn);return timers.length}
function clearTimeout(){}
class WebSocket { constructor(url){this.url=url;this.readyState=0} send(){} }
function check(ok, label){if(!ok)throw Error(label);print('PASS '+label)}
new Function('document','location','crypto','window','navigator','localStorage','setTimeout','clearTimeout','WebSocket',page)(
  document,location,crypto,window,navigator,localStorage,setTimeout,clearTimeout,WebSocket);
const e = id => document.getElementById(id);
const initial = e('voiceStatus').textContent;
check(window.isSecureContext === false, 'test is on an insecure context');
check(initial.includes('HTTPS') && initial.includes('使用 HTTPS 证书'), 'page explains HTTPS is required before any click');
check(!initial.includes('不支持网页录音'), 'insecure context is not misreported as unsupported browser');
e('voiceButton').onclick();
check(e('voiceStatus').textContent.includes('HTTPS'), 'voice click keeps the actionable HTTPS message');
check(micCalls === 0, 'no hidden microphone request in an insecure context');
e('continuousButton').onclick();
check(e('voiceStatus').textContent.includes('HTTPS'), 'continuous click also explains HTTPS is required');
check(!e('continuousButton').textContent.includes('结束持续语音'), 'continuous mode does not get stuck on in an insecure context');
check(micCalls === 0, 'continuous mode does not request the microphone in an insecure context');
print('INSECURE-JS-PASS');
