'use strict';
const fs = require('node:fs');
const path = require('node:path');

function configuredPath(value, folder) {
    if (!value) return undefined;
    const expanded = value.replaceAll('${workspaceFolder}', folder || '');
    return folder && !path.isAbsolute(expanded) ? path.resolve(folder, expanded) : expanded;
}

function libraryName(platform) {
    return platform === 'win32' ? 'typst.dll' : platform === 'darwin' ? 'libtypst.dylib' : 'libtypst.so';
}

function resolveTool(folder, configured, libraryPath, name, platform) {
    const executable = platform === 'win32' ? `${name}.exe` : name;
    const library = libraryName(platform);
    const runtime = path.join(__dirname, '..', 'native');
    let command = configuredPath(configured, folder);
    let libtypst = configuredPath(libraryPath, folder);

    // Choose a whole installation. A workspace Debug library must never
    // shadow the library shipped with the extension's ReleaseFast tools.
    if (!command && fs.existsSync(runtime)) {
        command = path.join(runtime, 'bin', executable);
        libtypst ||= path.join(runtime, 'lib', library);
    } else if (folder) {
        const local = path.join(folder, 'zig-out', 'bin', executable);
        if (!command && fs.existsSync(local)) command = local;
        libtypst ||= [
            path.join(folder, 'zig-out', 'lib', library),
            ...['debug', 'release'].map(profile => path.join(folder, 'libtypst', 'target', profile, library)),
        ].find(candidate => fs.existsSync(candidate));
    }
    return {
        command: command || executable,
        args: libtypst ? ['--libtypst', libtypst] : [],
        options: folder ? { cwd: folder } : undefined
    };
}

function resolveServer(folder, settings = {}, platform = process.platform) {
    return resolveTool(folder, settings.serverPath, settings.libtypstPath, 'huak-lsp', platform);
}

function resolveExecutable(folder, settings = {}, platform = process.platform) {
    return resolveTool(folder, settings.executablePath, settings.libtypstPath, 'huak', platform);
}

module.exports = { libraryName, resolveServer, resolveExecutable, configuredPath };
