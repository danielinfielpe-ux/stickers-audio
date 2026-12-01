package main

import (
	"bytes"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"google.golang.org/protobuf/proto"
)

func detectAudioMime(data []byte) string {
	if len(data) >= 4 && bytes.Equal(data[:4], []byte("OggS")) {
		return "audio/ogg; codecs=opus"
	}
	if len(data) >= 8 && bytes.Equal(data[4:8], []byte("ftyp")) {
		return "audio/mp4"
	}
	return "audio/ogg; codecs=opus"
}

// buildSoundStickerMessage constructs the WhatsApp protobuf Message wrapping
// StickerMessage (carrying AudioMessage in field 26) inside AudioStickerMessage (field 134).
// Matches `WA-audio-stickers/docs/como-funciona.md` (clean AudioMessage without PTT or Waveform).
func buildSoundStickerMessage(
	stickerUp whatsmeow.UploadResponse,
	audioUp whatsmeow.UploadResponse,
	seconds uint32,
	side uint32,
	audioMime string,
) *waE2E.Message {
	if seconds == 0 {
		seconds = 1
	}
	if side == 0 {
		side = 512
	}
	if audioMime == "" {
		audioMime = "audio/ogg; codecs=opus"
	}
	ts := time.Now().Unix()
	stickerMime := "image/webp"
	isAnim := true

	audioMsg := &waE2E.AudioMessage{
		URL:               proto.String(audioUp.URL),
		DirectPath:        proto.String(audioUp.DirectPath),
		MediaKey:          audioUp.MediaKey,
		FileSHA256:        audioUp.FileSHA256,
		FileEncSHA256:     audioUp.FileEncSHA256,
		FileLength:        proto.Uint64(audioUp.FileLength),
		Mimetype:          proto.String(audioMime),
		Seconds:           proto.Uint32(seconds),
		MediaKeyTimestamp: proto.Int64(ts),
	}

	stickerMsg := &waE2E.StickerMessage{
		URL:               proto.String(stickerUp.URL),
		DirectPath:        proto.String(stickerUp.DirectPath),
		MediaKey:          stickerUp.MediaKey,
		FileSHA256:        stickerUp.FileSHA256,
		FileEncSHA256:     stickerUp.FileEncSHA256,
		FileLength:        proto.Uint64(stickerUp.FileLength),
		Mimetype:          proto.String(stickerMime),
		Width:             proto.Uint32(side),
		Height:            proto.Uint32(side),
		IsAnimated:        &isAnim,
		MediaKeyTimestamp: proto.Int64(ts),
		Audio: &waE2E.StickerMessage_AudioMessage{
			AudioMessage: audioMsg,
		},
	}

	return &waE2E.Message{
		AudioStickerMessage: &waE2E.FutureProofMessage{
			Message: &waE2E.Message{
				StickerMessage: stickerMsg,
			},
		},
	}
}

func buildPlainStickerMessage(
	stickerUp whatsmeow.UploadResponse,
	side uint32,
	isAnimated bool,
) *waE2E.Message {
	if side == 0 {
		side = 512
	}
	ts := time.Now().Unix()
	stickerMime := "image/webp"
	return &waE2E.Message{
		StickerMessage: &waE2E.StickerMessage{
			URL:               proto.String(stickerUp.URL),
			DirectPath:        proto.String(stickerUp.DirectPath),
			MediaKey:          stickerUp.MediaKey,
			FileSHA256:        stickerUp.FileSHA256,
			FileEncSHA256:     stickerUp.FileEncSHA256,
			FileLength:        proto.Uint64(stickerUp.FileLength),
			Mimetype:          proto.String(stickerMime),
			Width:             proto.Uint32(side),
			Height:            proto.Uint32(side),
			IsAnimated:        proto.Bool(isAnimated),
			MediaKeyTimestamp: proto.Int64(ts),
		},
	}
}
