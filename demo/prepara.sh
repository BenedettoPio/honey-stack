#!/bin/bash
# demo/prepara.sh - prepara la DevStack per la demo di Honey-Stack.
#
# Da eseguire sulla DevStack come utente stack, dopo l'avvio della VM:
#   demo/prepara.sh
#
# Rimette in ordine cio' che un riavvio della DevStack lascia indietro:
#   1. indirizzo di br-ex, senza il quale floating IP e SSH verso le VM
#      non funzionano;
#   2. servizi di Honey-Stack (watcher e API) e Apache, che serve Horizon
#      con i pannelli Admin -> Honey-Stack;
#   3. VM con l'esca (predefinita web-01): accesa se e' spenta, rilasciata
#      se e' rimasta in quarantena da una demo precedente;
# e alla fine mostra le esche attive.
#
# Opzione: --azzera-allarmi mette da parte gli allarmi delle prove (prima
# salva una copia del database), cosi' la demo parte con il pannello
# Allarmi vuoto. Le esche non vengono toccate.
#
# I comandi honey-stack passano dalle API REST, come Horizon: per questo
# servono le credenziali di admin (openrc) e le API devono essere attive.

set -u

VM=${DEMO_VM:-web-01}
HONEY_STACK=${HONEY_STACK:-/opt/stack/data/venv/bin/honey-stack}
OPENRC=${OPENRC:-/opt/stack/devstack/openrc}
PYTHON=${PYTHON:-/opt/stack/data/venv/bin/python}
CONF=${HONEYSTACK_CONF:-/etc/honey-stack/honey-stack.conf}
AZZERA=0
[[ ${1:-} == --azzera-allarmi ]] && AZZERA=1

if [[ -t 1 ]]; then
    B=$'\e[1m'; GREEN=$'\e[32m'; RED=$'\e[31m'; CYAN=$'\e[36m'; R=$'\e[0m'
else
    B=; GREEN=; RED=; CYAN=; R=
fi
title() { echo; echo "${B}${CYAN}=== $* ===${R}"; }
ok()    { echo "  ${GREEN}$*${R}"; }
ko()    { echo "  ${RED}$*${R}"; }
die()   { echo "${RED}Errore: $*${R}" >&2; exit 1; }

# 1. Controlli iniziali: verifica di essere l'utente stack e carica openrc
#    con le credenziali di admin.
[[ $(id -un) == stack ]] || die "va eseguito come utente stack (sudo -u stack -i)"
[[ -x $HONEY_STACK ]] || die "comando honey-stack non trovato in $HONEY_STACK"
# openrc usa variabili non definite: set -u va sospeso mentre lo si carica
set +u
# shellcheck disable=SC1090
source "$OPENRC" admin admin > /dev/null 2>&1 || die "impossibile caricare $OPENRC"
set -u

# 2. Rete: rimette l'indirizzo 172.24.4.1/24 su br-ex; senza, floating IP
#    e SSH verso le VM non funzionano.
title "Rete"
if ping -c 1 -W 3 8.8.8.8 > /dev/null 2>&1; then
    ok "Rete verso l'esterno funzionante"
else
    ko "Nessuna rete verso l'esterno: su Windows controlla 'VMware NAT Service'"
fi
sudo ip link set br-ex up
sudo ip addr replace 172.24.4.1/24 dev br-ex
ok "br-ex: $(ip -4 -o addr show br-ex | awk '{print $4}')"

# 3. Servizi: riavvia watcher e API se sono fermi, poi controlla che le
#    API rispondano e che Horizon e i pannelli ci siano.
title "Servizi di Honey-Stack"
for s in devstack@honey-stack-watcher devstack@honey-stack-dashboard; do
    if ! systemctl is-active --quiet "$s"; then
        echo "  $s non attivo: lo riavvio"
        sudo systemctl restart "$s"
        sleep 3
    fi
    if systemctl is-active --quiet "$s"; then ok "$s attivo"; else ko "$s NON attivo"; fi
done
porta=$(awk -F' *= *' '$1 == "dashboard_port" {print $2}' "$CONF")
if curl -sf -o /dev/null --max-time 5 "http://127.0.0.1:${porta:-5050}/"; then
    ok "API di Honey-Stack in ascolto"
else
    ko "API di Honey-Stack NON raggiungibili: journalctl -u devstack@honey-stack-dashboard"
fi
if ! systemctl is-active --quiet apache2; then
    echo "  apache2 non attivo: lo riavvio"
    sudo systemctl restart apache2
fi
if ls /opt/stack/horizon/openstack_dashboard/local/enabled/_9*_honeystack_*.py > /dev/null 2>&1; then
    ok "Pannelli Honey-Stack presenti in Horizon (Admin -> Honey-Stack)"
else
    ko "Pannelli Honey-Stack NON installati in Horizon: vedi README, sezione Horizon"
fi

# 4. VM con l'esca: accende web-01 se e' spenta e la rilascia se e'
#    rimasta in quarantena.
title "VM con l'esca ($VM)"
riga=$(openstack server list --all-projects --name "^$VM\$" -f value -c ID -c Status | head -1)
[[ -n $riga ]] || die "la VM $VM non esiste: creala con 'honey-stack create-vm ESCA $VM'"
id=${riga%% *}
stato=${riga##* }
echo "  ID $id, stato $stato"
if [[ $stato == SHUTOFF ]]; then
    echo "  La accendo..."
    openstack server start "$id"
fi
for _ in $(seq 1 30); do
    stato=$(openstack server show "$id" -f value -c status)
    [[ $stato == ACTIVE ]] && break
    sleep 2
done
if [[ $stato == ACTIVE ]]; then ok "$VM ACTIVE"; else die "$VM e' in stato $stato"; fi

if "$HONEY_STACK" quarantine-list | grep -q "^$VM "; then
    echo "  $VM e' ancora in quarantena da una demo precedente: la rilascio"
    "$HONEY_STACK" release "$VM"
fi

# 5. Floating IP: aspetta che la VM risponda al ping (CirrOS ci mette
#    circa un minuto).
ip_vm=$(openstack server show "$id" -f value -c addresses | grep -oE '172\.24\.4\.[0-9]+' | head -1)
if [[ -n $ip_vm ]]; then
    echo "  Floating IP $ip_vm: attendo che risponda (CirrOS impiega circa un minuto ad avviarsi)..."
    for _ in $(seq 1 60); do
        ping -c 1 -W 2 "$ip_vm" > /dev/null 2>&1 && break
        sleep 2
    done
    if ping -c 1 -W 2 "$ip_vm" > /dev/null 2>&1; then ok "$VM risponde su $ip_vm"; else ko "$VM non risponde su $ip_vm"; fi
else
    ko "$VM non ha un floating IP"
fi

# 6. Allarmi ed esche: con --azzera-allarmi copia il database e svuota gli
#    allarmi delle prove (reset-alerts); alla fine mostra le esche attive.
if (( AZZERA )); then
    title "Allarmi"
    # strumento di amministrazione lato server, come keystone-manage
    "$PYTHON" -m honeystack.db reset-alerts \
        || die "pulizia degli allarmi non riuscita"
fi

title "Esche attive"
"$HONEY_STACK" list

echo
echo "${B}DevStack pronta. Apri Horizon (Admin -> Honey-Stack) e su Kali: demo/demo.sh check${R}"
