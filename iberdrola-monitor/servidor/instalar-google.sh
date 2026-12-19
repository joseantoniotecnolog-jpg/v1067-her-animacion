#!/bin/bash
# Instalador del vigilante de cargadores en Google Cloud (máquina e2-micro gratuita).
# Ejecútalo en Cloud Shell (https://shell.cloud.google.com):   bash instalar-google.sh
# Volver a ejecutarlo es seguro: actualiza el programa y conserva clave, tema y sesión.
set -euo pipefail

VM=cargadores
ZONA=us-central1-a          # e2-micro solo es gratis en us-central1, us-west1 y us-east1
PROYECTO=$(gcloud config get-value project 2>/dev/null || true)
if [ -z "$PROYECTO" ]; then
  echo "❌ No hay proyecto seleccionado. Crea uno en console.cloud.google.com y ejecuta:"
  echo "   gcloud config set project TU_PROYECTO"
  exit 1
fi
echo "▶ Proyecto: $PROYECTO"

echo "▶ Activando Compute Engine (la primera vez tarda 1-2 min)…"
gcloud services enable compute.googleapis.com

STARTUP=$(mktemp)
cat > "$STARTUP" <<'EOF_STARTUP'
#!/bin/bash
# Script de arranque de la máquina: se ejecuta en cada encendido.
set -e
md() { curl -fs -H "Metadata-Flavor: Google" "http://metadata.google.internal/computeMetadata/v1/$1"; }
CLAVE=$(md instance/attributes/cargadores-clave)
TEMA=$(md instance/attributes/cargadores-tema)
TG_TOKEN=$(md instance/attributes/cargadores-telegram-token || true)
TG_CHAT=$(md instance/attributes/cargadores-telegram-chat || true)
IP=$(md instance/network-interfaces/0/access-configs/0/external-ip)
DOMINIO="${IP//./-}.sslip.io"

timedatectl set-timezone Europe/Madrid || true
if ! command -v caddy >/dev/null; then
  apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -yq caddy python3
fi

mkdir -p /opt/cargadores /etc/cargadores
cat > /opt/cargadores/vigilante.py <<'EOF_PY'
#!/usr/bin/env python3
"""
Vigilante de cargadores Iberdrola para un servidor siempre encendido.

- Cada minuto consulta getMapChargePoints con TU sesión de la app.
- Avisa por ntfy (push al iPhone) cuando un cargador pasa a LIBRE,
  cuando la sesión va a caducar y cuando ya ha caducado.
- Escucha en 127.0.0.1:8080 (Caddy lo publica por HTTPS):
    POST /sesion   cabecera X-Clave, cuerpo = petición copiada de Stream (cruda o cURL)
    GET  /estado   cabecera X-Clave  → estado actual en texto

Solo librería estándar de Python 3.
Config: /etc/cargadores/config.json   Datos: $STATE_DIRECTORY o /var/lib/cargadores
"""

from __future__ import annotations

import base64
import gzip
import hmac
import json
import math
import os
import re
import shlex
import sys
import threading
import time
import urllib.error
import urllib.request
import zlib
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CONFIG_PATH = os.environ.get("CARGADORES_CONFIG", "/etc/cargadores/config.json")
DATA_DIR = os.environ.get("STATE_DIRECTORY", "/var/lib/cargadores").split(":")[0]

DEFAULTS = {
    "url_api": "https://eva.iberdrola.com/veappapi/map/getMapChargePoints",
    "cargadores": {"145612": "Puertas de San José", "145613": "Paseo Alfonso XIII"},
    "zona": {"lat": 37.6055, "lon": -0.9795, "radio_m": 420},  # misma zona que el script del iPhone
    "intervalo_segundos": 60,
    "ntfy_servidor": "https://ntfy.sh",
    "ntfy_tema": "",
    "clave": "",
    "escuchar": "127.0.0.1:8080",
    "avisar_tambien_ocupado": False,
    # Avisos también por Telegram (opcional)
    "telegram_token": "",
    "telegram_chat": "",
    # Renovación automática con refresh token (como la app oficial)
    "auth_url": "https://login-rp.iberdrola.com/oauth/token",
    "client_id": "6K4rRPc6x0LmBO7FLWKxrqhBewNEYbuU",
}

