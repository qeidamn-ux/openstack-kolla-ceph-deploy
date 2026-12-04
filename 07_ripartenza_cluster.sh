#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Davide Marino
# SPDX-License-Identifier: GPL-3.0-or-later
## DAVE
# =============================================================================
# 07_ripartenza_cluster.sh — Ripartenza dopo lo spegnimento di TUTTI i nodi
#   (o dopo lo standby dell'host del lab). Gira DALL'HOST di deploy, come gli
#   altri script. Topologia da lib_topology.sh.
#
#   PERCHE'
#     Galera NON riparte da solo dopo uno spegnimento completo: i nodi scrivono
#     safe_to_bootstrap: 0 / seqno: -1 e MariaDB resta in un ciclo di restart.
#     Dopo il recupero, le API con connessioni al DB rimaste appese (ProxySQL,
#     errore 9001) vanno riavviate. Prima era una procedura a mano nel README.
#
#   COSA FA (in ordine)
#     1. attende che tutti i nodi rispondano in SSH (max ATTESA_NODI secondi)
#     2. orologi: misura lo scarto; in LAB_MODE=1 forza il salto (chronyc
#        makestep): al risveglio dallo standby le VM sono indietro di ore
#     3. Ceph: stato; toglie 'noout' solo se tutti gli OSD sono up e in
#     4. Galera: se i nodi control non sono tutti Synced con cluster_size giusto,
#        attende ATTESA_GALERA secondi (puo' ancora riprendersi da solo), poi
#        'kolla-ansible mariadb-recovery' (sceglie il nodo con seqno piu' alto)
#     5. riavvia a rotazione (un nodo alla volta) le API con connessioni al DB:
#        solo se c'e' stato un recupero, o con --riavvia-api
#     6. RabbitMQ: controlla che il cluster abbia tutti i nodi (solo verifica)
#     6a. OVN: il chassis di ogni nodo deve avere il nome CORTO (= host di Nova); se un
#        deploy ha rimesso il FQDN lo riallinea e riavvia ovn_controller (PortBindingFailed)
#     6b. Cinder: un servizio abilitato ma "down" (battito fermo dopo un'interruzione
#        del DB, container healthy) viene riavviato sul suo nodo
#     6c. Masakari: un host lasciato in on_maintenance da una notifica fallita viene
#        rimesso in servizio SOLO se il suo nova-compute e' up (nodo vivo); riabilita
#        anche nova-compute se Masakari l'aveva disabilitato
#     7. verifica finale: Galera, servizi compute, agent di rete, container
#        unhealthy/in restart, Ceph. Exit 0 solo se tutto e' a posto.
#
#   USO
#     sudo LAB_MODE=1 bash 07_ripartenza_cluster.sh                # lab
#     sudo LAB_MODE=0 bash 07_ripartenza_cluster.sh                # ferro (chiede conferma prima del recupero)
#     sudo LAB_MODE=0 bash 07_ripartenza_cluster.sh --yes          # ferro, senza conferma
#     sudo LAB_MODE=1 bash 07_ripartenza_cluster.sh --verifica     # solo verifiche (non cambia nulla)
#     sudo LAB_MODE=1 bash 07_ripartenza_cluster.sh --riavvia-api  # riavvia le API anche senza recupero
#
#   VARIABILI (opzionali)
#     ATTESA_NODI=600      secondi di attesa dei nodi in SSH
#     ATTESA_GALERA=180    secondi concessi a Galera per riprendersi da solo
#     ATTESA_SYNC=900      secondi di attesa dopo mariadb-recovery
# =============================================================================
set -uo pipefail

# LAB_MODE esplicito, come 05: decide se l'orologio si puo' far saltare.
if [ -z "${LAB_MODE+x}" ] || { [ "$LAB_MODE" != 0 ] && [ "$LAB_MODE" != 1 ]; }; then
  echo "[ERROR] Esporta LAB_MODE esplicitamente (0 = ferro, 1 = lab)." >&2
  exit 1
