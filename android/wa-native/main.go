package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"regexp"
	"strings"
	"sync"
	"time"
	"unsafe"

	_ "github.com/mattn/go-sqlite3"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/store/sqlstore"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	waLog "go.mau.fi/whatsmeow/util/log"
	"google.golang.org/protobuf/proto"
)

const maxMediaBytes = 1_000_000
const maxStickerBytes = 10_000_000

var nonDigitsRe = regexp.MustCompile(`[^0-9]`)

var (
	mu          sync.Mutex
	dbPathVal   string
	container   *sqlstore.Container
	client      *whatsmeow.Client
	stateStr    = "disconnected"
	pairingCode string
	lastError   string
)

type statusPayload struct {
	Ok          bool   `json:"ok,omitempty"`
	State       string `json:"state"`
	LoggedIn    bool   `json:"loggedIn"`
	Connected   bool   `json:"connected"`
	Jid         string `json:"jid,omitempty"`
	Phone       string `json:"phone,omitempty"`
	PairingCode string `json:"pairingCode,omitempty"`
	LastError   string `json:"lastError,omitempty"`
}

func toCJson(v any) *C.char {
	b, err := json.Marshal(v)
	if err != nil {
		b = []byte(`{"ok":false,"error":"json marshal failed"}`)
	}
	return C.CString(string(b))
}

func errJson(msg string) *C.char {
	return toCJson(map[string]any{"ok": false, "error": msg})
}

func currentStatusLocked() statusPayload {
	var jidStr, phoneStr string
	var loggedIn, connected bool
	if client != nil {
		connected = client.IsConnected()
		if client.Store != nil && client.Store.ID != nil {
			nonAD := client.Store.ID.ToNonAD()
			jidStr = nonAD.String()
			phoneStr = nonAD.User
			loggedIn = client.IsLoggedIn() || nonAD.User != ""
		}
	}
	st := stateStr
	if loggedIn && connected {
		st = "connected"
	} else if loggedIn && st == "disconnected" {
		st = "logged_in"
	}
	return statusPayload{
		Ok:          true,
		State:       st,
		LoggedIn:    loggedIn,
		Connected:   connected,
		Jid:         jidStr,
		Phone:       phoneStr,
		PairingCode: pairingCode,
		LastError:   lastError,
	}
}

func attachEventHandler(cli *whatsmeow.Client) {
	cli.AddEventHandler(func(rawEvt any) {
		mu.Lock()
		defer mu.Unlock()
		if client != cli {
			return
		}
		switch evt := rawEvt.(type) {
		case *events.PairSuccess:
			pairingCode = ""
			lastError = ""
			stateStr = "connected"
		case *events.PairError:
			lastError = fmt.Sprintf("Error vinculando: %v", evt.Error)
			stateStr = "error"
		case *events.Connected:
			pairingCode = ""
			lastError = ""
			stateStr = "connected"
		case *events.Disconnected:
			if cli.Store != nil && cli.Store.ID != nil {
				stateStr = "disconnected"
			}
		case *events.LoggedOut:
			pairingCode = ""
			stateStr = "logged_out"
			lastError = fmt.Sprintf("Sesión cerrada (%v)", evt.Reason)
		case *events.ConnectFailure:
			lastError = fmt.Sprintf("Error de conexión (%v)", evt.Reason)
			stateStr = "error"
		}
	})
}

func openOrGetClientLocked() (*whatsmeow.Client, error) {
	if dbPathVal == "" {
		return nil, fmt.Errorf("base de datos no inicializada")
	}
	if container == nil {
		store.DeviceProps.Os = proto.String("Chrome (Android)")
		store.DeviceProps.RequireFullSync = proto.Bool(false)
		dsn := fmt.Sprintf("file:%s?_foreign_keys=on&_busy_timeout=5000", dbPathVal)
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		c, err := sqlstore.New(ctx, "sqlite3", dsn, waLog.Noop)
		if err != nil {
			return nil, fmt.Errorf("sqlstore.New: %w", err)
		}
		container = c
	}
	if client != nil {
		return client, nil
	}
	dev, err := container.GetFirstDevice(context.Background())
	if err != nil {
		return nil, fmt.Errorf("GetFirstDevice: %w", err)
	}
	cli := whatsmeow.NewClient(dev, waLog.Noop)
	attachEventHandler(cli)
	client = cli
	return cli, nil
}

func recreateFreshClientLocked() (*whatsmeow.Client, error) {
	if client != nil {
		old := client
		client = nil
		old.Disconnect()
		if old.Store != nil && old.Store.ID != nil {
			_ = old.Store.Delete(context.Background())
		}
	}
	dev := container.NewDevice()
	cli := whatsmeow.NewClient(dev, waLog.Noop)
	attachEventHandler(cli)
	client = cli
	return cli, nil
}

