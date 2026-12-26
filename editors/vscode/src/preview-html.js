'use strict';
const { randomBytes } = require('node:crypto');

function escape(value) {
    return String(value).replace(/[&<>"']/g, character => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[character]));
}

function previewHtml(cspSource, script, state) {
    const nonce = randomBytes(16).toString('hex');
    const command = (name, args) => escape(`command:${name}?${encodeURIComponent(JSON.stringify(args))}`);
    return `<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src ${escape(cspSource)}; style-src 'nonce-${nonce}'; script-src 'nonce-${nonce}'; base-uri 'none'; form-action 'none'">
<style nonce="${nonce}">
html,body{height:100%}body{box-sizing:border-box;margin:0;padding:16px;display:flex;flex-direction:column;gap:12px;color:var(--vscode-editor-foreground);background:var(--vscode-editor-background);font-family:var(--vscode-font-family)}
header{display:flex;align-items:center;gap:12px;flex-wrap:wrap}#zoom{font-variant-numeric:tabular-nums}h1{font-size:14px;font-weight:600;margin:0}a{color:var(--vscode-textLink-foreground)}
:focus-visible{outline:1px solid var(--vscode-focusBorder);outline-offset:1px}
#status{margin:0;color:var(--vscode-descriptionForeground);font-size:12px}pre{margin:0;max-height:25vh;overflow:auto;white-space:pre-wrap;overflow-wrap:anywhere;color:var(--vscode-errorForeground);border-left:3px solid currentColor;padding:8px 12px}
#canvas{flex:1;min-height:0;min-width:0;overflow:auto}#picture{display:block;max-width:none;max-height:none;height:auto;background:white;user-select:none;cursor:grab}#picture:active{cursor:grabbing}[hidden]{display:none!important}
</style><title>${escape(state.source)} · ${escape(state.name)}</title><script nonce="${nonce}" src="${escape(script)}" defer></script></head><body>
<header><h1>${escape(state.title)}</h1>
<span id="zoom" title="Ctrl/Cmd + wheel or +/− to zoom, 0 for 100%, F to fit. Drag to pan."></span>
<a href="${command('huak.exportPicture', [state.source, state.name])}">Export…</a>
<a href="${command('huak.selectPreviewOutput', [state.source])}">Choose output</a><a href="${command('huak.preview', [state.source, state.name])}">Render / Restart</a><a href="command:huak.stopPreview">Stop</a></header>
<p id="status" role="status">Starting render…</p><pre id="error" role="alert" hidden></pre>
<div id="canvas" tabindex="0" aria-label="Picture preview"><p id="empty">No rendered image yet.</p><img id="picture" draggable="false" alt="${escape(state.title)}" hidden></div>
</body></html>`;
}

function previewNotice(title, status) {
    return `<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'"></head>
<body><h1>${escape(title)}</h1><p role="status">${escape(status)}</p></body></html>`;
}

module.exports = { previewHtml, previewNotice };