fi

# ============================ CONFIG ========================================
source "$(dirname "$0")/lib_topology.sh"

VENV_PATH="/opt/kolla-venv"
INVENTORY="/etc/kolla/multinode"
ATTESA_NODI="${ATTESA_NODI:-600}"
ATTESA_GALERA="${ATTESA_GALERA:-180}"
ATTESA_SYNC="${ATTESA_SYNC:-900}"
SKEW_MAX="0.05"                         # secondi: oltre, i MON Ceph vanno in HEALTH_WARN
# API con connessioni al DB (solo quelle presenti sul nodo vengono riavviate)
API_CONTAINERS="keystone glance_api placement_api nova_api nova_metadata nova_conductor nova_scheduler
neutron_server cinder_api cinder_scheduler heat_api heat_api_cfn heat_engine barbican_api
barbican_worker masakari_api masakari_engine octavia_api octavia_driver_agent skyline_apiserver"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log_info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*"; }
log_step()  { echo -e "\n${BLUE}=== $* ===${NC}"; }
log_ok()    { echo -e "  ${GREEN}[OK]${NC} $*"; }
log_fail()  { echo -e "  ${RED}[FAIL]${NC} $*"; }

VERIFY_ONLY=0; FORCE_API=0; ASSUME_YES=0
for arg in "$@"; do
  case "$arg" in
    --verifica|--verify) VERIFY_ONLY=1 ;;
    --riavvia-api)       FORCE_API=1 ;;
    --yes)               ASSUME_YES=1 ;;
    --help|-h)           sed -n '2,48p' "$0"; exit 0 ;;
    *) log_error "Opzione sconosciuta: $arg"; exit 1 ;;
  esac
done

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o ConnectTimeout=15)
ssh_dep()  { ssh "${SSH_OPTS[@]}" -i "$DEPLOY_KEY" "root@${DEPLOY_NODE_IP}" "$@"; }
ssh_node() { local ip="$1"; shift; ssh "${SSH_OPTS[@]}" -i "$DEPLOY_KEY" "root@${ip}" "$@"; }
osc() { ssh_dep "source ${VENV_PATH}/bin/activate; source /root/admin-openrc.sh; $*" </dev/null; }

FAILS=0
RECOVERED=0
DBPASS=""

# ------------------------- 1. nodi raggiungibili -----------------------------
wait_nodes() {
  log_step "Nodi raggiungibili in SSH (attesa max ${ATTESA_NODI}s)"
  local n t0 missing
  t0=$(date +%s)
  while :; do
    missing=""
    for n in "${ALL_NODES[@]}"; do
      ssh_node "$(mgmt_ip "$n")" true </dev/null >/dev/null 2>&1 || missing+="$n "
    done
    [ -z "$missing" ] && break
    if [ $(( $(date +%s) - t0 )) -ge "$ATTESA_NODI" ]; then
      log_error "Nodi non raggiungibili dopo ${ATTESA_NODI}s: ${missing}"
      log_error "Senza tutti i nodi il recupero di Galera sceglierebbe il seqno su una parte del cluster: mi fermo."
      exit 1
    fi
    sleep 10
  done
  log_ok "tutti i nodi rispondono (${ALL_NODES[*]})"
}

