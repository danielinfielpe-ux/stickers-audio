package main

import (
	"encoding/json"
	"strings"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"google.golang.org/protobuf/proto"
)

func parseWaveform(waveformJson string) []byte {
	trimmed := strings.TrimSpace(waveformJson)
	if trimmed == "" || trimmed == "null" {
		return nil
	}
	var vals []int
	if err := json.Unmarshal([]byte(trimmed), &vals); err != nil || len(vals) == 0 {
		return nil
	}
	out := make([]byte, 64)
	for i := 0; i < 64; i++ {
		idx := (i * len(vals)) / 64
		v := vals[idx]
		if v < 0 {
			v = 0
		} else if v > 100 {
			v = 100
		}
		out[i] = byte(v)
	}
	return out
}

// buildSoundStickerMessage constructs the WhatsApp protobuf Message wrapping
// StickerMessage (carrying AudioMessage in field 26) inside AudioStickerMessage (field 134).
func buildSoundStickerMessage(
	stickerUp whatsmeow.UploadResponse,
	audioUp whatsmeow.UploadResponse,
	seconds uint32,
	side uint32,
	waveform []byte,
) *waE2E.Message {
	if seconds == 0 {
		seconds = 1
	}
	if side == 0 {
		side = 512
	}
	ts := time.Now().Unix()
	stickerMime := "image/webp"
	audioMime := "audio/ogg; codecs=opus"
	isAnim := true
	ptt := true

	audioMsg := &waE2E.AudioMessage{
		URL:               proto.String(audioUp.URL),
		DirectPath:        proto.String(audioUp.DirectPath),
		MediaKey:          audioUp.MediaKey,
		FileSHA256:        audioUp.FileSHA256,
		FileEncSHA256:     audioUp.FileEncSHA256,
		FileLength:        proto.Uint64(audioUp.FileLength),
		Mimetype:          proto.String(audioMime),
		Seconds:           proto.Uint32(seconds),
		PTT:               &ptt,
		MediaKeyTimestamp: proto.Int64(ts),
		Waveform:          waveform,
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
