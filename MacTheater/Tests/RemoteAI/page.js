// Run with macOS jsc from MacTheater. Test the embedded JavaScript, not a copy.
const page = readFile('Sources/M14Ops/Remote/RemoteAIPage.swift').split('<script>')[1].split('</script>')[0];
const elements = {}, sent = [], sockets = [], timers = [];
const document = {getElementById(id){return elements[id] ||= {value:'',textContent:'',checked:false,hidden:true}}};
const location = {protocol:'https:',host:'test.invalid:48808'};
const crypto = {randomUUID(){return 'aabb'}};
const window = {addEventListener(){},isSecureContext:true};
const navigator = {};
const remembered = {};
const localStorage = {getItem(k){return Object.prototype.hasOwnProperty.call(remembered,k)?remembered[k]:null}, setItem(k,v){remembered[k]=String(v)}};
function setTimeout(fn){timers.push(fn);return timers.length}
function clearTimeout(){}
class WebSocket {
 constructor(url){this.url=url;this.readyState=1;sockets.push(this)}
 send(text){sent.push(JSON.parse(text))}
}
function check(ok, label){if(!ok)throw Error(label);print('PASS '+label)}
new Function('document','location','crypto','window','navigator','localStorage','setTimeout','clearTimeout','WebSocket',page)(document,location,crypto,window,navigator,localStorage,setTimeout,clearTimeout,WebSocket);
let socket=sockets[0];socket.onopen();
check(socket.url==='wss://test.invalid:48808/api/ai/ws','WSS only');
const e=id=>document.getElementById(id);
check(e('consent').checked===true,'send consent defaults on');
e('query').value='播放';e('consent').checked=false;e('consent').onchange();e('ask').onsubmit({preventDefault(){}});check(sent.length===0&&remembered['mt.ai.sendAllowed']==='0','turning consent off blocks sends and is remembered');
e('consent').checked=true;e('consent').onchange();e('ask').onsubmit({preventDefault(){}});check(sent.length===1&&e('consent').checked===true&&remembered['mt.ai.sendAllowed']==='1','persistent consent does not reset after a send');
function receive(kind,seq,text,approval){socket.onmessage({data:JSON.stringify({request:'AABB',kind,seq,text,approval})})}
receive('accepted',1,'');receive('delta',2,'<em>text</em>');receive('delta',2,'twice');
check(e('answer').textContent==='<em>text</em>','literal text, duplicate ignored');
socket.readyState=3;socket.onclose({code:1001});timers.shift()();socket=sockets[1];socket.onopen();
check(sent[1].op==='resume'&&sent[1].after===2&&sent.length===2,'reconnect resumes instead of resending');
receive('approval',3,'https://test.invalid','token');e('allow').onclick();e('allow').onclick();
check(sent.length===3&&sent[2].op==='decide'&&sent[2].approval==='token','approval only once');
receive('result',4,'verified');receive('done',5,'done');
check(!e('send').disabled&&e('cancel').disabled&&e('results').textContent==='verified\n','terminal state and readback');
check(typeof e('voiceButton').onclick==='function'&&typeof e('voiceCancel').onclick==='function','voice controls wired');
e('consent').checked=false;e('consent').onchange();e('voiceButton').onclick();
check(e('voiceStatus').textContent.includes('请先勾选'),'voice uses the same persistent send consent');
e('consent').checked=true;e('consent').onchange();e('voiceButton').onclick();
check(e('voiceStatus').textContent.includes('不支持网页录音'),'voice reports an unsupported browser without pretending to record');