# ------------------------- 2. orologi ----------------------------------------
# scarto di ogni nodo rispetto all'host di deploy: chrony dice di quanto e' fuori.
check_clock() {
  log_step "Orologi (chrony)"
  local n off
  if [ "$LAB_MODE" = 1 ] && [ "$VERIFY_ONLY" = 0 ]; then
    log_info "lab: forzo il salto del clock su tutti i nodi (standby dell'host)"
    for n in "${ALL_NODES[@]}"; do
      ssh_node "$(mgmt_ip "$n")" "chronyc burst 4/4 >/dev/null 2>&1; sleep 8; chronyc makestep >/dev/null 2>&1" </dev/null &
    done
    wait
  fi
  for n in "${ALL_NODES[@]}"; do
    off="$(ssh_node "$(mgmt_ip "$n")" "chronyc tracking 2>/dev/null | awk -F': *' '/System time/{print \$2}' | awk '{print \$1}'" </dev/null 2>/dev/null)"
    if [ -z "$off" ]; then
      log_fail "${n}: chrony non risponde"; FAILS=$((FAILS+1))
    elif awk -v o="$off" -v m="$SKEW_MAX" 'BEGIN{exit !(o+0 <= m+0)}'; then
      log_ok "${n}: scarto ${off}s"
    else
      log_fail "${n}: scarto ${off}s (oltre ${SKEW_MAX}s)"
      [ "$LAB_MODE" = 0 ] && log_info "  sul ferro non forzo salti: verifica le sorgenti NTP ('chronyc sources') o lancia 'chronyc makestep' sul nodo"
      FAILS=$((FAILS+1))
    fi
  done
}

# ------------------------- 3. Ceph -------------------------------------------
check_ceph() {
  log_step "Ceph"
  local health stat
  health="$(ssh_dep "timeout 30 ceph health 2>/dev/null" </dev/null)"
  log_info "ceph health: ${health:-nessuna risposta}"
  ssh_dep "ceph osd dump 2>/dev/null | grep -q '^flags.*noout'" </dev/null || return 0
  stat="$(ssh_dep "ceph osd stat -f json 2>/dev/null" </dev/null)"
  if echo "$stat" | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if d["num_osds"]==d["num_up_osds"]==d["num_in_osds"] else 1)' 2>/dev/null; then
    if [ "$VERIFY_ONLY" = 1 ]; then
      log_warn "flag noout attivo e tutti gli OSD up/in: senza --verifica lo toglierei"
    else
      ssh_dep "ceph osd unset noout" </dev/null >/dev/null 2>&1 && log_ok "tutti gli OSD up e in: flag noout tolto"
    fi
  else
    log_warn "flag noout attivo ma non tutti gli OSD sono up/in: lo lascio (ceph osd stat)"
  fi
}

# ------------------------- 4. Galera -----------------------------------------
# stampa "<cluster_size> <state>" per il nodo, oppure "giu <stato container>"
galera_state() {
  local ip="$1" out
  out="$(printf '%s\n' "$DBPASS" | ssh_node "$ip" "read -r P; docker exec -e MYSQL_PWD=\"\$P\" mariadb mysql -uroot -N -B -e \"SHOW STATUS WHERE Variable_name IN ('wsrep_cluster_size','wsrep_local_state_comment')\" 2>/dev/null" 2>/dev/null)"
  if [ -n "$out" ]; then
    echo "$out" | awk '{v[$1]=$2} END{print v["wsrep_cluster_size"]+0, (v["wsrep_local_state_comment"]==""?"?":v["wsrep_local_state_comment"])}'
  else
    echo "giu $(ssh_node "$ip" "docker ps -a --filter name=^mariadb\$ --format '{{.Status}}'" </dev/null 2>/dev/null | tr ' ' '_' | cut -c1-40)"
  fi
}

galera_ok() {   # 0 se tutti i control sono Synced con cluster_size = numero di control
  local n st want="${#CONTROL_NODES[@]}" bad=0
  for n in "${CONTROL_NODES[@]}"; do
    st="$(galera_state "$(mgmt_ip "$n")")"
    [ "${1:-}" = print ] && echo "    ${n}: ${st}"
    [ "$st" = "${want} Synced" ] || bad=1
  done
  return $bad
}

