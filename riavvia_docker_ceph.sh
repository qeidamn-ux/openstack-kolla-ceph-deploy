#!/bin/bash
# =============================================================================
# riavvia_docker_ceph.sh — riavvia Docker su UN nodo Ceph senza lasciare
# container cephadm orfani.
#
#   Il 01b lo installa su ogni nodo come /usr/local/sbin/riavvia-docker-ceph.
#   Si lancia SUL NODO, un nodo alla volta:
#       riavvia-docker-ceph             # controlla, ferma Ceph, riavvia Docker, riavvia Ceph
#       riavvia-docker-ceph --verifica  # solo controlli (quorum, orfani), non tocca nulla
#
#   Perche': le unita' cephadm hanno KillMode=none e lanciano "docker run --rm".
#   Un "systemctl restart docker" con Ceph acceso lascia vivi i vecchi processi
#   Ceph fuori dal controllo di Docker (docker-init sotto containerd-shim, non
#   visibili in "docker ps"). Un ceph-mon orfano tiene il lock di store.db e il
#   mon nuovo non parte (lab, 7/12: quorum perso). Fermando prima il target
#   ceph-<fsid>.target i container escono con "docker stop", a Docker acceso.
#
#   Si ferma SENZA toccare nulla se:
#     - ci sono gia' processi Ceph orfani sul nodo (vanno chiusi a mano);
#     - non tutti i mon sono nel quorum (fermare questo nodo puo' far perdere il
#       quorum); --forza salta solo questo controllo.
#   Se dopo l'arresto del target restano processi Ceph, NON riavvia Docker.
#
#   Alla fine aspetta (T_SALUTE, default 900 s) che la salute di Ceph torni come
#   prima: nessun avviso nuovo (es. PG degradati dell'OSD appena ripartito).
#   Poi aspetta (T_KOLLA, default 600 s) che gli altri container del nodo (Kolla)
#   in esecuzione prima siano di nuovo su e sani.
#
#   Uscita: 0 riuscito, 1 errore durante la procedura, 2 precondizione non
#   soddisfatta (nessuna modifica fatta).
# =============================================================================
set -u
VERIFICA=0; FORZA=0
for a in "$@"; do
  case "$a" in
    --verifica) VERIFICA=1 ;;
    --forza)    FORZA=1 ;;
    -h|--help)  sed -n '2,/^# =====/p' "$0"; exit 0 ;;
    *) echo "opzione sconosciuta: $a" >&2; exit 2 ;;
  esac
done
T_STOP=${T_STOP:-300}; T_DOCKER=${T_DOCKER:-300}; T_AVVIO=${T_AVVIO:-600}; T_SALUTE=${T_SALUTE:-900}; T_KOLLA=${T_KOLLA:-600}

msg() { echo "[$(date +%H:%M:%S)] $*"; }
FSID=$(ls "${CEPH_DIR:-/var/lib/ceph}" 2>/dev/null | grep -E '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' | head -n1)