func ensureConnected(ctx context.Context) (*whatsmeow.Client, error) {
	mu.Lock()
	cli, err := openOrGetClientLocked()
	if err != nil {
		mu.Unlock()
		return nil, err
	}
	if cli.Store == nil || cli.Store.ID == nil {
		mu.Unlock()
		return nil, fmt.Errorf("no hay una cuenta de WhatsApp vinculada")
	}
	alreadyConn := cli.IsConnected()
	mu.Unlock()

	if !alreadyConn {
		if err := cli.Connect(); err != nil && !strings.Contains(strings.ToLower(err.Error()), "already connected") {
			return nil, fmt.Errorf("error conectando con WhatsApp: %w", err)
		}
		deadline := time.Now().Add(15 * time.Second)
		for time.Now().Before(deadline) {
			if cli.IsConnected() {
				break
			}
			select {
			case <-ctx.Done():
				return nil, ctx.Err()
			case <-time.After(150 * time.Millisecond):
			}
		}
		if !cli.IsConnected() {
			return nil, fmt.Errorf("tiempo de espera agotado conectando con WhatsApp")
		}
		// Give Noise/authenticated handshake a moment to settle if just connected.
		time.Sleep(400 * time.Millisecond)
	}
	return cli, nil
}

//export WaInit
func WaInit(dbPath *C.char) *C.char {
	p := C.GoString(dbPath)
	mu.Lock()
	dbPathVal = p
	cli, err := openOrGetClientLocked()
	if err != nil {
		lastError = err.Error()
		mu.Unlock()
		return errJson(err.Error())
	}
	hasSession := cli.Store != nil && cli.Store.ID != nil
	alreadyConn := cli.IsConnected()
	if hasSession && !alreadyConn {
		stateStr = "connecting"
	}
	st := currentStatusLocked()
	mu.Unlock()

	if hasSession && !alreadyConn {
		go func(c *whatsmeow.Client) {
			_ = c.Connect()
		}(cli)
	}
	return toCJson(st)
}

//export WaGetStatus
func WaGetStatus() *C.char {
	mu.Lock()
	defer mu.Unlock()
	if container != nil && client == nil {
		_, _ = openOrGetClientLocked()
	}
	return toCJson(currentStatusLocked())
}

