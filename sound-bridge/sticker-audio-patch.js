'use strict';

/**
 * Sound sticker protobuf patch (field 26 = AudioMessage inside StickerMessage).
 * Adapted from whatsapp-sound-sticker-bot.
 */

const STICKER_AUDIO_FIELD = 26;
const STICKER_AUDIO_TAG = (STICKER_AUDIO_FIELD << 3) | 2;
const MESSAGE_STICKER_FIELD = 26;
const PATCHED = Symbol.for('stickers-sound-bridge.encode-patched');

/** @type {Map<string, Uint8Array>} */
const pendingAudio = new Map();

const keyOf = (fileSha256) => Buffer.from(fileSha256).toString('base64');

function attachAudio(fileSha256, audioMessageBytes) {
    pendingAudio.set(keyOf(fileSha256), audioMessageBytes);
}

function detachAudio(fileSha256) {
    pendingAudio.delete(keyOf(fileSha256));
}

function installStickerAudioPatch(proto) {
    const StickerMessage = proto.Message.StickerMessage;
    if (StickerMessage.encode[PATCHED]) return;

    const originalEncode = StickerMessage.encode;
    const patchedEncode = function (message, writer) {
        const result = originalEncode.call(this, message, writer);
        try {
            if (message && message.fileSha256) {
                const audio = pendingAudio.get(keyOf(message.fileSha256));
                if (audio) result.uint32(STICKER_AUDIO_TAG).bytes(audio);
            }
        } catch (error) {
            console.error(`[ERR] could not embed audio in sticker: ${error.message}`);
        }
        return result;
    };
    patchedEncode[PATCHED] = true;
    StickerMessage.encode = patchedEncode;
}

function readVarint(buffer, position) {
    let result = 0n;
    let shift = 0n;
    for (;;) {
        const byte = buffer[position++];
        if (byte === undefined) throw new Error('unexpected end of buffer');
        result |= BigInt(byte & 0x7f) << shift;
        if (!(byte & 0x80)) return [result, position];
        shift += 7n;
    }
}

function parseRawFields(buffer) {
    const fields = [];
    let position = 0;
    while (position < buffer.length) {
        let tag;
        [tag, position] = readVarint(buffer, position);
        const field = Number(tag >> 3n);
        const wire = Number(tag & 7n);
        if (field === 0) throw new Error('invalid field 0');
        if (wire === 0) {
            let value;
            [value, position] = readVarint(buffer, position);
            fields.push({ field, type: 'varint', value: value.toString() });
        } else if (wire === 1 || wire === 5) {
            const size = wire === 1 ? 8 : 4;
            if (position + size > buffer.length) throw new Error('unexpected end of buffer');
            fields.push({ field, type: wire === 1 ? 'fixed64' : 'fixed32' });
            position += size;
        } else if (wire === 2) {
            let length;
            [length, position] = readVarint(buffer, position);
            const size = Number(length);
            if (position + size > buffer.length) throw new Error('unexpected end of buffer');
            fields.push({ field, type: 'bytes', length: size, payload: buffer.subarray(position, position + size) });
            position += size;
        } else {
            throw new Error(`unsupported wire type ${wire}`);
        }
    }
    return fields;
}

function embeddedAudioSize(encodedMessage) {
    const fields = parseRawFields(encodedMessage);
    const sticker = fields.find((f) => f.field === MESSAGE_STICKER_FIELD && f.type === 'bytes');
    if (!sticker) return null;
    const stickerFields = parseRawFields(sticker.payload);
    const audio = stickerFields.find((f) => f.field === STICKER_AUDIO_FIELD && f.type === 'bytes');
    return audio ? audio.length : null;
}

module.exports = {
    STICKER_AUDIO_FIELD,
    STICKER_AUDIO_TAG,
    attachAudio,
    detachAudio,
    installStickerAudioPatch,
    embeddedAudioSize
};
