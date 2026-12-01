package main

import (
	"testing"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/encoding/protowire"
	"google.golang.org/protobuf/proto"
)

func TestBuildSoundStickerMessageProtobuf(t *testing.T) {
	stickerUp := whatsmeow.UploadResponse{
		URL:           "https://mmg.whatsapp.net/sticker.enc",
		DirectPath:    "/v/t62.15575-24/sticker",
		MediaKey:      make([]byte, 32),
		FileSHA256:    make([]byte, 32),
		FileEncSHA256: make([]byte, 32),
		FileLength:    12345,
	}
	audioUp := whatsmeow.UploadResponse{
		URL:           "https://mmg.whatsapp.net/audio.enc",
		DirectPath:    "/v/t62.7114-24/audio",
		MediaKey:      make([]byte, 32),
		FileSHA256:    make([]byte, 32),
		FileEncSHA256: make([]byte, 32),
		FileLength:    6789,
	}
	waveform := make([]byte, 64)
	waveform[0] = 42

	msg := buildSoundStickerMessage(stickerUp, audioUp, 11, 512, waveform)

	// 1. Verify events.UnwrapMessage resolves AudioStickerMessage -> StickerMessage
	unwrapped := events.UnwrapMessage(msg)
	if unwrapped.GetStickerMessage() == nil {
		t.Fatalf("expected unwrapped message to carry StickerMessage")
	}
	if unwrapped.GetStickerMessage().GetAudioMessage() == nil {
		t.Fatalf("expected StickerMessage to embed AudioMessage")
	}
	if unwrapped.GetStickerMessage().GetAudioMessage().GetSeconds() != 11 {
		t.Fatalf("expected audio seconds=11, got %d", unwrapped.GetStickerMessage().GetAudioMessage().GetSeconds())
	}

	// 2. Marshal and inspect raw protobuf tags: Message field 134 -> Message field 26 -> StickerMessage field 26 (AudioMessage)
	raw, err := proto.Marshal(msg)
	if err != nil {
		t.Fatalf("proto.Marshal failed: %v", err)
	}

	var decoded waE2E.Message
	if err := proto.Unmarshal(raw, &decoded); err != nil {
		t.Fatalf("proto.Unmarshal failed: %v", err)
	}
	if decoded.GetAudioStickerMessage().GetMessage().GetStickerMessage().GetAudioMessage().GetURL() != audioUp.URL {
		t.Fatalf("round-trip AudioMessage URL mismatch")
	}

	// Verify wire tag 134 on Message and wire tag 26 on StickerMessage directly
	innerMsgBytes, ok := findLengthDelimitedField(raw, 134)
	if !ok {
		t.Fatalf("missing field 134 (audioStickerMessage) on Message wire output")
	}
	msg1Bytes, ok := findLengthDelimitedField(innerMsgBytes, 1)
	if !ok {
		t.Fatalf("missing field 1 (message) on FutureProofMessage wire output")
	}
	stickerBytes, ok := findLengthDelimitedField(msg1Bytes, 26)
	if !ok {
		t.Fatalf("missing field 26 (stickerMessage) on Message wire output")
	}
	audioBytes, ok := findLengthDelimitedField(stickerBytes, 26)
	if !ok || len(audioBytes) == 0 {
		t.Fatalf("missing field 26 (audioMessage) inside StickerMessage wire output")
	}
}

func findLengthDelimitedField(b []byte, want protowire.Number) ([]byte, bool) {
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return nil, false
		}
		b = b[n:]
		if typ == protowire.BytesType {
			val, m := protowire.ConsumeBytes(b)
			if m < 0 {
				return nil, false
			}
			if num == want {
				return val, true
			}
			b = b[m:]
		} else {
			m := protowire.ConsumeFieldValue(num, typ, b)
			if m < 0 {
				return nil, false
			}
			b = b[m:]
		}
	}
	return nil, false
}
