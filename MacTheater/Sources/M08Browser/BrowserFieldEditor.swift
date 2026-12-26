// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M08 · 仅处理显式点按的文本框；令牌和 DOM 引用保存在独立脚本世界。
import WebKit

@MainActor final class BrowserFieldEditor: NSObject, WKScriptMessageHandler {
    typealias Request = (WKFrameInfo, String, String, String, Bool) -> Void
    private static let channel = "mtFieldTap"
    private static let world = WKContentWorld.world(name: "MacTheater.FieldEditor")
    private weak var web: WKWebView?
    private struct Activation { let point: CGPoint; let url: URL?; let expiry: TimeInterval }
    private var activations: [Activation] = []
    var onRequest: Request?
    var onUnsupported: (() -> Void)?
    /// Unity 风格画布输入框获得焦点时自动呼出画布键盘；不携带也不读取字段内容。
    var onCanvasFocus: (() -> Void)?

    init(_ web: WKWebView) {
        self.web = web; super.init()
        let bridge = web.configuration.userContentController
        bridge.add(self, contentWorld: Self.world, name: Self.channel)
        installScript()
    }
    func installScript() { web?.configuration.userContentController.addUserScript(WKUserScript(source:Self.script, injectionTime:.atDocumentStart, forMainFrameOnly:false, in:Self.world)) }
    func close() { web?.configuration.userContentController.removeScriptMessageHandler(forName:Self.channel, contentWorld:Self.world); onRequest=nil; onUnsupported=nil; onCanvasFocus=nil }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === web, let value = message.body as? [String:String] else { return }
        if value["kind"] == "unsupported" { onUnsupported?(); return }
        if value["kind"] == "canvasFocus" { onCanvasFocus?(); return }
        if value["kind"] == "nativeCandidate", let id = value["id"], UUID(uuidString: id) != nil,
           let x = value["x"].flatMap(Double.init), let y = value["y"].flatMap(Double.init) {
            let now = ProcessInfo.processInfo.systemUptime
            activations.removeAll { $0.expiry < now }
            guard let index = activations.firstIndex(where: {
                $0.url == web?.url && abs($0.point.x - x) <= 2 && abs($0.point.y - y) <= 2
            }) else { return }
            activations.remove(at: index)
            web?.callAsyncJavaScript("return window.mtEditor?.acceptNative(id)", arguments: ["id": id],
                                     in: message.frameInfo, in: Self.world, completionHandler: nil)
            return
        }
        guard let token=value["token"], UUID(uuidString:token) != nil, let label=value["label"], let initial=value["initial"] else { return }
        let secure = value["kind"] == "password"
        onRequest?(message.frameInfo,token,secure ? "输入网页密码" : label,secure ? "" : initial,secure)
    }
    func run(_ body: String, frame: WKFrameInfo?, args: [String:Any]) async -> String? {
        guard let web else { return nil }
        return await WKWebEngine.boundedCall(web, body: body, arguments: args, frame: frame, world: Self.world)
    }
    /// The renderer identifies the actual native click target. Only an A press at that
    /// location authorizes the isolated editor to read that field and show the dock.
    func authorizeNativeTap(at point: CGPoint) {
        let now = ProcessInfo.processInfo.systemUptime
        activations.removeAll { $0.expiry < now }
        if activations.count >= 8 { activations.removeFirst() }
        activations.append(.init(point: point, url: web?.url, expiry: now + 0.8))
    }
    func invalidateNativeTaps() { activations.removeAll() }

    /// The dock stays key. Dispatch locally to the focused canvas document without
    /// changing key windows, moving the system pointer, or reading field contents.
    ///
    /// - Note: 光标落在网页 `input`/`textarea` 上时按当前选区退格并派发 `input`；
    ///   只在本机页面内计算新值，不把账号或密码内容返回给原生层。
    func canvasBackspace() {
        web?.evaluateJavaScript(Self.canvasBackspaceScript, in: nil, in: Self.world) { _ in }
    }

    /// Let the page re-arm focus-driven canvas keyboards once the dock has closed.
    func noteKeyboardSessionEnded() {
        web?.evaluateJavaScript("window.mtEditor?.sessionEnded?.(); 'ok'", in: nil, in: Self.world) { _ in }
    }

    static let canvasBackspaceScript = #"""
    (() => {
      let doc = document, target = doc.activeElement;
      for (let depth = 0; depth < 8 && target?.matches?.('iframe,frame'); ++depth) {
        try { const child = target.contentDocument; if (!child) return 'none'; doc = child; target = doc.activeElement; }
        catch (_) { return 'none'; }
      }
      if (target && (target.isContentEditable || target.matches?.('input,textarea'))) {
        if (target.isContentEditable) {
          // Prefer WebKit's editing command so beforeinput/undo still run; fall back to
          // deleting a real selection when the dock owns key status.
          try { if (doc.execCommand('delete')) return 'editor'; } catch (_) { }
          const selection = doc.getSelection?.();
          if (selection && !selection.isCollapsed && selection.rangeCount) {
            selection.deleteFromDocument();
            return 'editor';
          }
          return 'none';
        }
        const start = target.selectionStart, end = target.selectionEnd;
        if (typeof start !== 'number' || typeof end !== 'number') return 'none';
        const from = start === end ? start - 1 : start;
        if (from < 0) return 'none';
        const value = target.value ?? '';
        const next = value.slice(0, from) + value.slice(end);
        const proto = target.tagName === 'INPUT' ? HTMLInputElement.prototype : HTMLTextAreaElement.prototype;
        const descriptor = Object.getOwnPropertyDescriptor(proto, 'value');
        if (descriptor?.set) descriptor.set.call(target, next); else target.value = next;
        try { target.setSelectionRange(from, from); } catch (_) { }
        try {
          target.dispatchEvent(new InputEvent('input', {
            bubbles: true, composed: true, inputType: 'deleteContentBackward', data: null
          }));
        } catch (_) { }
        return 'field';
      }
      if (!target || target.matches?.('select,iframe,frame')) return 'none';
      const canvas = target.matches?.('canvas') ? target : Array.from(doc.querySelectorAll('canvas')).find(c=>{
        const r=c.getBoundingClientRect(), w=doc.defaultView;
        return r.width>0 && r.height>0 && r.right>0 && r.bottom>0 && r.left<w.innerWidth && r.top<w.innerHeight && w.getComputedStyle(c).visibility==='visible';
      });
      if (!canvas) return 'none';
      const KeyboardEvent = doc.defaultView.KeyboardEvent;
      const options={key:'Backspace',code:'Backspace',keyCode:8,which:8,charCode:0,bubbles:true,cancelable:true,composed:true,view:doc.defaultView};
      const recipient = target === doc.body || target === doc.documentElement ? canvas : target;
      recipient.dispatchEvent(new KeyboardEvent('keydown',options));
      // Unity 的键盘状态按帧轮询；同一任务里立刻 keyup 会被下一个渲染帧错过。
      setTimeout(() => {
        if (recipient.isConnected) recipient.dispatchEvent(new KeyboardEvent('keyup',options));
      }, 90);
      return 'canvas';
    })()
    """#

    static let script = #"""
    (()=>{
      if(window.mtEditor) return;
      const bus=window.webkit.messageHandlers.mtFieldTap; let current=null;
      function inputRoot(el){
        if(!el?.isContentEditable)return el;
        while(el.parentElement?.isContentEditable)el=el.parentElement;
        return el;
      }
      function active(doc){let el=doc.activeElement;while(el?.shadowRoot?.activeElement)el=el.shadowRoot.activeElement;return el;}
      function value(el){return el.isContentEditable?el.innerText:el.value;}
      function eligible(el){return el && !el.disabled && !el.readOnly && (el.isContentEditable || el.tagName==='TEXTAREA' || (el.tagName==='INPUT' && ['text','search','url','email','tel','number','password'].includes(el.type))) && !/(one-time-code|cc-)/i.test(el.autocomplete || '') && (el.type==='password' ? location.protocol==='https:' : !/password/i.test(el.autocomplete || ''));}
      function chain(){let w=window,frames=[];while(w!==w.top){const f=w.frameElement;if(!f)throw 0;frames.push(f);w=w.parent;}return frames;}
      function focused(s){return !!s && !s.invalid && eligible(s.el) && (s.el.type==='password')===s.secure && s.el.isConnected && s.doc===document && active(document)===s.el && s.url===location.href && chain().every(f=>active(f.ownerDocument)===f);}
      function tap(el){if(!eligible(el))return;try{chain()}catch(_){bus.postMessage({kind:'unsupported'});return;}
        const secure=el.type==='password';
        if((!secure && value(el).length>4096) || current)return;el.focus({preventScroll:true});if(active(document)!==el)return;
        const bytes=crypto.getRandomValues(new Uint8Array(16));bytes[6]=(bytes[6]&15)|64;bytes[8]=(bytes[8]&63)|128;
        const h=Array.from(bytes,b=>b.toString(16).padStart(2,'0')).join('');const token=h.slice(0,8)+'-'+h.slice(8,12)+'-'+h.slice(12,16)+'-'+h.slice(16,20)+'-'+h.slice(20);
        const saved=[];function capture(e){for(let n=e;n;n=n.parentElement){if(n.scrollHeight>n.clientHeight || n.scrollWidth>n.clientWidth || n===n.ownerDocument.scrollingElement)saved.push([n,n.scrollLeft,n.scrollTop]);}}
        capture(el);const parents=chain();parents.forEach(capture);const s={el,doc:document,url:location.href,token,saved,secure,initial:secure?null:value(el),invalid:false,cleanups:[]};current=s;
        // 1.3.8：已授权的原生点按（onRequest）会接管 overlay 输入框；标记该字段，
        // 让同一次点按的 focusin 自动呼出路径（canvasFocus）让位，避免一次点按发出两个键盘请求。
        autoState.nativeTap={field:el,until:performance.now()+240};
        // A native key-window transfer is not a DOM focus transfer. Only an actual focusin on a
        // different node invalidates this edit, including a sibling frame in a same-origin ancestor.
        for (const expected of [el,...parents]) { const doc=expected.ownerDocument;const changed=e=>{if(inputRoot(e.composedPath()[0])!==expected)s.invalid=true;};doc.addEventListener('focusin',changed,true);s.cleanups.push(()=>doc.removeEventListener('focusin',changed,true)); }
        bus.postMessage(secure ? {kind:'password',token,label:'',initial:''} : {token,label:(el.getAttribute('aria-label')||el.placeholder||'网页输入').slice(0,60),initial:value(el).slice(0,4096)});
      }
      // Unity WebGL 的文字输入框由游戏创建在画布容器上并在选中时聚焦；它们没有页面表单，
      // 控制器点按的命中结果可能是画布本身。只在真正的焦点事件后自动呼出画布键盘：
      // 不读取值、不把普通网页输入框升级为影院长键盘，也不越过已打开的长键盘。
      let autoState = { field: null, suppressUntil: 0, nativeTap: null };
      function canvasOverlayField(el){
        if(!el || !/^(INPUT|TEXTAREA)$/.test(el.tagName) || !eligible(el))return false;
        const parent=el.parentElement;
        if(!parent)return false;
        const canvas=parent.tagName==='CANVAS' ? parent : Array.from(parent.children).find(node=>node.tagName==='CANVAS');
        if(!canvas)return false;
        const style=parent.ownerDocument.defaultView.getComputedStyle(el);
        if(style.position!=='absolute' && style.position!=='fixed')return false;
        const rect=canvas.getBoundingClientRect();
        if(!(rect.width>0 && rect.height>0))return false;
        const box=el.getBoundingClientRect();
        return box.left<rect.right && box.right>rect.left && box.top<rect.bottom && box.bottom>rect.top;
      }
      document.addEventListener('focusin', event => {
        if(window!==window.top || current)return;
        const raw=event.composedPath?.()[0] || event.target;
        const el=inputRoot(raw);
        if(!canvasOverlayField(el))return;
        setTimeout(()=>{
          if(current || window!==window.top || performance.now()<autoState.suppressUntil)return;
          if(document.activeElement!==el || autoState.field===el)return;
          // 原生点按（controller A/手机 tap/touchpad click 经 authorizeNativeTap → acceptNative → tap）
          // 会在 click 后走 onRequest；给这条链路留出时间，避免同一次点按里 canvasFocus 先发出
          // 第二个键盘请求。Mac 本机鼠标点击没有原生点按授权，不会被打标记，仍走 canvasFocus。
          const nt=autoState.nativeTap;
          if(nt && nt.field===el && performance.now()<nt.until)return;
          autoState.field=el;
          try{bus.postMessage({kind:'canvasFocus'});}catch(_){ }
        }, 180);
      }, true);
      // 站点档案可在没有 DOM 输入框的画布登录页上识别字段点击；只转发本机自定义事件。
      document.addEventListener('mth-canvas-focus', () => {
        if(current || window!==window.top || performance.now()<autoState.suppressUntil)return;
        try{bus.postMessage({kind:'canvasFocus'});}catch(_){ }
      }, true);
      const nativeCandidates=new Map();
      function nativeCandidate(event){
        if(!event.isTrusted || event.button!==0)return;
        const el=inputRoot(event.composedPath()[0]);
        if(!eligible(el))return;
        let x=event.clientX,y=event.clientY;
        try { for(const f of chain()) {
          const r=f.getBoundingClientRect(), style=f.ownerDocument.defaultView.getComputedStyle(f);
          const sx=f.offsetWidth ? r.width/f.offsetWidth : 1, sy=f.offsetHeight ? r.height/f.offsetHeight : 1;
          x=r.left+sx*(x+f.clientLeft+(parseFloat(style.paddingLeft)||0));
          y=r.top+sy*(y+f.clientTop+(parseFloat(style.paddingTop)||0));
        } } catch (_) { return; }
        const id=crypto.randomUUID?.() || Array.from(crypto.getRandomValues(new Uint8Array(16)), (n,i)=>([4,6,8,10].includes(i)?'-':'')+n.toString(16).padStart(2,'0')).join('');
        if(nativeCandidates.size>=8)nativeCandidates.delete(nativeCandidates.keys().next().value);
        nativeCandidates.set(id,{el,url:location.href});setTimeout(()=>nativeCandidates.delete(id),800);
        bus.postMessage({kind:'nativeCandidate',id,x:String(x),y:String(y)});
      }
      document.addEventListener('click', nativeCandidate, true);
      window.mtEditor={acceptNative(id){const candidate=nativeCandidates.get(id);nativeCandidates.delete(id);
         if(candidate?.url===location.href && candidate.el.isConnected && active(document)===candidate.el)tap(candidate.el);
         return 'ok';}, reveal(t){const s=current;if(s?.token!==t || !focused(s))return 'stale'; chain().reverse().forEach(f=>f.scrollIntoView({block:'center',behavior:'instant'}));s.el.scrollIntoView({block:'center',inline:'nearest',behavior:'instant'});const r=s.el.getBoundingClientRect();return r.bottom>0 && r.top>=0 && r.bottom<=innerHeight && r.right>0 && r.left<innerWidth ? 'ok':'obscured';},
        finish(t,v,submit){const s=current;if(s?.token!==t)return 'stale';current=null;let ok=false;
          try{if(typeof v==='string' && focused(s) && (s.secure || value(s.el)===s.initial)){const e=s.el;
           if(e.isContentEditable){
             // Use WebKit's native editing command instead of innerHTML/textContent replacement:
             // respects beforeinput, editor models and undo. Never submit a comment implicitly.
             const selection=e.getRootNode().getSelection?.() || getSelection();const range=document.createRange();range.selectNodeContents(e);selection.removeAllRanges();selection.addRange(range);
             ok=document.execCommand(v?'insertText':'delete',false,v);
             if(!ok && focused(s) && value(e)===s.initial){
               // A WebKit view which lost key status to the dock may reject native editing commands.
               // Give the site a cancellable beforeinput, then insert a text node (never markup).
               const opts={bubbles:true,composed:true,inputType:'insertReplacementText',data:v};
               if(!e.dispatchEvent(new InputEvent('beforeinput',{...opts,cancelable:true})) || !focused(s))return 'cancel';
               e.replaceChildren(document.createTextNode(v));e.dispatchEvent(new InputEvent('input',opts));ok=true;
             }
             return ok?'ok':'cancel';
           }
           const proto=e.tagName==='INPUT'?HTMLInputElement.prototype:HTMLTextAreaElement.prototype;Object.getOwnPropertyDescriptor(proto,'value').set.call(e,v);e.dispatchEvent(new Event('input',{bubbles:true}));e.dispatchEvent(new Event('change',{bubbles:true}));
          const fields=e.form?e.form.querySelectorAll('input:not([type=hidden]),textarea').length:document.querySelectorAll('input:not([type=hidden]),textarea').length;
          const autoSubmit=(e.type==='search'||e.type==='password'||fields<=1);
          if(submit && autoSubmit && focused(s) && e.tagName==='INPUT'){e.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',code:'Enter',bubbles:true,cancelable:true}));}
          ok=true;}}
          finally{for(const clear of s.cleanups)clear();for(const [n,x,y] of s.saved.reverse())if(n.isConnected)n.scrollTo({left:x,top:y,behavior:'instant'});}return ok?'ok':'cancel';},
        sessionEnded(){autoState.field=null;autoState.nativeTap=null;autoState.suppressUntil=performance.now()+1200;}};
    })();
    """#
}
