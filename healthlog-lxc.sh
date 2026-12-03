#!/usr/bin/env bash
# =============================================================================
#  HealthLog – Proxmox-LXC-Installer
#  Im Stil der Proxmox-VE-Community-Scripts, aber eigenständig.
#
#  Auf dem PROXMOX-HOST als root ausführen:
#    bash healthlog-lxc.sh
#  oder, wenn du das Skript z. B. in deinem Forgejo/GitHub ablegst:
#    bash -c "$(curl -fsSL https://<dein-git>/raw/healthlog-lxc.sh)"
#
#  Was passiert:
#    1. Debian-LXC (unprivilegiert, Nesting an) wird angelegt
#    2. Docker + Compose werden im Container installiert
#    3. HealthLog (App + Postgres) wird nach /opt/healthlog deployt
#    4. Im Container liegt danach der Befehl `update-healthlog`
#
#  Alle Fragen haben Vorgaben (Enter = Vorgabe). Für einen Lauf ohne Fragen
#  vorher Variablen setzen, z. B.:
#    CTID=120 CT_IP=192.168.1.50/24 CT_GW=192.168.1.1 NONINTERACTIVE=1 bash healthlog-lxc.sh
# =============================================================================
set -euo pipefail

# ---------- Farben & Hilfsfunktionen -----------------------------------------
GN=$'\e[1;32m'; YW=$'\e[1;33m'; RD=$'\e[1;31m'; BL=$'\e[1;36m'; CL=$'\e[0m'
msg()  { echo -e " ${BL}➜${CL} $*"; }
ok()   { echo -e " ${GN}✔${CL} $*"; }
warn() { echo -e " ${YW}⚠${CL} $*"; }
die()  { echo -e " ${RD}✖ $*${CL}" >&2; exit 1; }

ask() { # ask VAR "Frage" "Vorgabe"
  local __var=$1 __q=$2 __def=$3 __ans
  if [[ -n "${!__var:-}" ]]; then return; fi          # schon per Env gesetzt
  if [[ "${NONINTERACTIVE:-0}" == "1" ]]; then printf -v "$__var" '%s' "$__def"; return; fi
  read -r -p "   ${__q} [${__def}]: " __ans </dev/tty || true
  printf -v "$__var" '%s' "${__ans:-$__def}"
}

trap 'die "Abbruch in Zeile $LINENO. Ein halb angelegter Container kann mit \"pct destroy ${CTID:-<id>}\" entfernt werden."' ERR

