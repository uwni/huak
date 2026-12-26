'use strict';
const vscode = acquireVsCodeApi();
const canvas = document.getElementById('canvas');
const image = document.getElementById('picture');
const zoom = document.getElementById('zoom');
const saved = vscode.getState();
let scale = saved?.source === document.title ? saved.scale : 1;
let drag;

function layout() {
    if (!image.naturalWidth || !image.naturalHeight) return;
    const factor = scale ?? Math.min(1, canvas.clientWidth / image.naturalWidth, canvas.clientHeight / image.naturalHeight);
    image.style.width = `${image.naturalWidth * factor}px`;
    zoom.textContent = `${scale === null ? 'Fit · ' : ''}${Number((factor * 100).toPrecision(4))}%`;
}

function setScale(next, pointer) {
    const before = image.getBoundingClientRect();
    if (!before.width || !before.height || !image.naturalWidth) return;
    const viewport = canvas.getBoundingClientRect();
    const x = pointer?.clientX ?? viewport.left + canvas.clientWidth / 2;
    const y = pointer?.clientY ?? viewport.top + canvas.clientHeight / 2;
    // Limit layout dimensions, independently of the panel size.
    const limit = 16000000 / Math.max(image.naturalWidth, image.naturalHeight);
    scale = next === null ? null : Math.min(limit, Math.max(1 / Math.max(image.naturalWidth, image.naturalHeight), next));
    layout();
    if (scale === null) canvas.scrollTo(0, 0);
    else {
        const after = image.getBoundingClientRect();
        canvas.scrollBy(after.left + (x - before.left) * after.width / before.width - x,
            after.top + (y - before.top) * after.height / before.height - y);
    }
    vscode.setState({ source: document.title, scale });
}

function magnify(factor, pointer) {
    const current = scale ?? image.getBoundingClientRect().width / image.naturalWidth;
    setScale(current * factor, pointer);
}

canvas.addEventListener('wheel', event => {
    if (!(event.ctrlKey || event.metaKey) || !event.deltaY) return;
    event.preventDefault();
    const pixels = event.deltaY * [1, 16, canvas.clientHeight][event.deltaMode];
    magnify(Math.exp(-Math.max(-100, Math.min(100, pixels)) * 0.005), event);
}, { passive: false });
window.addEventListener('keydown', event => {
    if (event.altKey) return;
    const modified = event.ctrlKey || event.metaKey;
    if (modified ? !['+', '=', '-', '0'].includes(event.key) : event.key !== 'f') return;
    event.preventDefault();
    event.stopImmediatePropagation();
    if (event.key === 'f') setScale(null);
    else if (event.key === '0') setScale(1);
    else magnify(event.key === '-' ? 0.8 : 1.25);
}, true);

image.addEventListener('pointerdown', event => {
    if (event.button !== 0 || drag) return;
    image.setPointerCapture(event.pointerId);
    drag = { id: event.pointerId, x: event.clientX + canvas.scrollLeft, y: event.clientY + canvas.scrollTop };
});
image.addEventListener('pointermove', event => {
    if (drag?.id === event.pointerId) canvas.scrollTo(drag.x - event.clientX, drag.y - event.clientY);
});
image.addEventListener('lostpointercapture', () => { drag = undefined; });
image.addEventListener('load', layout);
new ResizeObserver(() => { if (scale === null) layout(); }).observe(canvas);

window.addEventListener('message', ({ data }) => {
    document.getElementById('status').textContent = data.status;
    const error = document.getElementById('error');
    error.textContent = data.error;
    error.hidden = !data.error;
    document.getElementById('empty').hidden = Boolean(data.image);
    image.hidden = !data.image;
    if (data.image && image.getAttribute('src') !== data.image) image.src = data.image;
});
vscode.postMessage('ready');