//export WaPairPhone
func WaPairPhone(phone *C.char) *C.char {
	digits := nonDigitsRe.ReplaceAllString(C.GoString(phone), "")
	if len(digits) < 7 {
		return errJson("Ingresá tu número con código de país (ej: 5491112345678)")
	}
	if strings.HasPrefix(digits, "0") {
		return errJson("Escribí el código de país sin 0 inicial (ej: 54911...)")
	}

	mu.Lock()
	if _, err := openOrGetClientLocked(); err != nil {
		mu.Unlock()
		return errJson(err.Error())
	}
	if client.Store != nil && client.Store.ID != nil {
		st := currentStatusLocked()
		mu.Unlock()
		return toCJson(map[string]any{
			"ok":              true,
			"alreadyLoggedIn": true,
			"jid":             st.Jid,
			"phone":           st.Phone,
		})
	}

	cli, err := recreateFreshClientLocked()
	if err != nil {
		mu.Unlock()
		return errJson(err.Error())
	}
	pairingCode = ""
	lastError = ""
	stateStr = "connecting"
	mu.Unlock()

	qrChan, err := cli.GetQRChannel(context.Background())
	if err != nil {
		return errJson(fmt.Sprintf("GetQRChannel: %v", err))
	}

	if err := cli.Connect(); err != nil {
		return errJson(fmt.Sprintf("No se pudo conectar a WhatsApp: %v", err))
	}

	// Wait until WhatsApp server emits initial QR handshake item (socket & handshake ready for PairPhone)
	ready := make(chan struct{})
	var readyOnce sync.Once
	go func() {
		for evt := range qrChan {
			switch evt.Event {
			case "code":
				readyOnce.Do(func() { close(ready) })
			case "success":
				readyOnce.Do(func() { close(ready) })
				mu.Lock()
				pairingCode = ""
				lastError = ""
				stateStr = "connected"
				mu.Unlock()
			case "timeout":
				mu.Lock()
				if client == cli && (cli.Store == nil || cli.Store.ID == nil) {
					pairingCode = ""
					stateStr = "disconnected"
					lastError = "El código expiró; pedí uno nuevo."
				}
				mu.Unlock()
			case "error":
				readyOnce.Do(func() { close(ready) })
				mu.Lock()
				if client == cli {
					stateStr = "error"
					if evt.Error != nil {
						lastError = evt.Error.Error()
					}
				}
				mu.Unlock()
			}
		}
	}()

	select {
	case <-ready:
		time.Sleep(400 * time.Millisecond)
	case <-time.After(12 * time.Second):
		if !cli.IsConnected() {
			return errJson("Tiempo agotado conectando con los servidores de WhatsApp.")
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	code, err := cli.PairPhone(ctx, digits, true, whatsmeow.PairClientChrome, "Chrome (Linux)")
	if err != nil {
		mu.Lock()
		lastError = err.Error()
		stateStr = "error"
		mu.Unlock()
		return errJson(fmt.Sprintf("No se pudo generar el código: %v", err))
	}

	cleanCode := strings.ReplaceAll(code, "-", "")
	if len(cleanCode) == 8 && !strings.Contains(code, "-") {
		code = cleanCode[:4] + "-" + cleanCode[4:]
	}

	mu.Lock()
	pairingCode = code
	lastError = ""
	stateStr = "pairing"
	mu.Unlock()

	return toCJson(map[string]any{
		"ok":   true,
		"code": code,
	})
}

func resolveTargetJID(cli *whatsmeow.Client, targetPhone string) types.JID {
	digits := nonDigitsRe.ReplaceAllString(targetPhone, "")
	if digits == "" {
		return cli.Store.ID.ToNonAD()
	}
	return types.NewJID(digits, types.DefaultUserServer)
}

//export WaSendSoundSticker
func WaSendSoundSticker(
	webpPath *C.char,
	oggPath *C.char,
	seconds C.int,
	side C.int,
	waveformJson *C.char,
	targetPhone *C.char,
) *C.char {
	webpBytes, err := os.ReadFile(C.GoString(webpPath))
	if err != nil {
		return errJson(fmt.Sprintf("No se pudo leer el sticker WebP: %v", err))
	}
	oggBytes, err := os.ReadFile(C.GoString(oggPath))
	if err != nil {
		return errJson(fmt.Sprintf("No se pudo leer el audio: %v", err))
	}
	if len(webpBytes) > maxStickerBytes {
		return errJson(fmt.Sprintf("El sticker supera 10 MB (%d KB)", len(webpBytes)/1000))
	}
	if len(oggBytes) > maxMediaBytes {
		return errJson(fmt.Sprintf("El audio supera 1 MB (%d KB)", len(oggBytes)/1000))
	}

	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()

	cli, err := ensureConnected(ctx)
	if err != nil {
		return errJson(err.Error())
	}

	audioUp, err := cli.Upload(ctx, oggBytes, whatsmeow.MediaAudio)
	if err != nil {
		return errJson(fmt.Sprintf("Error subiendo audio: %v", err))
	}
	stickerUp, err := cli.Upload(ctx, webpBytes, whatsmeow.MediaImage)
	if err != nil {
		return errJson(fmt.Sprintf("Error subiendo sticker: %v", err))
	}

	sec := uint32(1)
	if int(seconds) > 1 {
		sec = uint32(seconds)
	}
	sidePx := uint32(512)
	if int(side) >= 64 {
		sidePx = uint32(side)
	}
	_ = C.GoString(waveformJson)
	audioMime := detectAudioMime(oggBytes)

	msg := buildSoundStickerMessage(stickerUp, audioUp, sec, sidePx, audioMime)
	target := resolveTargetJID(cli, C.GoString(targetPhone))
	resp, err := cli.SendMessage(ctx, target, msg)
	if err != nil {
		return errJson(fmt.Sprintf("Error enviando sticker con sonido: %v", err))
	}

	return toCJson(map[string]any{
		"ok":        true,
		"messageId": resp.ID,
		"target":    target.String(),
	})
}

//export WaSendPlainSticker
func WaSendPlainSticker(
	webpPath *C.char,
	side C.int,
	isAnimated C.int,
	targetPhone *C.char,
) *C.char {
	webpBytes, err := os.ReadFile(C.GoString(webpPath))
	if err != nil {
		return errJson(fmt.Sprintf("No se pudo leer el sticker WebP: %v", err))
	}
	if len(webpBytes) > maxStickerBytes {
		return errJson(fmt.Sprintf("El sticker supera 10 MB (%d KB)", len(webpBytes)/1000))
	}

	ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
	defer cancel()

	cli, err := ensureConnected(ctx)
	if err != nil {
		return errJson(err.Error())
	}

	stickerUp, err := cli.Upload(ctx, webpBytes, whatsmeow.MediaImage)
	if err != nil {
		return errJson(fmt.Sprintf("Error subiendo sticker: %v", err))
	}
	sidePx := uint32(512)
	if int(side) >= 64 {
		sidePx = uint32(side)
	}
	msg := buildPlainStickerMessage(stickerUp, sidePx, int(isAnimated) != 0)
	target := resolveTargetJID(cli, C.GoString(targetPhone))
	resp, err := cli.SendMessage(ctx, target, msg)
	if err != nil {
		return errJson(fmt.Sprintf("Error enviando sticker: %v", err))
	}
	return toCJson(map[string]any{
		"ok":        true,
		"messageId": resp.ID,
		"target":    target.String(),
	})
}

//export WaLogout
func WaLogout() *C.char {
	mu.Lock()
	cli := client
	client = nil
	pairingCode = ""
	lastError = ""
	stateStr = "disconnected"
	mu.Unlock()

	if cli != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		_ = cli.Logout(ctx)
		cancel()
		cli.Disconnect()
		if cli.Store != nil && cli.Store.ID != nil {
			_ = cli.Store.Delete(context.Background())
		}
	}
	return toCJson(map[string]any{"ok": true})
}

//export WaFreeString
func WaFreeString(ptr *C.char) {
	if ptr != nil {
		C.free(unsafe.Pointer(ptr))
	}
}

func main() {}
