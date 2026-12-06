// The web remote: one self-contained page (no external resources; works on a LAN without
// internet). Served by ControlServer at `/` with a hash-based Content-Security-Policy, so the
// `style` and `script` strings must stay byte-identical to what is hashed (they are constants).
//
// Visual language follows the Mac app's Theme.swift: ultraviolet→magenta accent gradient, neutral
// cool background, white/graphite rounded cards.

enum WebRemotePage {
    static func html(senderName: String) -> String {
        """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
        <meta name="color-scheme" content="light dark">
        <meta name="theme-color" media="(prefers-color-scheme: light)" content="#F3F2F7">
        <meta name="theme-color" media="(prefers-color-scheme: dark)" content="#1C1B21">
        <meta name="apple-mobile-web-app-capable" content="yes">
        <meta name="mobile-web-app-capable" content="yes">
        <meta name="apple-mobile-web-app-title" content="SyncCast">
        <meta name="apple-mobile-web-app-status-bar-style" content="default">
        <meta name="format-detection" content="telephone=no">
        <meta name="synccast-sender" content="\(senderName)">
        <title>SyncCast Remote</title>
        <link rel="manifest" href="/manifest.webmanifest">
        <link rel="apple-touch-icon" href="/apple-touch-icon.png">
        <link rel="icon" href="/icon.svg" type="image/svg+xml">
        <style>\(style)</style>
        </head>
        <body>
        \(body)
        <script>\(script)</script>
        </body>
        </html>
        """
    }

    // MARK: - Markup

    static let body = #"""
    <svg class="sprite" aria-hidden="true" focusable="false" xmlns="http://www.w3.org/2000/svg">
      <symbol id="mark" viewBox="100 100 824 824"><circle cx="345" cy="512" r="62" fill="currentColor"/><g fill="none" stroke="currentColor" stroke-width="54" stroke-linecap="round"><path d="M417 380.4A150 150 0 0 1 417 643.6"/><path d="M417 277.8A245 245 0 0 1 417 746.2"/><path d="M417 179.7A340 340 0 0 1 417 844.3"/></g></symbol>
      <symbol id="i-laptop" viewBox="0 0 24 24"><path fill-rule="evenodd" d="M4.5 5.6c0-.9.7-1.6 1.6-1.6h11.8c.9 0 1.6.7 1.6 1.6V15h-15zM6.4 6v7.1h11.2V6z"/><path d="M1.6 16.2h20.8l-.5 1.5c-.3.8-1 1.3-1.8 1.3H3.9c-.8 0-1.5-.5-1.8-1.3z"/></symbol>
      <symbol id="i-display" viewBox="0 0 24 24"><path fill-rule="evenodd" d="M2.5 5.6C2.5 4.2 3.6 3 5 3h14c1.4 0 2.5 1.2 2.5 2.6v8.3c0 1.4-1.1 2.6-2.5 2.6H5c-1.4 0-2.5-1.2-2.5-2.6zM4.5 5v9.5h15V5z"/><path d="M9.6 16.5h4.8l.5 2.6h1.4a.95.95 0 0 1 0 1.9H7.7a.95.95 0 0 1 0-1.9h1.4z"/></symbol>
      <symbol id="i-desktop" viewBox="0 0 24 24"><path fill-rule="evenodd" d="M2.5 5.1C2.5 3.9 3.4 3 4.6 3h14.8c1.2 0 2.1.9 2.1 2.1v10.3c0 1.2-.9 2.1-2.1 2.1H4.6c-1.2 0-2.1-.9-2.1-2.1zM4.5 5v9.4h15V5z"/><path d="M9.8 17.5h4.4l.4 2h1.2a.75.75 0 0 1 0 1.5H8.2a.75.75 0 0 1 0-1.5h1.2z"/></symbol>
      <symbol id="i-headphones" viewBox="0 0 24 24"><path d="M12 3a8.6 8.6 0 0 0-8.6 8.6v5.5c0 1.6 1.2 2.9 2.8 2.9h1c.7 0 1.2-.5 1.2-1.2v-5.2c0-.7-.5-1.2-1.2-1.2H5.4v-1a6.6 6.6 0 0 1 13.2 0v1h-1.8c-.7 0-1.2.5-1.2 1.2v5.2c0 .7.5 1.2 1.2 1.2h1c1.6 0 2.8-1.3 2.8-2.9v-5.5A8.6 8.6 0 0 0 12 3z"/></symbol>
      <symbol id="i-speaker" viewBox="0 0 24 24"><path fill-rule="evenodd" d="M7.2 2h9.6C18 2 19 3 19 4.2v15.6c0 1.2-1 2.2-2.2 2.2H7.2C6 22 5 21 5 19.8V4.2C5 3 6 2 7.2 2zM12 4.3a1.9 1.9 0 1 0 0 3.8 1.9 1.9 0 0 0 0-3.8zm0 5.6a4.6 4.6 0 1 0 0 9.2 4.6 4.6 0 0 0 0-9.2zm0 2.6a2 2 0 1 1 0 4 2 2 0 0 1 0-4z"/></symbol>
      <symbol id="i-homepod" viewBox="0 0 24 24"><path fill-rule="evenodd" d="M6.5 5c0-1.7 2.5-3 5.5-3s5.5 1.3 5.5 3v13.6c0 1.9-2.5 3.4-5.5 3.4s-5.5-1.5-5.5-3.4zM12 3.7c-2 0-3.3.7-3.3 1.3S10 6.3 12 6.3s3.3-.7 3.3-1.3S14 3.7 12 3.7z"/></symbol>
      <symbol id="i-homepodmini" viewBox="0 0 24 24"><path fill-rule="evenodd" d="M12 4.5c4.8 0 8.5 2.4 8.5 6.6 0 4.9-3.6 8.4-8.5 8.4s-8.5-3.5-8.5-8.4c0-4.2 3.7-6.6 8.5-6.6zm0 1.8c-2.6 0-4.4.8-4.4 1.6S9.4 9.5 12 9.5s4.4-.8 4.4-1.6-1.8-1.6-4.4-1.6z"/></symbol>
      <symbol id="i-tv" viewBox="0 0 24 24"><path fill-rule="evenodd" d="M4 7.5C4 6.1 5.1 5 6.5 5h11C18.9 5 20 6.1 20 7.5v7c0 1.4-1.1 2.5-2.5 2.5h-11A2.5 2.5 0 0 1 4 14.5zm4.2 2.6v.9h1.2v3h1v-3h1.2v-.9zm4.1 0 1.3 3.9h1l1.3-3.9h-1l-.8 2.6-.8-2.6z"/><path d="M8 18.5h8a.75.75 0 0 1 0 1.5H8a.75.75 0 0 1 0-1.5z"/></symbol>
      <symbol id="i-airplay" viewBox="0 0 24 24"><path d="M4.4 3.5h15.2c1.3 0 2.4 1.1 2.4 2.4v9.2c0 1.3-1.1 2.4-2.4 2.4h-1.9l-1.6-2h3.5V5.5H4.4v10h3.5l-1.6 2H4.4A2.4 2.4 0 0 1 2 15.1V5.9c0-1.3 1.1-2.4 2.4-2.4z"/><path d="M11.2 13.2a1 1 0 0 1 1.6 0l4.7 6.1c.5.7 0 1.7-.8 1.7H7.3c-.8 0-1.3-1-.8-1.7z"/></symbol>
      <symbol id="i-macmini" viewBox="0 0 24 24"><path fill-rule="evenodd" d="M5.2 8h13.6C20.6 8 22 9.4 22 11.2v1.6c0 1.8-1.4 3.2-3.2 3.2H5.2A3.2 3.2 0 0 1 2 12.8v-1.6C2 9.4 3.4 8 5.2 8zm.8 3.2a.8.8 0 1 0 0 1.6.8.8 0 0 0 0-1.6z"/><path d="M6.5 17h11l-.4 1.2c-.1.5-.6.8-1.1.8H8c-.5 0-1-.3-1.1-.8z"/></symbol>
      <symbol id="i-bluetooth" viewBox="0 0 24 24"><path fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" d="m6.5 7.5 10 9L12 20.5v-17l4.5 4-10 9"/></symbol>
      <symbol id="i-usb" viewBox="0 0 24 24"><path fill-rule="evenodd" d="M9 2h6v6h1.2c.6 0 1 .4 1 1v5.8a5 5 0 0 1-4.2 4.9V22h-2v-2.3a5 5 0 0 1-4.2-4.9V9c0-.6.4-1 1-1H9zm1.8 1.8v3.4h.9V3.8zm1.5 0v3.4h.9V3.8z"/></symbol>
      <symbol id="i-cast" viewBox="0 0 24 24"><path d="M3.5 4.5h17c.8 0 1.5.7 1.5 1.5v12c0 .8-.7 1.5-1.5 1.5H14v-2h6v-11H4V8H2V6c0-.8.7-1.5 1.5-1.5z"/><path d="M2 10.5a8.5 8.5 0 0 1 8.5 8.5v.5h-2V19A6.5 6.5 0 0 0 2 12.5zm0 4a4.5 4.5 0 0 1 4.5 4.5v.5H2z"/></symbol>
      <symbol id="i-router" viewBox="0 0 24 24"><path fill-rule="evenodd" d="M7 4h10c1.7 0 3 1.3 3 3v10c0 1.7-1.3 3-3 3H7c-1.7 0-3-1.3-3-3V7c0-1.7 1.3-3 3-3zm5 10.5a1.5 1.5 0 1 0 0 3 1.5 1.5 0 0 0 0-3z"/></symbol>
      <symbol id="i-wave" viewBox="0 0 24 24"><rect x="2.5" y="9.5" width="2.6" height="5" rx="1.3"/><rect x="6.6" y="6" width="2.6" height="12" rx="1.3"/><rect x="10.7" y="2.5" width="2.6" height="19" rx="1.3"/><rect x="14.8" y="7" width="2.6" height="10" rx="1.3"/><rect x="18.9" y="10" width="2.6" height="4" rx="1.3"/></symbol>
      <symbol id="i-app" viewBox="0 0 24 24"><rect x="3" y="3" width="8" height="8" rx="2.4"/><rect x="13" y="3" width="8" height="8" rx="2.4"/><rect x="3" y="13" width="8" height="8" rx="2.4"/><rect x="13" y="13" width="8" height="8" rx="2.4"/></symbol>
      <symbol id="i-mic" viewBox="0 0 24 24"><path d="M12 2a3.6 3.6 0 0 1 3.6 3.6v5.8a3.6 3.6 0 0 1-7.2 0V5.6A3.6 3.6 0 0 1 12 2z"/><path d="M5.3 10.5a1 1 0 0 1 2 0v.8a4.7 4.7 0 0 0 9.4 0v-.8a1 1 0 0 1 2 0v.8a6.7 6.7 0 0 1-5.7 6.6V20h2.6a1 1 0 0 1 0 2H8.4a1 1 0 0 1 0-2H11v-2.1a6.7 6.7 0 0 1-5.7-6.6z"/></symbol>
      <symbol id="i-tx" viewBox="0 0 24 24"><circle cx="7.2" cy="12" r="2.4"/><path class="w1" fill="none" stroke="currentColor" stroke-width="2.3" stroke-linecap="round" d="M11.4 8.1a5.6 5.6 0 0 1 0 7.8"/><path class="w2" fill="none" stroke="currentColor" stroke-width="2.3" stroke-linecap="round" d="M14.9 4.9a10.2 10.2 0 0 1 0 14.2"/></symbol>
      <symbol id="i-wait" viewBox="0 0 24 24"><path fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" d="M7 3h10M7 21h10M8 3v3.4c0 2 1.6 3.5 4 5.6 2.4-2.1 4-3.6 4-5.6V3M8 21v-3.4c0-2 1.6-3.5 4-5.6 2.4 2.1 4 3.6 4 5.6V21"/></symbol>
      <symbol id="i-warn" viewBox="0 0 24 24"><path fill-rule="evenodd" d="M10.2 3.8a2.1 2.1 0 0 1 3.6 0l8.2 14.1c.8 1.4-.2 3.1-1.8 3.1H3.8c-1.6 0-2.6-1.7-1.8-3.1zM11 9v5.2h2V9zm0 6.6V18h2v-2.4z"/></symbol>
      <symbol id="i-vol0" viewBox="0 0 24 24"><path d="M4.5 9h2.8L11 5.5c.6-.6 1.6-.1 1.6.7v11.6c0 .8-1 1.3-1.6.7L7.3 15H4.5c-.6 0-1-.4-1-1v-4c0-.6.4-1 1-1z"/></symbol>
      <symbol id="i-vol3" viewBox="0 0 24 24"><path d="M2.5 9h2.8L9 5.5c.6-.6 1.6-.1 1.6.7v11.6c0 .8-1 1.3-1.6.7L5.3 15H2.5c-.6 0-1-.4-1-1v-4c0-.6.4-1 1-1z"/><path fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" d="M13.6 9.2a4 4 0 0 1 0 5.6M16.3 6.6a7.6 7.6 0 0 1 0 10.8M19 4a11.2 11.2 0 0 1 0 16"/></symbol>
      <symbol id="i-more" viewBox="0 0 24 24"><circle cx="5.5" cy="12" r="2"/><circle cx="12" cy="12" r="2"/><circle cx="18.5" cy="12" r="2"/></symbol>
      <symbol id="i-offline" viewBox="0 0 24 24"><path fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" d="M2.5 8.8a14 14 0 0 1 5-2.9M11 5.2a14 14 0 0 1 10.5 3.6M5.6 12.3a9.4 9.4 0 0 1 4-2.1M14.6 10.4a9.4 9.4 0 0 1 3.8 1.9M8.9 15.6a4.8 4.8 0 0 1 6.2 0M3.5 3.5l17 17"/><circle cx="12" cy="19.2" r="1.4"/></symbol>
    </svg>

