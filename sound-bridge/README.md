# Stickers Sound Bridge

Puente local basado en [Baileys](https://github.com/WhiskeySockets/Baileys) (mismo mecanismo de `whatsapp-sound-sticker-bot`) para enviar **stickers con sonido real a WhatsApp** (campo protobuf 26, hasta **60 segundos**) directamente desde la app Android **Stickers**.

## Cómo usarlo

1. En tu PC (en la misma red Wi-Fi que tu celular), ejecutá:
   - Windows: doble clic en `start.cmd` (o `npm install && npm start`)
   - Linux / macOS: `./start.sh`
2. La consola imprimirá la URL Wi-Fi, por ejemplo:
   ```text
   Wi-Fi:  http://192.168.1.50:3847
   ```
3. Vinculá WhatsApp de una de estas dos formas:
   - Escaneando el **QR** de la consola con **WhatsApp → Dispositivos vinculados → Vincular un dispositivo**, o
   - Desde la misma app Android (**Enviar con sonido a WhatsApp → Vincular con código**), escribiendo tu número con código de país.
4. En la app Android, abrí cualquier sticker con audio (o el botón **Enviar con sonido** en un pack), pegá la URL `http://192.168.x.x:3847` y tocá **Enviar**.
   - Si dejás el destinatario vacío, se envía a tu propio chat **"Mensajes para ti"** para que lo guardes en favoritos al instante.

## Seguridad y privacidad

- La sesión de WhatsApp queda solo en `whatsapp_session/` en tu PC (ya está en `.gitignore`; nunca la compartas).
- Opcionalmente podés crear un archivo `.env` con `BRIDGE_TOKEN=tu-clave-secreta` y `PORT=3847`.
- **Aviso**: Usa el protocolo de dispositivos vinculados (Baileys, no oficial). Usalo para fines personales y sin spam.