# Processi docker-init di Ceph il cui container non e' tra quelli vivi di Docker.
orfani() {
  local live p s id
  live=$(docker ps -q --no-trunc 2>/dev/null)
  for p in $(pgrep -f '[d]ocker-init -- /usr/bin/ceph-'); do
    s=$(ps -o ppid= -p "$p" | tr -d ' ')
    id=$(tr '\0' ' ' </proc/"$s"/cmdline 2>/dev/null | grep -o -- '-id [0-9a-f]*' | cut -d' ' -f2)
    if [ -z "$id" ] || ! grep -q "$id" <<<"$live"; then
      echo "  ORFANO pid=$p avviato $(ps -o lstart= -p "$p") $(ps -o args= -p "$p" | cut -c1-90)"
    fi
  done
}
# Quorum letto dal mon locale (socket di amministrazione, non servono ceph-common ne' chiavi sul nodo);
# se il nodo non ha un mon si usa "ceph mon stat", quando ceph e la chiave admin ci sono.
quorum_completo() {
  local c id s n
  c=$(docker ps --filter "name=ceph-$FSID-mon" --format '{{.Names}}' 2>/dev/null | head -n1)
  if [ -n "$c" ]; then
    id=${c#ceph-$FSID-mon-}; id=${id#ceph-$FSID-mon.}
    timeout 30 docker exec "$c" ceph daemon "mon.$id" mon_status 2>/dev/null |
      python3 -c 'import json,sys; d=json.load(sys.stdin); m=len(d["monmap"]["mons"]); q=len(d.get("quorum",[])); print("mon %s: %d/%d nel quorum (%s)" % (d["name"], q, m, d["state"]), file=sys.stderr); sys.exit(0 if m and q==m else 1)'
    return
  fi
  command -v ceph >/dev/null && [ -r /etc/ceph/ceph.client.admin.keyring ] || return 1
  s=$(timeout 30 ceph mon stat 2>/dev/null) || return 1
  [[ $s =~ e[0-9]+:\ ([0-9]+)\ mons ]] || return 1
  n=${BASH_REMATCH[1]}
  grep -Eq "quorum ([^ ]+,){$((n - 1))}[^ ,]+" <<<"$s"
}
# "ceph ..." eseguito nel container del mon locale con la chiave del mon (nessuna chiave admin sul nodo);
# senza mon locale, ceph dell'host se c'e' la chiave admin.
ceph_locale() {
  local c id
  c=$(docker ps --filter "name=ceph-$FSID-mon" --format '{{.Names}}' 2>/dev/null | head -n1)
  if [ -n "$c" ]; then
    id=${c#ceph-$FSID-mon-}; id=${id#ceph-$FSID-mon.}
    timeout 30 docker exec "$c" ceph -n mon. -k "/var/lib/ceph/mon/ceph-$id/keyring" "$@" 2>/dev/null
  elif command -v ceph >/dev/null && [ -r /etc/ceph/ceph.client.admin.keyring ]; then
    timeout 30 ceph "$@" 2>/dev/null
  else return 1; fi
}
# Nomi dei controlli di salute attivi (uno per riga, ordinati); "ILLEGGIBILE" se ceph non risponde.
# FIX (blocco 23): lo script dichiarava OK appena tornato il quorum, con l'OSD appena ripartito e il cluster
# ancora in HEALTH_WARN (lab, 7/12). Ora alla fine aspetta che non ci siano avvisi nuovi rispetto a prima.
controlli_salute() {
  local j; j=$(ceph_locale health -f json) || { echo ILLEGGIBILE; return; }
  python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print("\n".join(sorted(d.get("checks",{}))))' "$j" 2>/dev/null || echo ILLEGGIBILE
}
contenitori() { docker ps -q --filter "name=ceph-$FSID" 2>/dev/null | wc -l; }
processi()    { pgrep -fc '[d]ocker-init -- /usr/bin/ceph-' 2>/dev/null || true; }

if [ -z "$FSID" ]; then
  msg "nessun cluster cephadm su $(hostname) (/var/lib/ceph/<fsid> assente)"
  [ "$VERIFICA" = 1 ] && exit 0
  msg "riavvio Docker"; timeout "$T_DOCKER" systemctl restart docker; exit $?
fi
PRIMA=$(contenitori)
msg "$(hostname): fsid $FSID, container Ceph $PRIMA, processi docker-init Ceph $(processi)"

# 1. Precondizioni (nessuna modifica)
o=$(orfani)
if [ -n "$o" ]; then
  echo "$o"; msg "STOP: processi Ceph orfani gia' presenti, non tocco nulla (vanno chiusi prima a mano)"; exit 2
fi
if quorum_completo; then msg "tutti i mon nel quorum"
elif [ "$FORZA" = 1 ]; then msg "ATTENZIONE: quorum non completo o non leggibile, proseguo per --forza"
else msg "STOP: non tutti i mon sono nel quorum (o ceph non risponde): non tocco nulla (--forza per ignorare)"; exit 2
fi
# FIX (blocco 24): anche i container non Ceph del nodo (Kolla) ripartono con Docker. Si annotano quelli in
# esecuzione e quelli gia' non sani prima, per aspettarli alla fine.
altri() { docker ps --format '{{.Names}}' 2>/dev/null | grep -v "^ceph-$FSID-" | sort; }
non_sani() { { docker ps --filter health=unhealthy --format '{{.Names}}'; docker ps --filter health=starting --format '{{.Names}}'; } 2>/dev/null | grep -v "^ceph-$FSID-" | sort -u; }
ALTRI_PRIMA=$(altri); NON_SANI_PRIMA=$(non_sani)
SALUTE_PRIMA=$(controlli_salute)
msg "avvisi di salute prima: $(echo ${SALUTE_PRIMA:-nessuno})"
[ "$VERIFICA" = 1 ] && { msg "verifica superata, nessuna modifica"; exit 0; }

# 2. Arresto di Ceph con Docker acceso
msg "fermo ceph-$FSID.target"
timeout "$T_STOP" systemctl stop "ceph-$FSID.target"
for _ in $(seq 1 $((T_STOP / 5))); do
  [ "$(contenitori)" = 0 ] && [ "$(processi)" = 0 ] && break
  sleep 5
done
if [ "$(contenitori)" != 0 ] || [ "$(processi)" != 0 ]; then
  docker ps --filter "name=ceph-$FSID" --format '  {{.Names}} {{.Status}}'
  ps -o pid,lstart,args -p "$(pgrep -fd, '[d]ocker-init -- /usr/bin/ceph-')" 2>/dev/null | cut -c1-140
  msg "ERRORE: processi Ceph ancora vivi dopo l'arresto del target: Docker NON riavviato."
  msg "Ceph e' fermo su questo nodo: per riaccenderlo 'systemctl start ceph-$FSID.target'"
  exit 1
fi
msg "Ceph fermo, nessun processo residuo"

# 3. Riavvio di Docker
msg "riavvio Docker"
if ! timeout "$T_DOCKER" systemctl restart docker || ! systemctl is-active --quiet docker; then
  systemctl list-jobs --no-pager | head -n 20
  msg "ERRORE: Docker non e' tornato attivo; Ceph resta fermo su questo nodo"; exit 1
fi

# 4. Riavvio di Ceph
msg "avvio ceph-$FSID.target"
systemctl reset-failed "ceph-$FSID@*" 2>/dev/null
systemctl start "ceph-$FSID.target"
# FIX (blocco 23): il numero atteso di container e' quello di prima dell'arresto (list-unit-files non elenca le
# istanze delle unita' cephadm: stampava "3/0").
ok=0
for _ in $(seq 1 $((T_AVVIO / 10))); do
  if [ "$(contenitori)" -ge "$PRIMA" ] && [ -z "$(orfani)" ] && quorum_completo; then ok=1; break; fi
  sleep 10
done
docker ps --filter "name=ceph-$FSID" --format '  {{.Names}} {{.Status}}'
o=$(orfani); [ -n "$o" ] && echo "$o"
if [ "$ok" != 1 ]; then
  msg "ERRORE: dopo ${T_AVVIO} s container $(contenitori)/$PRIMA, quorum $(quorum_completo && echo completo || echo INCOMPLETO)"
  systemctl --failed --no-legend "ceph-$FSID@*"
  exit 1
fi
msg "$(contenitori)/$PRIMA container Ceph attivi, nessun orfano, tutti i mon nel quorum; attendo la salute del cluster"
nuovi=""
for _ in $(seq 1 $((T_SALUTE / 15))); do
  ora=$(controlli_salute)
  nuovi=$(comm -13 <(printf '%s\n' "$SALUTE_PRIMA" | sed '/^$/d') <(printf '%s\n' "$ora" | sed '/^$/d'))
  grep -qx ILLEGGIBILE <<<"$ora" && nuovi=ILLEGGIBILE
  [ -z "$nuovi" ] && break
  sleep 15
done
if [ -n "$nuovi" ]; then
  ceph_locale health detail | head -n 30
  msg "ERRORE: Ceph e' acceso ma dopo ${T_SALUTE} s restano avvisi che prima non c'erano: $(echo $nuovi)"
  msg "Non riavviare Docker su un altro nodo finche' 'ceph -s' non torna come prima."
  exit 1
fi
msg "Ceph: $(contenitori)/$PRIMA container attivi, nessun orfano, quorum completo, salute come prima ($(echo ${ora:-HEALTH_OK}))"
# FIX (blocco 24): in lab dopo il riavvio su node01 octavia_health_manager e' rimasto "unhealthy" per 2-3 minuti.
# Si aspetta (T_KOLLA, default 600 s) che gli altri container in esecuzione prima siano di nuovo su e sani
# (quelli gia' non sani prima non contano).
manca=""; male=""
for _ in $(seq 1 $((T_KOLLA / 10))); do
  manca=$(comm -23 <(printf '%s\n' "$ALTRI_PRIMA" | sed '/^$/d') <(altri))
  male=$(comm -13 <(printf '%s\n' "$NON_SANI_PRIMA" | sed '/^$/d') <(non_sani))
  [ -z "$manca$male" ] && break
  sleep 10
done
if [ -n "$manca$male" ]; then
  [ -n "$manca" ] && msg "ATTENZIONE: container non ripartiti: $(echo $manca)"
  [ -n "$male" ] && msg "ATTENZIONE: container non sani: $(echo $male)"
  msg "Ceph e' a posto, ma dopo ${T_KOLLA} s i container sopra non sono tornati come prima: controllarli prima di passare a un altro nodo"
  exit 1
fi
msg "OK: Ceph a posto e $(printf '%s\n' "$ALTRI_PRIMA" | sed '/^$/d' | wc -l) altri container di nuovo su e sani"
exit 0
