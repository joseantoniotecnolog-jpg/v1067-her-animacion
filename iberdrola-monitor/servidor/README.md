# Vigilante de cargadores en Google Cloud

Una máquina gratuita de Google consulta los dos cargadores **cada minuto**, las
24 horas, y te manda una notificación al iPhone (app **ntfy**) cuando uno queda
**libre**. El iPhone puede estar bloqueado.

```
Iberdrola ◀── consulta cada 60 s ── máquina Google (vigilante.py)
                                          │
                       push ntfy ◀────────┤  avisos: LIBRE / sesión caduca
Atajo iPhone ── POST /sesion (HTTPS) ────▶┘  renovar la sesión cada ~10 h
```

## Archivos
- `instalar-google.sh`: lo único que necesitas. Crea y configura la máquina.
  Lleva dentro una copia de `vigilante.py`.
- `vigilante.py`: el programa que corre en la máquina (por si quieres leerlo o
  probarlo).

## 1. Cuenta de Google Cloud (una sola vez)
1. Entra en <https://console.cloud.google.com> con tu cuenta de Google.
2. Acepta las condiciones y crea un proyecto, por ejemplo «cargadores».
3. Google pide una tarjeta para activar la facturación. La máquina **e2-micro**
   en `us-central1` está en el nivel gratuito, pero **revisa la facturación los
   primeros días**: Google puede cobrar la IP pública (unos 3–4 USD al mes).
   En *Facturación → Presupuestos* puedes crear una alerta de 1 €.

## 2. Instalar (5 minutos, se puede hacer desde el iPhone)
1. Abre <https://shell.cloud.google.com>. Se abre una terminal.
2. Menú **⋮ → Subir (Upload)** y elige `instalar-google.sh`.
3. Escribe:
   ```bash
   gcloud config set project TU_PROYECTO
   bash instalar-google.sh
   ```
4. Te preguntará el nombre del tema de ntfy. Pulsa Intro para usar uno aleatorio.
5. Al final verás algo así. **Guárdalo**:
   ```
   Tema de ntfy:            cargadores-1a2b3c4d5e6f
   Dirección para subir:    https://34-1-2-3.sslip.io/sesion
   Dirección para estado:   https://34-1-2-3.sslip.io/estado
   Clave (cabecera X-Clave): 0123456789abcdef...
   ```

## 3. Avisos en el iPhone
Instala **ntfy** (App Store), pulsa **+** y suscríbete al tema que te dio el
instalador. Activa sus notificaciones. Los avisos de «LIBRE» llegan con prioridad
alta.

## 4. Atajos del iPhone

### Atajo «Subir sesión Iberdrola»
App **Atajos** → **+** → añade estas acciones:
1. **Obtener portapapeles**
2. **Obtener contenido de URL**
   - URL: `https://…sslip.io/sesion` (la tuya)
   - Pulsa *Mostrar más*: **Método** `POST`
   - **Cabeceras**: añade `X-Clave` = tu clave
   - **Cuerpo de la solicitud**: `Archivo` → elige la variable **Portapapeles**
3. **Mostrar resultado** (con *Contenido de la URL*)

### Atajo «Estado cargadores»
1. **Obtener contenido de URL**: `https://…sslip.io/estado`, método `GET`,
   cabecera `X-Clave` = tu clave.
2. **Mostrar resultado**

## 5. Uso diario
- Cuando te llegue **«⏳ Sesión a punto de caducar»** (cada ~10 h):
  1. Activa Stream y abre la app de Iberdrola en el mapa de los cargadores.
  2. En Stream, abre la petición `getMapChargePoints` y cópiala entera (cabeceras + cuerpo).
  3. Pulsa el Atajo **Subir sesión Iberdrola**. Te contestará con el estado
     actual de los dos cargadores.
- Si recibes **«Iberdrola rechaza la consulta… aunque el token aún vale»**,
  Iberdrola está bloqueando al servidor de Google (protección antibots). Dímelo y
  buscamos alternativa.

## Mantenimiento
- Ver el registro:
  `gcloud compute ssh cargadores --zone us-central1-a --command "sudo journalctl -u cargadores -n 50"`
- Actualizar el programa: sube la nueva versión de `instalar-google.sh` y
  ejecútalo otra vez. Conserva la clave, el tema y la sesión.
- Borrarlo todo:
  `gcloud compute instances delete cargadores --zone us-central1-a` y
  `gcloud compute firewall-rules delete cargadores-web`.

## Seguridad
- La sesión solo viaja por HTTPS (certificado automático de Let's Encrypt
  vía Caddy y `sslip.io`). Sin la clave, el servidor no acepta nada.
- La sesión se guarda en la máquina con permisos solo para el servicio.
- Cualquiera que conozca el nombre del tema de ntfy puede leer los avisos (solo
  dicen libre/ocupado). Usa un nombre difícil de adivinar.
