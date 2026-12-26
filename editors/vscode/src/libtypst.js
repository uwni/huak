'use strict';
const vscode = require('vscode');
const fs = require('node:fs/promises');
const path = require('node:path');
const { createHash } = require('node:crypto');
const { promisify } = require('node:util');
const execFile = promisify(require('node:child_process').execFile);
const { resolveExecutable, libraryName } = require('./server');

const repository = 'uwni/huak';
const releasePage = `https://github.com/${repository}/releases/tag/`;

function releaseTag(input) {
    let tag = input.trim();
    if (tag.startsWith(releasePage)) tag = tag.slice(releasePage.length).replace(/\/$/, '');
    if (/^[a-f0-9]{40}$/i.test(tag)) tag = 'libtypst-nightly-' + tag.toLowerCase();
    if (/^libtypst-[a-zA-Z0-9._-]+$/.test(tag)) return tag;
}

async function request(url, timeout = 15000) {
    const response = await fetch(url, {
        headers: { 'User-Agent': 'huak-vscode' }, signal: AbortSignal.timeout(timeout)
    });
    if (!response.ok) throw new Error(`GitHub returned HTTP ${response.status} for ${url}`);
    return response;
}

const releases = `https://api.github.com/repos/${repository}/releases`;

// Pre-manifest archives are identified by immutable archive digest, not by
// release date or a guessed commit range.
const legacyAbi = require('./legacy-abi.json');

function releaseAbi(assets, digest) {
    const manifests = assets.filter(item => item.name.startsWith('libtypst-abi-'));
    if (manifests.length > 1) return;
    const value = manifests.length
        ? /^libtypst-abi-([0-9]+\.[0-9]+)\.json$/.exec(manifests[0].name)?.[1]
        : legacyAbi[digest];
    if (!value) return;
    const [major, minor] = value.split('.').map(Number);
    if (major <= 65535 && minor <= 65535) return { major, minor };
}

function version({ major, minor }) {
    return `${major}.${minor}`;
}

function candidate(release, name, host) {
    const tag = release.tag_name;
    if (release.draft || !tag || releaseTag(tag) !== tag) return;
    const asset = release.assets.find(item => item.name === name);
    if (!asset || !/^sha256:[a-f0-9]{64}$/.test(asset.digest)) return;
    const library = releaseAbi(release.assets, asset.digest);
    // Same compatibility rule as src/typst/binding.zig. The native probe also
    // checks the actual binary's version, symbols and required capabilities.
    if (!library || library.major !== host.major || library.minor < host.minor) return;
    return {
        label: release.name || tag,
        description: `${release.published_at.slice(0, 10)} · ABI ${version(library)}`,
        detail: tag,
        published: release.published_at, tag, asset
    };
}

async function chooseRelease(platform) {
    const { abi: host } = require('../native/include/libtypst.json');
    const name = `libtypst-${platform}.tar.gz`;
    const items = new Map();
    const more = { label: '$(chevron-down) Load older releases' };
    const manual = { label: '$(edit) Enter a tag, commit SHA or release URL…' };
    const retry = { label: '$(refresh) Retry GitHub request', retry: true };
    async function load(page) {
        let response;
        try {
            response = await request(`${releases}?per_page=30&page=${page}`);
            for (const row of await response.json()) {
                const item = candidate(row, name, host);
                if (item) items.set(item.tag, item);
            }
        } catch (error) {
            return [...items.values(), { ...retry, detail: error.message }, manual];
        }
        const choices = [...items.values()].sort((a, b) => b.published.localeCompare(a.published));
        if (response.headers.get('link')?.includes('rel="next"')) choices.push(more);
        if (!choices.length) return [{ ...manual, detail: 'No compatible releases found. Enter a version manually.' }];
        return [...choices, manual];
    }
    let page = 1;
    for (;;) {
        const choice = await vscode.window.showQuickPick(load(page), {
            title: `Install libtypst · ${platform} · host ABI ${version(host)}`,
            placeHolder: 'Choose a compatible uwni/huak release to set the user library path',
            matchOnDescription: true, matchOnDetail: true
        });
        if (!choice || choice.asset) return choice;
        if (choice === more) { page++; continue; }
        if (choice.retry) continue;
        const input = await vscode.window.showInputBox({
            title: 'Install libtypst from uwni/huak',
            prompt: 'Paste a release tag, full commit SHA or release URL',
            validateInput: value => releaseTag(value) ? undefined : 'Enter a libtypst release from uwni/huak.'
        });
        if (!input) return;
        const tag = releaseTag(input);
        if (!tag) throw new Error('Invalid libtypst release.');
        const release = await (await request(`${releases}/tags/${tag}`)).json();
        const selected = candidate(release, name, host);
        if (!selected) throw new Error(`${tag} has no verified ${platform} archive compatible with ABI ${version(host)}.`);
        return selected;
    }
}