    <div id="boot" class="screen center">
      <div class="logo big"><svg><use href="#mark"/></svg></div>
      <div class="boot-text"><span class="spinner"></span><span id="boot-label">Connecting…</span></div>
    </div>

    <section id="pair" class="screen center" hidden>
      <div class="pair">
        <div class="logo big"><svg><use href="#mark"/></svg></div>
        <div class="eyebrow">SyncCast Remote</div>
        <h1 class="pair-title">Connect to <span class="sender-name"></span></h1>
        <p class="pair-text" id="pair-text">Enter the 6-digit code shown in SyncCast on the Mac.</p>
        <form id="pair-form" autocomplete="off" novalidate>
          <input id="code" class="code" type="text" inputmode="numeric" autocomplete="one-time-code" pattern="[0-9]*" maxlength="7" placeholder="000000" aria-label="Pairing code" enterkeyhint="go">
          <button id="pair-btn" class="primary" type="submit">Connect</button>
        </form>
        <p id="pair-error" class="pair-error" role="alert"></p>
        <p class="pair-hint">Tip: scan the QR code on the Mac to connect without typing.</p>
      </div>
    </section>

    <section id="main" class="screen" hidden>
      <div class="wrap">
        <header class="topbar">
          <div class="logo"><svg><use href="#mark"/></svg></div>
          <div class="titles">
            <div class="eyebrow">SyncCast</div>
            <h1 class="sender-name"></h1>
          </div>
          <button id="menu-btn" class="icon-btn" type="button" aria-label="More options"><svg><use href="#i-more"/></svg></button>
        </header>
        <div id="banner" class="banner" role="status" hidden><span class="spinner small"></span><span id="banner-text">Reconnecting…</span></div>

        <section class="hero" aria-label="Source">
          <div id="src-tile" class="src-tile"><svg><use id="src-icon" href="#i-wave"/></svg></div>
          <div class="src-text">
            <div id="src-name" class="src-name"></div>
            <div class="src-status"><span id="src-dot" class="dot"></span><span id="src-detail"></span></div>
          </div>
          <div id="meter" class="meter" aria-hidden="true">
            <div class="meter-row"><i id="lvl-l"></i></div>
            <div class="meter-row"><i id="lvl-r"></i></div>
          </div>
        </section>