recover_galera() {
  log_step "MariaDB Galera"
  DBPASS="$(ssh_dep "awk '/^database_password:/{print \$2}' /etc/kolla/passwords.yml" </dev/null 2>/dev/null)"
  [ -n "$DBPASS" ] || { log_error "database_password non trovata in /etc/kolla/passwords.yml sul nodo di deploy"; exit 1; }

  if galera_ok print; then log_ok "Galera: ${#CONTROL_NODES[@]} nodi Synced"; return 0; fi
  if [ "$VERIFY_ONLY" = 1 ]; then
    log_fail "Galera non e' sana (con --verifica non tento il recupero)"; FAILS=$((FAILS+1)); return 0
  fi

  log_info "Galera non sana: attendo fino a ${ATTESA_GALERA}s che si riprenda da sola..."
  local t0; t0=$(date +%s)
  while [ $(( $(date +%s) - t0 )) -lt "$ATTESA_GALERA" ]; do
    sleep 15
    if galera_ok; then log_ok "Galera ripresa da sola"; galera_ok print; return 0; fi
  done

  log_warn "Galera non si e' ripresa: serve 'kolla-ansible mariadb-recovery'."
  log_info "grastate.dat per nodo (il recupero parte dal seqno piu' alto):"
  local n
  for n in "${CONTROL_NODES[@]}"; do
    ssh_node "$(mgmt_ip "$n")" "cat /var/lib/docker/volumes/mariadb/_data/grastate.dat 2>/dev/null | grep -E 'seqno|safe_to_bootstrap' | tr '\n' ' '" </dev/null 2>/dev/null \
      | sed "s/^/    ${n}: /"; echo
  done
  if [ "$LAB_MODE" = 0 ] && [ "$ASSUME_YES" = 0 ]; then
    local ans
    read -r -p "Lancio mariadb-recovery sul cluster di PRODUZIONE? Scrivi 'si' per procedere: " ans
    [ "$ans" = si ] || { log_error "Annullato: nessuna modifica."; exit 1; }
  fi

  local log_file="/var/log/os-mariadb-recovery.log"
  log_info "kolla-ansible mariadb-recovery (log sul nodo di deploy: ${log_file})"
  if ! ssh_dep "source ${VENV_PATH}/bin/activate; timeout 1800 kolla-ansible mariadb-recovery -i ${INVENTORY} --configdir /etc/kolla > ${log_file} 2>&1" </dev/null; then
    log_error "mariadb-recovery fallito. Ultime righe:"
    ssh_dep "tail -25 ${log_file}" </dev/null | sed 's/^/    /'
    exit 1
  fi
  RECOVERED=1
  t0=$(date +%s)
  until galera_ok; do
    if [ $(( $(date +%s) - t0 )) -ge "$ATTESA_SYNC" ]; then
      log_fail "Galera non Synced ${ATTESA_SYNC}s dopo il recupero:"; galera_ok print; FAILS=$((FAILS+1)); return 0
    fi
    sleep 15
  done
  log_ok "Galera recuperata:"; galera_ok print
}

# ------------------------- 5. API --------------------------------------------
restart_apis() {
  if [ "$VERIFY_ONLY" = 1 ]; then return 0; fi
  if [ "$RECOVERED" = 0 ] && [ "$FORCE_API" = 0 ]; then
    log_info "nessun recupero di Galera: API non riavviate (--riavvia-api per forzare)"; return 0
  fi
  log_step "Riavvio API con connessioni al DB (un nodo alla volta)"
  local n ip present list c
  for n in "${CONTROL_NODES[@]}"; do
    ip="$(mgmt_ip "$n")"
    present="$(ssh_node "$ip" "docker ps -a --format '{{.Names}}'" </dev/null 2>/dev/null)"
    list=""
    for c in $API_CONTAINERS; do echo "$present" | grep -qx "$c" && list+="$c "; done
    [ -z "$list" ] && { log_info "${n}: nessuna API da riavviare"; continue; }
    if ssh_node "$ip" "docker restart ${list}" </dev/null >/dev/null 2>&1; then
      log_ok "${n}: riavviati ${list}"
    else
      log_fail "${n}: riavvio non riuscito per qualche container (${list})"; FAILS=$((FAILS+1))
    fi
    sleep 20   # il nodo successivo solo quando questo ha ripreso a servire dietro HAProxy
  done
}

