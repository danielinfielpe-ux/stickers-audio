'use strict';

/**
 * Local WhatsApp Sound Sticker Bridge Server.
 *
 * Connects to WhatsApp as a linked device (via Baileys) and exposes a small local
 * HTTP API for the Stickers Android app to send real sound stickers (WebP + Ogg/Opus
 * embedded in StickerMessage protobuf field 26, up to 60 seconds).
 */

const http = require('node:http');
const os = require('node:os');
const fs = require('node:fs');
const path = require('node:path');
const pino = require('pino');
const qrcode = require('qrcode-terminal');
const {
    default: makeWASocket,
    useMultiFileAuthState,
    fetchLatestBaileysVersion,
    DisconnectReason,
    prepareWAMessageMedia,
    generateWAMessageFromContent,
    proto
} = require('@whiskeysockets/baileys');

const {
    installStickerAudioPatch,
    attachAudio,
    detachAudio,
    embeddedAudioSize
} = require('./sticker-audio-patch');

// Load optional .env file next to server.js
const envPath = path.join(__dirname, '.env');
if (fs.existsSync(envPath)) {
    for (const line of fs.readFileSync(envPath, 'utf8').split(/\r?\n/)) {
        const trimmed = line.trim();
        if (!trimmed || trimmed.startsWith('#')) continue;
        const eq = trimmed.indexOf('=');
        if (eq > 0) {
            const key = trimmed.slice(0, eq).trim();
            const val = trimmed.slice(eq + 1).trim().replace(/^["']|["']$/g, '');
            if (!(key in process.env)) process.env[key] = val;
        }
    }
}

const PORT = Number(process.env.PORT || 3847);
const HOST = process.env.HOST || '0.0.0.0';
const SESSION_DIR = path.resolve(__dirname, process.env.SESSION_DIR || 'whatsapp_session');
const BRIDGE_TOKEN = (process.env.BRIDGE_TOKEN || '').trim();
const MAX_BODY_BYTES = 12 * 1024 * 1024; // 12 MB JSON limit
const AUDIO_MIMETYPE = 'audio/ogg; codecs=opus';

installStickerAudioPatch(proto);

/** @type {any} */
let sock = null;
let connectionStatus = 'starting'; // starting | qr | connecting | open | logged_out | closed
let latestQr = null;
let latestPairingCode = null;
let lastError = null;
let reconnecting = false;

function getLanAddresses() {
    const nets = os.networkInterfaces();
    const out = [];
    for (const entries of Object.values(nets)) {
        for (const net of entries || []) {
            if (net.family === 'IPv4' && !net.internal) {
                out.push(net.address);
            }
        }
    }
    return out;
}

function normalizePhoneToJid(rawPhone) {
    const digits = String(rawPhone || '').replace(/[^\d]/g, '');
    if (!digits) return null;
    return `${digits}@s.whatsapp.net`;
}

function getOwnChatJid() {
    if (!sock || !sock.user || !sock.user.id) return null;
    // Strip device suffix (e.g. "5491112345678:12@s.whatsapp.net" -> "5491112345678@s.whatsapp.net")
    const base = sock.user.id.replace(/:\d+(?=@)/, '');
    return base;
}

function getOwnUserDisplay() {
    const jid = getOwnChatJid();
    if (!jid) return null;
    return jid.split('@')[0];
}

async function connectWhatsApp() {
    if (reconnecting) return;
    reconnecting = true;
    connectionStatus = 'connecting';
    lastError = null;
    try {
        fs.mkdirSync(SESSION_DIR, { recursive: true });
        const { state, saveCreds } = await useMultiFileAuthState(SESSION_DIR);
        const { version } = await fetchLatestBaileysVersion();

        sock = makeWASocket({
            version,
            auth: state,
            logger: pino({ level: 'silent' }),
            browser: ['Stickers Sound Bridge', 'Chrome', '1.0.0']
        });

        sock.ev.on('creds.update', saveCreds);

        sock.ev.on('connection.update', ({ connection, lastDisconnect, qr }) => {
            if (qr) {
                latestQr = qr;
                connectionStatus = 'qr';
                console.log('\n[LOGIN] Escanea este QR desde WhatsApp > Dispositivos vinculados > Vincular un dispositivo:');
                qrcode.generate(qr, { small: true });
                console.log('[LOGIN] O vincula con código de 8 caracteres directamente desde la app Android.\n');
            }
            if (connection === 'open') {
                latestQr = null;
                latestPairingCode = null;
                lastError = null;
                connectionStatus = 'open';
                console.log(`[WHATSAPP] Conectado como +${getOwnUserDisplay()}`);
            } else if (connection === 'close') {
                const status = lastDisconnect?.error?.output?.statusCode;
                const msg = lastDisconnect?.error?.message || `code ${status}`;
                console.log(`[WHATSAPP] Conexion cerrada (${msg})`);
                if (status === DisconnectReason.loggedOut) {
                    connectionStatus = 'logged_out';
                    lastError = 'Sesion cerrada desde WhatsApp. Borra la sesion o vuelve a vincular.';
                    sock = null;
                    return;
                }
                connectionStatus = 'closed';
                lastError = msg;
                setTimeout(() => {
                    connectWhatsApp().catch((e) => {
                        lastError = e.message;
                        console.error(`[ERR] reconnect failed: ${e.message}`);
                    });
                }, 2500);
            }
        });
    } catch (e) {
        connectionStatus = 'closed';
        lastError = e.message;
        console.error(`[ERR] connectWhatsApp failed: ${e.message}`);
    } finally {
        reconnecting = false;
    }
}

async function sendSoundStickerBuffer({
    webpBuffer,
    audioBuffer,
    audioMimeType,
    seconds,
    waveformArray,
    targetPhone,
    isAnimated = true
}) {
    if (!sock || connectionStatus !== 'open') {
        throw new Error('WhatsApp no esta conectado en el puente. Vincula tu cuenta primero.');
    }
    const chatJid = normalizePhoneToJid(targetPhone) || getOwnChatJid();
    if (!chatJid) {
        throw new Error('No se pudo determinar el chat destino.');
    }

    const safeSeconds = Math.max(1, Math.min(60, Math.round(Number(seconds) || 1)));
    const mime = (audioMimeType && audioMimeType.includes('opus')) ? AUDIO_MIMETYPE : (audioMimeType || AUDIO_MIMETYPE);
    const waveform = Uint8Array.from(
        Array.isArray(waveformArray) && waveformArray.length === 64
            ? waveformArray.map((v) => Math.max(0, Math.min(100, Math.round(Number(v) || 0))))
            : new Array(64).fill(35)
    );

    const uploadOptions = { upload: sock.waUploadToServer };

    const uploadedAudio = await prepareWAMessageMedia(
        { audio: audioBuffer, mimetype: mime, seconds: safeSeconds },
        uploadOptions
    );
    const uploadedSticker = await prepareWAMessageMedia(
        { sticker: webpBuffer, isAnimated: Boolean(isAnimated) },
        uploadOptions
    );

    const audio = uploadedAudio.audioMessage;
    const audioMessageBytes = proto.Message.AudioMessage.encode(
        proto.Message.AudioMessage.create({
            url: audio.url,
            mimetype: mime,
            fileSha256: audio.fileSha256,
            fileLength: audio.fileLength,
            seconds: safeSeconds,
            ptt: true,
            mediaKey: audio.mediaKey,
            fileEncSha256: audio.fileEncSha256,
            directPath: audio.directPath,
            mediaKeyTimestamp: audio.mediaKeyTimestamp || Math.floor(Date.now() / 1000),
            waveform
        })
    ).finish();

    const sticker = uploadedSticker.stickerMessage;
    sticker.isAnimated = Boolean(isAnimated);
    sticker.width = 512;
    sticker.height = 512;

    attachAudio(sticker.fileSha256, audioMessageBytes);
    try {
        const message = generateWAMessageFromContent(
            chatJid,
            { stickerMessage: sticker },
            { userJid: getOwnChatJid() }
        );
        const encoded = Buffer.from(proto.Message.encode(message.message).finish());
        const audioSize = embeddedAudioSize(encoded);
        if (audioSize === null) {
            throw new Error('Fallo la inyeccion del campo protobuf 26 en StickerMessage');
        }
        await sock.relayMessage(chatJid, message.message, { messageId: message.key.id });
        console.log(`[SENT] Sound sticker -> ${chatJid} (${safeSeconds}s, webp=${Math.round(webpBuffer.length / 1024)}KB, audio=${Math.round(audioBuffer.length / 1024)}KB, field26=${audioSize}B)`);
        return {
            ok: true,
            messageId: message.key.id,
            chatJid,
            seconds: safeSeconds,
            embeddedAudioBytes: audioSize
        };
    } finally {
        detachAudio(sticker.fileSha256);
    }
}

function sendJson(res, statusCode, payload) {
    const body = JSON.stringify(payload);
    res.writeHead(statusCode, {
        'Content-Type': 'application/json; charset=utf-8',
        'Content-Length': Buffer.byteLength(body),
        'Access-Control-Allow-Origin': '*',
        'Access-Control-Allow-Headers': 'Content-Type, Authorization',
        'Access-Control-Allow-Methods': 'GET, POST, OPTIONS'
    });
    res.end(body);
}

function readJsonBody(req) {
    return new Promise((resolve, reject) => {
        const chunks = [];
        let total = 0;
        req.on('data', (chunk) => {
            total += chunk.length;
            if (total > MAX_BODY_BYTES) {
                reject(new Error('Payload too large'));
                req.destroy();
                return;
            }
            chunks.push(chunk);
        });
        req.on('end', () => {
            try {
                const raw = Buffer.concat(chunks).toString('utf8');
                resolve(raw ? JSON.parse(raw) : {});
            } catch {
                reject(new Error('Invalid JSON body'));
            }
        });
        req.on('error', reject);
    });
}

function checkAuth(req) {
    if (!BRIDGE_TOKEN) return true;
    const header = req.headers.authorization || '';
    return header === `Bearer ${BRIDGE_TOKEN}`;
}

const server = http.createServer(async (req, res) => {
    if (req.method === 'OPTIONS') {
        res.writeHead(204, {
            'Access-Control-Allow-Origin': '*',
            'Access-Control-Allow-Headers': 'Content-Type, Authorization',
            'Access-Control-Allow-Methods': 'GET, POST, OPTIONS'
        });
        res.end();
        return;
    }

    if (!checkAuth(req)) {
        sendJson(res, 401, { ok: false, error: 'Token invalido (Authorization: Bearer <token>)' });
        return;
    }

    const url = (req.url || '/').split('?')[0];

    try {
        if (req.method === 'GET' && (url === '/' || url === '/api/status')) {
            sendJson(res, 200, {
                ok: true,
                connected: connectionStatus === 'open',
                status: connectionStatus,
                phone: getOwnUserDisplay(),
                hasQr: Boolean(latestQr),
                pairingCode: latestPairingCode,
                lastError
            });
            return;
        }

        if (req.method === 'POST' && url === '/api/pair') {
            const body = await readJsonBody(req);
            const digits = String(body.phoneNumber || '').replace(/[^\d]/g, '');
            if (digits.length < 8) {
                sendJson(res, 400, { ok: false, error: 'Ingresa tu numero con codigo de pais (solo digitos, ej: 5491112345678)' });
                return;
            }
            if (connectionStatus === 'open') {
                sendJson(res, 200, { ok: true, alreadyConnected: true, phone: getOwnUserDisplay() });
                return;
            }
            if (!sock) {
                await connectWhatsApp();
            }
            const code = await sock.requestPairingCode(digits);
            latestPairingCode = code;
            console.log(`[LOGIN] Codigo de vinculacion para +${digits}: ${code}`);
            sendJson(res, 200, { ok: true, pairingCode: code });
            return;
        }

        if (req.method === 'POST' && url === '/api/logout') {
            try {
                if (sock) await sock.logout();
            } catch { /* ignore */ }
            sock = null;
            latestQr = null;
            latestPairingCode = null;
            fs.rmSync(SESSION_DIR, { recursive: true, force: true });
            connectionStatus = 'logged_out';
            setTimeout(() => connectWhatsApp().catch(() => {}), 800);
            sendJson(res, 200, { ok: true });
            return;
        }

        if (req.method === 'POST' && url === '/api/send-sound-sticker') {
            const body = await readJsonBody(req);
            if (!body.webpBase64 || !body.audioBase64) {
                sendJson(res, 400, { ok: false, error: 'Faltan webpBase64 o audioBase64' });
                return;
            }
            const webpBuffer = Buffer.from(body.webpBase64, 'base64');
            const audioBuffer = Buffer.from(body.audioBase64, 'base64');
            if (webpBuffer.length === 0 || audioBuffer.length === 0) {
                sendJson(res, 400, { ok: false, error: 'Archivo WebP o audio vacio' });
                return;
            }
            if (webpBuffer.length > 512 * 1024) {
                sendJson(res, 400, { ok: false, error: `Sticker WebP pesa ${Math.round(webpBuffer.length / 1024)} KB (limite 500 KB)` });
                return;
            }

            const result = await sendSoundStickerBuffer({
                webpBuffer,
                audioBuffer,
                audioMimeType: body.audioMimeType || AUDIO_MIMETYPE,
                seconds: body.seconds,
                waveformArray: body.waveform,
                targetPhone: body.targetPhone,
                isAnimated: body.isAnimated !== false
            });
            sendJson(res, 200, result);
            return;
        }

        sendJson(res, 404, { ok: false, error: 'Endpoint no encontrado' });
    } catch (error) {
        console.error(`[ERR] ${req.method} ${url}: ${error.message}`);
        sendJson(res, 500, { ok: false, error: error.message });
    }
});

server.listen(PORT, HOST, () => {
    console.log('==============================================================');
    console.log('  Stickers Sound Bridge (WhatsApp Protobuf Field 26 - 60s)');
    console.log('==============================================================');
    console.log(`  Local:  http://127.0.0.1:${PORT}`);
    for (const ip of getLanAddresses()) {
        console.log(`  Wi-Fi:  http://${ip}:${PORT}   <-- pone esta URL en tu celular`);
    }
    if (BRIDGE_TOKEN) {
        console.log('  Auth:   Token activo (BRIDGE_TOKEN)');
    }
    console.log('==============================================================\n');
    connectWhatsApp();
});
