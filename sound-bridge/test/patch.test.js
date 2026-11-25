'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { proto } = require('@whiskeysockets/baileys');
const {
    installStickerAudioPatch,
    attachAudio,
    detachAudio,
    embeddedAudioSize
} = require('../sticker-audio-patch');

test('embeds AudioMessage into StickerMessage protobuf field 26', () => {
    installStickerAudioPatch(proto);
    const fakeSha = Uint8Array.from(Array.from({ length: 32 }, (_, i) => i + 1));
    const audioBytes = proto.Message.AudioMessage.encode(
        proto.Message.AudioMessage.create({
            mimetype: 'audio/ogg; codecs=opus',
            seconds: 45,
            ptt: true,
            waveform: Uint8Array.from(new Array(64).fill(50))
        })
    ).finish();

    attachAudio(fakeSha, audioBytes);
    try {
        const msg = proto.Message.create({
            stickerMessage: {
                mimetype: 'image/webp',
                fileSha256: fakeSha,
                isAnimated: true,
                width: 512,
                height: 512
            }
        });
        const encoded = Buffer.from(proto.Message.encode(msg).finish());
        const size = embeddedAudioSize(encoded);
        assert.equal(size, audioBytes.length);
    } finally {
        detachAudio(fakeSha);
    }

    // Detached sticker must not carry field 26
    const plain = proto.Message.create({
        stickerMessage: {
            mimetype: 'image/webp',
            fileSha256: fakeSha,
            isAnimated: true
        }
    });
    const plainEncoded = Buffer.from(proto.Message.encode(plain).finish());
    assert.equal(embeddedAudioSize(plainEncoded), null);
});
