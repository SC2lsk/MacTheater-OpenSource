// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Embedded so the remote service does not require a Package.swift resource change.
public enum CinemaRemotePage {
    public static let html = #"""
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover,user-scalable=no">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
<meta name="theme-color" content="#071016">
<title>MacTheater 遥控</title>
<style>
:root{color-scheme:dark;--bg:#071016;--panel:#111e27;--line:#2a3d49;--mint:#71f0c2;--muted:#93a8b4;--danger:#ff8c86}
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
html,body{margin:0;width:100%;height:100%;overflow:hidden;background:#000;color:#fff;font:16px -apple-system,BlinkMacSystemFont,"PingFang SC",sans-serif;overscroll-behavior:none}
button,input{font:inherit}
button{color:inherit;border:1px solid var(--line);background:var(--panel);border-radius:14px;min-height:48px;padding:10px 14px;touch-action:manipulation}
button:active{background:#244253;transform:scale(.98)}
button.primary{background:var(--mint);color:#06231a;border-color:var(--mint);font-weight:700}
button.on{border-color:var(--mint);color:var(--mint)}
input{min-width:0;width:100%;min-height:50px;border-radius:12px;border:1px solid var(--line);background:#081219;color:#fff;padding:10px 12px}
.muted{color:var(--muted)}
.hidden{display:none!important}
.screen{position:fixed;inset:0;display:flex;flex-direction:column;padding:env(safe-area-inset-top) env(safe-area-inset-right) env(safe-area-inset-bottom) env(safe-area-inset-left);background:var(--bg)}
#pair{height:100%;display:grid;place-items:center;padding:24px;overflow:auto}
.card{width:min(440px,100%);padding:26px;border:1px solid var(--line);border-radius:22px;background:var(--panel)}
h1{font-size:26px;margin:0 0 8px}
p{line-height:1.55}
.row{display:flex;gap:8px;align-items:center}
.grow{flex:1;min-width:0}
.notice{min-height:20px;font-size:13px;color:var(--danger);margin:8px 0 0}

/* 1.3.6：投射画面在最上层，下方为遥控器。--app-h 跟随 visualViewport，键盘弹起时不遮输入框。 */
#remote{position:fixed;left:0;right:0;top:var(--app-top,0px);bottom:auto;height:var(--app-h,100dvh);display:flex;flex-direction:column;padding:0;background:#000;overflow:hidden}
#stage{position:relative;flex:0 0 auto;width:100%;height:min(56.25vw,calc(var(--app-h,100dvh)*.42));background:#000;overflow:hidden;touch-action:none;user-select:none;-webkit-user-select:none;-webkit-touch-callout:none}
#remote.typing #stage{height:min(56.25vw,calc(var(--app-h,100dvh)*.25))}
#stage video,#stage img{position:absolute;inset:0;width:100%;height:100%;object-fit:contain;display:block;background:#000;pointer-events:none;-webkit-user-drag:none;user-select:none;-webkit-user-select:none;-webkit-touch-callout:none}
#stage,#stage *{touch-action:none}
#stage .empty{position:absolute;inset:0;display:grid;place-items:center;color:var(--muted);padding:30px;text-align:center;pointer-events:none;z-index:1}
.ripple{position:absolute;width:46px;height:46px;margin:-23px 0 0 -23px;border-radius:50%;border:2px solid rgba(255,255,255,.9);background:rgba(255,255,255,.18);pointer-events:none;z-index:3;display:none}
.ripple.show{display:block;animation:mt-ripple .32s ease-out}
@keyframes mt-ripple{0%{transform:scale(.35);opacity:.95}100%{transform:scale(1.45);opacity:0}}
.statusbar{position:fixed;left:0;right:0;top:0;z-index:30;display:flex;justify-content:center;padding:calc(env(safe-area-inset-top) + 8px) 12px 6px;pointer-events:none}
.statusbar .badge,#status{display:block;max-width:min(92vw,520px);padding:6px 12px;border-radius:999px;border:1px solid rgba(255,255,255,.2);background:rgba(7,16,22,.88);color:#eaf2f6;font-size:12px;line-height:1.35;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;box-shadow:0 2px 12px rgba(0,0,0,.35)}
#assist{position:fixed;right:calc(10px + env(safe-area-inset-right));top:calc(min(56.25vw,calc(var(--app-h,100dvh)*.42)) / 2 - 23px);z-index:40;width:46px;height:46px;min-height:0;padding:0;border-radius:50%;border:1px solid rgba(255,255,255,.42);background:rgba(255,255,255,.2);opacity:.55;display:flex;align-items:center;justify-content:center;box-shadow:0 2px 10px rgba(0,0,0,.35);backdrop-filter:blur(6px);-webkit-backdrop-filter:blur(6px);touch-action:none;user-select:none;-webkit-user-select:none;-webkit-touch-callout:none;transition:opacity .15s ease,background .15s ease}
#remote.typing #assist{top:calc(min(56.25vw,calc(var(--app-h,100dvh)*.25)) / 2 - 23px)}
#remote.fullscreen #assist{top:calc(50% - 23px)}
#assist:active{opacity:.85;background:rgba(255,255,255,.3);transform:none}
.assist-dot{width:16px;height:16px;border-radius:50%;background:rgba(255,255,255,.9);box-shadow:0 0 0 4px rgba(255,255,255,.18);pointer-events:none}
#exitFull{position:fixed;top:calc(env(safe-area-inset-top) + 8px);right:calc(10px + env(safe-area-inset-right));z-index:50;width:44px;height:44px;min-height:0;padding:0;border-radius:50%;border:1px solid rgba(255,255,255,.4);background:rgba(7,16,22,.72);color:#fff;display:flex;align-items:center;justify-content:center;box-shadow:0 2px 12px rgba(0,0,0,.4);backdrop-filter:blur(8px);-webkit-backdrop-filter:blur(8px)}
#exitFull:active{background:rgba(36,66,83,.9);transform:scale(.96)}
#exitFull svg{width:22px;height:22px;pointer-events:none}

/* 遥控区：手柄/触摸板 + 贴底键位条与文字输入；内容超出时可纵向滚动。 */
#remotePanel{flex:1 1 auto;min-height:0;display:flex;flex-direction:column;overflow-y:auto;overscroll-behavior:contain;-webkit-overflow-scrolling:touch;scrollbar-width:none;-ms-overflow-style:none;background:var(--bg);border-top:1px solid var(--line);padding:6px calc(8px + env(safe-area-inset-right)) 0 calc(8px + env(safe-area-inset-left))}
#remotePanel::-webkit-scrollbar{display:none;width:0;height:0}
.panel-foot{position:sticky;bottom:0;z-index:4;flex:0 0 auto;margin:0 calc(-8px - env(safe-area-inset-right)) 0 calc(-8px - env(safe-area-inset-left));padding:6px calc(8px + env(safe-area-inset-right)) calc(6px + env(safe-area-inset-bottom)) calc(8px + env(safe-area-inset-left));background:linear-gradient(180deg,rgba(7,16,22,.94),var(--bg) 34%);border-top:1px solid var(--line);box-shadow:0 -8px 18px rgba(0,0,0,.35)}

/* Xbox 手柄（内联 SVG 外壳 + CSS 按键；无中文可见文字） */
#gamepad{flex:1 0 auto;display:flex;align-items:center;justify-content:center;padding:4px 0 8px}
.pad{position:relative;width:100%;max-width:440px;aspect-ratio:460/330;margin:0 auto;touch-action:pan-y}
.pad-shell{position:absolute;inset:0;width:100%;height:100%;pointer-events:none;filter:drop-shadow(0 10px 16px rgba(0,0,0,.55))}
.pad button{position:absolute;min-height:0;min-width:0;padding:0;border:0;border-radius:0;background:none;box-shadow:none;color:#eaf2f6;display:flex;align-items:center;justify-content:center;font-weight:700;line-height:1;letter-spacing:.02em;touch-action:manipulation}
.pad button:active,.pad button.pressed{transform:scale(.94)}
.pad button svg{pointer-events:none}
#gpLT,#gpRT{top:3.03%;width:16.522%;height:16.97%;border-radius:36% 36% 42% 42% / 46%;background:linear-gradient(180deg,#42535f,#1b2830);border:1px solid #5a6f7c;color:#c9d9e1;font-size:clamp(9px,2.5vw,13px);box-shadow:inset 0 1px 0 rgba(255,255,255,.2),0 3px 6px rgba(0,0,0,.5)}
#gpLT{left:9.565%}
#gpRT{left:75.652%}
#gpLB,#gpRB{top:3.03%;width:16.957%;height:16.97%;border-radius:11px 11px 16px 16px;background:linear-gradient(180deg,#50646f,#263640);border:1px solid #6c8391;color:#d7e5ec;font-size:clamp(9px,2.5vw,13px);box-shadow:inset 0 1px 0 rgba(255,255,255,.22),0 3px 6px rgba(0,0,0,.45)}
#gpLB{left:26.957%}
#gpRB{left:57.826%}
#gpLogo{left:44.783%;top:7.273%;width:12.174%;height:16.97%;border-radius:50%;background:radial-gradient(circle at 36% 28%,#f2fbf7,#93c2b2 28%,#2f7d63 72%,#163b2d);border:1px solid rgba(255,255,255,.42);color:#fff;box-shadow:0 2px 8px rgba(0,0,0,.55),inset 0 1px 0 rgba(255,255,255,.45)}
#gpLogo svg{width:64%;height:64%}
#gpView,#gpMenu{left:44.783%;width:12.174%;height:16.97%;border-radius:50%;background:radial-gradient(circle at 36% 28%,#3e505c,#1a262e);border:1px solid #566b78;color:#d9e7ee;box-shadow:0 2px 5px rgba(0,0,0,.45),inset 0 1px 0 rgba(255,255,255,.16)}
#gpView{top:26.667%}
#gpMenu{top:46.061%}
#gpView svg,#gpMenu svg{width:54%;height:54%;fill:none;stroke:currentColor;stroke-width:2;stroke-linecap:round;stroke-linejoin:round}
#gpLeftStick,#gpRightStick{position:absolute;border-radius:50%;background:radial-gradient(circle at 50% 42%,#2b3c46,#0b141a 74%);border:1px solid #40545f;box-shadow:inset 0 3px 8px rgba(0,0,0,.72),0 2px 6px rgba(0,0,0,.42);touch-action:none;user-select:none;-webkit-user-select:none}
#gpLeftStick{left:14.783%;top:24.848%;width:16.522%;height:23.03%}
#gpRightStick{left:70.87%;top:73.333%;width:14.783%;height:20.606%;pointer-events:none}
.pad-stick .stick-cap{position:absolute;left:16%;top:16%;width:68%;height:68%;border-radius:50%;background:radial-gradient(circle at 36% 28%,#8ea4b1,#364a55 58%,#18242b);border:1px solid rgba(255,255,255,.22);box-shadow:0 2px 5px rgba(0,0,0,.6),inset 0 1px 0 rgba(255,255,255,.28);transform:translate(var(--sx,0px),var(--sy,0px));transition:transform .05s linear}
#gpLeftStick:active .stick-cap{transition:none}
#gpDpad{position:absolute;left:10.87%;top:48.485%;width:36.522%;height:50.909%;display:grid;grid-template-columns:repeat(3,1fr);grid-template-rows:repeat(3,1fr);gap:2px}
#gpDpad button{position:relative;width:100%;height:100%;border-radius:12px;background:linear-gradient(180deg,#31424d,#16222a);border:1px solid #4d626f;color:#d3e2e9;box-shadow:0 2px 4px rgba(0,0,0,.42),inset 0 1px 0 rgba(255,255,255,.13)}
#gpDpad button svg{width:44%;height:44%}
#gpDpadUp{grid-area:1/2}
#gpDpadLeft{grid-area:2/1}
#gpDpadRight{grid-area:2/3}
#gpDpadDown{grid-area:3/2}
.dpad-hub{grid-area:2/2;display:flex;align-items:center;justify-content:center;pointer-events:none}
.dpad-hub::after{content:"";width:44%;height:44%;border-radius:50%;background:radial-gradient(circle at 36% 30%,#3d515d,#0f191f);box-shadow:inset 0 1px 2px rgba(0,0,0,.65)}
.abxy{position:absolute;left:58.696%;top:20%;width:36.522%;height:50.909%;display:grid;grid-template-columns:repeat(3,1fr);grid-template-rows:repeat(3,1fr);pointer-events:none}
.abxy button{position:relative;width:100%;height:100%;border-radius:50%;border:1px solid rgba(255,255,255,.38);display:flex;align-items:center;justify-content:center;font-size:clamp(13px,4vw,20px);pointer-events:auto;box-shadow:0 3px 6px rgba(0,0,0,.48),inset 0 1px 0 rgba(255,255,255,.4)}
#gpY{grid-area:1/2;background:radial-gradient(circle at 36% 28%,#ffe873,#d3a40b);color:#2b2200}
#gpX{grid-area:2/1;background:radial-gradient(circle at 36% 28%,#74bcff,#1d6fd6);color:#04182e}
#gpB{grid-area:2/3;background:radial-gradient(circle at 36% 28%,#ff817a,#cc2e2d);color:#2b0606}
#gpA{grid-area:3/2;background:radial-gradient(circle at 36% 28%,#9ae864,#3f9a12);color:#08240b}

/* 触摸板 + 右侧上下滚动摇杆（仅浏览器模式；1.3.7） */
#touchpadWrap{flex:1 1 auto;display:flex;gap:8px;align-items:stretch;min-height:150px;padding:2px 0 8px}
#touchpad{position:relative;flex:1 1 auto;min-width:0;min-height:150px;border-radius:20px;border:1px solid #2f4553;background:radial-gradient(120% 90% at 50% 0%,#1a2b36 0%,#0e1a22 55%,#0a1319 100%);box-shadow:inset 0 2px 18px rgba(0,0,0,.55),inset 0 1px 0 rgba(255,255,255,.06);overflow:hidden;touch-action:none;user-select:none;-webkit-user-select:none;-webkit-touch-callout:none;display:flex;align-items:center;justify-content:center;transition:border-color .12s ease,background .12s ease,box-shadow .12s ease}
#touchpad.touching{border-color:rgba(113,240,194,.55);background:radial-gradient(120% 90% at 50% 0%,#203744 0%,#10202a 55%,#0b151c 100%)}
#touchpad.tapped{box-shadow:inset 0 0 0 2px rgba(113,240,194,.62),inset 0 2px 18px rgba(0,0,0,.55)}
.tp-hint{width:min(46%,200px);height:auto;color:#8fa9b6;opacity:.22;pointer-events:none}
#scrollStick{flex:0 0 64px;width:64px;position:relative;display:flex;flex-direction:column;align-items:center;justify-content:space-between;padding:6px 0;border-radius:18px;border:1px solid #2f4553;background:radial-gradient(120% 100% at 50% 0%,#172833 0%,#0e1a22 58%,#091218 100%);box-shadow:inset 0 2px 14px rgba(0,0,0,.55),inset 0 1px 0 rgba(255,255,255,.06);overflow:hidden;touch-action:none;user-select:none;-webkit-user-select:none;-webkit-touch-callout:none;transition:border-color .12s ease,background .12s ease}
#scrollStick.active{border-color:rgba(113,240,194,.55);background:radial-gradient(120% 100% at 50% 0%,#1e3743 0%,#10222b 58%,#0b161c 100%)}
#scrollStick.active .ss-arrow{color:var(--mint)}
.ss-arrow{width:16px;height:14px;flex:0 0 14px;color:#8fa9b6;opacity:.85;pointer-events:none;transition:color .12s ease}
.ss-track{position:relative;flex:1 1 auto;width:44px;min-height:60px;margin:4px 0;border-radius:22px;border:1px solid #314855;background:linear-gradient(180deg,#0a1319,#152630 50%,#0a1319);box-shadow:inset 0 2px 8px rgba(0,0,0,.65);touch-action:none}
.ss-knob{position:absolute;left:50%;top:50%;width:44px;height:44px;margin:-22px 0 0 -22px;border-radius:50%;background:radial-gradient(circle at 36% 28%,#a8f7dd,#3fbf95 46%,#1c6e57 100%);border:1px solid rgba(255,255,255,.42);box-shadow:0 3px 8px rgba(0,0,0,.55),inset 0 1px 0 rgba(255,255,255,.5);transform:translateY(0px);pointer-events:none;will-change:transform}
@media(max-width:360px){#scrollStick{flex-basis:56px;width:56px}}

/* 键位条：触摸板模式多 A/B/菜单；系统键两种模式都在；8 个键全部图标/字母、无文字标签 */
#keybar{display:flex;flex-wrap:wrap;gap:5px;align-items:center}
.keygroup{display:flex;gap:5px;flex:1 1 auto;min-width:0;justify-content:center}
.keygroup.hidden{display:none!important}
.keybtn{flex:1 1 0;min-width:38px;max-width:56px;height:42px;min-height:42px;padding:0;border-radius:12px;display:flex;align-items:center;justify-content:center;color:#dbe8ee;background:linear-gradient(180deg,#1b2c37,#101c24);border:1px solid #314855;box-shadow:0 1px 3px rgba(0,0,0,.4),inset 0 1px 0 rgba(255,255,255,.06);font-weight:700;font-size:17px}
.keybtn svg{width:21px;height:21px;fill:none;stroke:currentColor;stroke-width:1.9;stroke-linecap:round;stroke-linejoin:round;pointer-events:none}
.keybtn:active,.keybtn.pressed{background:#244253;transform:scale(.95)}
#keyA{color:#9ae864}
#keyB{color:#ff817a}
#macMute.on,#phoneMute.on{color:var(--mint);border-color:var(--mint);background:#12352e}
#full{color:var(--mint);border-color:rgba(113,240,194,.45)}

/* 文字输入条：两种模式常驻；标准 input（≥16px 防 iOS 放大），图标按钮无文字 */
.text-row{margin-top:6px}
#keyboard{display:flex;align-items:center;gap:6px}
#text{flex:1 1 auto;min-width:0;min-height:46px;height:46px;padding:8px 12px;font-size:17px;line-height:1.2;border-radius:12px;border:1px solid #314855;background:#081219;color:#fff;user-select:text;-webkit-user-select:text}
#text::placeholder{color:#7f95a2}
#text:focus{outline:none;border-color:var(--mint);box-shadow:0 0 0 2px rgba(113,240,194,.18)}
.tbtn{flex:0 0 auto;width:44px;height:46px;min-height:46px;padding:0;border-radius:12px;display:flex;align-items:center;justify-content:center;color:#dbe8ee;background:linear-gradient(180deg,#1b2c37,#101c24);border:1px solid #314855}
.tbtn svg{width:21px;height:21px;fill:none;stroke:currentColor;stroke-width:1.9;stroke-linecap:round;stroke-linejoin:round;pointer-events:none}
.tbtn:active,.tbtn.pressed{background:#244253;transform:scale(.95)}
.tbtn.primary{background:linear-gradient(180deg,#8ff5cf,#5cd8ad);color:#06231a;border-color:#8ff5cf}
.tbtn.primary:active,.tbtn.primary.pressed{background:#5cd8ad}

/* 全屏：隐藏遥控区，画面铺满；竖屏时 CSS 旋转 90° 模拟横屏（宽=innerHeight，高=innerWidth） */
#remote.fullscreen{touch-action:none;overscroll-behavior:none}
#remote.fullscreen #remotePanel,#remote.fullscreen #keybar,#remote.fullscreen #textRow{display:none!important}
#remote.fullscreen #stage{position:fixed;left:0;top:var(--app-top,0px);width:100%;height:var(--app-h,100dvh);z-index:1;background:#000}
#remote.fullscreen.fs-rotated #stage{width:var(--fs-w,100vh);height:var(--fs-h,100vw);left:50%;top:50%;transform:translate(-50%,-50%) rotate(90deg);transform-origin:center center}

@media(max-width:380px){
  #remotePanel{padding-left:6px;padding-right:6px}
  .panel-foot{margin-left:-6px;margin-right:-6px;padding-left:6px;padding-right:6px}
  .keybtn{height:40px;min-height:40px;min-width:36px;font-size:16px}
  #keybar{gap:4px}.keygroup{gap:4px}
  #text{min-height:44px;height:44px;padding:6px 10px}
  .tbtn{width:42px;height:44px;min-height:44px}
}
@media(max-height:520px){
  #remotePanel{padding-top:3px}
  .panel-foot{padding-top:4px}
  #keybar .keybtn{height:38px;min-height:38px}
  .text-row{margin-top:4px}
  #text{min-height:42px;height:42px}
  .tbtn{width:42px;height:42px;min-height:42px}
  #touchpadWrap{min-height:110px;padding-bottom:6px}
  #touchpad{min-height:110px}
  /* 矮高度（如 844×390 非全屏）压缩摇杆上下留白与箭头；ID 选择器确保压过基础 #scrollStick 的 padding。
     JS 几何直接读取 .ss-track 的 bbox，旋钮始终正好贴合轨道（与 padding/箭头实际高度无关）。 */
  #scrollStick{padding:3px 0}
  .ss-arrow{width:14px;height:10px;flex-basis:10px}
  .ss-track{margin:3px 0}
  .statusbar{padding-top:calc(env(safe-area-inset-top) + 4px)}
}
</style>
</head>
<body>
<section id="pair" class="screen"><div class="card"><h1>MacTheater 遥控</h1><p class="muted">请输入影院管理页显示的配对码。配对成功后，这台手机会被保存为受信任设备。</p><div class="row"><input id="code" autocomplete="one-time-code" autocapitalize="off" autocorrect="off" spellcheck="false" maxlength="32" placeholder="配对码（区分大小写）"><button id="pairButton" class="primary">配对</button></div><div class="row" style="margin-top:8px"><input id="deviceName" autocomplete="off" maxlength="60" placeholder="设备名称（可在影院管理中修改）"></div><div id="pairError" class="notice"></div><p class="muted">仅在同一受信任局域网使用。网页不保存密码，也不会读取你的其他网站数据。</p></div></section>
<section id="remote" class="screen hidden">
<div id="gameCover" class="hidden" style="position:fixed;inset:0;z-index:38;background:#0a141e;color:white;display:grid;place-content:center;text-align:center;padding:24px">
<h2>游戏中</h2><p>投屏已暂停。返回影院不会退出游戏。</p>
<button type="button" id="gameReturn" class="primary" aria-label="返回影院，保留游戏">返回影院</button><p id="gameMessage" role="status"></p></div>
<div id="stage" class="stage">
<video id="video" autoplay playsinline muted disableRemotePlayback class="hidden"></video>
<img id="image" class="hidden" alt="影院画面" draggable="false">
<div id="empty" class="empty">等待影院画面…</div>
<div id="ripple" class="ripple hidden"></div>
</div>
<div id="statusbar" class="statusbar hidden"><span id="status" class="badge">连接中</span></div>
<button id="assist" type="button" aria-label="轻点返回，拖动移动"><span class="assist-dot"></span></button>
<button id="exitFull" class="hidden" type="button" aria-label="退出全屏" title="退出全屏"><svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M9 4v5H4M15 4v5h5M9 20v-5H4M15 20v-5h5" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg></button>
<div id="remotePanel" class="remote-panel">
<div id="gamepad" class="gamepad">
<div class="pad">
<svg class="pad-shell" viewBox="0 0 460 330" aria-hidden="true" focusable="false">
<defs>
<linearGradient id="mtPadBody" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#42545f"/><stop offset=".55" stop-color="#27353e"/><stop offset="1" stop-color="#131d24"/></linearGradient>
<linearGradient id="mtPadGrip" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#2d3d47"/><stop offset="1" stop-color="#0c1419"/></linearGradient>
<linearGradient id="mtPadShoulder" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#3b4d58"/><stop offset="1" stop-color="#1c2a32"/></linearGradient>
<radialGradient id="mtPadGlow" cx=".5" cy=".3" r=".7"><stop offset="0" stop-color="#6f8b9a" stop-opacity=".5"/><stop offset="1" stop-color="#6f8b9a" stop-opacity="0"/></radialGradient>
</defs>
<path d="M42 64 C48 42 78 30 120 30 L202 38 L202 76 L54 84 Z" fill="url(#mtPadShoulder)" stroke="#4c626f" stroke-width="1.5"/>
<path d="M418 64 C412 42 382 30 340 30 L262 38 L262 76 L406 84 Z" fill="url(#mtPadShoulder)" stroke="#4c626f" stroke-width="1.5"/>
<path d="M230 22 C194 22 170 30 148 40 C116 52 84 54 66 80 C42 114 26 164 22 214 C18 268 34 322 74 330 C112 338 158 330 180 302 C196 280 208 258 230 252 C234 251 238 251 242 252 C258 258 272 280 288 302 C310 330 356 338 394 330 C434 322 444 268 440 214 C436 164 420 114 396 80 C378 54 346 52 314 40 C292 30 266 22 230 22 Z" fill="url(#mtPadBody)" stroke="#607684" stroke-width="2"/>
<path d="M230 34 C198 34 176 42 156 52 C130 64 106 68 90 90 C72 116 58 160 54 208 C51 254 62 296 88 306 C112 316 140 302 156 278 C172 254 194 244 220 240 C225 239 228 239 230 239 C232 239 235 239 240 240 C266 244 288 254 304 278 C320 302 348 316 372 306 C398 296 409 254 406 208 C402 160 388 116 370 90 C354 68 330 64 304 52 C284 42 262 34 230 34 Z" fill="url(#mtPadGrip)" stroke="#2c3c46" stroke-width="1.5"/>
<ellipse cx="230" cy="150" rx="118" ry="58" fill="url(#mtPadGlow)" opacity=".55"/>
<path d="M98 96 C152 68 308 68 362 96" fill="none" stroke="#8aa4b2" stroke-opacity=".22" stroke-width="2" stroke-linecap="round"/>
</svg>
<button id="gpLT" type="button" aria-label="快退 60 秒" title="快退 60 秒">LT</button>
<button id="gpLB" type="button" aria-label="快退 10 秒" title="快退 10 秒">LB</button>
<button id="gpRB" type="button" aria-label="快进 10 秒" title="快进 10 秒">RB</button>
<button id="gpRT" type="button" aria-label="快进 60 秒" title="快进 60 秒">RT</button>
<button id="gpLogo" type="button" aria-label="打开设置" title="打开设置"><svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><circle cx="12" cy="12" r="9" fill="none" stroke="currentColor" stroke-width="1.4" opacity=".6"/><path d="M7.6 7.6c2.9 2.5 5.9 5.5 8.8 8.8M16.4 7.6c-2.9 2.5-5.9 5.5-8.8 8.8" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round"/></svg></button>
<button id="gpView" type="button" aria-label="播放或暂停" title="播放或暂停"><svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><rect x="3.5" y="7.5" width="11" height="9.5" rx="2"/><rect x="9.5" y="4.5" width="11" height="9.5" rx="2"/></svg></button>
<button id="gpMenu" type="button" aria-label="菜单" title="菜单"><svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M4 7h16M4 12h16M4 17h16"/></svg></button>
<div id="gpLeftStick" class="pad-stick left" aria-label="左摇杆"><span class="stick-cap"></span></div>
<div id="gpRightStick" class="pad-stick right" aria-hidden="true"><span class="stick-cap"></span></div>
<div id="gpDpad">
<button id="gpDpadUp" type="button" aria-label="上" title="上"><svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M6 15l6-6 6 6" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"/></svg></button>
<button id="gpDpadLeft" type="button" aria-label="左" title="左"><svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M15 6l-6 6 6 6" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"/></svg></button>
<span class="dpad-hub" aria-hidden="true"></span>
<button id="gpDpadRight" type="button" aria-label="右" title="右"><svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M9 6l6 6-6 6" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"/></svg></button>
<button id="gpDpadDown" type="button" aria-label="下" title="下"><svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M6 9l6 6 6-6" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"/></svg></button>
</div>
<div class="abxy">
<button id="gpY" type="button" aria-label="Y 音轨" title="音轨">Y</button>
<button id="gpX" type="button" aria-label="X 字幕" title="字幕">X</button>
<button id="gpB" type="button" aria-label="B 返回" title="返回">B</button>
<button id="gpA" type="button" aria-label="A 确认" title="确认">A</button>
</div>
</div>
</div>
<div id="touchpadWrap" class="touchpad-wrap hidden">
<div id="touchpad" class="touchpad" role="application" aria-label="触摸板：单指移动光标，轻点确认，双指滚动">
<svg class="tp-hint" viewBox="0 0 120 84" aria-hidden="true" focusable="false">
<g fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round">
<rect x="36" y="8" width="48" height="68" rx="24"/>
<path d="M60 20v12M54 26l6-6 6 6"/>
<path d="M60 64V52M54 58l6 6 6-6"/>
<circle cx="60" cy="42" r="6" fill="currentColor" stroke="none" opacity=".85"/>
</g>
</svg>
</div>
<div id="scrollStick" class="scroll-stick" role="slider" aria-label="上下滚动" aria-orientation="vertical" aria-valuemin="-1" aria-valuemax="1" aria-valuenow="0">
<svg class="ss-arrow up" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M6 15l6-6 6 6" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"/></svg>
<div class="ss-track"><div id="scrollKnob" class="ss-knob"></div></div>
<svg class="ss-arrow down" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M6 9l6 6 6-6" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"/></svg>
</div>
</div>
<div class="panel-foot">
<div id="keybar" class="keybar">
<div id="touchKeys" class="keygroup hidden">
<button id="keyA" class="keybtn key-a" type="button" aria-label="确认" title="确认">A</button>
<button id="keyB" class="keybtn key-b" type="button" aria-label="返回" title="返回">B</button>
<button id="keyMenu" class="keybtn" type="button" aria-label="菜单" title="菜单"><svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M4 7h16M4 12h16M4 17h16"/></svg></button>
</div>
<div id="sysKeys" class="keygroup">
<button id="volDown" class="keybtn" type="button" aria-label="音量减小" title="音量减小"><svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M4 9.5v5h3.5L12 18V6L7.5 9.5H4z" fill="currentColor" stroke="none"/><path d="M16 12h5"/></svg></button>
<button id="volUp" class="keybtn" type="button" aria-label="音量增大" title="音量增大"><svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M4 9.5v5h3.5L12 18V6L7.5 9.5H4z" fill="currentColor" stroke="none"/><path d="M15.5 12h5M18 9.5v5"/></svg></button>
<button id="macMute" class="keybtn" type="button" aria-label="Mac 静音" title="Mac 静音" aria-pressed="false"><svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><rect x="2.5" y="4" width="19" height="12" rx="2"/><path d="M8.5 20.5h7M12 16v4.5"/><path d="M9.2 9.6v4.8h1.9l2.8 2.1V7.5l-2.8 2.1H9.2z" fill="currentColor" stroke="none"/><path d="M16.3 9.7l3.5 4.6M19.8 9.7l-3.5 4.6"/></svg></button>
<button id="phoneMute" class="keybtn" type="button" aria-label="手机静音" title="手机静音" aria-pressed="false"><svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><rect x="6.5" y="2.5" width="11" height="19" rx="2.5"/><path d="M10.5 18.5h3"/><path d="M9.4 9.8v4.2h1.7l2.4 1.8V8l-2.4 1.8H9.4z" fill="currentColor" stroke="none"/><path d="M12.8 9.7l3.8 4.6M16.6 9.7l-3.8 4.6"/></svg></button>
<button id="full" class="keybtn" type="button" aria-label="全屏" title="全屏"><svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M9 4H4v5M15 4h5v5M9 20H4v-5M15 20h5v-5"/></svg></button>
</div>
</div>
<div id="textRow" class="text-row">
<form id="keyboard" class="keyboard" autocomplete="off">
<input id="text" type="text" autocomplete="off" autocapitalize="off" autocorrect="off" spellcheck="false" enterkeyhint="send" placeholder="输入文字" aria-label="输入文字">
<button id="backspace" class="tbtn" type="button" aria-label="退格" title="退格"><svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M9.5 5H20a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H9.5L3 12l6.5-7z"/><path d="M12.5 9.5l5 5M17.5 9.5l-5 5"/></svg></button>
<button id="submitText" class="tbtn primary" type="submit" aria-label="发送文字" title="发送文字"><svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 19V5M6 11l6-6 6 6"/></svg></button>
<button id="pressEnter" class="tbtn" type="button" aria-label="回车" title="回车"><svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M20 6v7a3 3 0 0 1-3 3H5M9 12l-4 4 4 4"/></svg></button>
</form>
</div>
</div>
</div>
</section>
<script>'use strict';
const $=id=>document.getElementById(id);
const pair=$('pair'),remote=$('remote'),stage=$('stage'),video=$('video'),image=$('image'),empty=$('empty'),statusbar=$('statusbar'),assist=$('assist'),exitFull=$('exitFull'),gamepad=$('gamepad'),touchpadWrap=$('touchpadWrap'),touchpad=$('touchpad'),scrollStick=$('scrollStick'),scrollKnob=$('scrollKnob'),touchKeys=$('touchKeys'),text=$('text'),keyboard=$('keyboard'),ripple=$('ripple'),gpLeftStick=$('gpLeftStick');
const ssTrack=(scrollStick&&typeof scrollStick.querySelector==='function')?scrollStick.querySelector('.ss-track'):null;
const WATCHDOG_MS=8000,MAX_AUTO_RETRIES=2,TAP_PX=8,SWIPE_V_PX=14,SWIPE_H_PX=20,DRAG_PX=8;
const TP_TAP_PX=10,TP_FLUSH_MS=20,TP_MAX_PER_SEC=55,STICK_REPEAT_MS=110,STICK_DEADZONE=.24,ASSIST_DRAG_PX=8,ASSIST_SIZE=46,TEXT_MAX_BYTES=4096;
const SNAPSHOT_SOON_MS=140,SNAPSHOT_MIN_INTERVAL=250;
const SS_DEADZONE=.16,SS_INTERVAL_MS=50,SS_DY=36,SS_KNOB=44;
let socket=null,reconnectTimer=null,reconnectDelay=500,connectTimer=null,snapshotTimer=null,streamMode='snapshot',autoMode=true,lastPlaying=null;
let mediaSource=null,sourceBuffer=null,appendQueue=[],videoObjectURL=null,imageObjectURL=null,wsGeneration=0,currentRecording=null,initKey=null,pendingInitialization=null,lastInit=null,initializing=false,initialized=false,msGeneration=0,sourceOpenTimer=null;
let state=null,authorized=false,requestSequence=0;const pending=new Map();
let manualMode=false,userSnapshot=false,autoDegraded=false,mseFailure=null,autoRetries=0,linkDown=false,stopReason=null,waitingHint=false,freshInitOnly=false,probing=false,notice='',noticeUntil=0;
let lastStreaming=null;
let textFocused=false,composing=false,browserMode=false;
let assistDrag=null,rippleTimer=null;
let scrollPending=0,scrollFlushTimer=null,scrollLastAt=-1e9,scrollWindowStart=0,scrollWindowCount=0;
let snapshotSoonTimer=null,snapshotLastAt=-1e9,snapshotWanted=false,snapshotActive=0,snapshotSeq=0;
let ssPointer=null,ssOffset=0,ssTimer=null;
let pressedBtn=null;
let stick=null,stickDir=null,stickTimer=null,stickErrorReported=false;
let tpPointers=new Map(),tpGesture=null,tpDragging=false,tpMulti=false,tpStartX=0,tpStartY=0,tpLastX=0,tpLastY=0,tpAccX=0,tpAccY=0,tpW=1,tpH=1,tpScrollY=0,tpPendingX=0,tpPendingY=0,tpFlushTimer=null,tpLastCursorAt=-1e9,tpTapTimer=null,tpWindowStart=0,tpWindowCount=0;
let pointers=new Map(),pinch=0,pinchAccumulated=0,lastPinchAt=0,multiEver=false,lastPointerMove=0;

// ---- 通用小工具 ----
// 同时挂 addEventListener 与 DOM0 属性（按同一事件对象去重）：真实浏览器只触发一次，JSC mock 里 dispatch('click') 与 .onclick() 均可用。
function bindEvent(el,type,handler){
  if(!el||typeof el.addEventListener!=='function')return;
  let last=null;
  const run=e=>{if(e&&e===last)return undefined;last=e;return handler(e)};
  el.addEventListener(type,run);
  try{el['on'+type]=run}catch{}
}
function bindClick(el,handler){if(typeof el==='string')el=$(el);bindEvent(el,'click',handler)}
function setCssVar(el,name,value){
  if(!el||!el.style)return;
  try{if(typeof el.style.setProperty==='function')el.style.setProperty(name,value)}catch{}
  try{el.style[name]=value}catch{}
}
function viewportSize(){return {w:window.innerWidth||(document.documentElement&&document.documentElement.clientWidth)||390,h:window.innerHeight||(document.documentElement&&document.documentElement.clientHeight)||844}}
function setEmpty(textValue){empty.textContent=textValue||'等待影院画面…'}

// ---- 配对 / 命令通道 ----
$('deviceName').value=navigator.platform||'手机';
const redeemPair=async()=>{
  const code=$('code').value.trim(),deviceName=$('deviceName').value.trim()||'手机';
  $('pairError').textContent='';
  if(!code)return;
  try{await post('/api/pair/redeem',{nonce:code,deviceName});location.href='/'}catch(e){$('pairError').textContent=e.message}
};
bindClick($('pairButton'),redeemPair);
$('code').addEventListener('keydown',e=>{
  if(e.key!=='Enter')return;
  const button=$('pairButton');
  if(button&&typeof button.click==='function')button.click();
  else if(button&&typeof button.onclick==='function')button.onclick();
});
const suppliedNonce=new URLSearchParams(location.search).get('nonce');
if(suppliedNonce){$('code').value=suppliedNonce;history.replaceState(null,'',location.pathname);setTimeout(redeemPair,0)}
function stopConnection(){
  wsGeneration++;clearTimeout(reconnectTimer);reconnectTimer=null;clearTimeout(connectTimer);connectTimer=null;
  if(socket){try{socket.close()}catch{}socket=null}
  for(const item of pending.values()){clearTimeout(item.timer);item.reject(Error('连接已关闭'))}pending.clear();
  clearInterval(snapshotTimer);snapshotTimer=null;
  resetSnapshotSoon();
}
async function post(path,body){
  const r=await fetch(path,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(body||{})});
  const data=await r.json().catch(()=>({}));
  if(!r.ok){const error=Error(data.error?.message||data.message||('HTTP '+r.status));error.status=r.status;throw error}
  return data.data||data;
}
function sendCommand(command){
  const requestID='r'+(++requestSequence).toString(36),payload={...command,requestID};
  if(socket&&socket.readyState===WebSocket.OPEN)return new Promise((resolve,reject)=>{
    const timer=setTimeout(()=>{pending.delete(requestID);reject(Error('确认超时'))},5000);
    pending.set(requestID,{resolve,reject,timer});socket.send(JSON.stringify(payload));
  });
  return post('/api/action',payload).then(data=>{if(data?.ok!==true)throw Error(data?.message||'操作失败');return true}).catch(e=>{if(e.status===401)showPair('配对已失效，请重新配对');throw e});
}
function rawSend(command){
  if(!socket||socket.readyState!==WebSocket.OPEN)return false;
  try{socket.send(JSON.stringify({...command,requestID:'r'+(++requestSequence).toString(36)}));return true}catch{return false}
}
function action(type,extra={}){
  let command;
  if(['up','down','left','right','confirm','back','menu','playPause','stop','subtitle','audioTrack','openSettings','pressEnter','nextImage','previousImage','pageNext','pagePrev','browserBack','browserForward'].includes(type))command={type:'action',action:type};
  else command={type,...extra};
  return sendCommand(command);
}
function friendlyMessage(input){
  let textValue=typeof input==='string'?input:(input&&(input.message||input.error?.message))||'';
  textValue=String(textValue||'操作失败');
  if(textValue.includes('rate_limited'))return '操作过于频繁，请稍后再试';
  if(textValue.includes('invalid_command'))return '指令无效';
  if(textValue.includes('not-editable'))return '当前没有可输入的文字框';
  if(textValue.includes('insert failed'))return '文字输入失败';
  if(textValue==='操作失败')return '操作失败，请重试';
  if(textValue==='确认超时')return '确认超时，请检查连接';
  if(textValue==='连接已关闭')return '连接已关闭，请重试';
  if(/^HTTP 429\b/.test(textValue))return '操作过于频繁，请稍后再试';
  if(/^HTTP 5\d\d\b/.test(textValue))return '服务暂时不可用，请稍后重试';
  if(/^HTTP 409\b/.test(textValue))return '当前无法完成该操作';
  return textValue;
}
function report(input){const message=friendlyMessage(input);notice=message;noticeUntil=performance.now()+2500;setStatus(message)}

// ---- 手柄 / 键位 / 文字按钮动作 ----
function runAction(type,extra){
  const p=action(type,extra);
  snapshotSoon(); // 1.3.7：非连续动作发送即触发快照刷新（不等 ack）
  p.catch(report);
  return p;
}
function bindAction(id,type,extra){
  bindClick(id,()=>runAction(type,typeof extra==='function'?extra():extra));
}
bindAction('gpA','confirm');
bindAction('gpB','back');
bindAction('gpX','subtitle');
bindAction('gpY','audioTrack');
bindAction('gpView','playPause');
bindAction('gpMenu','menu');
bindAction('gpLogo','openSettings');
bindAction('gpLB','seek',{milliseconds:-10000});
bindAction('gpRB','seek',{milliseconds:10000});
bindAction('gpLT','seek',{milliseconds:-60000});
bindAction('gpRT','seek',{milliseconds:60000});
bindAction('gpDpadUp','up');
bindAction('gpDpadDown','down');
bindAction('gpDpadLeft','left');
bindAction('gpDpadRight','right');
bindAction('keyA','confirm');
bindAction('keyB','back');
bindAction('keyMenu','menu');
bindAction('volDown','volumeDelta',{delta:-0.05});
bindAction('volUp','volumeDelta',{delta:0.05});
bindClick('macMute',()=>runAction('setMacMuted',{muted:!state?.macMuted}));
bindClick('phoneMute',()=>runAction('setPhoneMuted',{muted:!state?.phoneMuted}));
bindClick('full',()=>enterFullscreen());
bindClick('exitFull',()=>exitFullscreen());
bindClick('backspace',()=>{if(composing)return;return runAction('text',{text:'',backspaces:1})});
bindClick('pressEnter',()=>{if(composing)return;return runAction('pressEnter')});
bindEvent(keyboard,'submit',e=>{if(e&&e.preventDefault)e.preventDefault();if(composing)return;return submitText()});
bindClick('submitText',e=>{if(e&&e.preventDefault)e.preventDefault();if(e&&e.stopPropagation)e.stopPropagation();if(composing)return;return submitText()});

function setStatus(value){$('status').textContent=value;refreshStatusBar()}
function statusShouldShow(){
  if(linkDown)return true;
  if(notice&&performance.now()<noticeUntil)return true;
  if(autoDegraded&&mseFailure&&streamMode==='snapshot')return true;
  if(waitingHint)return true;
  // 1.3.8：Mac 屏幕键盘打开时主动展示操作提示（手机遥控改道到屏幕键盘）。
  if(state&&state.keyboardOpen===true)return true;
  if(state&&(state.online===false||state.inputAvailable===false))return true;
  return false;
}
function refreshStatusBar(){statusbar.classList.toggle('hidden',!statusShouldShow())}
function displayStatus(){
  if(linkDown){if(stopReason==='stopped')return '服务已停止，等待恢复…';return '连接中断，重连中'}
  if(notice&&performance.now()<noticeUntil)return notice;
  if(autoDegraded&&mseFailure&&streamMode==='snapshot')return mseFailure;
  if(!state)return '连接中';
  if(state.online===false)return '服务未连接';
  // 1.3.8 缺陷二：屏幕键盘打开提示优先于「等待播放」与「请回到影院窗口」，避免被盖掉。
  if(state.keyboardOpen===true)return 'Mac 屏幕键盘已打开 · 文本框发送 · A 确认 · B 取消';
  if(streamMode==='video'&&state.playing!==true)return '等待影院开始播放…';
  if(state.inputAvailable===false)return '请回到影院窗口';
  return state.captureStatus||'已连接';
}

// ---- 状态与模式切换 ----
function setBrowserMode(on){
  const next=!!on;
  if(next!==browserMode){browserMode=next;resetTouchpad();stopStick()}
  remote.classList.toggle('browser-mode',next);
  gamepad.classList.toggle('hidden',next);
  touchpadWrap.classList.toggle('hidden',!next);
  touchKeys.classList.toggle('hidden',!next);
}
let returnPending=false,gameID=null;
async function returnToCinema(){
  if(returnPending||!gameID||!state?.canReturn)return;
  const id=gameID;returnPending=true;$('gameReturn').disabled=true;$('gameMessage').textContent='正在返回…';
  try{
    const res=await fetch('/api/game/return',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(id)});
    if(gameID===id)$('gameMessage').textContent=res.ok?'已返回影院':'尚未确认返回，请检查影院窗口';
  }catch{if(gameID===id)$('gameMessage').textContent='连接中断，请核对当前状态'}
  finally{returnPending=false;$('gameReturn').disabled=!state?.canReturn}
}
$('gameReturn').addEventListener('click',returnToCinema);
function renderState(){
  if(!state)return;
  const activeGame=state.gameMode===true;
  $('gameCover').classList.toggle('hidden',!activeGame);
  if(gameID!==(state.gameSession||null))$('gameMessage').textContent='';
  gameID=activeGame?state.gameSession:null;
  $('gameReturn').disabled=returnPending||!state.canReturn;
  const macMute=$('macMute'),phoneMute=$('phoneMute');
  macMute.classList.toggle('on',!!state.macMuted);macMute.setAttribute('aria-pressed',String(!!state.macMuted));
  phoneMute.classList.toggle('on',!!state.phoneMuted);phoneMute.setAttribute('aria-pressed',String(!!state.phoneMuted));
  setBrowserMode(state.route==='browser');
  const streaming=!!state.streaming;
  if(lastStreaming!==null&&streaming!==lastStreaming){
    if(streaming){
      // 进入全屏视频：先静音再开 MSE。静音才能在没有再次点击时让 iOS 自动播放。
      userSnapshot=false;autoMode=true;manualMode=false;autoDegraded=false;mseFailure=null;autoRetries=0;freshInitOnly=false;
      video.muted=true;
      applyMode('video');
    }else{
      userSnapshot=false;autoDegraded=false;
      applyMode('snapshot');
    }
  }
  if(lastStreaming===null||streaming!==lastStreaming)lastStreaming=streaming;
  video.muted=!!state.phoneMuted;if(!video.muted)video.play().catch(()=>{});
  const playing=!!state.playing,changed=playing!==lastPlaying;lastPlaying=playing;
  if(changed&&playing&&streaming&&autoDegraded&&!userSnapshot&&autoRetries<MAX_AUTO_RETRIES){
    autoRetries++;mseFailure=null;autoMode=true;manualMode=false;applyMode('video',true);
  }
  if(streamMode==='video'&&(playing||streaming)){
    if(!mediaSource)setupMSE();
    else if(!sourceBuffer&&!initialized){try{ensureSourceBuffer()}catch{failMSE('视频格式不受支持，已切换抓图')}}
    if(waitingHint&&playing){waitingHint=false;setEmpty('等待影院画面…')}
  }
  setStatus(displayStatus());
}
function applyMode(mode,fresh){
  const previous=streamMode;streamMode=mode;
  if(mode==='video'&&fresh)freshInitOnly=true;
  video.classList.toggle('hidden',mode!=='video');image.classList.toggle('hidden',mode!=='snapshot');
  if(mode==='video'){
    clearInterval(snapshotTimer);snapshotTimer=null;
    resetSnapshotSoon();
    waitingHint=state?.playing!==true;
    if(!initialized)empty.classList.remove('hidden');
    setEmpty(waitingHint?'等待影院开始播放…':'等待影院画面…');
    setupMSE();
  }else{
    if(previous!=='snapshot'||mediaSource)resetPlayback(false);
    waitingHint=false;
    startSnapshots();snapshot();
    if(!autoDegraded&&!image.src){empty.classList.remove('hidden');setEmpty('等待影院画面…')}
  }
}
function showPair(error=''){
  authorized=false;probing=false;linkDown=false;stopReason=null;notice='';noticeUntil=0;reconnectDelay=500;
  stopConnection();resetPlayback(true);
  streamMode='snapshot';autoMode=true;manualMode=false;userSnapshot=false;autoDegraded=false;mseFailure=null;autoRetries=0;waitingHint=false;freshInitOnly=false;lastStreaming=null;
  // 配对失效/失败：退出页面全屏与原生全屏/方向锁定，避免残留。
  if(isFullscreen())exitFullscreen();
  else{resetFullscreenUI();if(document.fullscreenElement||document.webkitFullscreenElement){exitNativeFullscreen();unlockOrientation()}}
  composing=false;setTextFocused(false);setBrowserMode(false);resetTouchpad();stopStick();
  pointers.clear();multiEver=false;pinch=0;pinchAccumulated=0;assistDrag=null;
  try{if(document.activeElement&&document.activeElement.blur)document.activeElement.blur()}catch{}
  ripple.classList.add('hidden');ripple.classList.remove('show');statusbar.classList.add('hidden');
  state=null;lastPlaying=null;
  setEmpty('等待影院画面…');remote.classList.add('hidden');pair.classList.remove('hidden');$('pairError').textContent=error||'';setStatus('');
}

// ---- 抓图 / MSE 播放（沿用 1.3.5 状态机；1.3.7 增加动作后即时快照刷新） ----
// 1.3.7 snapshotSoon：动作发送后约 140ms 请求一次最新快照；单飞；任意两次请求间隔 ≥250ms；仅 snapshot 模式+已授权。
function resetSnapshotSoon(){
  if(snapshotSoonTimer){clearTimeout(snapshotSoonTimer);snapshotSoonTimer=null}
  snapshotWanted=false;snapshotActive=0;snapshotLastAt=-1e9;
  snapshotSeq++; // 使 reset 前已发出的 in-flight 响应/收尾失效（不覆盖新会话画面、不误清新 wanted）
}
function snapshotSoon(){
  if(!authorized||streamMode!=='snapshot')return;
  if(snapshotSoonTimer)return; // 合并同一窗口内多次动作
  const wait=Math.max(1,SNAPSHOT_SOON_MS,Math.ceil(SNAPSHOT_MIN_INTERVAL-(performance.now()-snapshotLastAt)));
  snapshotSoonTimer=setTimeout(runSnapshotSoon,wait);
}
function runSnapshotSoon(){
  snapshotSoonTimer=null;
  if(!authorized||streamMode!=='snapshot')return;
  const gap=SNAPSHOT_MIN_INTERVAL-(performance.now()-snapshotLastAt);
  if(gap>0){snapshotSoonTimer=setTimeout(runSnapshotSoon,Math.ceil(gap)+1);return}
  snapshot();
}
function tickSnapshot(){
  if(streamMode!=='snapshot')return;
  if(performance.now()-snapshotLastAt>=SNAPSHOT_MIN_INTERVAL)snapshot();
  else snapshotSoon();
}
function startSnapshots(){clearInterval(snapshotTimer);if(streamMode==='snapshot')snapshotTimer=setInterval(tickSnapshot,1000)}
function showImageURL(url){const next=new Image();next.onload=()=>{if(streamMode!=='snapshot'){URL.revokeObjectURL(url);return}if(imageObjectURL)URL.revokeObjectURL(imageObjectURL);imageObjectURL=url;image.src=url;image.classList.remove('hidden');empty.classList.add('hidden')};next.onerror=()=>URL.revokeObjectURL(url);next.src=url}
async function snapshot(){
  if(state?.gameMode)return;
  if(streamMode!=='snapshot')return;
  if(snapshotActive){snapshotWanted=true;return} // 单飞：同一时刻不并发 snapshot
  const token=++snapshotSeq;
  snapshotActive=token;snapshotLastAt=performance.now();
  try{
    const r=await fetch('/api/snapshot',{cache:'no-store'});
    if(r.status===401){if(token===snapshotSeq&&authorized)showPair('配对已失效，请重新配对');return}
    if(!r.ok||streamMode!=='snapshot'||!authorized||token!==snapshotSeq)return;
    const blob=await r.blob();
    if(streamMode!=='snapshot'||!authorized||token!==snapshotSeq)return;
    showImageURL(URL.createObjectURL(blob));
  }catch{}
  finally{
    if(snapshotActive===token){
      snapshotActive=0;
      if(snapshotWanted){snapshotWanted=false;if(authorized&&streamMode==='snapshot')snapshotSoon()}
    }
  }
}
function clearSourceOpenTimer(){if(sourceOpenTimer){clearTimeout(sourceOpenTimer);sourceOpenTimer=null}}
function pauseMSE(){msGeneration++;clearSourceOpenTimer();mediaSource=null;sourceBuffer=null;appendQueue=[];initializing=false;initialized=false;video.pause();video.removeAttribute('src');video.srcObject=null;video.load();if(videoObjectURL){URL.revokeObjectURL(videoObjectURL);videoObjectURL=null}}
function resetPlayback(clearLast){pauseMSE();pendingInitialization=null;initKey=null;currentRecording=null;if(clearLast)lastInit=null;resetSnapshotSoon()}
function degradeToSnapshot(message){
  autoDegraded=true;mseFailure=message;waitingHint=false;
  applyMode('snapshot');
  empty.classList.remove('hidden');setEmpty('视频暂不可用，已切换抓图');
  setStatus(message);
}
function failMSE(message){if(!mediaSource||streamMode!=='video')return;degradeToSnapshot(message)}
function initAudioTrack(data){try{const view=new DataView(data),containers=new Set(['moov','trak','mdia','minf','stbl']);let audio=null;
 function boxes(start,end){const result=[];let offset=start;while(offset+8<=end){let size=view.getUint32(offset),header=8;const type=String.fromCharCode(view.getUint8(offset+4),view.getUint8(offset+5),view.getUint8(offset+6),view.getUint8(offset+7));if(size===1){if(offset+16>end)break;size=Number(view.getBigUint64(offset+8));header=16}else if(size===0)size=end-offset;if(size<header||offset+size>end)break;result.push({type,start:offset+header,end:offset+size});offset+=size}return result}
 function walk(start,end){for(const box of boxes(start,end)){if(box.type==='hdlr'&&box.end-box.start>=12){const handler=String.fromCharCode(view.getUint8(box.start+8),view.getUint8(box.start+9),view.getUint8(box.start+10),view.getUint8(box.start+11));if(handler==='soun')audio=true;else if(handler==='vide'&&audio!==true)audio=false}if(containers.has(box.type))walk(box.start,box.end)}}
 walk(0,view.byteLength);return audio}catch{return null}}
function selectedMIME(init){const hasAudio=init?.audio??state?.hasAudioTrack!==false;return 'video/mp4; codecs="hvc1.1.6.L93.B0'+(hasAudio?',mp4a.40.2':'')+'"'}
function ensureSourceBuffer(){
  if(!mediaSource||sourceBuffer||mediaSource.readyState!=='open')return;
  // R2-UI-02：仅播放态应用/回放 init；空闲手动切视频、失败重试或自动重试时保留看门狗等待播放/新 init。
  if(state?.playing!==true&&state?.streaming!==true)return;
  let init=pendingInitialization;
  if(!init&&!freshInitOnly&&(autoMode||manualMode)&&!userSnapshot)init=lastInit;
  if(!init)return;
  const mime=selectedMIME(init),Probe=window.MediaSource||window.ManagedMediaSource;
  if(typeof Probe?.isTypeSupported==='function'&&!Probe.isTypeSupported(mime))throw Error('unsupported codec');
  const buffer=mediaSource.addSourceBuffer(mime),generation=msGeneration;
  sourceBuffer=buffer;buffer.mode='segments';
  buffer.addEventListener('updateend',()=>{if(generation===msGeneration)drain()});
  buffer.addEventListener('error',()=>{if(generation===msGeneration)failMSE('视频帧无法解码，已切换抓图')});
  buffer.addEventListener('abort',()=>{if(generation===msGeneration)failMSE('视频解码中断，已切换抓图')});
  appendInitialization(buffer,init);
}
function appendInitialization(buffer,init){
  const generation=msGeneration;if(pendingInitialization===init)pendingInitialization=null;
  initializing=true;buffer.appendBuffer(init.data);
  buffer.addEventListener('updateend',()=>{
    if(generation!==msGeneration)return;
    initializing=false;initialized=true;clearSourceOpenTimer();
    mseFailure=null;autoDegraded=false;autoRetries=0;waitingHint=false;freshInitOnly=false;
    if(streamMode==='video'){empty.classList.add('hidden');setStatus(displayStatus())}
    drain();
  },{once:true});
}
function armSourceWatchdog(generation){
  clearSourceOpenTimer();
  sourceOpenTimer=setTimeout(()=>{
    if(generation!==msGeneration)return;
    // 全屏已经预告、影片还在加载时不要把 MSE 拆掉，否则又会回到「必须先开视频模式再播放」。
    if(state?.streaming===true&&state?.playing!==true&&!initialized){armSourceWatchdog(generation);return}
    failMSE(mediaSource&&mediaSource.readyState==='open'?'视频初始化超时，已切换抓图':'视频源启动超时，已切换抓图');
  },WATCHDOG_MS);
}
function setupMSE(){
  if(mediaSource)return;
  const MSE=window.MediaSource||window.ManagedMediaSource;
  if(!MSE){degradeToSnapshot('浏览器不支持视频播放，已切换抓图');return}
  let ms;try{ms=new MSE()}catch{degradeToSnapshot('视频源创建失败，已切换抓图');return}
  const generation=++msGeneration,useManaged=!window.MediaSource&&!!window.ManagedMediaSource;
  mediaSource=ms;sourceBuffer=null;if(!pendingInitialization)appendQueue=[];initializing=false;initialized=false;
  video.disableRemotePlayback=true;video.playsInline=true;
  if(useManaged){video.srcObject=ms}else{videoObjectURL=URL.createObjectURL(ms);video.src=videoObjectURL}
  let opened=false;
  const onOpen=()=>{if(generation!==msGeneration||opened)return;opened=true;try{ensureSourceBuffer()}catch{failMSE('视频格式不受支持，已切换抓图')}};
  ms.addEventListener('sourceopen',onOpen,{once:true});
  ms.addEventListener('error',()=>{if(generation===msGeneration)failMSE('视频源出错，已切换抓图')});
  ms.addEventListener('sourceclose',()=>{if(generation===msGeneration)failMSE('视频源已关闭，已切换抓图')});
  armSourceWatchdog(generation);
  video.play().catch(()=>{});
  if(ms.readyState==='open')setTimeout(onOpen,0);
}
function drain(){if(!sourceBuffer||sourceBuffer.updating)return;if(pendingInitialization){const init=pendingInitialization;pendingInitialization=null;appendInitialization(sourceBuffer,init);return}if(initializing||!appendQueue.length)return;const next=appendQueue.shift();try{sourceBuffer.appendBuffer(next)}catch{failMSE('视频帧无法解码，已切换抓图')}}
function mediaBytes(bytes){if(!bytes.length)return null;const kind=bytes[0];if(kind===1)return{kind,data:bytes.slice(1).buffer};if(bytes.length<21)return null;const id=Array.from(bytes.slice(1,17)).map(v=>v.toString(16).padStart(2,'0')).join(''),sequence=new DataView(bytes.buffer,bytes.byteOffset+17,4).getUint32(0),data=bytes.slice(21).buffer;return{kind,id,sequence,data}}
function acceptMedia(bytes){
  const segment=mediaBytes(bytes);if(!segment)return;
  if(segment.kind===1){if(streamMode==='snapshot')showImageURL(URL.createObjectURL(new Blob([segment.data],{type:'image/jpeg'})));return}
  if(segment.kind===2){
    const key=segment.id+':'+segment.sequence;
    const init={key,id:segment.id,data:segment.data,audio:initAudioTrack(segment.data)};
    lastInit=init;
    const sameInit=initKey===key&&currentRecording===segment.id;
    const reusable=!sameInit&&mediaSource&&!sourceBuffer&&!initialized&&!pendingInitialization&&!initializing;
    if(!sameInit){initKey=key;currentRecording=segment.id;pendingInitialization=init;appendQueue=[]}
    const playing=state?.playing===true;
    if(streamMode==='snapshot'){
      // R2-UI-01：init 早于 state.playing=true 也记录 currentRecording 并缓存早到 media。
      // R2-P1-01：自动降级（非用户手动切抓图）且处于播放态时，迟到 init 自动恢复视频。
      if((playing||state?.streaming)&&!userSnapshot&&(autoMode||autoDegraded)){
        autoDegraded=false;mseFailure=null;autoRetries=0;manualMode=false;userSnapshot=false;autoMode=true;freshInitOnly=false;
        applyMode('video');setStatus(displayStatus());
      }
      return;
    }
    if(sameInit){
      if(sourceBuffer||initializing)return;
      if(mediaSource){if(mediaSource.readyState==='open'){try{ensureSourceBuffer()}catch{failMSE('视频格式不受支持，已切换抓图')}}return}
    }
    if(reusable){
      if(mediaSource.readyState==='open'){try{ensureSourceBuffer()}catch{failMSE('视频格式不受支持，已切换抓图')}}
      return;
    }
    pauseMSE();setupMSE();return;
  }
  if(segment.kind===3){
    if(segment.id!==currentRecording)return;
    if(streamMode==='video'){
      if(appendQueue.length>=8)return;
      appendQueue.push(segment.data);
      if(sourceBuffer)drain();
    }else if(pendingInitialization&&pendingInitialization.id===segment.id&&!userSnapshot&&state?.playing!==true){
      // R2-UI-01：仅缓存早到（播放状态尚未到达）的 media，避免手动抓图期间堆积旧分片。
      if(appendQueue.length<8)appendQueue.push(segment.data);
    }
  }
}

// ---- WebSocket 与自动重连（沿用 1.3.5） ----
function connect(){
  if(!authorized)return;
  clearTimeout(reconnectTimer);reconnectTimer=null;
  if(socket&&[WebSocket.OPEN,WebSocket.CONNECTING].includes(socket.readyState))return;
  resetPlayback(false);
  const generation=++wsGeneration;
  setStatus('连接中');
  let ws;
  try{ws=new WebSocket((location.protocol==='https:'?'wss://':'ws://')+location.host+'/remote/ws')}catch{linkDown=true;if(stopReason!=='stopped')stopReason='interrupted';probeState();schedule();return}
  socket=ws;ws.binaryType='arraybuffer';
  clearTimeout(connectTimer);connectTimer=setTimeout(()=>{if(generation===wsGeneration&&ws.readyState===WebSocket.CONNECTING){try{ws.close()}catch{}}},10000);
  ws.onopen=()=>{
    if(generation!==wsGeneration)return;
    clearTimeout(connectTimer);connectTimer=null;
    reconnectDelay=500;linkDown=false;stopReason=null;lastPlaying=null;
    setStatus('已连接');startSnapshots();
    if(streamMode==='video'){empty.classList.remove('hidden');setupMSE()}
    setEmpty('等待影院画面…');
  };
  ws.onmessage=e=>{
    if(generation!==wsGeneration)return;
    if(typeof e.data==='string'){
      let message;try{message=JSON.parse(e.data)}catch{return}
      if(message.type==='ack'){const item=pending.get(message.requestID);if(item){clearTimeout(item.timer);pending.delete(message.requestID);message.ok?item.resolve(true):item.reject(Error(message.message||'操作失败'))}}
      else{state=message;renderState()}
      return;
    }
    return acceptMedia(new Uint8Array(e.data));
  };
  ws.onclose=e=>{
    if(generation!==wsGeneration)return;
    clearTimeout(connectTimer);connectTimer=null;socket=null;
    for(const item of pending.values()){clearTimeout(item.timer);item.reject(Error('连接已关闭'))}pending.clear();
    resetPlayback(false);
    if(e.code===4401||e.code===401){showPair('配对已失效，请重新配对');return}
    linkDown=true;
    if(e.code===1001){stopReason='stopped'}
    else if(stopReason!=='stopped'){stopReason='interrupted'}
    if(!initialized){empty.classList.remove('hidden');setEmpty(stopReason==='stopped'?'服务已停止，等待恢复…':'连接中断，重连中')}
    setStatus(displayStatus());
    if(e.code===1001){schedule()}
    else{probeState();schedule()}
  };
  ws.onerror=()=>{try{ws.close()}catch{}};
}
async function probeState(){
  if(probing||!authorized)return;
  probing=true;
  try{
    const r=await fetch('/api/state',{cache:'no-store'});
    if(r.status===401){if(!socket||socket.readyState!==WebSocket.OPEN)showPair('配对已失效，请重新配对');return}
    let online=null;
    if(r.ok){try{const data=await r.json(),s=data?.data||data;if(s&&typeof s.online==='boolean')online=s.online}catch{}}
    if(online===false)stopReason='stopped';
    else if(online===true)stopReason='interrupted';
    if(linkDown&&!socket){setStatus(displayStatus());if(!initialized){empty.classList.remove('hidden');setEmpty(stopReason==='stopped'?'服务已停止，等待恢复…':'连接中断，重连中')}}
  }catch{
    // 网络失败（服务停止/离线）：保持授权并继续重连，不当作配对失效。
  }finally{probing=false}
}
function schedule(){
  if(!authorized)return;
  clearTimeout(reconnectTimer);
  setStatus(displayStatus());
  reconnectTimer=setTimeout(()=>{reconnectTimer=null;connect()},reconnectDelay);
  reconnectDelay=Math.min(8000,reconnectDelay*1.6);
}
window.addEventListener('online',()=>{if(authorized)connect()});
window.addEventListener('offline',()=>socket?.close());
document.addEventListener('visibilitychange',()=>{if(!document.hidden&&authorized&&(!socket||socket.readyState!==WebSocket.OPEN))connect()});

// ---- 视口 / 键盘弹起（visualViewport -> --app-h / --app-top） ----
function syncViewport(){
  const v=viewportSize();
  const vv=(typeof window!=='undefined'&&window.visualViewport)||null;
  let vh=v.h,vt=0;
  if(vv&&Number.isFinite(vv.height)&&vv.height>0){vh=vv.height;if(Number.isFinite(vv.offsetTop))vt=Math.max(0,vv.offsetTop)}
  const hpx=Math.round(vh)+'px',tpx=Math.round(vt)+'px';
  setCssVar(remote,'--app-h',hpx);setCssVar(remote,'--app-top',tpx);
  setCssVar(document.documentElement,'--app-h',hpx);setCssVar(document.documentElement,'--app-top',tpx);
  if(remote.style){remote.style.height=hpx;remote.style.top=tpx}
  remote.classList.toggle('typing',!!textFocused);
}
function setTextFocused(on){
  const next=!!on;
  if(!next)composing=false; // 键盘收起/失焦后复位组合态，避免残留 true 阻塞后续输入
  if(next===textFocused&&remote.classList.contains('typing')===next)return;
  textFocused=next;
  remote.classList.toggle('typing',next);
  if(next){
    try{if(typeof window.scrollTo==='function')window.scrollTo(0,0)}catch{}
  }
  syncViewport();
  if(next)setTimeout(()=>{try{if(typeof text.scrollIntoView==='function')text.scrollIntoView({block:'nearest'})}catch{}},60);
}
function onViewportChange(){
  syncViewport();
  if(isFullscreen())syncFullscreenRotation();
  reclampAssist();
}
text.addEventListener('focus',()=>setTextFocused(true));
text.addEventListener('blur',()=>{composing=false;enforceTextLimit();setTextFocused(false)});

// ---- 文字输入（标准 input，不拦截输入法；4096 字节限制仅非组合态生效） ----
function utf8Length(value){return new TextEncoder().encode(value).length}
function enforceTextLimit(){
  const input=$('text'),value=input.value;
  if(utf8Length(value)<=TEXT_MAX_BYTES)return;
  let result='',bytes=0;
  for(const character of value){const size=utf8Length(character);if(bytes+size>TEXT_MAX_BYTES)break;result+=character;bytes+=size}
  input.value=result;report('文字上限为 4096 字节（中文约 1365 字）');
}
async function submitText(){
  if(composing)return;
  const input=$('text'),value=input.value;
  if(!value)return;
  if(utf8Length(value)>TEXT_MAX_BYTES){enforceTextLimit();return}
  try{
    const sent=action('text',{text:value,backspaces:0});
    snapshotSoon(); // 1.3.7：文本发送后尽快刷新画面（发送即触发）
    await sent;
    if(!composing&&$('text').value===value)$('text').value='';
  }catch(e){report(e)}
}
text.addEventListener('compositionstart',()=>{composing=true});
text.addEventListener('compositionend',()=>{composing=false;enforceTextLimit()});
text.addEventListener('input',e=>{if(composing||(e&&e.isComposing))return;enforceTextLimit()});
text.addEventListener('keydown',e=>{
  if(!e)return;
  const isEnter=e.key==='Enter'||e.keyCode===13;
  if(!isEnter)return;
  if(composing||e.isComposing||e.keyCode===229)return;
  if(e.preventDefault)e.preventDefault();
  submitText();
});
// 保持输入框焦点：点文字行按钮时不因 mousedown 失焦收起键盘。
['backspace','submitText','pressEnter'].forEach(id=>{
  const button=$(id);
  if(button&&typeof button.addEventListener==='function')button.addEventListener('mousedown',e=>{if(e&&e.preventDefault)e.preventDefault()});
});

// ---- 小白点：点按=返回（不计时长），拖动=移动并记忆；无按压计时/无菜单 ----
function clampAssist(left,top){const v=viewportSize(),size=assist.offsetWidth||ASSIST_SIZE;return {left:Math.max(4,Math.min(v.w-size-4,left)),top:Math.max(4,Math.min(v.h-size-4,top))}}
function placeAssist(left,top){const p=clampAssist(left,top);assist.style.left=p.left+'px';assist.style.top=p.top+'px';assist.style.right='auto';assist.style.bottom='auto';return p}
function saveAssistPos(left,top){try{localStorage.setItem('mtAssistPos',JSON.stringify({left:Math.round(left),top:Math.round(top)}))}catch{}}
function restoreAssistPos(){try{const raw=localStorage.getItem('mtAssistPos');if(!raw)return;const p=JSON.parse(raw);if(p&&Number.isFinite(p.left)&&Number.isFinite(p.top))placeAssist(p.left,p.top)}catch{}}
function reclampAssist(){if(assist.style&&(assist.style.left||assist.style.top)){const r=assist.getBoundingClientRect();placeAssist(r.left,r.top)}}
assist.addEventListener('pointerdown',e=>{
  if(e.button!==undefined&&e.button!==0)return;
  if(e.preventDefault)e.preventDefault();
  const r=assist.getBoundingClientRect();
  assistDrag={id:e.pointerId,startX:e.clientX,startY:e.clientY,left:r.left,top:r.top,moved:false};
  try{assist.setPointerCapture&&assist.setPointerCapture(e.pointerId)}catch{}
});
assist.addEventListener('pointermove',e=>{
  if(!assistDrag||assistDrag.id!==e.pointerId)return;
  const dx=e.clientX-assistDrag.startX,dy=e.clientY-assistDrag.startY;
  if(!assistDrag.moved&&Math.hypot(dx,dy)>ASSIST_DRAG_PX)assistDrag.moved=true;
  if(assistDrag.moved){if(e.preventDefault)e.preventDefault();placeAssist(assistDrag.left+dx,assistDrag.top+dy)}
});
assist.addEventListener('pointerup',e=>{
  if(!assistDrag||assistDrag.id!==e.pointerId)return;
  const moved=assistDrag.moved;assistDrag=null;
  try{assist.releasePointerCapture&&assist.releasePointerCapture(e.pointerId)}catch{}
  if(moved){
    const r=assist.getBoundingClientRect();saveAssistPos(r.left,r.top);
    return;
  }
  runAction('back');
});
assist.addEventListener('pointercancel',()=>{assistDrag=null});
assist.addEventListener('lostpointercapture',e=>{if(assistDrag&&assistDrag.id===e.pointerId)assistDrag=null});
bindClick(assist,e=>{if(e){if(e.preventDefault)e.preventDefault();if(e.stopPropagation)e.stopPropagation()}});
restoreAssistPos();

// ---- 按压反馈 + 阻止选字/右键菜单（输入框除外） ----
function closestButton(target){try{return target&&typeof target.closest==='function'?target.closest('button'):null}catch{return null}}
function pressButton(target,on){
  const button=closestButton(target);
  if(on){
    if(pressedBtn&&pressedBtn!==button){pressedBtn.classList.remove('pressed');pressedBtn=null}
    if(button){button.classList.add('pressed');pressedBtn=button}
  }else{
    if(pressedBtn){pressedBtn.classList.remove('pressed');pressedBtn=null}
    if(button)button.classList.remove('pressed');
  }
}
document.addEventListener('pointerdown',e=>pressButton(e&&e.target,true),true);
document.addEventListener('pointerup',e=>pressButton(e&&e.target,false),true);
document.addEventListener('pointercancel',e=>pressButton(e&&e.target,false),true);
document.addEventListener('contextmenu',e=>{if(e&&e.target&&e.target.id==='text')return;if(e&&e.preventDefault)e.preventDefault()});

// ---- 画面区手势：旋转全屏下先换算舞台本地坐标，再算 contentRect/tap/pointer/涟漪/滑动 ----
function isFullscreen(){return remote.classList.contains('fullscreen')}
function isFsRotated(){return remote.classList.contains('fs-rotated')}
function stagePoint(clientX,clientY){
  if(isFsRotated()){const v=viewportSize();return {x:clientY,y:v.w-clientX}}
  const r=stage.getBoundingClientRect();return {x:clientX-r.left,y:clientY-r.top};
}
function stageBounds(){
  if(isFsRotated()){const v=viewportSize();return {left:0,top:0,width:v.h,height:v.w}}
  const r=stage.getBoundingClientRect();return {left:0,top:0,width:r.width,height:r.height};
}
function contentRect(){
  const bounds=stageBounds(),media=streamMode==='snapshot'?image:video;
  const vw=media.naturalWidth||media.videoWidth,vh=media.naturalHeight||media.videoHeight;
  if(!vw||!vh)return null;
  const scale=Math.min(bounds.width/vw,bounds.height/vh),cw=vw*scale,ch=vh*scale;
  return{left:(bounds.width-cw)/2,top:(bounds.height-ch)/2,width:cw,height:ch};
}
function inside(rect,x,y){return !!rect&&x>=rect.left&&x<=rect.left+rect.width&&y>=rect.top&&y<=rect.top+rect.height}
function showRipple(localX,localY){
  ripple.style.left=localX+'px';ripple.style.top=localY+'px';
  ripple.classList.remove('hidden');ripple.classList.remove('show');void ripple.offsetWidth;ripple.classList.add('show');
  if(rippleTimer){clearTimeout(rippleTimer);rippleTimer=null}
  rippleTimer=setTimeout(()=>{ripple.classList.add('hidden');ripple.classList.remove('show');rippleTimer=null},320);
}
function sendTap(local,rect){
  const x=Math.max(0,Math.min(1,(local.x-rect.left)/rect.width)),y=Math.max(0,Math.min(1,(local.y-rect.top)/rect.height));
  showRipple(local.x,local.y);
  const sent=sendCommand({type:'tap',x,y});
  snapshotSoon(); // 1.3.7：点按发送后尽快刷新快照（发送即触发）
  sent.catch(report);
  return true;
}
function pointerCommand(local,phase,rect,allowLetterbox){
  if(!rect||!rect.width||!rect.height||socket?.readyState!==WebSocket.OPEN)return false;
  if(phase==='began'&&!inside(allowLetterbox?stageBounds():rect,local.x,local.y))return false;
  const x=Math.max(0,Math.min(1,(local.x-rect.left)/rect.width)),y=Math.max(0,Math.min(1,(local.y-rect.top)/rect.height));
  socket.send(JSON.stringify({type:'pointer',x,y,phase,requestID:'p'+(++requestSequence).toString(36)}));
  snapshotSoon(); // 1.3.7：鼠标拖拽实际发送后触发快照刷新
  return true;
}
// 滚动合并/限流：画面区上下滑与触摸板双指滚动共用；约 20ms 合并发送一次 + 每秒 ≤55 条护栏，
// 手势结束 trailing flush 剩余 dy；取消/切模式丢弃。原始 WS 发送（不等 ack），dx/dy 协议不变。
const SCROLL_FLUSH_MS=20,SCROLL_MAX_PER_SEC=55;
function armScrollBurst(){if(!scrollPending&&!scrollFlushTimer)scrollLastAt=-1e9}
function discardScroll(){
  if(scrollFlushTimer){clearTimeout(scrollFlushTimer);scrollFlushTimer=null}
  scrollPending=0;scrollLastAt=-1e9;scrollWindowStart=0;scrollWindowCount=0;
}
function flushScroll(){
  if(scrollFlushTimer){clearTimeout(scrollFlushTimer);scrollFlushTimer=null}
  if(!scrollPending)return;
  const now=performance.now();
  if(now-scrollWindowStart>=1000){scrollWindowStart=now;scrollWindowCount=0}
  if(scrollWindowCount>=SCROLL_MAX_PER_SEC){
    const wait=Math.max(1,1000-(now-scrollWindowStart));
    if(!scrollFlushTimer)scrollFlushTimer=setTimeout(()=>{scrollFlushTimer=null;flushScroll()},wait);
    return;
  }
  const dy=scrollPending;scrollPending=0;
  scrollLastAt=now;
  if(!socket||socket.readyState!==WebSocket.OPEN)return;
  const clamped=Math.max(-2000,Math.min(2000,dy));
  socket.send(JSON.stringify({type:'scroll',dy:clamped,requestID:'s'+(++requestSequence).toString(36)}));
  scrollWindowCount++;
  snapshotSoon(); // 1.3.7：scroll 实际发送后触发快照刷新（含画面滑动/触摸板双指/滚动摇杆）
}
function sendScroll(dy){
  if(!dy)return;
  scrollPending+=dy;
  const now=performance.now(),wait=SCROLL_FLUSH_MS-(now-scrollLastAt);
  if(wait<=0)flushScroll();
  else if(!scrollFlushTimer)scrollFlushTimer=setTimeout(()=>{scrollFlushTimer=null;flushScroll()},wait);
}
function classifyAxis(pointer,dx,dy){
  if(pointer.axis)return pointer.axis;
  const imageBrowser=!!state?.imageBrowser;
  // 1.4.0：APP 自绘页面（files/home，含其上的设置/快捷菜单/历史/下载等原生界面）纵向滑动
  // 不发 scroll（它们不是 NSScrollView，滚动无效）；改为抬手时发一次 down/up 移动选择/焦点。
  // browser/player/unknown 仍走连续 scroll；imageBrowser 纵向保持忽略（image-v）。
  const nativeV=!imageBrowser&&(state?.route==='files'||state?.route==='home');
  // 1.3.7 阈值：垂直 14px、水平 20px（主轴需明显大于副轴）；tap 仍 ≤8px。
  if(Math.abs(dy)>=SWIPE_V_PX&&Math.abs(dy)>Math.abs(dx)+4)return imageBrowser?'image-v':(nativeV?'native-v':'scroll');
  if(Math.abs(dx)>=SWIPE_H_PX&&Math.abs(dx)>Math.abs(dy))return 'horizontal';
  return null;
}
// 1.3.7 水平滑动语义：按当前场景（图片浏览器 > route）映射；左滑 dx<0 / 右滑 dx>0（旋转全屏用本地 dx）。
function horizontalSwipe(dx){
  const left=dx<0;
  if(state?.imageBrowser)return runAction(left?'nextImage':'previousImage');
  const route=state?.route;
  if(route==='browser')return runAction(left?'browserForward':'browserBack');
  if(route==='files'||route==='home')return runAction(left?'pageNext':'pagePrev');
  if(route==='player')return runAction('seek',{milliseconds:left?10000:-10000});
  return runAction(left?'left':'right');
}
function pinchDistance(){const p=[...pointers.values()];return p.length>1?Math.hypot(p[0].x-p[1].x,p[0].y-p[1].y):0}
document.addEventListener('pointerdown',e=>{
  const target=e&&e.target;
  const button=closestButton(target);
  // 第二指落在遥控控件（摇杆/滚动摇杆/触摸板）时，取消舞台手势残留。
  let inControl=!!(target&&(target.id==='gpLeftStick'||target.id==='scrollStick'));
  if(!inControl&&target&&typeof target.closest==='function'){
    try{inControl=!!(target.closest('#gpLeftStick')||target.closest('#scrollStick')||target.closest('#touchpad'))}catch{}
  }
  if(pointers.size&&(button||inControl)){pointers.clear();pinch=0;pinchAccumulated=0;multiEver=true}
},true);
stage.addEventListener('pointerdown',e=>{
  if(e.target&&e.target.closest&&e.target.closest('button'))return;
  armScrollBurst();
  const local=stagePoint(e.clientX,e.clientY),rect=contentRect();
  pointers.set(e.pointerId,{x:local.x,y:local.y,startX:local.x,startY:local.y,type:e.pointerType,rect,dragged:false,axis:null});
  try{stage.setPointerCapture&&stage.setPointerCapture(e.pointerId)}catch{}
  if(pointers.size>1){multiEver=true;for(const pointer of pointers.values())pointer.dragged=false;pinch=pinchDistance();pinchAccumulated=0;lastPinchAt=performance.now();return}
  if(e.pointerType==='mouse')pointers.get(e.pointerId).dragged=false;
});
// 1.3.7：move/up/cancel 改挂 window（按 pointers 的 pointerId 过滤）——捕获失败、目标切换、全屏旋转时仍能跟踪；
// pointerdown 仍在 #stage；setPointerCapture 仅作增强。
window.addEventListener('pointermove',e=>{
  const pointer=pointers.get(e.pointerId);if(!pointer)return;
  const prevY=pointer.y,local=stagePoint(e.clientX,e.clientY);
  pointer.x=local.x;pointer.y=local.y;
  if(pointers.size>1){
    const next=pinchDistance();pinchAccumulated+=next-pinch;pinch=next;
    const now=performance.now();
    if(now-lastPinchAt>=300){const delta=Math.max(-1,Math.min(1,pinchAccumulated/500));pinchAccumulated=0;lastPinchAt=now;if(Math.abs(delta)>=0.02)runAction('volumeDelta',{delta})}
    return;
  }
  if(pointer.type==='mouse'){
    const now=performance.now(),distance=Math.hypot(local.x-pointer.startX,local.y-pointer.startY);
    if(!pointer.dragged&&distance>DRAG_PX){pointer.dragged=pointerCommand({x:pointer.startX,y:pointer.startY},'began',pointer.rect,true)}
    if(pointer.dragged&&now-lastPointerMove>16){pointerCommand(local,'moved',pointer.rect,true);lastPointerMove=now}
    return;
  }
  if(pointer.axis==='scroll'){sendScroll(local.y-prevY);return}
  // 1.4.0：native-v（APP 自绘页面纵向滑动）在 move 阶段不发送 scroll，只在抬手时发一次 down/up。
  if(pointer.axis)return;
  const dx=local.x-pointer.startX,dy=local.y-pointer.startY,axis=classifyAxis(pointer,dx,dy);
  if(!axis)return;
  pointer.axis=axis;
  if(axis==='scroll')sendScroll(dy)
});
window.addEventListener('pointerup',e=>{
  const pointer=pointers.get(e.pointerId);
  if(!pointer){if(multiEver&&pointers.size===0)multiEver=false;return}
  pointers.delete(e.pointerId);pinch=pinchDistance();
  if(pointers.size)return;
  const local=stagePoint(e.clientX,e.clientY);
  const dx=local.x-pointer.startX,dy=local.y-pointer.startY,distance=Math.hypot(dx,dy),rect=pointer.rect;
  if(pointer.type==='mouse'){
    if(pointer.dragged){pointerCommand(local,'ended',rect,true)}
    else if(distance<=TAP_PX&&inside(rect,pointer.startX,pointer.startY)&&inside(rect,local.x,local.y)){sendTap(local,rect)}
  }else if(!multiEver){
    if(!pointer.axis){const axis=classifyAxis(pointer,dx,dy);if(axis)pointer.axis=axis}
    if(pointer.axis==='scroll'){
      // 尾部增量（最后一次 move 到抬手）并入合并队列并 trailing flush；总 dy 守恒。
      const tail=local.y-pointer.y;
      if(tail)sendScroll(tail);
      flushScroll();
    }
    else if(pointer.axis==='image-v'){}
    else if(pointer.axis==='native-v'){
      // 1.4.0：APP 自绘页面纵向滑动 → 抬手发送一次动作（复用既有 action up/down，不新增协议）。
      // 手指上滑（本地 dy<0）→ down（下一项/向下移动）；手指下滑（dy>0）→ up（上一项/向上移动）。
      if(dy<0)runAction('down');else if(dy>0)runAction('up');
    }
    else if(pointer.axis==='horizontal'){horizontalSwipe(dx)}
    else if(distance<=TAP_PX&&inside(rect,pointer.startX,pointer.startY)&&inside(rect,local.x,local.y)){sendTap(local,rect)}
  }
  multiEver=false;pinchAccumulated=0;
});
window.addEventListener('pointercancel',e=>{
  const pointer=pointers.get(e.pointerId);
  if(!pointer){if(multiEver&&pointers.size===0)multiEver=false;return}
  pointers.delete(e.pointerId);
  if(pointer.axis==='scroll')discardScroll();
  if(pointer.type==='mouse'&&pointer.dragged){const local=stagePoint(e.clientX,e.clientY);pointerCommand(local,'ended',pointer.rect,true)}
  if(!pointers.size)multiEver=false;
  pinch=pinchDistance();pinchAccumulated=0;
});

// ---- 触摸板（浏览器模式）：单指相对移动/点按确认，双指重心纵向滚动 ----
function resetTouchpad(){
  if(tpFlushTimer){clearTimeout(tpFlushTimer);tpFlushTimer=null}
  if(tpTapTimer){clearTimeout(tpTapTimer);tpTapTimer=null}
  tpPointers.clear();tpGesture=null;tpDragging=false;tpMulti=false;
  tpPendingX=0;tpPendingY=0;tpAccX=0;tpAccY=0;tpLastCursorAt=-1e9;tpWindowStart=0;tpWindowCount=0;
  discardScroll();
  resetScrollStick();
  touchpad.classList.remove('touching');touchpad.classList.remove('tapped');
}
function tpRectSize(){const r=touchpad.getBoundingClientRect();return {w:Math.max(1,r.width||touchpad.offsetWidth||1),h:Math.max(1,r.height||touchpad.offsetHeight||1)}}
function tpCentroid(){let sx=0,sy=0;for(const p of tpPointers.values()){sx+=p.x;sy+=p.y}const n=tpPointers.size||1;return {x:sx/n,y:sy/n}}
function tpCentroidY(){return tpCentroid().y}
function sendCursorMove(dx,dy){
  if(!dx&&!dy)return false;
  const ax=Math.max(-4,Math.min(4,dx)),ay=Math.max(-4,Math.min(4,dy));
  return rawSend({type:'cursorMove',dx:ax,dy:ay});
}
function flushCursorMove(){
  if(tpFlushTimer){clearTimeout(tpFlushTimer);tpFlushTimer=null}
  if(!tpPendingX&&!tpPendingY)return;
  const now=performance.now();
  if(now-tpWindowStart>=1000){tpWindowStart=now;tpWindowCount=0}
  if(tpWindowCount>=TP_MAX_PER_SEC){
    // 护栏：同一秒最多约 55 条 cursorMove（服务端 continuous 档 60 次/秒）；超出则保留 pending 到下一窗口。
    const wait=Math.max(1,1000-(now-tpWindowStart));
    if(!tpFlushTimer)tpFlushTimer=setTimeout(()=>{tpFlushTimer=null;flushCursorMove()},wait);
    return;
  }
  const dx=tpPendingX,dy=tpPendingY;tpPendingX=0;tpPendingY=0;
  tpLastCursorAt=now;
  if(sendCursorMove(dx,dy)){tpWindowCount++;snapshotSoon()} // 1.3.7：cursorMove 实际发送后触发快照刷新
}
function queueCursorMove(dx,dy){
  tpPendingX+=dx;tpPendingY+=dy;
  const now=performance.now(),wait=TP_FLUSH_MS-(now-tpLastCursorAt);
  if(wait<=0){flushCursorMove()}
  else if(!tpFlushTimer){tpFlushTimer=setTimeout(()=>{tpFlushTimer=null;flushCursorMove()},wait)}
}
function touchpadConfirm(){
  touchpad.classList.add('tapped');
  if(tpTapTimer)clearTimeout(tpTapTimer);
  tpTapTimer=setTimeout(()=>{tpTapTimer=null;touchpad.classList.remove('tapped')},160);
  const p=action('confirm');
  snapshotSoon(); // 1.3.7：点按确认发出后触发快照刷新
  p.catch(report);
  return p;
}
function tpDown(e){
  if(!browserMode)return;
  if(e.button!==undefined&&e.button!==0)return;
  if(e.preventDefault)e.preventDefault();
  if(typeof touchpad.setPointerCapture==='function'){try{touchpad.setPointerCapture(e.pointerId)}catch{}}
  if(tpPointers.size===0){
    const r=tpRectSize();tpW=r.w;tpH=r.h;
    tpStartX=tpLastX=e.clientX;tpStartY=tpLastY=e.clientY;
    tpAccX=0;tpAccY=0;tpDragging=false;tpMulti=false;tpGesture='single';tpScrollY=0;
    // 若上一手势因 55/s 护栏留有延迟 pending，保留其 pending/timer（新手势位移并入同一次 flush）；
    // 仅当没有遗留时重置节流起点，让本次拖动首包立即发送。
    if(!tpPendingX&&!tpPendingY&&!tpFlushTimer)tpLastCursorAt=-1e9;
  }
  tpPointers.set(e.pointerId,{x:e.clientX,y:e.clientY});
  touchpad.classList.add('touching');
  if(tpPointers.size>=2){
    // 第二指落下：丢弃未发光标移动，进入双指滚动；不移动光标、不触发确认。
    if(tpFlushTimer){clearTimeout(tpFlushTimer);tpFlushTimer=null}
    tpPendingX=0;tpPendingY=0;tpAccX=0;tpAccY=0;
    tpDragging=false;tpMulti=true;tpGesture='scroll';
    tpScrollY=tpCentroidY();
    armScrollBurst();
  }
}
function tpMove(e){
  const pointer=tpPointers.get(e.pointerId);
  if(!pointer)return;
  if(e.preventDefault)e.preventDefault();
  pointer.x=e.clientX;pointer.y=e.clientY;
  if(tpGesture==='scroll'){
    if(tpPointers.size>=2){const cy=tpCentroidY(),dy=cy-tpScrollY;tpScrollY=cy;if(dy)sendScroll(dy)}
    return;
  }
  if(tpGesture!=='single'||tpMulti)return;
  const dx=e.clientX-tpLastX,dy=e.clientY-tpLastY;
  tpLastX=e.clientX;tpLastY=e.clientY;
  tpAccX+=dx;tpAccY+=dy;
  if(!tpDragging){
    if(Math.hypot(e.clientX-tpStartX,e.clientY-tpStartY)<=TP_TAP_PX)return;
    tpDragging=true;
  }
  const nx=tpAccX/(tpW||1),ny=tpAccY/(tpH||1);
  tpAccX=0;tpAccY=0;
  if(nx||ny)queueCursorMove(nx,ny);
}
function tpUp(e,cancelled){
  const pointer=tpPointers.get(e.pointerId);
  if(!pointer)return;
  if(typeof touchpad.releasePointerCapture==='function'){try{touchpad.releasePointerCapture(e.pointerId)}catch{}}
  tpPointers.delete(e.pointerId);
  let keepPending=false;
  if(tpGesture==='single'&&!tpMulti&&!cancelled){
    const fx=e.clientX,fy=e.clientY;
    const nx=(tpAccX+(fx-tpLastX))/(tpW||1),ny=(tpAccY+(fy-tpLastY))/(tpH||1);
    tpAccX=0;tpAccY=0;tpLastX=fx;tpLastY=fy;
    const distance=Math.hypot(fx-tpStartX,fy-tpStartY);
    if(tpDragging||distance>TP_TAP_PX){
      // 拖动（含抬手才越界）：把从上次刷新到抬手的全部累计位移排入队列并 trailing flush；不确认。
      tpDragging=true;
      if(nx||ny)queueCursorMove(nx,ny);
      flushCursorMove();
      keepPending=true; // 55/s 护栏延迟 flush 时，抬手后仍保留 pending/timer 让它发完
    }else{
      touchpadConfirm();
      keepPending=true; // 点按不产生 cursorMove；保留可能存在的护栏延迟 pending
    }
  }else if(tpGesture==='scroll'||tpMulti){
    if(cancelled){
      // 双指取消：丢弃未发滚动与光标位移，不确认。
      discardScroll();
      if(tpFlushTimer){clearTimeout(tpFlushTimer);tpFlushTimer=null}
      tpPendingX=0;tpPendingY=0;
    }else{
      // 双指滚动结束：trailing flush 剩余 dy（护栏下保留 pending/timer 等它发完）。
      flushScroll();
    }
    tpAccX=0;tpAccY=0;
  }else if(cancelled){
    // 单指取消：丢弃未发 cursorMove，不确认。
    if(tpFlushTimer){clearTimeout(tpFlushTimer);tpFlushTimer=null}
    tpPendingX=0;tpPendingY=0;tpAccX=0;tpAccY=0;
  }
  if(tpPointers.size===0){
    touchpad.classList.remove('touching');
    tpGesture=null;tpDragging=false;tpMulti=false;tpAccX=0;tpAccY=0;tpScrollY=0;
    if(!keepPending){
      if(tpFlushTimer){clearTimeout(tpFlushTimer);tpFlushTimer=null}
      tpPendingX=0;tpPendingY=0;
    }
  }
}
touchpad.addEventListener('pointerdown',e=>{if(!browserMode)return;tpDown(e)});
touchpad.addEventListener('pointermove',e=>{if(!browserMode)return;tpMove(e)});
touchpad.addEventListener('pointerup',e=>{if(!browserMode)return;tpUp(e,false)});
touchpad.addEventListener('pointercancel',e=>{if(!browserMode)return;tpUp(e,true)});
touchpad.addEventListener('lostpointercapture',e=>{if(browserMode&&tpPointers.has(e.pointerId))tpUp(e,true)});

// ---- 滚动摇杆（浏览器模式，触摸板右侧；1.3.7）：按住/拖动连续发 scroll（鼠标滚轮），松手回中 ----
// 几何：直接读取 .ss-track 的 getBoundingClientRect()（中心 + 半行程），自动贴合 CSS 高度/矮高度媒体查询/1px 边框，
// 不再手算 inset 或判断 window.innerHeight；旋钮 ±1 时中心位于轨道内缩 SS_KNOB/2=22px 处，正好贴合轨道上下边
// （不溢出轨道、不压上下箭头）；track 未布局时退化为居中且不滚动。offset=-1 最上…+1 最下。
// 按住每 50ms 发一次 sendScroll(offset*36)（正=向下、负=向上；满偏 720px/s）；死区 0.16；不产生 cursorMove/confirm。
function ssTrackEl(){return ssTrack||(scrollStick&&typeof scrollStick.querySelector==='function'?scrollStick.querySelector('.ss-track'):null)}
function ssTrackBox(){
  const track=ssTrackEl(),r=track&&typeof track.getBoundingClientRect==='function'?track.getBoundingClientRect():null;
  if(r&&r.height>0)return {top:r.top,bottom:r.bottom,height:r.height};
  const stick=scrollStick.getBoundingClientRect(),mid=(stick.top+stick.bottom)/2; // 未布局（隐藏/异常）时退化为不滚动
  return {top:mid,bottom:mid,height:0};
}
function ssRecenter(){
  ssOffset=0;
  if(scrollKnob)scrollKnob.style.transform='translateY(0px)';
  scrollStick.setAttribute('aria-valuenow','0');
}
function ssApplyOffset(clientY){
  const track=ssTrackBox();
  const center=(track.top+track.bottom)/2;
  const half=Math.max(1,(track.height-SS_KNOB)/2);
  const clamped=Math.max(center-half,Math.min(center+half,clientY));
  ssOffset=Math.max(-1,Math.min(1,(clamped-center)/half));
  if(scrollKnob)scrollKnob.style.transform='translateY('+(ssOffset*half).toFixed(1)+'px)';
  scrollStick.setAttribute('aria-valuenow',ssOffset.toFixed(2));
}
function ssActiveDy(){
  if(Math.abs(ssOffset)<SS_DEADZONE)return 0;
  return ssOffset*SS_DY;
}
function ssTick(){const dy=ssActiveDy();if(dy)sendScroll(dy)}
function stopScrollStick(){
  if(ssTimer){clearInterval(ssTimer);ssTimer=null}
  ssPointer=null;
  scrollStick.classList.remove('active');
  ssRecenter();
}
function resetScrollStick(){stopScrollStick()}
function scrollStickDown(e){
  if(!browserMode)return;
  if(e.button!==undefined&&e.button!==0)return;
  if(ssPointer!==null)return;
  if(e.preventDefault)e.preventDefault();
  ssPointer=e.pointerId;
  if(typeof scrollStick.setPointerCapture==='function'){try{scrollStick.setPointerCapture(e.pointerId)}catch{}}
  scrollStick.classList.add('active');
  ssApplyOffset(e.clientY);
  if(ssTimer){clearInterval(ssTimer);ssTimer=null}
  ssTick(); // 按下立即按位置滚一次（死区内不发）
  ssTimer=setInterval(ssTick,SS_INTERVAL_MS);
}
function scrollStickMove(e){
  if(ssPointer===null||e.pointerId!==ssPointer)return;
  if(e.preventDefault)e.preventDefault();
  ssApplyOffset(e.clientY);
}
function scrollStickUp(e){
  if(ssPointer===null)return;
  if(e&&e.pointerId!==undefined&&e.pointerId!==ssPointer)return;
  stopScrollStick();
}
scrollStick.addEventListener('pointerdown',scrollStickDown);
window.addEventListener('pointermove',scrollStickMove);
window.addEventListener('pointerup',scrollStickUp);
window.addEventListener('pointercancel',scrollStickUp);
scrollStick.addEventListener('lostpointercapture',e=>{if(ssPointer!==null&&e&&e.pointerId===ssPointer)stopScrollStick()});

// ---- 左摇杆：越过死区按方向重复（约 110ms）；右摇杆仅装饰 ----
function stickVector(e){
  const r=gpLeftStick.getBoundingClientRect();
  const w=r.width||1,h=r.height||1,cx=r.left+w/2,cy=r.top+h/2,radius=Math.max(1,Math.min(w,h)/2);
  let nx=(e.clientX-cx)/radius,ny=(e.clientY-cy)/radius;
  const d=Math.hypot(nx,ny);
  if(d>1){nx/=d;ny/=d}
  const magnitude=Math.min(1,Math.hypot(nx,ny));
  let dir=null;
  if(magnitude>STICK_DEADZONE)dir=Math.abs(nx)>=Math.abs(ny)?(nx>0?'right':'left'):(ny>0?'down':'up');
  return {nx,ny,dir,radius};
}
function moveStickVisual(v){
  const travel=v.radius*.34;
  setCssVar(gpLeftStick,'--sx',(v.nx*travel).toFixed(1)+'px');
  setCssVar(gpLeftStick,'--sy',(v.ny*travel).toFixed(1)+'px');
}
function stickSetDir(dir){
  if(!stick)return;
  if(dir===stickDir)return;
  stickDir=dir;stickErrorReported=false;
  if(stickTimer){clearInterval(stickTimer);stickTimer=null}
  if(!dir)return;
  // 首次/换向：走普通 action（有 ack）；重复：原始 WS 发送，不产生 ack 错误刷屏。
  // 方向 action 是非 continuous 档（240 次/分钟），被 rate_limited 时最多提示一次并停止该方向重复。
  const first=action(dir);
  snapshotSoon(); // 1.3.7：左摇杆首次/换向动作发出后触发快照刷新（重复 tick 不额外触发）
  first.catch(err=>{
    if(!stick||stickDir!==dir)return;
    if(!stickErrorReported){stickErrorReported=true;report(err)}
    if(stickTimer){clearInterval(stickTimer);stickTimer=null}
  });
  // 重复 tick 也按「发送即触发」刷新快照（受 140ms/250ms 门合并；视频模式 inert）；图片阅读器内平移可及时看到画面。
  stickTimer=setInterval(()=>{if(stick&&stickDir&&rawSend({type:'action',action:stickDir}))snapshotSoon()},STICK_REPEAT_MS);
}
function stopStick(){
  if(stickTimer){clearInterval(stickTimer);stickTimer=null}
  stick=null;stickDir=null;stickErrorReported=false;
  setCssVar(gpLeftStick,'--sx','0px');setCssVar(gpLeftStick,'--sy','0px');
}
function stickDown(e){
  if(e.button!==undefined&&e.button!==0)return;
  if(stick)return;
  if(e.preventDefault)e.preventDefault();
  stick={id:e.pointerId};
  if(typeof gpLeftStick.setPointerCapture==='function'){try{gpLeftStick.setPointerCapture(e.pointerId)}catch{}}
  const v=stickVector(e);moveStickVisual(v);stickSetDir(v.dir);
}
function stickMove(e){
  if(!stick||stick.id!==e.pointerId)return;
  if(e.preventDefault)e.preventDefault();
  const v=stickVector(e);moveStickVisual(v);stickSetDir(v.dir);
}
function stickUp(e){
  if(!stick)return;
  if(e&&e.pointerId!==undefined&&stick.id!==e.pointerId)return;
  stopStick();
}
gpLeftStick.addEventListener('pointerdown',stickDown);
gpLeftStick.addEventListener('pointermove',stickMove);
gpLeftStick.addEventListener('pointerup',stickUp);
gpLeftStick.addEventListener('pointercancel',stickUp);
gpLeftStick.addEventListener('lostpointercapture',stickUp);

// ---- 全屏：页面内全屏 + 横屏（必要时 CSS 旋转模拟） ----
function clearStageInline(){['width','height','left','top','transform','position'].forEach(key=>{try{stage.style[key]=''}catch{}})}
function syncFullscreenRotation(){
  if(!isFullscreen()){remote.classList.remove('fs-rotated');clearStageInline();return}
  const v=viewportSize();
  if(v.h>v.w){
    // 视口仍竖屏（如 iOS 不支持原生全屏/方向锁定）：CSS 顺时针旋转 90° 模拟横屏。
    remote.classList.add('fs-rotated');
    stage.style.width=v.h+'px';stage.style.height=v.w+'px';
    stage.style.left='50%';stage.style.top='50%';
    stage.style.transform='translate(-50%,-50%) rotate(90deg)';
  }else{
    remote.classList.remove('fs-rotated');clearStageInline();
  }
}
function lockLandscape(){
  try{
    const orientation=(typeof screen!=='undefined'&&screen&&screen.orientation)||null;
    if(orientation&&typeof orientation.lock==='function'){const request=orientation.lock('landscape');if(request&&typeof request.catch==='function')request.catch(()=>{})}
  }catch{}
}
function unlockOrientation(){
  try{
    const orientation=(typeof screen!=='undefined'&&screen&&screen.orientation)||null;
    if(orientation&&typeof orientation.unlock==='function'){const request=orientation.unlock();if(request&&typeof request.catch==='function')request.catch(()=>{})}
  }catch{}
}
function enterFullscreen(){
  if(isFullscreen())return;
  if(textFocused){try{text.blur&&text.blur()}catch{}setTextFocused(false)}
  composing=false;
  resetTouchpad();stopStick();
  remote.classList.add('fullscreen');
  exitFull.classList.remove('hidden');
  syncFullscreenRotation();
  unlockPhoneAudio();
  let request=null;
  try{request=remote.requestFullscreen||remote.webkitRequestFullscreen||null}catch{}
  if(typeof request==='function'){
    let result=null;
    try{result=request.call(remote)}catch{}
    if(result&&typeof result.then==='function')result.then(()=>lockLandscape(),()=>{});
    else lockLandscape();
  }else{
    lockLandscape();
  }
  reclampAssist();
}
function resetFullscreenUI(){
  remote.classList.remove('fullscreen','fs-rotated');
  clearStageInline();
  exitFull.classList.add('hidden');
}
function exitNativeFullscreen(){
  try{
    if(document.fullscreenElement||document.webkitFullscreenElement){
      const exit=(document.exitFullscreen||document.webkitExitFullscreen)||null;
      if(typeof exit==='function'){const result=exit.call(document);if(result&&typeof result.catch==='function')result.catch(()=>{})}
    }
  }catch{}
}
function exitFullscreen(){
  if(!isFullscreen())return;
  resetFullscreenUI();
  exitNativeFullscreen();
  unlockOrientation();
  syncViewport();
  reclampAssist();
}
function onFullscreenChange(){
  const element=document.fullscreenElement||document.webkitFullscreenElement||null;
  if(!isFullscreen())return;
  if(!element)exitFullscreen();
  else syncFullscreenRotation();
}
document.addEventListener('fullscreenchange',onFullscreenChange);
document.addEventListener('webkitfullscreenchange',onFullscreenChange);

// ---- 键盘 / 音频解锁 / 视口监听 ----
function unlockPhoneAudio(){if(!state)return;video.muted=!!state.phoneMuted;if(!video.muted)video.play().catch(()=>{})}
document.addEventListener('pointerdown',()=>{unlockPhoneAudio()});
window.addEventListener('keydown',e=>{
  const target=e&&e.target;
  // 焦点在输入框/按钮上时不抢 Enter/Space/方向键（按钮自身可激活）；仅页面级按键映射到遥控动作。
  if(target){
    if(target.tagName==='INPUT'||target.tagName==='BUTTON'||target.tagName==='TEXTAREA'||target.tagName==='SELECT')return;
    if(closestButton(target))return;
    if(typeof target.closest==='function'){try{if(target.closest('input,textarea,select'))return}catch{}}
  }
  if(isFullscreen()&&e.key==='Escape'){if(e.preventDefault)e.preventDefault();exitFullscreen();return}
  const map={ArrowUp:'up',ArrowDown:'down',ArrowLeft:'left',ArrowRight:'right',Enter:'confirm',Escape:'back',' ':'playPause',Backspace:'back'};
  if(map[e.key]){if(e.preventDefault)e.preventDefault();runAction(map[e.key])}
});
window.addEventListener('resize',onViewportChange);
window.addEventListener('orientationchange',onViewportChange);
if(typeof window.visualViewport!=='undefined'&&window.visualViewport&&typeof window.visualViewport.addEventListener==='function'){
  window.visualViewport.addEventListener('resize',onViewportChange);
  window.visualViewport.addEventListener('scroll',onViewportChange);
}
syncViewport();

// ---- 初始状态：/api/state -> 配对页或进入遥控页 ----
fetch('/api/state',{cache:'no-store'}).then(async r=>{
  if(r.status===401){showPair('配对已失效，请重新配对');return}
  authorized=true;
  if(!r.ok){setStatus('状态读取失败，重连中');return}
  const data=await r.json();state=data.data||data;renderState();
}).catch(()=>{authorized=true;linkDown=true;stopReason='interrupted';setStatus('连接中断，重连中')}).finally(()=>{
  if(!authorized)return;
  pair.classList.add('hidden');remote.classList.remove('hidden');
  if(state?.streaming)video.muted=true;
  lastStreaming=!!state?.streaming;
  applyMode(state?.streaming?'video':'snapshot');connect();
  syncViewport();reclampAssist();
});
</script>
</body></html>
"""#
}