UA_AUTH = "azkarga/4430102 CFNetwork/3896.200.61 Darwin/27.2.0"
UA_API = "azkarga/4.43.1 (es.iberdrola.recargaverde; build:4430102; iOS 27.2.0) Alamofire/4.9.1"
HEADERS_APP = {
    "Accept-Language": "es-ES", "Plataforma": "iOS", "versionApp": "IOS-4.43.1",
    "societyId": "1", "darkMode": "1", "Cache-Control": "no-cache",
    "deviceModel": "iPhone18,1", "User-Agent": UA_API,
    "Content-Type": "application/json", "Accept": "application/json",
}

LIBRE, OCUPADO, RESERVADO, FUERA, DESCONOCIDO = (
    "LIBRE", "OCUPADO", "RESERVADO", "FUERA DE SERVICIO", "DESCONOCIDO")
EMOJI = {LIBRE: "🟢", OCUPADO: "🔴", RESERVADO: "🟠", FUERA: "⚫", DESCONOCIDO: "❔"}


def log(*a):
    print(datetime.now().strftime("%d/%m %H:%M:%S"), *a, flush=True)


def cargar_config() -> dict:
    cfg = dict(DEFAULTS)
    if os.path.exists(CONFIG_PATH):
        with open(CONFIG_PATH, encoding="utf-8") as f:
            cfg.update(json.load(f))
    return cfg


CFG = cargar_config()


# ------------------------------------------------------------------ almacén
def ruta(nombre: str) -> str:
    os.makedirs(DATA_DIR, exist_ok=True)
    return os.path.join(DATA_DIR, nombre)