# ------------------------- 6. RabbitMQ ---------------------------------------
check_rabbitmq() {
  log_step "RabbitMQ"
  local first out running
  first="$(mgmt_ip "${CONTROL_NODES[0]}")"
  out="$(ssh_node "$first" "docker exec rabbitmq rabbitmqctl cluster_status --formatter json 2>/dev/null" </dev/null 2>/dev/null)"
  running="$(echo "$out" | python3 -c 'import json,sys; print(len(json.load(sys.stdin).get("running_nodes",[])))' 2>/dev/null)"
  if [ "${running:-0}" = "${#CONTROL_NODES[@]}" ]; then
    log_ok "RabbitMQ: ${running} nodi nel cluster"
  else
    log_fail "RabbitMQ: ${running:-0} nodi su ${#CONTROL_NODES[@]} nel cluster"
    log_info "  a freddo: kolla-ansible deploy -i ${INVENTORY} --configdir /etc/kolla --tags common,haproxy,rabbitmq"
    FAILS=$((FAILS+1))
  fi
}

# ------------------------- 6a. chassis OVN -----------------------------------
fix_ovn_chassis() {
  log_step "Chassis OVN: nome corto (= host di Nova)"
  local n ip cur short fixed=0 bad=0
  ssh_dep "grep -qxF '${OVS_HOSTNAME_LINE}' /etc/kolla/globals.yml" </dev/null 2>/dev/null \
    || log_warn "globals.yml senza ${OVS_HOSTNAME_LINE}: il prossimo deploy/reconfigure rimettera' il FQDN (rilancia 02 --config-only)"
  for n in "${ALL_NODES[@]}"; do
    ip="$(mgmt_ip "$n")"
    short="$(ssh_node "$ip" "hostname -s" </dev/null 2>/dev/null)"
    cur="$(ssh_node "$ip" "docker exec openvswitch_vswitchd ovs-vsctl get open . external_ids:hostname" </dev/null 2>/dev/null | tr -d '"')"
    if [ -z "$cur" ] || [ -z "$short" ]; then
      log_fail "${n}: impossibile leggere hostname/external_ids (openvswitch_vswitchd attivo?)"; FAILS=$((FAILS+1)); continue
    fi
    if [ "$cur" = "$short" ]; then log_ok "${n}: chassis '${cur}'"; continue; fi
    if [ "$VERIFY_ONLY" = 1 ]; then
      log_fail "${n}: chassis '${cur}' invece di '${short}' (PortBindingFailed): senza --verifica lo riallineerei"
      bad=$((bad+1)); FAILS=$((FAILS+1)); continue
    fi
    if ssh_node "$ip" "docker exec openvswitch_vswitchd ovs-vsctl set open . external_ids:hostname=${short} && docker restart ovn_controller >/dev/null" </dev/null >/dev/null 2>&1; then
      log_info "${n}: chassis '${cur}' -> '${short}', ovn_controller riavviato"; fixed=$((fixed+1))
    else
      log_fail "${n}: riallineamento del chassis non riuscito"; FAILS=$((FAILS+1)); bad=$((bad+1))
    fi
  done
  [ "$fixed" -gt 0 ] || return 0
  sleep 15
  local fq
  fq="$(osc "openstack network agent list -f value -c Host" 2>/dev/null | grep -c '[.]')"
  if [ "${fq:-0}" -eq 0 ]; then
    log_ok "agent OVN tutti col nome corto"
    log_info "VM rimaste in ERROR per PortBindingFailed: vanno ricreate"
  else
    log_fail "${fq} agent risultano ancora con FQDN (openstack network agent list)"; FAILS=$((FAILS+1))
  fi
}