async function download(storage, { tag, asset }, command) {
    const { name } = asset;
    const url = `https://github.com/${repository}/releases/download/${tag}/${name}`;
    const bytes = Buffer.from(await (await request(url, 120000)).arrayBuffer());
    const digest = createHash('sha256').update(bytes).digest('hex');
    if ('sha256:' + digest !== asset.digest) throw new Error('libtypst checksum mismatch.');

    const root = path.join(storage, 'libtypst', tag);
    await fs.mkdir(root, { recursive: true });
    const stage = await fs.mkdtemp(path.join(root, 'install-'));
    const library = libraryName(process.platform);
    const destination = path.join(root, digest);
    try {
        const options = { cwd: stage, windowsHide: true, timeout: 30000 };
        await fs.writeFile(path.join(stage, name), bytes);
        await execFile('tar', ['-xzf', name, library], options);
        if (!(await fs.lstat(path.join(stage, library))).isFile()) throw new Error('Expected a regular library file.');
        // Exercise actual typesetting before changing the user's working configuration.
        await fs.writeFile(path.join(stage, 'probe.huak'), `import drawing.drawing
import paint.{picture, label}
pic := picture(40, 40)
default pic
drawing pic do
    +label(typ[Huak], (5, 20))
end
`);
        await execFile(command, ['run', 'probe.huak', '--libtypst', path.join(stage, library), '--output', 'probe.svg'], options);
        await fs.mkdir(destination, { recursive: true });
        const file = path.join(destination, library);
        try {
            await fs.link(path.join(stage, library), file);
        } catch (error) {
            if (error.code !== 'EEXIST' || !(await fs.readFile(file)).equals(await fs.readFile(path.join(stage, library)))) throw error;
        }
        return file;
    } finally {
        await fs.rm(stage, { recursive: true, force: true, maxRetries: 3 });
    }
}

async function installLibtypst(context) {
    const platform = { 'darwin-arm64': 'macos-arm64', 'linux-x64': 'linux-x86_64', 'win32-x64': 'windows-x86_64' }[`${process.platform}-${process.arch}`];
    if (!platform) throw new Error('No libtypst release for this extension host.');
    const selected = await chooseRelease(platform);
    if (!selected) return;
    const { tag } = selected;
    const uri = vscode.window.activeTextEditor?.document.uri;
    const settings = vscode.workspace.getConfiguration('huak', uri);
    const { command } = resolveExecutable(undefined, {});
    const file = await vscode.window.withProgress({
        location: vscode.ProgressLocation.Notification, title: `Installing ${tag} (${platform})`
    }, () => download(context.globalStorageUri.fsPath, selected, command));
    await settings.update('libtypstPath', file, vscode.ConfigurationTarget.Global);
    if (vscode.workspace.getConfiguration('huak', uri).get('libtypstPath') !== file) {
        vscode.window.showWarningMessage('libtypst installed. This workspace overrides huak.libtypstPath.');
    } else vscode.window.showInformationMessage(`Huak: installed ${tag}.`);
}

module.exports = { installLibtypst };