def leer_json(nombre: str, defecto):
    try:
        with open(ruta(nombre), encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return defecto


def guardar_json(nombre: str, valor) -> None:
    tmp = ruta(nombre + ".tmp")
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(valor, f, ensure_ascii=False, indent=1)
    os.chmod(tmp, 0o600)
    os.replace(tmp, ruta(nombre))


# ------------------------------------------------------------------ sesión
def parsear_peticion(texto: str) -> dict:
    """Devuelve las cabeceras de una petición copiada (cruda o cURL)."""
    t = texto.replace("\r\n", "\n").strip()
    headers: dict[str, str] = {}
    if t.startswith("curl") or t.startswith("$ curl"):
        tokens = shlex.split(t.replace("\\\n", " ").lstrip("$ "))
        i = 0
        while i < len(tokens):
            if tokens[i] in ("-H", "--header") and i + 1 < len(tokens) and ":" in tokens[i + 1]:
                k, v = tokens[i + 1].split(":", 1)
                headers[k.strip()] = v.strip()
                i += 2
            elif tokens[i] in ("-b", "--cookie") and i + 1 < len(tokens):
                headers["Cookie"] = tokens[i + 1]
                i += 2
            else:
                i += 1
    else:
        cabecera = t.split("\n\n", 1)[0].split("\n")
        for linea in cabecera[1:] if re.match(r"^[A-Z]+ \S+", cabecera[0]) else cabecera:
            if ":" in linea:
                k, v = linea.split(":", 1)
                headers[k.strip()] = v.strip()
    for h in list(headers):
        if h.lower() in ("content-length", "host", "connection", "accept-encoding"):
            del headers[h]
    if not any(h.lower() == "authorization" for h in headers):
        raise ValueError("No encuentro la cabecera Authorization en lo que has copiado.")
    headers["Content-Type"] = "application/json"
    headers["Accept"] = "application/json"
    return headers


def caducidad(headers: dict) -> float | None:
    auth = next((v for k, v in headers.items() if k.lower() == "authorization"), "")
    try:
        p = auth.split()[1].split(".")[1]
        p += "=" * (-len(p) % 4)
        exp = json.loads(base64.urlsafe_b64decode(p)).get("exp")
        return float(exp) if exp else None
    except Exception:  # noqa: BLE001
        return None


def hora(ts: float | None) -> str:
    return datetime.fromtimestamp(ts).strftime("%H:%M") if ts else "?"


# ------------------------------------------------------------------ consulta
class SesionRechazada(Exception):
    pass


def pedir_token(refresh: str) -> dict:
    """Canjea el refresh token por un access token nuevo (Auth0 de Iberdrola)."""
    datos = json.dumps({"grant_type": "refresh_token", "client_id": CFG["client_id"],
                        "refresh_token": refresh}).encode()
    req = urllib.request.Request(CFG["auth_url"], data=datos, method="POST",
                                 headers={"Content-Type": "application/json", "User-Agent": UA_AUTH})
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            res = json.loads(r.read())
    except urllib.error.HTTPError as e:
        cuerpo = e.read().decode("utf-8", "replace")[:200]
        if e.code in (400, 401, 403):
            raise SesionRechazada(f"renovación rechazada ({e.code}: {cuerpo})")
        raise RuntimeError(f"renovación HTTP {e.code}")
    if not res.get("access_token"):
        raise SesionRechazada("renovación sin access_token")
    return res


def cabeceras_sesion(sesion: dict) -> dict:
    """Devuelve las cabeceras listas para consultar; renueva el token si hace falta."""
    if "refresh" not in sesion:
        return sesion["headers"]
    if not sesion.get("access") or time.time() > sesion.get("exp", 0) - 300:
        res = pedir_token(sesion["refresh"])
        sesion.update(access=res["access_token"],
                      refresh=res.get("refresh_token") or sesion["refresh"],
                      exp=time.time() + int(res.get("expires_in") or 36000))
        guardar_json("sesion.json", sesion)
        log("token renovado, válido hasta", hora(sesion["exp"]))
    return dict(HEADERS_APP, Authorization=f"Bearer {sesion['access']}")


def cuerpo_zona() -> bytes:
    z = CFG["zona"]
    dlat = z["radio_m"] / 111_320
    dlon = z["radio_m"] / (111_320 * math.cos(math.radians(z["lat"])))
    return json.dumps({
        "loadSpeedCodes": [], "placeTypes": [], "connectorTypeCodes": [],
        "autocharge": False, "advantageous": False, "iberdrola": False,
        "latitudeMin": z["lat"] - dlat, "latitudeMax": z["lat"] + dlat,
        "longitudeMin": z["lon"] - dlon, "longitudeMax": z["lon"] + dlon,
    }).encode()


def clasificar(codigo) -> str:
    c = str(codigo or "").upper()
    if c in ("AVAILABLE", "FREE", "DISPONIBLE"):
        return LIBRE
    if c == "RESERVED":
        return RESERVADO
    if c in ("OCCUPIED", "CHARGING", "BUSY", "IN_USE", "PREPARING", "FINISHING"):
        return OCUPADO
    if c in ("UNAVAILABLE", "OUT_OF_SERVICE", "FAULTED", "OFFLINE", "UNKNOWN"):
        return FUERA
    return DESCONOCIDO


def consultar(headers: dict) -> dict:
    h = dict(headers)
    h["Accept-Encoding"] = "gzip, deflate"
    req = urllib.request.Request(CFG["url_api"], data=cuerpo_zona(), headers=h, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            raw = r.read()
            enc = (r.headers.get("Content-Encoding") or "").lower()
    except urllib.error.HTTPError as e:
        if e.code in (401, 403):
            raise SesionRechazada(f"HTTP {e.code}")
        raise RuntimeError(f"HTTP {e.code} {e.reason}")
    if enc == "gzip":
        raw = gzip.decompress(raw)
    elif enc == "deflate":
        raw = zlib.decompress(raw)
    texto = raw.decode("utf-8", "replace")
    try:
        datos = json.loads(texto)
    except ValueError:
        if "<html" in texto[:500].lower():
            raise SesionRechazada("respuesta HTML")
        raise RuntimeError("respuesta no JSON: " + texto[:150])
    if not isinstance(datos, list):
        raise RuntimeError("respuesta inesperada: " + texto[:150])
    res = {}
    for p in datos:
        cid = str(p.get("cpId"))
        if cid in CFG["cargadores"]:
            codigo = (p.get("cpStatus") or {}).get("statusCode")
            res[cid] = {"estado": clasificar(codigo), "codigo": codigo}
    for cid in CFG["cargadores"]:
        res.setdefault(cid, {"estado": DESCONOCIDO, "codigo": "no aparece en la zona"})
    return res


# ------------------------------------------------------------------ avisos
def avisar(titulo: str, mensaje: str, prioridad: int = 3, tags: list | None = None) -> None:
    log("AVISO", titulo, "|", mensaje)
    if CFG.get("telegram_token") and CFG.get("telegram_chat"):
        try:
            d = json.dumps({"chat_id": CFG["telegram_chat"], "text": f"{titulo}\n{mensaje}"}).encode()
            r = urllib.request.Request(f"https://api.telegram.org/bot{CFG['telegram_token']}/sendMessage",
                                       data=d, headers={"Content-Type": "application/json"}, method="POST")
            urllib.request.urlopen(r, timeout=15).close()
        except Exception as e:  # noqa: BLE001
            log("no se pudo enviar Telegram:", e)
    if not CFG.get("ntfy_tema"):
        return
    datos = json.dumps({"topic": CFG["ntfy_tema"], "title": titulo, "message": mensaje,
                        "priority": prioridad, "tags": tags or []}).encode()
    try:
        r = urllib.request.Request(CFG["ntfy_servidor"].rstrip("/") + "/", data=datos,
                                   headers={"Content-Type": "application/json"}, method="POST")
        urllib.request.urlopen(r, timeout=15).close()
    except Exception as e:  # noqa: BLE001
        log("no se pudo enviar ntfy:", e)


# ------------------------------------------------------------------ estado compartido
LOCK = threading.Lock()
ESTADO = leer_json("estado.json", {"cargadores": {}, "ultima": None, "error": None,
                                   "aviso_caducada": False, "aviso_pronto": False})


def estado_json() -> dict:
    with LOCK:
        return {
            "vigilando": bool(ESTADO.get("vigilando")),
            "desde": hora(ESTADO.get("vigilando_desde")) if ESTADO.get("vigilando") else None,
            "ultima": hora(ESTADO.get("ultima")),
            "error": ESTADO.get("error"),
            "cargadores": {CFG["cargadores"][c]: (ESTADO["cargadores"].get(c) or {}).get("estado", DESCONOCIDO)
                           for c in CFG["cargadores"]},
        }


def cambiar_vigilancia(on: bool) -> None:
    with LOCK:
        if on and not ESTADO.get("vigilando"):
            ESTADO.update(vigilando=True, vigilando_desde=time.time())
            avisar("👀 Vigilando", "San José y Alfonso XIII cada minuto. Te aviso aquí cuando quede uno libre.", 2)
        elif not on and ESTADO.get("vigilando"):
            ESTADO.update(vigilando=False)
            avisar("⏹ Vigilancia parada", "La has parado tú.", 2)
        guardar_json("estado.json", ESTADO)
    if on:
        ciclo()  # consulta ya: si alguno está libre, avisa al momento


def resumen() -> str:
    with LOCK:
        lineas = []
        for cid, nombre in CFG["cargadores"].items():
            info = ESTADO["cargadores"].get(cid)
            if info:
                lineas.append(f"{EMOJI[info['estado']]} {nombre}: {info['estado']}")
            else:
                lineas.append(f"❔ {nombre}: sin datos")
        sesion = leer_json("sesion.json", None)
        lineas.append(f"Última consulta: {hora(ESTADO['ultima'])}")
        if sesion and "refresh" in sesion:
            lineas.append("Sesión: se renueva sola")
        else:
            exp = caducidad(sesion["headers"]) if sesion else None
            lineas.append(f"Sesión válida hasta: {hora(exp)}" if exp else "Sin sesión cargada")
        lineas.append(f"Vigilancia: ACTIVA desde {hora(ESTADO.get('vigilando_desde'))}"
                      if ESTADO.get("vigilando") else "Vigilancia: parada")
        if ESTADO.get("error"):
            lineas.append("⚠️ " + ESTADO["error"])
        return "\n".join(lineas)


CICLO = threading.Lock()


def ciclo() -> None:
    """Una consulta completa con sus avisos (nunca dos a la vez)."""
    with CICLO:
        _ciclo()


def _ciclo() -> None:
    sesion = leer_json("sesion.json", None)
    if not sesion:
        with LOCK:
            ESTADO["error"] = "Sin sesión: súbela con el Atajo."
        return
    automatica = "refresh" in sesion
    exp = None if automatica else caducidad(sesion["headers"])
    ahora = time.time()

    if exp and 0 < exp - ahora < 30 * 60 and not ESTADO["aviso_pronto"]:
        avisar("⏳ Sesión Iberdrola a punto de caducar",
               f"Caduca a las {hora(exp)}. Abre la app de Iberdrola, copia la petición en Stream y pulsa el Atajo.",
               4, ["hourglass"])
        ESTADO["aviso_pronto"] = True

    try:
        actual = consultar(cabeceras_sesion(sesion))
    except SesionRechazada as e:
        if automatica and "renovación" not in str(e):
            sesion["exp"] = 0  # fuerza renovar el token en la próxima vuelta
            guardar_json("sesion.json", sesion)
        caducado = automatica and "renovación" in str(e) or (exp is not None and exp <= ahora)
        msg = (("Sesión caducada" + (f" ({e})" if automatica else "")) if caducado else
               f"Iberdrola rechaza la petición ({e}) aunque el token aún vale: "
               "puede que bloquee al servidor de Google")
        with LOCK:
            ESTADO["error"] = msg
            if not ESTADO["aviso_caducada"]:
                avisar("⚠️ " + ("Sesión Iberdrola caducada" if caducado else "Iberdrola rechaza la consulta"),
                       msg + (". Abre «Cargadores Cartagena» en Scriptable y pulsa «Enviar sesión al servidor»."
                              if automatica else ". Copia la petición en Stream y pulsa el Atajo."), 4, ["warning"])
                ESTADO["aviso_caducada"] = True
            guardar_json("estado.json", ESTADO)
        return
    except Exception as e:  # noqa: BLE001
        with LOCK:
            ESTADO["error"] = f"Error de consulta: {e}"
            ESTADO.setdefault("fallos", 0)
            ESTADO["fallos"] += 1
            if ESTADO["fallos"] == 5:
                avisar("⚠️ Vigilante de cargadores", f"5 errores seguidos: {e}", 3, ["warning"])
            guardar_json("estado.json", ESTADO)
        log("error:", e)
        return

    with LOCK:
        for cid, info in actual.items():
            antes = (ESTADO["cargadores"].get(cid) or {}).get("estado")
            if antes and antes != info["estado"] and info["estado"] != DESCONOCIDO:
                log(f"CAMBIO {CFG['cargadores'][cid]}: {antes} → {info['estado']}")
        if ESTADO.get("vigilando"):
            libres = [CFG["cargadores"][c] for c, i in actual.items() if i["estado"] == LIBRE]
            if libres:
                nombres = " y ".join(libres)
                avisar(f"⚡ LIBRE: {nombres}",
                       f"{hora(time.time())} · ¡Corre! Vigilancia parada; pulsa ☁️ Vigilar para volver a empezar.",
                       5, ["electric_plug"])
                ESTADO.update(vigilando=False, encontrado=time.time())
        ESTADO.update(cargadores=actual, ultima=time.time(), error=None,
                      aviso_caducada=False, fallos=0)
        guardar_json("estado.json", ESTADO)


def bucle() -> None:
    while True:
        try:
            ciclo()
        except Exception as e:  # noqa: BLE001
            log("fallo inesperado:", e)
        time.sleep(CFG["intervalo_segundos"])


# ------------------------------------------------------------------ HTTP
class Manejador(BaseHTTPRequestHandler):
    server_version = "cargadores"

    def _autorizado(self) -> bool:
        clave = self.headers.get("X-Clave", "")
        return bool(CFG.get("clave")) and hmac.compare_digest(clave, CFG["clave"])

    def _responder(self, codigo: int, texto: str) -> None:
        b = texto.encode("utf-8")
        self.send_response(codigo)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def _json(self, obj) -> None:
        b = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def do_GET(self):  # noqa: N802
        ruta = self.path.rstrip("/")
        if ruta not in ("/estado", "/estado.json"):
            return self._responder(404, "No encontrado")
        if not self._autorizado():
            return self._responder(403, "Clave incorrecta")
        if ruta == "/estado.json":
            return self._json(estado_json())
        self._responder(200, resumen())

    def do_POST(self):  # noqa: N802
        ruta = self.path.rstrip("/")
        if ruta in ("/vigilar", "/parar"):
            if not self._autorizado():
                return self._responder(403, "Clave incorrecta")
            cambiar_vigilancia(ruta == "/vigilar")
            return self._json(estado_json())
        if ruta != "/sesion":
            return self._responder(404, "No encontrado")
        if not self._autorizado():
            return self._responder(403, "Clave incorrecta")
        n = int(self.headers.get("Content-Length") or 0)
        if not 0 < n <= 64_000:
            return self._responder(400, "Cuerpo vacío o demasiado grande")
        texto = self.rfile.read(n).decode("utf-8", "replace")
        try:
            refresh = json.loads(texto).get("refresh_token")
        except (ValueError, AttributeError):
            refresh = None
        if refresh:
            sesion = {"refresh": refresh, "access": None, "exp": 0, "subida": time.time()}
            try:
                cabeceras_sesion(sesion)  # comprueba que la renovación funciona y la guarda
            except Exception as e:  # noqa: BLE001
                return self._responder(400, f"❌ Iberdrola no acepta esa sesión: {e}")
            with LOCK:
                ESTADO.update(aviso_caducada=False, aviso_pronto=False)
            log("sesión automática (refresh token) guardada")
            ciclo()
            return self._responder(200, "✅ Sesión guardada: el servidor la renovará solo.\n" + resumen())
        try:
            headers = parsear_peticion(texto)
        except ValueError as e:
            return self._responder(400, f"❌ {e}")
        exp = caducidad(headers)
        if exp and exp <= time.time():
            return self._responder(400, f"❌ Ese token ya caducó a las {hora(exp)}. Abre la app de Iberdrola y cópiala de nuevo.")
        with LOCK:
            guardar_json("sesion.json", {"headers": headers, "subida": time.time()})
            ESTADO.update(aviso_caducada=False, aviso_pronto=False)
        log("sesión nueva, válida hasta", hora(exp))
        ciclo()
        self._responder(200, "✅ Sesión guardada\n" + resumen())

    def log_message(self, fmt, *args):
        log("http", self.address_string(), fmt % args)


def main() -> None:
    host, port = CFG["escuchar"].rsplit(":", 1)
    if not CFG.get("clave"):
        log("AVISO: sin 'clave' en la config, el servidor HTTP rechazará todo.")
    threading.Thread(target=bucle, daemon=True).start()
    log(f"Vigilando {', '.join(CFG['cargadores'].values())} cada {CFG['intervalo_segundos']} s; "
        f"HTTP en {host}:{port}")
    ThreadingHTTPServer((host, int(port)), Manejador).serve_forever()


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(0)
EOF_PY

python3 - "$CLAVE" "$TEMA" "$TG_TOKEN" "$TG_CHAT" <<'EOF_CFG'
import json, os, sys
p = "/etc/cargadores/config.json"
cfg = json.load(open(p)) if os.path.exists(p) else {}
cfg.update(clave=sys.argv[1], ntfy_tema=sys.argv[2], telegram_token=sys.argv[3], telegram_chat=sys.argv[4])
json.dump(cfg, open(p, "w"), ensure_ascii=False, indent=1)
os.chmod(p, 0o600)
EOF_CFG

cat > /etc/systemd/system/cargadores.service <<'EOF_UNIT'
[Unit]
Description=Vigilante de cargadores Iberdrola
After=network-online.target
Wants=network-online.target

[Service]
DynamicUser=yes
StateDirectory=cargadores
LoadCredential=config.json:/etc/cargadores/config.json
Environment=CARGADORES_CONFIG=%d/config.json TZ=Europe/Madrid PYTHONUNBUFFERED=1
ExecStart=/usr/bin/python3 /opt/cargadores/vigilante.py
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF_UNIT

cat > /etc/caddy/Caddyfile <<EOF_CADDY
$DOMINIO {
	reverse_proxy 127.0.0.1:8080
}
EOF_CADDY

systemctl daemon-reload
systemctl enable cargadores caddy
systemctl restart cargadores caddy
echo "cargadores listo en https://$DOMINIO"
EOF_STARTUP

if gcloud compute instances describe "$VM" --zone "$ZONA" >/dev/null 2>&1; then
  echo "▶ La máquina ya existe: actualizo el programa y la reinicio."
  gcloud compute instances add-metadata "$VM" --zone "$ZONA" --metadata-from-file startup-script="$STARTUP"
  gcloud compute instances reset "$VM" --zone "$ZONA" --quiet
else
  read -r -p "Nombre del tema de ntfy (Intro = uno aleatorio): " TEMA || true
  TEMA=${TEMA:-cargadores-$(openssl rand -hex 6)}
  CLAVE=$(openssl rand -hex 16)

  echo "▶ Abriendo puertos 80/443 solo para esta máquina…"
  gcloud compute firewall-rules describe cargadores-web >/dev/null 2>&1 || \
    gcloud compute firewall-rules create cargadores-web --allow tcp:80,tcp:443 \
      --target-tags cargadores --description "HTTPS del vigilante de cargadores"

  echo "▶ Creando la máquina e2-micro gratuita…"
  gcloud compute instances create "$VM" --zone "$ZONA" \
    --machine-type e2-micro \
    --image-family debian-12 --image-project debian-cloud \
    --boot-disk-size 10GB --boot-disk-type pd-standard \
    --tags cargadores \
    --metadata "cargadores-clave=$CLAVE,cargadores-tema=$TEMA" \
    --metadata-from-file startup-script="$STARTUP"
fi
rm -f "$STARTUP"

CLAVE=$(gcloud compute instances describe "$VM" --zone "$ZONA" \
  --format='value(metadata.items.cargadores-clave)')
TEMA=$(gcloud compute instances describe "$VM" --zone "$ZONA" \
  --format='value(metadata.items.cargadores-tema)')
IP=$(gcloud compute instances describe "$VM" --zone "$ZONA" \
  --format='value(networkInterfaces[0].accessConfigs[0].natIP)')
URL="https://${IP//./-}.sslip.io"

cat <<FIN

✅ Listo. La máquina tarda 2-3 minutos en arrancar e instalar todo.

  Tema de ntfy (suscríbete en la app ntfy):  $TEMA
  Dirección para subir la sesión:            $URL/sesion
  Dirección para ver el estado:              $URL/estado
  Clave (cabecera X-Clave):                  $CLAVE

Guarda estos datos: los necesitas para los Atajos del iPhone.
Para verlos otra vez, vuelve a ejecutar:  bash instalar-google.sh
Comprobar que funciona:  curl -s -H "X-Clave: $CLAVE" $URL/estado
Ver el registro:  gcloud compute ssh $VM --zone $ZONA --command "sudo journalctl -u cargadores -n 50"
FIN