        <div class="columns">
          <div class="group">
            <div class="section-label">This Mac</div>
            <div id="list-local" class="card list"></div>
          </div>
          <div class="group">
            <div class="section-label">Network</div>
            <div id="list-network" class="card list"></div>
          </div>
        </div>
      </div>

      <footer class="dock">
        <div class="dock-inner">
          <div class="master">
            <svg class="vol-icon"><use href="#i-vol3"/></svg>
            <div id="master" class="slider" role="slider" tabindex="0" aria-label="Master volume" aria-valuemin="0" aria-valuemax="100"><div class="track"><div class="fill"></div></div><div class="thumb"></div></div>
            <div id="master-value" class="vol-value">–</div>
          </div>
          <div class="summary"><span id="summary-dot" class="dot"></span><span id="summary"></span></div>
        </div>
      </footer>

      <div id="offline" class="overlay" hidden>
        <div class="sheet offline-card" role="alertdialog" aria-labelledby="offline-title">
          <div class="offline-icon"><svg><use href="#i-offline"/></svg></div>
          <h2 id="offline-title">Can’t reach <span class="sender-name"></span></h2>
          <p>SyncCast isn’t responding. The Mac may be asleep, SyncCast may have quit, or remote control was turned off.</p>
          <div class="retry-line"><span class="spinner small"></span><span id="retry-text">Trying again…</span></div>
          <button id="retry-btn" class="secondary" type="button">Try Now</button>
        </div>
      </div>

