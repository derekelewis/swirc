#!/bin/bash
# Drives a real swirc against throwaway IRC servers on this machine. See SKILL.md.
# Everything it writes goes in $V; swirc never sees your own config, state or logs.
set -euo pipefail

V=${SWIRC_VERIFY_DIR:-/tmp/swirc-verify}
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$HERE/../../.." && pwd)
SWIRC=$V/build/debug/swirc
SIZE=${SWIRC_VERIFY_SIZE:-110x32}

die() { echo "verify.sh: $*" >&2; exit 1; }
tm() { env -u TMUX tmux -L swirc-verify "$@"; }
root() { if [ "$(id -u)" = 0 ]; then "$@"; else sudo "$@"; fi; }
nobody() { root setpriv --reuid=65534 --regid=65534 --clear-groups env HOME="$V/irc" "$@"; }

# wait_until <seconds> <what> <command...>: runs the command until it succeeds.
wait_until() {
    local tries=$(($1 * 5)) what=$2
    shift 2
    for ((i = 0; i < tries; i++)); do "$@" >/dev/null 2>&1 && return; sleep 0.2; done
    return 1
}
listening() { (: <"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }

# Swift 6.4 from the image CI uses. The checkout is read-only in the container, and nothing runs as
# root: one test expects a read-only folder to refuse writes.
swift_in_docker() {
    local image ca=${SSL_CERT_FILE:-/etc/ssl/certs/ca-certificates.crt}
    image=$(sed -n 's/^ *container: *\(swift:[^ ]*\).*/\1/p' "$REPO/.github/workflows/ci.yml" | head -1)
    [ -n "$image" ] || die "no swift image in .github/workflows/ci.yml"
    if ! root docker info >/dev/null 2>&1; then
        root sh -c 'nohup dockerd >/tmp/dockerd.log 2>&1 &'
        wait_until 30 docker root docker info || die "dockerd did not start, see /tmp/dockerd.log"
    fi
    mkdir -p "$V/build" "$V/build-tests" "$V/home"
    root chown 65534:65534 "$V/build" "$V/build-tests" "$V/home"
    # Host networking and the CA file let SwiftPM clone the dependencies through a cloud session's proxy.
    root docker run --rm --init --network host --user 65534:65534 \
        -e HOME="$V/home" -e HTTPS_PROXY="${HTTPS_PROXY:-}" -e GIT_SSL_CAINFO=/ca.crt \
        -v "$ca:/ca.crt:ro" -v "$V:$V" -v "$REPO:$REPO:ro" -w "$REPO" "$image" "$@"
}

# The servers run as nobody, and only $V/irc/run is theirs. The rest of $V/irc belongs to you.
# ircd <name> <network name> <plain port> <extra config>: writes a server's config
ircd() {
    cat >"$V/irc/$1.conf" <<EOF
<server name="$1.test" description="swirc test server" network="$2">
<admin name="test" email="test@example.test" nick="test">
<bind address="127.0.0.1" port="$3" type="clients">
<connect allow="*" maxchans="50" threshold="1000" commandrate="100000" fakelag="no"
    localmax="100" globalmax="100" resolvehostnames="no">
<path datadir="$V/irc/run" logdir="$V/irc/run" runtimedir="$V/irc/run">
<pid file="$V/irc/run/$1.pid">
<log method="file" type="* -USERINPUT -USEROUTPUT" level="default" target="$1.log">
<options prefixquit="Quit: " syntaxhints="no" customversion="">
<security hideserver="" userstats="Pu">
<performance softlimit="1024" quietbursts="yes">
<module name="cap"><module name="ircv3"><module name="ircv3_servertime"><module name="ircv3_msgid">
<module name="ircv3_ctctags"><module name="ircv3_chghost"><module name="ircv3_echomessage">
<module name="ircv3_invitenotify"><module name="ircv3_capnotify"><module name="namesx"><module name="uhnames">
<module name="monitor"><module name="services_account">
<files motd="$V/irc/motd">
$4
EOF
}

run_ircd() {
    local port
    port=$(sed -n '3s/.*port="\([0-9]*\)".*/\1/p' "$V/irc/$1.conf")
    nobody /usr/sbin/inspircd --config="$V/irc/$1.conf" >"$V/irc/$1.out" 2>&1 || { cat "$V/irc/$1.out"; die "$1 did not start"; }
    wait_until 5 port listening "${2:-$port}" || die "$1 is not listening, see $V/irc/run/$1.log"
}

# testnet lets people in only once the login service is linked. Otherwise a swirc that reconnects first
# finds no SASL and gives up. $1 starts the service, if it isn't running.
run_testnet() {
    local synced
    cp "$V/irc/testnet.conf" "$V/irc/testnet.full"
    grep -v 'type="clients"' "$V/irc/testnet.full" >"$V/irc/testnet.conf"
    synced=$(services_links)
    run_ircd testnet 17000
    ${1:-true}
    wait_until 15 services services_linked "$synced" || die "services did not link, see $V/irc/run/atheme.log"
    mv "$V/irc/testnet.full" "$V/irc/testnet.conf"
    root kill -HUP "$(cat "$V/irc/run/testnet.pid")"
    wait_until 5 port eval 'listening 16667 && listening 16697' || die "testnet did not open, see $V/irc/run/testnet.log"
}
services_links() { grep -c 'finished synching' "$V/irc/run/atheme.log" 2>/dev/null || true; }
services_linked() { [ "$(services_links)" -gt "${1:-0}" ]; }
start_services() {
    nobody atheme-services -c "$V/irc/atheme.conf" -D "$V/irc/run" -l "$V/irc/run/atheme.log" -p "$V/irc/run/atheme.pid" \
        >"$V/irc/atheme.out" 2>&1 || { cat "$V/irc/atheme.out"; die "atheme did not start"; }
}

servers_up() {
    for tool in inspircd atheme-services tmux openssl; do
        PATH=$PATH:/usr/sbin command -v $tool >/dev/null || die "$tool is missing: see Install in SKILL.md"
    done
    servers_down
    wait_until 10 ports eval '! listening 16667 && ! listening 26667' || die "something else is on port 16667 or 26667"
    root rm -rf "$V/irc" "$V/config" "$V/state" "$V/logs" "$V/home-user"
    mkdir -p "$V/irc/run" "$V/config/swirc" "$V/home-user"
    openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj /CN=localhost \
        -keyout "$V/irc/run/key.pem" -out "$V/irc/run/cert.pem" 2>/dev/null
    printf 'swirc test server, nothing here is real.\n' >"$V/irc/motd"
    cat >"$V/irc/atheme.conf" <<EOF
loadmodule "modules/protocol/inspircd"; loadmodule "modules/backend/opensex"; loadmodule "modules/crypto/pbkdf2v2";
loadmodule "modules/nickserv/main"; loadmodule "modules/nickserv/register"; loadmodule "modules/nickserv/identify";
loadmodule "modules/saslserv/main"; loadmodule "modules/saslserv/plain";
serverinfo { name = "services.test"; desc = "test services"; numeric = "00A"; recontime = 1; netname = "TestNet";
    adminname = "test"; adminemail = "test@example.test"; registeremail = "test@example.test";
    mta = "/bin/true"; loglevel = { error; info; admin; }; maxusers = 50; maxnicks = 5; maxchans = 5; auth = none; casemapping = rfc1459; };
uplink "testnet.test" { host = "127.0.0.1"; port = 17000; send_password = "link"; receive_password = "link"; };
nickserv { nick = "NickServ"; user = "NickServ"; host = "services.test"; real = "Nickname services"; };
saslserv { nick = "SaslServ"; user = "SaslServ"; host = "services.test"; real = "SASL"; };
general { };
EOF
    chmod 755 "$V" "$V/irc"
    root chown -R 65534:65534 "$V/irc/run"
    ircd testnet TestNet 16667 "<module name=\"sasl\"><module name=\"ssl_gnutls\"><module name=\"spanningtree\">
<sslprofile name=\"tls\" provider=\"gnutls\" certfile=\"$V/irc/run/cert.pem\" keyfile=\"$V/irc/run/key.pem\">
<bind address=\"127.0.0.1\" port=\"16697\" type=\"clients\" sslprofile=\"tls\">
<bind address=\"127.0.0.1\" port=\"17000\" type=\"servers\">
<link name=\"services.test\" ipaddr=\"127.0.0.1\" port=\"17001\" allowmask=\"127.0.0.1\" sendpass=\"link\" recvpass=\"link\">
<uline server=\"services.test\" silent=\"yes\"><sasl target=\"services.test\">"
    ircd othernet OtherNet 26667 ""
    run_testnet start_services
    run_ircd othernet
    python3 "$HERE/people.py" "$V" >"$V/people.out" 2>&1 &
    wait_until 20 people eval '[ -e "$V/people.ready" ] || ! kill -0 $! ' || true
    [ -e "$V/people.ready" ] || { cat "$V/people.out"; die "the test people did not connect"; }
    disown
    write_config
    echo "up: testnet 16667 (TLS 16697), othernet 26667; config $V/config/swirc/config.toml"
}

write_config() {
    cat >"$V/config/swirc/config.toml" <<EOF
[identity]
nick = "tester"
alt_nicks = ["tester_"]
user = "tester"
realname = "Test User"

[notify]
nicks = ["carol"]
highlight_words = ["deploy"]

[logging]
directory = "$V/logs"

[[servers]]
name = "testnet"
host = "127.0.0.1"
port = 16697
tls = true
tls_verify = false             # the test certificate is self-signed
channels = ["#swift", "#ops"]
sasl_mechanism = "plain"
sasl_username = "tester"
sasl_password = "test-password"

[[servers]]
name = "othernet"
host = "127.0.0.1"
port = 26667
tls = false
nick = "tester_other"
channels = ["#debian"]

[[windows]]
name = "merged"
buffers = ["channel:testnet/#ops", "channel:othernet/#debian"]

[[relay]]
name = "verify"
listen = ["127.0.0.1:19440"]

[[relay.tokens]]
name = "verify"
token = "verify-relay-token-0001"
EOF
    chmod 600 "$V/config/swirc/config.toml"
}

# stop <pid file> <text in its command line>: a leftover pid file may name someone else's process by now.
stop() {
    [ -e "$1" ] || return 0
    local pid
    pid=$(cat "$1")
    if { tr '\0' ' ' <"/proc/$pid/cmdline"; } 2>/dev/null | grep -qF -- "$2"; then
        root kill "$pid"
        wait_until 10 exit gone "$pid" || die "$2 (pid $pid) did not stop"
    fi
    root rm -f "$1"
}
# A zombie has an empty command line. It has exited, whether or not anyone collects it.
gone() { [ -z "$({ tr '\0' ' ' <"/proc/$1/cmdline"; } 2>/dev/null)" ]; }

# Closing the terminal makes swirc say goodbye to its servers, so give it time to leave.
stop_swirc() {
    local shell pid
    shell=$(tm display-message -p -t swirc '#{pane_pid}' 2>/dev/null) || return 0
    pid=$(pgrep -P "$shell" -x swirc || true)
    tm kill-server 2>/dev/null || true
    [ -z "$pid" ] || wait_until 10 exit gone "$pid" || die "the old swirc (pid $pid) did not stop"
}

servers_down() {
    stop_swirc
    stop "$V/people.pid" "$HERE/people.py"
    stop "$V/irc/run/testnet.pid" "$V/irc/testnet.conf"
    stop "$V/irc/run/othernet.pid" "$V/irc/othernet.conf"
    stop "$V/irc/run/atheme.pid" "$V/irc/atheme.conf"
    rm -f "$V/people.ready" "$V/people.online"
}

start() {
    [ -x "$SWIRC" ] || die "build first"
    stop_swirc
    tm -f /dev/null new-session -d -s swirc -x "${SIZE%x*}" -y "${SIZE#*x}" \
        env HOME="$V/home-user" XDG_CONFIG_HOME="$V/config" XDG_STATE_HOME="$V/state" PS1='shell$ ' PATH="$V/build/debug:$PATH" \
        bash --norc -i
    tm set -g history-limit 0
    wait_for 'shell\$' 5
    tm send-keys -l "clear; swirc $*; echo \"swirc exited with \$?\""
    tm send-keys Enter
}

online() { grep -qxF -- "$1" "$V/people.online"; }

# say <person> <raw IRC line, or CONNECT>
say() {
    kill -0 "$(cat "$V/people.pid" 2>/dev/null)" 2>/dev/null || die "the test people are not running: verify.sh up"
    [ "$2" = CONNECT ] || online "$1" || die "$1 is not online: verify.sh say $1 CONNECT"
    printf '%s %s\n' "$1" "$2" >"$V/people.fifo"
    [ "$2" != CONNECT ] || wait_until 10 person online "$1" || die "$1 could not connect, see $V/people.log"
}

restore() {
    case $1 in
        testnet) run_testnet; say alice CONNECT; say bob CONNECT ;;
        othernet) run_ircd othernet; say dave CONNECT ;;
        *) die "restore testnet or othernet" ;;
    esac
}