# ------------------------- 6b. Cinder ----------------------------------------
# Seconda difesa (la prima e' il timeout DB in cinder.conf, scritto dal 02): un servizio
# Cinder abilitato ma "down" con il container in esecuzione ha il battito bloccato.
fix_cinder() {
  log_step "Servizi Cinder"
  local out down host bin cont ip t0 still
  out="$(osc "openstack volume service list -f json" 2>/dev/null)"
  [ -n "$out" ] || { log_fail "API Cinder non risponde (openstack volume service list)"; FAILS=$((FAILS+1)); return 0; }
  down="$(echo "$out" | python3 -c '
import json,sys
for s in json.load(sys.stdin):
    if s.get("Status")=="enabled" and s.get("State")!="up":
        print(s["Binary"]+" "+s["Host"].split("@")[0])' 2>/dev/null)"
  if [ -z "$down" ]; then log_ok "servizi Cinder tutti up"; return 0; fi
  if [ "$VERIFY_ONLY" = 1 ]; then
    log_fail "servizi Cinder giu: $(echo "$down" | tr '\n' ' ')(senza --verifica li riavvierei)"; FAILS=$((FAILS+1)); return 0
  fi
  while read -r bin host; do
    [ -n "$bin" ] || continue
    cont="${bin//-/_}"
    _in_array "$host" "${ALL_NODES[@]}" || { log_warn "${bin}@${host}: host non in topologia, salto"; continue; }
    ip="$(mgmt_ip "$host")"
    if ssh_node "$ip" "docker restart ${cont}" </dev/null >/dev/null 2>&1; then
      log_info "${bin}@${host} down: riavviato il container ${cont}"
    else
      log_fail "${bin}@${host}: riavvio di ${cont} non riuscito"; FAILS=$((FAILS+1))
    fi
  done <<< "$down"
  t0=$(date +%s)
  while :; do
    sleep 10
    still="$(osc "openstack volume service list -f json" 2>/dev/null | python3 -c '
import json,sys
print(" ".join(s["Binary"]+"@"+s["Host"] for s in json.load(sys.stdin) if s.get("Status")=="enabled" and s.get("State")!="up"))' 2>/dev/null)"
    [ -z "$still" ] && { log_ok "servizi Cinder di nuovo up"; return 0; }
    [ $(( $(date +%s) - t0 )) -ge 180 ] && break
  done
  log_fail "servizi Cinder ancora giu dopo il riavvio: ${still}"; FAILS=$((FAILS+1))
}

# ------------------------- 6c. Masakari --------------------------------------
fix_masakari() {
  local segs seg hosts name uuid st
  segs="$(osc "openstack segment list -f value -c uuid" 2>/dev/null)" || return 0
  [ -n "$segs" ] || return 0
  log_step "Masakari: host in manutenzione"
  local any=0
  for seg in $segs; do
    hosts="$(osc "openstack segment host list ${seg} -f json" 2>/dev/null | python3 -c '
import json,sys
for h in json.load(sys.stdin):
    if h.get("on_maintenance") in (True,"True","true"):
        print(h["name"]+" "+h["uuid"])' 2>/dev/null)"
    while read -r name uuid; do
      [ -n "$name" ] || continue
      any=1
      st="$(osc "openstack compute service list --service nova-compute --host ${name} -f value -c State -c Status" 2>/dev/null)"
      case "$st" in
        up*) ;;
        *) log_warn "${name}: on_maintenance=True e nova-compute non up (${st:-?}): lo lascio (guasto vero?)"; continue ;;
      esac
      if [ "$VERIFY_ONLY" = 1 ]; then
        log_fail "${name}: on_maintenance=True con nova-compute vivo (${st}): senza --verifica lo rimetterei in servizio"
        FAILS=$((FAILS+1)); continue
      fi
      case "$st" in
        *disabled*) osc "openstack compute service set --enable ${name} nova-compute" >/dev/null 2>&1 \
                      && log_info "${name}: nova-compute riabilitato" ;;
      esac
      if osc "openstack segment host update --on_maintenance False ${seg} ${uuid}" >/dev/null 2>&1; then
        log_ok "${name}: on_maintenance=False (nodo vivo, notifica di guasto non valida)"
      else
        log_fail "${name}: impossibile togliere on_maintenance"; FAILS=$((FAILS+1))
      fi
    done <<< "$hosts"
  done
  [ "$any" = 0 ] && log_ok "nessun host in manutenzione"
  return 0
}