      <div id="menu" class="overlay bottom" hidden>
        <div class="sheet menu-sheet" role="dialog" aria-label="Options">
          <div class="menu-head">
            <div class="logo"><svg><use href="#mark"/></svg></div>
            <div><div class="menu-title sender-name"></div><div id="menu-sub" class="menu-sub"></div></div>
          </div>
          <button id="unpair-btn" class="menu-item danger" type="button">Forget This Mac</button>
          <button id="menu-close" class="menu-item" type="button">Done</button>
        </div>
      </div>
    </section>
    """#

    // MARK: - Style

    static let style = #"""
    :root{--accent:#5B3FE6;--accent2:#C2369A;--bg:#F3F2F7;--card:#FFFFFF;--stroke:rgba(0,0,0,.07);--sep:rgba(0,0,0,.08);
    --text:#17141F;--text2:rgba(23,20,31,.56);--text3:rgba(23,20,31,.34);--track:rgba(22,19,31,.10);--inactive:rgba(22,19,31,.28);
    --control:rgba(22,19,31,.06);--hero1:#ECE8FF;--hero2:#F6EEFB;--hero-stroke:rgba(91,63,230,.16);--accent-soft:rgba(91,63,230,.11);
    --danger:#C92A3D;--danger-soft:rgba(201,42,61,.10);--warning:#A75F00;--warning-soft:rgba(242,163,58,.18);--hot:#F07A2E;
    --dock:rgba(246,245,250,.84);--overlay:rgba(23,20,31,.28);--thumb-shadow:0 0 0 .5px rgba(0,0,0,.10),0 2px 6px rgba(0,0,0,.22);
    --card-shadow:0 1px 1px rgba(22,19,31,.03),0 6px 24px rgba(22,19,31,.05);--grad:linear-gradient(120deg,var(--accent),var(--accent2));
    --font:-apple-system,BlinkMacSystemFont,"SF Pro Text","Segoe UI",system-ui,Roboto,"Helvetica Neue",Arial,sans-serif;color-scheme:light dark}
    @media (prefers-color-scheme:dark){:root{--accent:#9D8CFF;--accent2:#EE6CC0;--bg:#1C1B21;--card:#2A2930;--stroke:rgba(255,255,255,.07);
    --sep:rgba(255,255,255,.08);--text:#F4F2FA;--text2:rgba(235,233,245,.60);--text3:rgba(235,233,245,.34);--track:rgba(255,255,255,.13);
    --inactive:rgba(255,255,255,.36);--control:rgba(255,255,255,.09);--hero1:#2C2550;--hero2:#261F3C;--hero-stroke:rgba(157,140,255,.22);
    --accent-soft:rgba(157,140,255,.18);--danger:#FF6D7C;--danger-soft:rgba(255,109,124,.16);--warning:#F5B14C;--warning-soft:rgba(245,177,76,.15);
    --hot:#FF9150;--dock:rgba(28,27,33,.84);--overlay:rgba(0,0,0,.45);--card-shadow:0 1px 1px rgba(0,0,0,.2),0 6px 24px rgba(0,0,0,.18)}}
    *{box-sizing:border-box}
    [hidden]{display:none!important}
    html{-webkit-text-size-adjust:100%;text-size-adjust:100%}
    body{margin:0;min-height:100vh;min-height:100dvh;background:var(--bg);color:var(--text);font:16px/1.35 var(--font);
    -webkit-font-smoothing:antialiased;-webkit-tap-highlight-color:transparent;overscroll-behavior-y:none}
    button{font:inherit;color:inherit;border:0;background:none;padding:0;cursor:pointer;touch-action:manipulation}
    svg{width:100%;height:100%;display:block;fill:currentColor}
    .sprite{position:absolute;width:0;height:0;overflow:hidden}
    .screen.center{min-height:100vh;min-height:100dvh;display:flex;flex-direction:column;align-items:center;justify-content:center;
    padding:calc(env(safe-area-inset-top) + 24px) 24px calc(env(safe-area-inset-bottom) + 24px)}
    .logo{width:34px;height:34px;flex:none;border-radius:9px;background:var(--grad);color:#fff;padding:6px;
    box-shadow:0 2px 8px rgba(91,63,230,.30),inset 0 0 0 .5px rgba(255,255,255,.18)}
    .logo.big{width:76px;height:76px;border-radius:20px;padding:14px;box-shadow:0 10px 30px rgba(91,63,230,.32),inset 0 0 0 .5px rgba(255,255,255,.2)}
    .eyebrow{font-size:12px;font-weight:700;letter-spacing:.08em;text-transform:uppercase;color:var(--accent)}
    .spinner{width:16px;height:16px;border-radius:50%;border:2px solid var(--accent-soft);border-top-color:var(--accent);
    display:inline-block;flex:none;animation:spin .8s linear infinite}
    .spinner.small{width:13px;height:13px;border-width:1.8px}
    @keyframes spin{to{transform:rotate(360deg)}}
    .boot-text{margin-top:22px;display:flex;align-items:center;gap:10px;color:var(--text2);font-size:15px}
    .pair{width:100%;max-width:360px;display:flex;flex-direction:column;align-items:center;text-align:center}
    .pair .eyebrow{margin-top:22px}
    .pair-title{font-size:26px;line-height:1.15;font-weight:700;letter-spacing:-.01em;margin:6px 0 10px}
    .pair-text{margin:0 0 22px;color:var(--text2);font-size:15.5px}
    #pair-form{width:100%;display:flex;flex-direction:column;gap:12px}
    .code{width:100%;height:64px;border-radius:16px;border:1px solid var(--stroke);background:var(--card);color:var(--text);
    font:650 32px/1 var(--font);font-variant-numeric:tabular-nums;letter-spacing:.3em;text-indent:.3em;text-align:center;
    box-shadow:var(--card-shadow);outline:none;-webkit-appearance:none;appearance:none;transition:border-color .15s,box-shadow .15s}
    .code::placeholder{color:var(--text3);opacity:.6}
    .code:focus{border-color:var(--accent);box-shadow:0 0 0 4px var(--accent-soft)}
    .code.shake{animation:shake .38s}
    @keyframes shake{20%,60%{transform:translateX(-7px)}40%,80%{transform:translateX(7px)}}
    .primary{height:54px;border-radius:16px;background:var(--grad);color:#fff;font-weight:650;font-size:17px;
    box-shadow:0 6px 18px rgba(91,63,230,.30);transition:transform .1s,opacity .15s}
    .primary:active{transform:scale(.98)}
    .primary:disabled{opacity:.5}
    .secondary{height:46px;padding:0 26px;border-radius:14px;background:var(--accent-soft);color:var(--accent);font-weight:650}
    .pair-error{min-height:22px;margin:14px 0 0;color:var(--danger);font-size:14.5px}
    .pair-hint{margin:18px 0 0;color:var(--text3);font-size:13.5px}
    .wrap{max-width:640px;margin:0 auto;padding:calc(env(safe-area-inset-top) + 12px) max(16px,env(safe-area-inset-right))
    calc(env(safe-area-inset-bottom) + 132px) max(16px,env(safe-area-inset-left))}
    .topbar{display:flex;align-items:center;gap:12px;padding:6px 2px 14px}
    .titles{flex:1;min-width:0}
    .titles .eyebrow{font-size:11px}
    .topbar h1{margin:1px 0 0;font-size:21px;line-height:1.15;font-weight:700;letter-spacing:-.01em;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
    .icon-btn{width:40px;height:40px;flex:none;border-radius:20px;padding:9px;color:var(--text2);background:var(--control)}
    .icon-btn:active{opacity:.6}
    .banner{display:flex;align-items:center;justify-content:center;gap:8px;margin:0 0 12px;padding:9px 14px;border-radius:12px;
    background:var(--warning-soft);color:var(--warning);font-size:14px;font-weight:600}
    .banner .spinner{border-color:rgba(167,95,0,.2);border-top-color:var(--warning)}
    .hero{display:grid;grid-template-columns:52px minmax(0,1fr);column-gap:14px;row-gap:14px;align-items:center;padding:16px;
    border-radius:20px;background:linear-gradient(135deg,var(--hero1),var(--hero2));border:1px solid var(--hero-stroke)}
    .src-tile{width:52px;height:52px;border-radius:14px;padding:12px;color:#fff;background:var(--grad);box-shadow:0 4px 12px rgba(91,63,230,.28)}
    .src-tile.idle{background:var(--control);color:var(--text2);box-shadow:none}
    .src-name{font-size:20px;font-weight:650;line-height:1.2;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
    .src-status{display:flex;align-items:center;gap:7px;margin-top:3px;color:var(--text2);font-size:14.5px;min-width:0}
    .src-status span:last-child{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
    .dot{width:8px;height:8px;border-radius:50%;flex:none;background:var(--text3)}
    .dot.on{background:var(--accent);box-shadow:0 0 0 3px var(--accent-soft)}
    .meter{grid-column:1/-1;display:flex;flex-direction:column;gap:4px;transition:opacity .3s}
    .meter.off{opacity:.45}
    .meter-row{position:relative;height:6px;background:var(--track);
    -webkit-mask:repeating-linear-gradient(90deg,#000 0 7px,transparent 7px 9px);mask:repeating-linear-gradient(90deg,#000 0 7px,transparent 7px 9px)}
    .meter-row i{position:absolute;inset:0;background:linear-gradient(90deg,var(--accent) 0%,var(--accent) 55%,var(--accent2) 80%,var(--hot) 100%);
    clip-path:inset(0 100% 0 0);transition:clip-path .12s linear}
    .columns{display:block}
    .section-label{margin:24px 6px 8px;font-size:12px;font-weight:650;letter-spacing:.07em;text-transform:uppercase;color:var(--text2)}
    .card{background:var(--card);border:1px solid var(--stroke);border-radius:18px;box-shadow:var(--card-shadow)}
    .list{overflow:hidden}
    .empty{padding:20px 16px;color:var(--text3);font-size:14.5px;text-align:center}
    .row{position:relative;display:grid;grid-template-columns:46px minmax(0,1fr) auto;grid-template-areas:"tile info tx" "vol vol vol";
    column-gap:12px;row-gap:0;align-items:center;padding:12px 14px 4px 14px}
    .row+.row::before{content:"";position:absolute;top:0;left:72px;right:0;height:1px;background:var(--sep)}
    .tile{grid-area:tile;width:46px;height:46px;border-radius:12px;padding:11px;background:var(--control);color:var(--text2);transition:background .25s,color .25s}
    .row[data-state=playing] .tile{background:var(--grad);color:#fff;box-shadow:0 3px 10px rgba(91,63,230,.25)}
    .row[data-state=connecting] .tile{background:var(--accent-soft);color:var(--accent)}
    .info{grid-area:info;min-width:0}
    .name{font-size:16.5px;font-weight:600;line-height:1.25;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
    .status{margin-top:2px;font-size:14px;line-height:1.3;color:var(--text2);display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden}
    .status .accent{color:var(--accent);font-weight:600}
    .status .bad{color:var(--danger)}
    .tx{grid-area:tx;position:relative;width:60px;height:38px;border-radius:19px;padding:8px 17px;color:var(--text2);
    background:var(--control);box-shadow:inset 0 0 0 1px var(--stroke);transition:background .2s,color .2s,box-shadow .2s,transform .1s}
    .tx:active{transform:scale(.94)}
    .tx svg{width:26px;height:22px;margin:0 auto}
    .tx .spin{display:none;position:absolute;left:50%;top:50%;width:16px;height:16px;margin:-8px 0 0 -8px;border-radius:50%;
    border:2px solid var(--accent-soft);border-top-color:var(--accent);animation:spin .8s linear infinite}
    .row[data-state=playing] .tx{background:var(--grad);color:#fff;box-shadow:0 3px 10px rgba(91,63,230,.35)}
    .row[data-state=playing] .tx .w1{animation:wave 1.8s ease-in-out infinite}
    .row[data-state=playing] .tx .w2{animation:wave 1.8s ease-in-out .3s infinite}
    @keyframes wave{0%,100%{opacity:1}50%{opacity:.35}}
    .row[data-state=connecting] .tx{background:var(--accent-soft);box-shadow:inset 0 0 0 1.5px var(--accent)}
    .row[data-state=connecting] .tx svg{visibility:hidden}
    .row[data-state=connecting] .tx .spin{display:block}
    .row[data-state=failed] .tx{background:var(--danger-soft);color:var(--danger);box-shadow:inset 0 0 0 1px var(--danger)}
    .row[data-state=reconnecting] .tile{background:var(--warning-soft);color:var(--warning)}
    .row[data-state=reconnecting] .tx{background:var(--warning-soft);box-shadow:inset 0 0 0 1.5px var(--warning)}
    .row[data-state=reconnecting] .tx svg{visibility:hidden}
    .row[data-state=reconnecting] .tx .spin{display:block;border-color:var(--warning-soft);border-top-color:var(--warning)}
    .row[data-state=waiting] .tx{background:var(--control);color:var(--accent);box-shadow:inset 0 0 0 1.5px var(--accent-soft)}
    .row[data-state=waiting] .tile,.row[data-state=waiting] .info{opacity:.55}
    .status .warn{color:var(--warning);font-weight:600}
    .row.unavailable .tile,.row.unavailable .info{opacity:.5}
    .vol{grid-area:vol;display:flex;align-items:center;gap:6px;padding-left:58px}
    .vol svg{width:16px;height:16px;flex:none;color:var(--text3)}
    .slider{--v:.5;position:relative;flex:1;height:38px;touch-action:pan-y;cursor:pointer;outline:none;-webkit-user-select:none;user-select:none}
    .slider .track{position:absolute;left:13px;right:13px;top:50%;height:6px;margin-top:-3px;border-radius:3px;background:var(--track);overflow:hidden}
    .slider .fill{height:100%;width:calc(var(--v) * 100%);border-radius:3px;background:var(--grad)}
    .slider.inactive .fill{background:var(--inactive)}
    .slider .thumb{position:absolute;top:50%;left:calc(var(--v) * (100% - 26px));width:26px;height:26px;margin-top:-13px;border-radius:50%;
    background:#fff;box-shadow:var(--thumb-shadow);transition:transform .12s}
    .slider.dragging .thumb{transform:scale(1.12)}
    .slider:focus-visible .thumb{box-shadow:var(--thumb-shadow),0 0 0 4px var(--accent-soft)}
    .dock{position:fixed;left:0;right:0;bottom:0;z-index:10;background:var(--dock);border-top:1px solid var(--sep);
    -webkit-backdrop-filter:saturate(180%) blur(20px);backdrop-filter:saturate(180%) blur(20px);
    padding:10px max(16px,env(safe-area-inset-right)) calc(env(safe-area-inset-bottom) + 10px) max(16px,env(safe-area-inset-left))}
    .dock-inner{max-width:640px;margin:0 auto}
    .master{display:flex;align-items:center;gap:8px}
    .vol-icon{width:22px;height:22px;flex:none;color:var(--accent)}
    .master .slider{height:44px}
    .master .slider .track{height:8px;margin-top:-4px;border-radius:4px}
    .master .slider .thumb{width:30px;height:30px;margin-top:-15px;left:calc(var(--v) * (100% - 30px))}
    .master .slider .track{left:15px;right:15px}
    .vol-value{width:46px;flex:none;text-align:right;font-size:15px;font-weight:650;font-variant-numeric:tabular-nums;color:var(--text)}
    .summary{display:flex;align-items:center;gap:8px;margin:2px 0 0 2px;font-size:13.5px;color:var(--text2);min-width:0}
    .summary span:last-child{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
    #main.stale .columns,#main.stale .hero,#main.stale .dock .master{opacity:.45;pointer-events:none;filter:saturate(.4);transition:opacity .3s}
    .overlay{position:fixed;inset:0;z-index:20;display:flex;align-items:center;justify-content:center;padding:24px;background:var(--overlay);
    -webkit-backdrop-filter:blur(6px);backdrop-filter:blur(6px);animation:fade .2s}
    .overlay.bottom{align-items:flex-end;padding:0}
    @keyframes fade{from{opacity:0}}
    .sheet{background:var(--card);border-radius:22px;box-shadow:0 20px 60px rgba(0,0,0,.25)}
    .offline-card{width:100%;max-width:360px;padding:28px 24px 24px;text-align:center}
    .offline-card h2{margin:14px 0 8px;font-size:20px;line-height:1.2}
    .offline-card p{margin:0 0 16px;color:var(--text2);font-size:15px}
    .offline-icon{width:56px;height:56px;margin:0 auto;border-radius:28px;padding:14px;background:var(--warning-soft);color:var(--warning)}
    .retry-line{display:flex;align-items:center;justify-content:center;gap:8px;margin-bottom:18px;color:var(--text3);font-size:14px}
    .menu-sheet{width:100%;max-width:640px;border-radius:22px 22px 0 0;padding:20px 16px calc(env(safe-area-inset-bottom) + 14px);animation:up .22s ease-out}
    @keyframes up{from{transform:translateY(40px);opacity:.4}}
    .menu-head{display:flex;align-items:center;gap:12px;padding:0 4px 16px}
    .menu-title{font-size:17px;font-weight:650}
    .menu-sub{font-size:13.5px;color:var(--text2);margin-top:2px}
    .menu-item{display:block;width:100%;height:52px;margin-top:8px;border-radius:14px;background:var(--control);font-size:16.5px;font-weight:600}
    .menu-item.danger{color:var(--danger)}
    @media (min-width:760px){
      .wrap{max-width:1040px;padding-left:32px;padding-right:32px}
      .columns{display:grid;grid-template-columns:1fr 1fr;gap:0 24px;align-items:start}
      .hero{grid-template-columns:56px minmax(0,1fr) minmax(200px,38%);row-gap:0}
      .src-tile{width:56px;height:56px}
      .meter{grid-column:auto}
      .dock{left:50%;right:auto;bottom:calc(env(safe-area-inset-bottom) + 16px);width:min(560px,calc(100% - 48px));transform:translateX(-50%);
      border:1px solid var(--stroke);border-radius:22px;padding:10px 18px 10px;box-shadow:0 12px 40px rgba(22,19,31,.16)}
    }
    @media (max-width:360px){
      .row{grid-template-columns:40px minmax(0,1fr) auto;column-gap:10px;padding:11px 12px 3px 12px}
      .row+.row::before{left:62px}
      .tile{width:40px;height:40px;border-radius:11px;padding:9px}
      .tx{width:52px;height:34px;padding:6px 13px}
      .vol{padding-left:50px}
      .name{font-size:16px}
      .hero{grid-template-columns:46px minmax(0,1fr);padding:14px}
      .src-tile{width:46px;height:46px;padding:10px}
    }
    @media (prefers-reduced-motion:reduce){*{animation-duration:.01s!important;transition:none!important}}
    """#

    // MARK: - Script

    static let script = #"""
    'use strict';
    (function () {
      var doc = document;
      var $ = function (id) { return doc.getElementById(id); };
      var meta = doc.querySelector('meta[name="synccast-sender"]');
      var senderName = (meta && meta.content) || 'SyncCast';
      var TOKEN_KEY = 'synccast.remote.token';
      var SEND_INTERVAL = 70;      // ms between two sends for the same slider (latest value wins)
      var HOLD_AFTER_ACK = 1500;   // ms a local value outranks a differing server value after its ack
      var STALL_TIMEOUT = 35000;   // no bytes (incl. 15 s heartbeats) for this long = dead stream
      var OFFLINE_AFTER = 4000;    // ms of failed reconnects before the "can't reach" sheet

      var token = null, pendingTicket = null;
      var state = null;
      var controls = {};           // coalescing key -> local-control record (echo suppression)
      var rows = {};               // speaker id -> row element
      var conn = { gen: 0, ctrl: null, live: false, paused: false, lastData: 0, downSince: 0, attempt: 0, timer: 0 };
      var hideTimer = 0, lockTimer = 0;
      var levels = { l: 0, r: 0 };

      function now() { return Date.now(); }
      function loadToken() { try { return localStorage.getItem(TOKEN_KEY); } catch (e) { return null; } }
      function saveToken(t) { try { if (t) localStorage.setItem(TOKEN_KEY, t); else localStorage.removeItem(TOKEN_KEY); } catch (e) {} }

      function show(id) {
        ['boot', 'pair', 'main'].forEach(function (s) { $(s).hidden = s !== id; });
      }
      function setSenderName(name) {
        if (!name) return;
        senderName = name;
        var els = doc.querySelectorAll('.sender-name');
        for (var i = 0; i < els.length; i++) els[i].textContent = name;
        doc.title = name + ' · SyncCast';
      }

      function deviceName() {
        var ua = navigator.userAgent, dev = 'Browser', br = '';
        if (/iPhone/.test(ua)) dev = 'iPhone';
        else if (/iPad/.test(ua) || (/Macintosh/.test(ua) && navigator.maxTouchPoints > 1)) dev = 'iPad';
        else if (/Android/.test(ua)) dev = /Mobile/.test(ua) ? 'Android phone' : 'Android tablet';
        else if (/CrOS/.test(ua)) dev = 'Chromebook';
        else if (/Macintosh/.test(ua)) dev = 'Mac';
        else if (/Windows/.test(ua)) dev = 'Windows PC';
        else if (/Linux/.test(ua)) dev = 'Linux PC';
        if (/EdgiOS|Edg\//.test(ua)) br = 'Edge';
        else if (/FxiOS|Firefox\//.test(ua)) br = 'Firefox';
        else if (/CriOS|Chrome\//.test(ua)) br = 'Chrome';
        else if (/Safari\//.test(ua)) br = 'Safari';
        return br ? dev + ' · ' + br : dev;
      }

      // ---------------------------------------------------------------- pairing
      function showPair(message) {
        stopStream();
        show('pair');
        $('pair-error').textContent = message || '';
        var input = $('code');
        input.value = '';
        setTimeout(function () { try { input.focus(); } catch (e) {} }, 50);
      }

      function lockout(seconds) {
        var until = now() + seconds * 1000, input = $('code'), btn = $('pair-btn');
        input.disabled = true; btn.disabled = true;
        clearInterval(lockTimer);
        function tick() {
          var left = Math.max(0, Math.ceil((until - now()) / 1000));
          if (left <= 0) {
            clearInterval(lockTimer); input.disabled = false; btn.disabled = false;
            $('pair-error').textContent = ''; try { input.focus(); } catch (e) {}
            return;
          }
          var m = Math.floor(left / 60), s = left % 60;
          $('pair-error').textContent = 'Too many wrong codes. Try again in ' + m + ':' + (s < 10 ? '0' : '') + s + '.';
        }
        tick();
        lockTimer = setInterval(tick, 1000);
      }

      function pair(body) {
        body.name = deviceName();
        $('pair-btn').disabled = true;
        return fetch('/api/pair', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body), cache: 'no-store' })
          .then(function (res) {
            return res.json().catch(function () { return {}; }).then(function (j) { return { res: res, j: j }; });
          })
          .then(function (r) {
            $('pair-btn').disabled = false;
            if (r.res.ok && r.j.token) {
              token = r.j.token; saveToken(token); pendingTicket = null;
              setSenderName(r.j.senderName);
              start();
              return true;
            }
            if (r.res.status === 429) { show('pair'); lockout(r.j.retryAfter || 30); return false; }
            var msg;
            if (r.j.error === 'pairing_closed') msg = 'Pairing is turned off on the Mac. Turn it on in SyncCast’s Remote settings.';
            else if (body.ticket) msg = 'This link was already used. Enter the code shown on the Mac instead.';
            else msg = 'That code isn’t right. Check the code shown on the Mac.';
            showPair(msg);
            if (!body.ticket) { var input = $('code'); input.classList.remove('shake'); void input.offsetWidth; input.classList.add('shake'); }
            return false;
          })
          .catch(function () {
            $('pair-btn').disabled = false;
            showPair('Can’t reach the Mac. Make sure this device is on the same network.');
            return false;
          });
      }

      $('pair-form').addEventListener('submit', function (e) {
        e.preventDefault();
        var digits = $('code').value.replace(/\D/g, '');
        if (digits.length !== 6) { $('pair-error').textContent = 'Enter all 6 digits.'; return; }
        pair({ code: digits });
      });
      $('code').addEventListener('input', function () {
        var input = $('code'), digits = input.value.replace(/\D/g, '').slice(0, 6);
        if (input.value !== digits) input.value = digits;
        $('pair-error').textContent = '';
        if (digits.length === 6) pair({ code: digits });
      });

      function unauthorized(message) {
        token = null; saveToken(null);
        state = null; controls = {};
        if (pendingTicket) { var t = pendingTicket; pendingTicket = null; show('boot'); pair({ ticket: t }); return; }
        showPair(message || 'This device is no longer paired with the Mac. Enter the code shown in SyncCast to connect again.');
      }

      // ---------------------------------------------------------------- stream
      function start() {
        show(state ? 'main' : 'boot');
        $('boot-label').textContent = 'Connecting to ' + senderName + '…';
        reconnectNow();
      }

      function stopStream() {
        conn.gen++;
        if (conn.ctrl) { try { conn.ctrl.abort(); } catch (e) {} }
        conn.ctrl = null; conn.live = false;
        clearTimeout(conn.timer); conn.timer = 0;
      }

      function reconnectNow() {
        if (!token) return;
        conn.paused = false; conn.attempt = 0;
        clearTimeout(conn.timer); conn.timer = 0;
        openStream();
      }

      function openStream() {
        stopStream();
        var gen = conn.gen, ctrl = new AbortController();
        conn.ctrl = ctrl;
        fetch('/api/events?levels=1', { headers: { 'Authorization': 'Bearer ' + token }, cache: 'no-store', signal: ctrl.signal })
          .then(function (res) {
            if (gen !== conn.gen) return;
            if (res.status === 401) { unauthorized(); return; }
            if (!res.ok || !res.body) { streamDown(gen); return; }
            conn.live = true; conn.attempt = 0; conn.lastData = now();
            var reader = res.body.getReader(), dec = new TextDecoder(), buf = '';
            function pump() {
              return reader.read().then(function (r) {
                if (gen !== conn.gen) { try { reader.cancel(); } catch (e) {} return; }
                if (r.done) { streamDown(gen); return; }
                conn.lastData = now();
                buf += dec.decode(r.value, { stream: true });
                var i;
                while ((i = buf.indexOf('\n\n')) >= 0) { var block = buf.slice(0, i); buf = buf.slice(i + 2); onBlock(block); }
                if (buf.length > 4000000) throw new Error('overflow');
                return pump();
              });
            }
            return pump();
          })
          .catch(function () { if (gen === conn.gen) streamDown(gen); });
      }

      function onBlock(block) {
        var ev = 'message', data = [];
        block.split('\n').forEach(function (line) {
          if (!line || line.charAt(0) === ':') return;
          var c = line.indexOf(':'), field = c < 0 ? line : line.slice(0, c), val = c < 0 ? '' : line.slice(c + 1);
          if (val.charAt(0) === ' ') val = val.slice(1);
          if (field === 'event') ev = val; else if (field === 'data') data.push(val);
        });
        if (ev === 'state') {
          try { onState(JSON.parse(data.join('\n'))); } catch (e) {}
        } else if (ev === 'levels') {
          try { var l = JSON.parse(data.join('\n')); levels.l = +l.l || 0; levels.r = +l.r || 0; renderLevels(); } catch (e) {}
        } else if (ev === 'revoked') {
          unauthorized();
        }
      }

      function streamDown(gen) {
        if (gen !== conn.gen) return;
        conn.live = false;
        if (!conn.downSince) conn.downSince = now();
        conn.attempt++;
        var delay = Math.min(8000, 400 * Math.pow(2, conn.attempt - 1)) * (0.85 + Math.random() * 0.3);
        clearTimeout(conn.timer);
        conn.timer = setTimeout(function () { conn.timer = 0; if (!conn.paused && token) openStream(); }, delay);
        renderConnection();
      }

      function renderConnection() {
        var main = $('main');
        if (conn.live) conn.downSince = 0;
        var down = !conn.live && conn.downSince && !conn.paused;
        var long = down && now() - conn.downSince > OFFLINE_AFTER;
        var short = down && !long && now() - conn.downSince > 700;
        if (state) show('main');
        $('banner').hidden = !short;
        $('offline').hidden = !long || !state;
        main.classList.toggle('stale', !!down && !!state);
        if (!state && long) { $('boot-label').textContent = 'Can’t reach ' + senderName + '. Retrying…'; }
      }

      setInterval(function () {
        if (conn.live && now() - conn.lastData > STALL_TIMEOUT) openStream();
        reconcile();
        renderConnection();
      }, 1000);

      doc.addEventListener('visibilitychange', function () {
        clearTimeout(hideTimer);
        if (doc.hidden) {
          // Phones freeze background pages anyway; release the sender's slot after a while.
          hideTimer = setTimeout(function () { conn.paused = true; stopStream(); }, 15000);
        } else if (token && (conn.paused || !conn.live || now() - conn.lastData > 20000)) {
          reconnectNow();
        }
      });
      window.addEventListener('pageshow', function (e) { if (e.persisted && token) reconnectNow(); });
      doc.addEventListener('resume', function () { if (token && (!conn.live || now() - conn.lastData > 20000)) reconnectNow(); });
      window.addEventListener('online', function () { if (token) reconnectNow(); });
      $('retry-btn').addEventListener('click', function () { reconnectNow(); });

      // ---------------------------------------------------------------- commands + echo suppression
      // While a control is being dragged, or one of its values is in flight, or its last value was
      // acknowledged less than HOLD_AFTER_ACK ago and the server still shows something else, the
      // local value wins: pushes caused by our own earlier (intermediate) values never move it.
      function control(key, makeCommand) {
        var c = controls[key];
        if (!c) { c = controls[key] = { key: key, local: null, sent: undefined, inflight: false, dragging: false, timer: 0, lastSend: 0, lastAck: 0 }; }
        if (makeCommand) c.make = makeCommand;
        return c;
      }
      function setLocal(key, value, makeCommand) {
        var c = control(key, makeCommand);
        c.local = value;
        pumpControl(c);
      }
      function pumpControl(c) {
        if (c.inflight || c.timer || c.local === c.sent || !token) return;
        var wait = c.lastSend + SEND_INTERVAL - now();
        if (wait > 0) { c.timer = setTimeout(function () { c.timer = 0; pumpControl(c); }, wait); return; }
        var value = c.local;
        c.sent = value; c.inflight = true; c.lastSend = now();
        sendCommand(c.make(value)).then(function () {
          c.inflight = false; c.lastAck = now();
          if (c.local !== c.sent) pumpControl(c); else reconcile();
        });
      }
      function sendCommand(cmd) {
        return fetch('/api/command', { method: 'POST', headers: { 'Authorization': 'Bearer ' + token, 'Content-Type': 'application/json' }, body: JSON.stringify(cmd), cache: 'no-store' })
          .then(function (res) { if (res.status === 401) unauthorized(); })
          .catch(function () {});
      }
      function serverValue(key) {
        if (!state) return undefined;
        if (key === 'master') return state.masterVolume;
        var c = key.indexOf(':'), kind = key.slice(0, c), id = key.slice(c + 1);
        for (var i = 0; i < state.speakers.length; i++) {
          var s = state.speakers[i];
          if (s.id === id) return kind === 'volume' ? s.volume : s.isActive;
        }
        return undefined;
      }
      function same(a, b) { return typeof a === 'number' && typeof b === 'number' ? Math.abs(a - b) < 0.002 : a === b; }
      function reconcile() {
        var changed = false;
        Object.keys(controls).forEach(function (key) {
          var c = controls[key], sv = serverValue(key);
          if (c.dragging || c.inflight || c.timer || c.local !== c.sent) return;
          if (sv === undefined || same(sv, c.sent) || now() - c.lastAck > HOLD_AFTER_ACK) { delete controls[key]; changed = true; }
        });
        if (changed && state) render();
      }
      function effective(key, value) {
        var c = controls[key];
        return c && c.local !== null ? c.local : value;
      }

      // ---------------------------------------------------------------- slider
      function makeSlider(el, opts) {
        var startX = 0, startY = 0, active = false, down = false, pid = null;
        function valueAt(x) {
          var r = el.getBoundingClientRect(), pad = (el.querySelector('.thumb').offsetWidth || 26) / 2;
          return Math.min(1, Math.max(0, (x - r.left - pad) / Math.max(1, r.width - 2 * pad)));
        }
        function set(v, done) { v = Math.round(v * 1000) / 1000; paintSlider(el, v); opts.onChange(v, done); }
        el.addEventListener('pointerdown', function (e) {
          if (e.button > 0 || el.classList.contains('disabled')) return;
          down = true; active = false; startX = e.clientX; startY = e.clientY; pid = e.pointerId;
          if (e.pointerType === 'mouse') { active = true; begin(); set(valueAt(e.clientX), false); }
          try { el.setPointerCapture(pid); } catch (err) {}
        });
        el.addEventListener('pointermove', function (e) {
          if (!down || e.pointerId !== pid) return;
          if (!active) {
            if (Math.abs(e.clientX - startX) < 6) return;
            if (Math.abs(e.clientY - startY) > Math.abs(e.clientX - startX)) { down = false; return; }
            active = true; begin();
          }
          e.preventDefault();
          set(valueAt(e.clientX), false);
        });
        function begin() { el.classList.add('dragging'); opts.onBegin(); }
        function finish(e, cancelled) {
          if (!down || e.pointerId !== pid) return;
          down = false;
          if (!active && !cancelled) { begin(); set(valueAt(e.clientX), true); }
          else if (active) set(valueAt(e.clientX), true);
          el.classList.remove('dragging');
          opts.onEnd();
        }
        el.addEventListener('pointerup', function (e) { finish(e, false); });
        el.addEventListener('pointercancel', function (e) {
          if (!down || e.pointerId !== pid) return;
          down = false;
          if (active) { el.classList.remove('dragging'); opts.onEnd(); }
        });
        el.addEventListener('keydown', function (e) {
          var v = +el.dataset.v || 0, step = { ArrowRight: 0.05, ArrowUp: 0.05, ArrowLeft: -0.05, ArrowDown: -0.05, PageUp: 0.1, PageDown: -0.1 }[e.key];
          if (e.key === 'Home') step = -1; if (e.key === 'End') step = 1;
          if (step === undefined) return;
          e.preventDefault();
          opts.onBegin(); set(Math.min(1, Math.max(0, v + step)), true); opts.onEnd();
        });
      }
      function paintSlider(el, v) {
        el.dataset.v = v;
        el.style.setProperty('--v', v);
        var pct = Math.round(v * 100);
        el.setAttribute('aria-valuenow', pct);
        el.setAttribute('aria-valuetext', pct + '%');
      }
      function bindVolume(el, key, makeCommand, onPaint) {
        makeSlider(el, {
          onBegin: function () { control(key, makeCommand).dragging = true; },
          onChange: function (v) { setLocal(key, v, makeCommand); if (onPaint) onPaint(v); },
          onEnd: function () { var c = control(key, makeCommand); c.dragging = false; pumpControl(c); }
        });
      }

      // ---------------------------------------------------------------- rendering
      var ICONS = { laptop: 'i-laptop', desktop: 'i-desktop', display: 'i-display', usb: 'i-usb', bluetooth: 'i-bluetooth',
        headphones: 'i-headphones', airpods: 'i-headphones', speaker: 'i-speaker', airplay: 'i-airplay', homepod: 'i-homepod', homepodMini: 'i-homepodmini',
        appleTV: 'i-tv', airportExpress: 'i-router', mac: 'i-macmini', satellite: 'i-macmini', chromecast: 'i-cast' };
      function iconFor(s) { return ICONS[s.icon] || (s.kind === 'local' ? 'i-speaker' : s.kind === 'chromecast' ? 'i-cast' : 'i-airplay'); }

      function svgUse(id, cls) {
        var NS = 'http://www.w3.org/2000/svg', svg = doc.createElementNS(NS, 'svg'), use = doc.createElementNS(NS, 'use');
        use.setAttribute('href', '#' + id); svg.appendChild(use);
        if (cls) svg.setAttribute('class', cls);
        return svg;
      }
      function el(tag, cls, text) { var e = doc.createElement(tag); if (cls) e.className = cls; if (text != null) e.textContent = text; return e; }

      function makeRow(s) {
        var row = el('div', 'row'); row.dataset.id = s.id;
        var tile = el('div', 'tile'); tile.appendChild(svgUse(iconFor(s)));
        var info = el('div', 'info'), name = el('div', 'name'), status = el('div', 'status');
        info.appendChild(name); info.appendChild(status);
        var tx = el('button', 'tx'); tx.type = 'button'; tx.appendChild(svgUse('i-tx')); tx.appendChild(el('span', 'spin'));
        var vol = el('div', 'vol'), slider = el('div', 'slider');
        slider.setAttribute('role', 'slider'); slider.tabIndex = 0;
        slider.setAttribute('aria-valuemin', '0'); slider.setAttribute('aria-valuemax', '100');
        var track = el('div', 'track'); track.appendChild(el('div', 'fill')); slider.appendChild(track); slider.appendChild(el('div', 'thumb'));
        vol.appendChild(svgUse('i-vol0')); vol.appendChild(slider); vol.appendChild(svgUse('i-vol3'));
        row.appendChild(tile); row.appendChild(info); row.appendChild(tx); row.appendChild(vol);
        row.refs = { tile: tile, name: name, status: status, tx: tx, slider: slider, icon: '' };
        var id = s.id;
        tx.addEventListener('click', function () {
          var sp = speaker(id); if (!sp) return;
          var key = 'active:' + id, on = effective(key, sp.isActive);
          setLocal(key, !on, function (v) { return { type: 'setSpeakerActive', id: id, active: v }; });
          render();
        });
        bindVolume(slider, 'volume:' + id, function (v) { return { type: 'setSpeakerVolume', id: id, volume: v }; });
        return row;
      }
      function speaker(id) {
        if (!state) return null;
        for (var i = 0; i < state.speakers.length; i++) if (state.speakers[i].id === id) return state.speakers[i];
        return null;
      }

      function updateRow(row, s) {
        var r = row.refs;
        var active = effective('active:' + s.id, s.isActive), st = s.state;
        if (controls['active:' + s.id]) {
          var on = s.isActive && (s.state === 'playing' || s.state === 'reconnecting' || s.state === 'waiting');
          st = active ? (on ? s.state : 'connecting') : 'off';
        }
        if (row.dataset.state !== st) row.dataset.state = st;
        row.classList.toggle('unavailable', s.isAvailable === false);
        var icon = iconFor(s);
        if (r.icon !== icon) { r.tile.textContent = ''; r.tile.appendChild(svgUse(icon)); r.icon = icon; }
        if (r.name.textContent !== s.name) r.name.textContent = s.name;
        r.status.textContent = '';
        if (st === 'reconnecting') {
          r.status.appendChild(el('span', 'warn', 'Reconnecting…'));
          if (s.detail) r.status.appendChild(doc.createTextNode(' · ' + s.detail));
        } else if (st === 'waiting') r.status.textContent = 'Not available — will connect when it appears';
        else if (s.isAvailable === false) r.status.textContent = 'Unavailable' + (s.detail ? ' · ' + s.detail : '');
        else if (st === 'playing' || st === 'connecting') {
          r.status.appendChild(el('span', 'accent', st === 'playing' ? 'Playing' : 'Connecting…'));
          if (st === 'playing' && s.detail) r.status.appendChild(doc.createTextNode(' · ' + s.detail));
        } else if (st === 'failed') r.status.appendChild(el('span', 'bad', s.failure || 'Couldn’t connect'));
        else r.status.textContent = s.detail || 'Off';
        r.tx.setAttribute('aria-pressed', active ? 'true' : 'false');
        r.tx.setAttribute('aria-label', (active ? 'Stop playing on ' : 'Play on ') + s.name);
        r.tx.disabled = s.isAvailable === false && !active;
        var txIcon = st === 'failed' ? 'warn' : st === 'waiting' ? 'wait' : 'tx';
        if ((r.tx.dataset.icon || 'tx') !== txIcon) {
          r.tx.textContent = ''; r.tx.appendChild(svgUse('i-' + txIcon)); r.tx.appendChild(el('span', 'spin'));
          r.tx.dataset.icon = txIcon;
        }
        var v = effective('volume:' + s.id, s.volume);
        paintSlider(r.slider, v);
        r.slider.classList.toggle('inactive', st !== 'playing' && st !== 'connecting' && st !== 'reconnecting');
        r.slider.setAttribute('aria-label', 'Volume for ' + s.name);
      }

      function renderList(container, list, emptyText) {
        var seen = {};
        if (!list.length) {
          if (!container.querySelector('.empty')) { container.textContent = ''; container.appendChild(el('div', 'empty', emptyText)); }
          return;
        }
        var empty = container.querySelector('.empty'); if (empty) empty.remove();
        list.forEach(function (s, i) {
          var row = rows[s.id];
          if (!row) row = rows[s.id] = makeRow(s);
          seen[s.id] = true;
          if (container.children[i] !== row) container.insertBefore(row, container.children[i] || null);
          updateRow(row, s);
        });
        Array.prototype.slice.call(container.children).forEach(function (child) {
          if (child.dataset && child.dataset.id && !seen[child.dataset.id] && child.parentNode === container) {
            container.removeChild(child);
            if (!isListed(child.dataset.id)) delete rows[child.dataset.id];
          }
        });
      }
      function isListed(id) { return !!speaker(id); }

      function render() {
        if (!state) return;
        setSenderName(state.senderName);
        var srcName = state.sourceName || 'No source';
        $('src-name').textContent = srcName;
        var capturing = !!state.isCapturing;
        var detail = capturing ? (state.sourceDetail ? 'Capturing · ' + state.sourceDetail : 'Capturing') : (state.sourceName ? 'Paused' : 'Choose a source on the Mac');
        $('src-detail').textContent = detail;
        $('src-dot').className = 'dot' + (capturing ? ' on' : '');
        $('src-tile').className = 'src-tile' + (capturing ? '' : ' idle');
        $('src-icon').setAttribute('href', state.sourceIcon === 'input' ? '#i-mic' : state.sourceIcon === 'app' ? '#i-app' : '#i-wave');
        var hasLevels = (state.capabilities || []).indexOf('levels') >= 0;
        $('meter').hidden = !hasLevels;
        $('meter').classList.toggle('off', !capturing);

        var local = [], network = [];
        state.speakers.forEach(function (s) { (s.kind === 'local' ? local : network).push(s); });
        renderList($('list-local'), local, 'No output devices');
        renderList($('list-network'), network, 'No network speakers found');

        var mv = effective('master', state.masterVolume);
        paintSlider($('master'), mv);
        $('master-value').textContent = Math.round(mv * 100) + '%';

        var playing = 0, connecting = 0, failed = 0, reconnecting = 0, waiting = 0;
        state.speakers.forEach(function (s) {
          var row = rows[s.id], st = row ? row.dataset.state : s.state;
          if (st === 'playing') playing++; else if (st === 'connecting') connecting++; else if (st === 'failed') failed++;
          else if (st === 'reconnecting') reconnecting++; else if (st === 'waiting') waiting++;
        });
        var parts = [];
        if (playing) parts.push('Playing on ' + playing + (playing === 1 ? ' speaker' : ' speakers'));
        if (connecting) parts.push(connecting + ' connecting');
        if (reconnecting) parts.push(reconnecting + ' reconnecting');
        if (waiting) parts.push(waiting + ' waiting');
        if (failed) parts.push(failed + ' failed');
        $('summary').textContent = parts.length ? parts.join(' · ') : 'No speakers playing';
        $('summary-dot').className = 'dot' + (playing ? ' on' : '');
      }

      function dB(v) { if (v <= 0.0001) return 0; var d = 20 * Math.log10(v); return Math.min(1, Math.max(0, (d + 50) / 50)); }
      function renderLevels() {
        $('lvl-l').style.clipPath = 'inset(0 ' + ((1 - dB(levels.l)) * 100).toFixed(1) + '% 0 0)';
        $('lvl-r').style.clipPath = 'inset(0 ' + ((1 - dB(levels.r)) * 100).toFixed(1) + '% 0 0)';
      }

      function onState(s) {
        if (!s || !Array.isArray(s.speakers)) return;
        state = s;
        reconcile();
        render();
        renderConnection();
        if (!$('main').hidden) return;
        show('main');
      }

      bindVolume($('master'), 'master', function (v) { return { type: 'setMasterVolume', volume: v }; },
        function (v) { $('master-value').textContent = Math.round(v * 100) + '%'; });

      // ---------------------------------------------------------------- menu
      $('menu-btn').addEventListener('click', function () { $('menu-sub').textContent = 'Connected · ' + location.host; $('menu').hidden = false; });
      $('menu-close').addEventListener('click', function () { $('menu').hidden = true; });
      $('menu').addEventListener('click', function (e) { if (e.target === $('menu')) $('menu').hidden = true; });
      $('unpair-btn').addEventListener('click', function () {
        $('menu').hidden = true;
        var t = token;
        fetch('/api/unpair', { method: 'POST', headers: { 'Authorization': 'Bearer ' + t }, cache: 'no-store' }).catch(function () {});
        unauthorized('This device was disconnected. Enter the code shown on the Mac to connect again.');
      });

      // ---------------------------------------------------------------- boot
      setSenderName(senderName);
      var m = /(?:^#|&)t=([A-Za-z0-9_-]{8,64})/.exec(location.hash || '');
      if (m) {
        pendingTicket = m[1];
        try { history.replaceState(null, '', location.pathname + location.search); } catch (e) {}
      }
      token = loadToken();
      if (token) start();
      else if (pendingTicket) { var t0 = pendingTicket; pendingTicket = null; $('boot-label').textContent = 'Pairing with ' + senderName + '…'; pair({ ticket: t0 }); }
      else showPair();

      window.__synccast = { state: function () { return state; }, conn: function () { return conn; }, controls: function () { return controls; } };
    })();
    """#
}