cat <<'BANNER'

   _   _            _ _   _     _
  | | | | ___  __ _| | |_| |__ | |    ___   __ _
  | |_| |/ _ \/ _` | | __| '_ \| |   / _ \ / _` |
  |  _  |  __/ (_| | | |_| | | | |__| (_) | (_| |
  |_| |_|\___|\__,_|_|\__|_| |_|_____\___/ \__, |
                         Proxmox-LXC-Installer |___/

BANNER

# ---------- Vorprüfungen -----------------------------------------------------
[[ $EUID -eq 0 ]]             || die "Bitte als root auf dem Proxmox-Host ausführen."
command -v pct  >/dev/null    || die "pct nicht gefunden – läuft das wirklich auf einem Proxmox-Host?"
command -v pveam >/dev/null   || die "pveam nicht gefunden."

# ---------- Einstellungen ----------------------------------------------------
echo -e "${BL}Einstellungen${CL} (Enter übernimmt die Vorgabe)\n"
ask CTID       "Container-ID"                         "$(pvesh get /cluster/nextid)"
ask CT_HOST    "Hostname"                             "healthlog"
ask CT_CORES   "CPU-Kerne"                            "2"
ask CT_RAM     "RAM in MB"                            "2048"
ask CT_DISK    "Disk in GB"                           "10"
ask CT_STORAGE "Storage für die Disk"                 "local-lvm"
ask TPL_STORAGE "Storage für Templates"               "local"
ask CT_BRIDGE  "Netzwerk-Bridge"                      "vmbr0"
ask CT_IP      "IP (dhcp oder z. B. 192.168.1.50/24)" "dhcp"
if [[ "$CT_IP" != "dhcp" ]]; then
  ask CT_GW    "Gateway"                              "$(ip route | awk '/default/ {print $3; exit}')"
fi
ask CT_VLAN    "VLAN-Tag (leer = keins)"              ""

pct status "$CTID" &>/dev/null && die "Container-ID $CTID ist bereits belegt."

# ---------- Template ---------------------------------------------------------
ARCH=$(dpkg --print-architecture)   # amd64 auf x86 (NUC), arm64 auf ARM-Hosts
msg "Suche aktuelles Debian-Template für ${ARCH} …"
pveam update >/dev/null
find_tpl() { pveam available --section system | awk '{print $2}' \
  | grep -E "^debian-$1-standard_.*_${ARCH}\.tar\.(zst|gz|xz)$" | sort -V | tail -1 || true; }
TEMPLATE=$(find_tpl 13)
[[ -z "$TEMPLATE" ]] && TEMPLATE=$(find_tpl 12)
[[ -n "$TEMPLATE" ]] || die "Kein Debian-Template für ${ARCH} gefunden."
if ! pveam list "$TPL_STORAGE" | grep -q "$TEMPLATE"; then
  msg "Lade $TEMPLATE herunter …"
  pveam download "$TPL_STORAGE" "$TEMPLATE" >/dev/null
fi
ok "Template: $TEMPLATE"

# ---------- Container anlegen ------------------------------------------------
NET="name=eth0,bridge=${CT_BRIDGE}"
if [[ "$CT_IP" == "dhcp" ]]; then NET+=",ip=dhcp"; else NET+=",ip=${CT_IP},gw=${CT_GW}"; fi
[[ -n "$CT_VLAN" ]] && NET+=",tag=${CT_VLAN}"

ROOT_PW=$(openssl rand -base64 18)

msg "Lege Container $CTID ($CT_HOST) an …"
pct create "$CTID" "${TPL_STORAGE}:vztmpl/${TEMPLATE}" \
  --hostname "$CT_HOST" --arch "$ARCH" \
  --cores "$CT_CORES" --memory "$CT_RAM" --swap 512 \
  --rootfs "${CT_STORAGE}:${CT_DISK}" \
  --net0 "$NET" \
  --unprivileged 1 --features nesting=1,keyctl=1 \
  --onboot 1 --ostype debian \
  --tags "health;docker" \
  --description "HealthLog – https://github.com/MBombeck/HealthLog" \
  --password "$ROOT_PW" >/dev/null
ok "Container angelegt"

msg "Starte Container …"
pct start "$CTID"
for i in {1..30}; do
  pct exec "$CTID" -- getent hosts deb.debian.org &>/dev/null && break
  sleep 2
  [[ $i -eq 30 ]] && die "Container bekommt kein Netzwerk/DNS."
done
ok "Netzwerk ist da"

CT_ADDR=$(pct exec "$CTID" -- hostname -I | awk '{print $1}')

# ---------- Öffentliche URL --------------------------------------------------
echo
echo -e "   Unter welcher URL rufst du HealthLog später auf?"
echo -e "   Mit Reverse Proxy z. B. ${GN}https://health.deinedomain.de${CL}"
ask APP_URL "Öffentliche URL" "http://${CT_ADDR}:3000"
APP_URL="${APP_URL%/}"

# ---------- Docker installieren ----------------------------------------------
msg "Installiere Docker im Container (dauert etwas) …"
pct exec "$CTID" -- bash -c '
  set -e
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get -y -qq upgrade
  apt-get install -y -qq curl ca-certificates openssl >/dev/null
  curl -fsSL https://get.docker.com | sh >/dev/null 2>&1
  systemctl enable --now docker >/dev/null 2>&1
'
ok "Docker installiert: $(pct exec "$CTID" -- docker --version)"

# ---------- HealthLog deployen -----------------------------------------------
msg "Richte HealthLog in /opt/healthlog ein …"
pct exec "$CTID" -- env APP_URL="$APP_URL" bash -c '
  set -e
  install -d -m 700 /opt/healthlog
  cd /opt/healthlog
  REPO=https://raw.githubusercontent.com/MBombeck/HealthLog/main
  curl -fsSL -o docker-compose.yml "$REPO/docker-compose.yml"
  curl -fsSL -o .env.example       "$REPO/.env.example"

  if [[ "$APP_URL" == https://* ]]; then
    COOKIE_LINE="# SESSION_COOKIE_SECURE bleibt leer (HTTPS über Reverse Proxy)"
    PROXY_LINE="TRUST_PROXY_HOPS=1"
  else
    COOKIE_LINE="SESSION_COOKIE_SECURE=false"
    PROXY_LINE="# TRUST_PROXY_HOPS=1   # setzen, sobald ein Reverse Proxy davor steht"
  fi

  umask 077
  cat > .env <<EOF
# ===== HealthLog – erzeugt vom Proxmox-Installer am $(date +%F) =====
# !!! Diese Datei sichern! Ohne ENCRYPTION_KEY sind verschlüsselte Daten verloren.
# Alle weiteren Optionen: siehe .env.example und Kommentare in docker-compose.yml

POSTGRES_PASSWORD=$(openssl rand -hex 32)
ENCRYPTION_KEY=$(openssl rand -hex 32)
API_TOKEN_HMAC_KEY=$(openssl rand -hex 32)

NEXT_PUBLIC_APP_URL=$APP_URL
APP_URL=$APP_URL
$COOKIE_LINE
$PROXY_LINE

# ---- OIDC / SSO (alle drei setzen, dann erscheint "Sign in with SSO") ----
# OIDC_ISSUER_URL=https://auth.deinedomain.de/...
# OIDC_CLIENT_ID=
# OIDC_CLIENT_SECRET=
# OIDC_BUTTON_LABEL=SSO
# OIDC_ONLY=false     # true = nur noch SSO-Login (sperrt die iOS-App aus!)

# ---- Lokale KI (optional), z. B. Ollama – Details siehe .env.example ----
EOF

  cat > /usr/local/bin/update-healthlog <<'"'"'UPD'"'"'
#!/usr/bin/env bash
# Aktualisiert HealthLog. Vorher die Release-Notes lesen:
# https://github.com/MBombeck/HealthLog/releases
set -euo pipefail
cd /opt/healthlog
ts=$(date +%Y%m%d-%H%M%S)
cp docker-compose.yml "docker-compose.yml.$ts.bak"
curl -fsSL -o docker-compose.yml https://raw.githubusercontent.com/MBombeck/HealthLog/main/docker-compose.yml
curl -fsSL -o .env.example       https://raw.githubusercontent.com/MBombeck/HealthLog/main/.env.example
docker compose pull
docker compose up -d
docker image prune -f >/dev/null
echo "HealthLog aktualisiert. Alte Compose-Datei: docker-compose.yml.$ts.bak"
UPD
  chmod +x /usr/local/bin/update-healthlog

  docker compose pull -q
  docker compose up -d
'

msg "Warte, bis HealthLog gesund ist (erster Start inkl. Migrationen) …"
for i in {1..60}; do
  if pct exec "$CTID" -- curl -fsS http://127.0.0.1:3000/api/health &>/dev/null; then
    HEALTHY=1; break
  fi
  sleep 5
done
if [[ "${HEALTHY:-0}" == "1" ]]; then ok "HealthLog läuft"
else warn "Noch nicht erreichbar – Logs: pct exec $CTID -- docker compose -f /opt/healthlog/docker-compose.yml logs -f"; fi

trap - ERR

# ---------- Zusammenfassung --------------------------------------------------
cat <<EOF

${GN}════════════════════════════════════════════════════════════════${CL}
 ${GN}HealthLog ist installiert${CL}

  Container:      $CTID ($CT_HOST)
  Lokal:          http://${CT_ADDR}:3000
  Öffentl. URL:   $APP_URL
  Root-Passwort:  $ROOT_PW   (oder einfach: pct enter $CTID)

  ${YW}Erster Benutzer, der sich registriert, wird Admin – also gleich selbst!${CL}

  Konfiguration:  /opt/healthlog/.env
  Update:         pct exec $CTID -- update-healthlog
  Logs:           pct exec $CTID -- docker compose -f /opt/healthlog/docker-compose.yml logs -f

  ${YW}WICHTIG:${CL} /opt/healthlog/.env enthält die Verschlüsselungs-Keys.
  Kopie in Vaultwarden ablegen – ohne sie ist ein Restore wertlos.
${GN}════════════════════════════════════════════════════════════════${CL}
EOF