# ------------------------- 7. verifica finale --------------------------------
final_check() {
  log_step "Verifica finale"
  local out n bad
  out="$(osc "openstack compute service list -f value -c Binary -c Host -c State" 2>/dev/null)"
  if [ -z "$out" ]; then
    log_fail "API compute non risponde (openstack compute service list)"; FAILS=$((FAILS+1))
  else
    bad="$(echo "$out" | awk '$3!="up"{print $1"@"$2}' | tr '\n' ' ')"
    [ -z "$bad" ] && log_ok "servizi compute tutti up" || { log_fail "servizi compute giu: ${bad}"; FAILS=$((FAILS+1)); }
    bad="$(osc "openstack compute service list --service nova-compute -f value -c Host -c Status" 2>/dev/null | awk '$2!="enabled"{print $1}' | tr '\n' ' ')"
    [ -n "$bad" ] && log_warn "nova-compute disabilitato su: ${bad} (dopo un test Masakari: openstack compute service set --enable <nodo> nova-compute)"
  fi
  out="$(osc "openstack network agent list -f json" 2>/dev/null)"
  bad="$(echo "$out" | python3 -c 'import json,sys; print(" ".join(a.get("Binary","?")+"@"+a.get("Host","?") for a in json.load(sys.stdin) if a.get("Alive") not in (True,"True",":-)")))' 2>/dev/null)"
  if [ -z "$out" ]; then log_fail "API Neutron non risponde"; FAILS=$((FAILS+1))
  elif [ -n "$bad" ]; then log_fail "agent di rete non vivi: ${bad}"; FAILS=$((FAILS+1))
  else log_ok "agent di rete tutti vivi"; fi
  for n in "${ALL_NODES[@]}"; do
    out="$(ssh_node "$(mgmt_ip "$n")" "docker ps -a --format '{{.Names}} {{.Status}}' | grep -E 'unhealthy|Restarting|Exited \([1-9]'" </dev/null 2>/dev/null)"
    if [ -n "$out" ]; then
      log_fail "${n}: container non sani:"; echo "$out" | sed 's/^/      /'; FAILS=$((FAILS+1))
    else
      log_ok "${n}: nessun container unhealthy/in restart"
    fi
  done
  out="$(ssh_dep "timeout 30 ceph health 2>/dev/null" </dev/null)"
  case "$out" in
    HEALTH_OK*)   log_ok "Ceph: ${out}" ;;
    HEALTH_WARN*) log_warn "Ceph: ${out} (puo' essere transitorio dopo la ripartenza)" ;;
    *)            log_fail "Ceph: ${out:-nessuna risposta}"; FAILS=$((FAILS+1)) ;;
  esac
}

main() {
  log_step "07 Ripartenza cluster ($([ "$LAB_MODE" = 1 ] && echo lab || echo ferro)$([ "$VERIFY_ONLY" = 1 ] && echo ', solo verifica'))"
  topo_validate || { log_error "Topologia non valida (lib_topology.sh)"; exit 1; }
  topo_summary
  wait_nodes
  check_clock
  check_ceph
  recover_galera
  restart_apis
  check_rabbitmq
  fix_ovn_chassis
  fix_cinder
  fix_masakari
  final_check
  echo
  if [ "$FAILS" -eq 0 ]; then
    log_ok "Cluster ripartito: tutto a posto$([ "$RECOVERED" = 1 ] && echo ' (Galera recuperata con mariadb-recovery)')"
    exit 0
  fi
  log_error "${FAILS} problema/i: vedi [FAIL] sopra"
  exit 1
}

main
## DAVE