screen() { tm capture-pane -p -t swirc; }
on_screen() { screen | grep -qE -- "$1"; }
wait_for() { wait_until "${2:-10}" "$1" on_screen "$1" || { screen; die "not on screen after ${2:-10}s: $1"; }; }

shot() {
    local out=${1:?shot <file.png>}
    tm capture-pane -p -e -N -t swirc >"$V/shot.ansi"
    NODE_PATH=${NODE_PATH:-$(npm root -g)} node "$HERE/shot.js" "$V/shot.ansi" "$out"
}

case ${1:-} in
    # Tests can't be linked statically, so they have their own build folder.
    build) swift_in_docker swift build --scratch-path "$V/build" --static-swift-stdlib ;;
    test) shift; swift_in_docker swift test --scratch-path "$V/build-tests" "$@" ;;
    up) servers_up ;;
    down) servers_down ;;
    start) shift; start "$@" ;;
    # tmux takes a ; at the end of an argument for its own, so it needs a backslash.
    # The pause keeps swirc from reading two lines in a row as one paste.
    type) tm send-keys -t swirc -l -- "${2/%;/\\;}"; tm send-keys -t swirc Enter; sleep 0.1 ;;
    keys) shift; tm send-keys -t swirc "${@/%;/\\;}" ;;
    paste) tm set-buffer -- "${2/%;/\\;}"; tm paste-buffer -p -t swirc ;;
    say) say "$2" "$3" ;;
    cut) stop "$V/irc/run/${2:?cut <server>}.pid" "$V/irc/$2.conf" ;;
    restore) restore "$2" ;;
    relay) shift; node "$HERE/relay.js" "${@:-verify-relay-token-0001}" ;;
    screen) screen ;;
    wait) wait_for "$2" "${3:-10}" ;;
    shot) shot "$2" ;;
    *) sed -n '/^## The commands/,/^## /p' "$HERE/SKILL.md" | sed '1d;$d'; exit 64 ;;
esac
