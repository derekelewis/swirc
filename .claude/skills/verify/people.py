"""The other people on the test servers: they join channels, talk, and say what they are told to.

Usage: people.py <verify dir>. Lines written to <dir>/people.fifo look like
"alice PRIVMSG #swift :hello" and go out as that person, byte for byte. "carol CONNECT" brings
someone online. Everything anyone receives is in <dir>/people.log, so it also shows what swirc
really sent. <dir>/people.online lists who is connected.
"""
import os
import selectors
import socket
import sys
import time

DIR = sys.argv[1]
TESTNET, OTHERNET = 16667, 26667
PORTS = {"alice": TESTNET, "bob": TESTNET, "dave": OTHERNET}  # anyone else is on testnet
# What each person does whenever they connect. #room01 and on give /list something to sort and filter.
SETUP = {
    "alice": ["JOIN #swift,#ops", "TOPIC #swift :Test channel: Swift 6.4 and friends"],
    "bob": ["JOIN #swift,#ops", "JOIN " + ",".join(f"#room{n:02}" for n in range(1, 31)), "TOPIC #room07 :Lucky room"],
    "dave": ["JOIN #debian"],
}

log = open(f"{DIR}/people.log", "w", buffering=1)
socks, buffers = {}, {}
selector = selectors.DefaultSelector()


def write_online():
    with open(f"{DIR}/people.online.new", "w") as file:
        file.write("".join(nick + "\n" for nick in socks))
    os.replace(f"{DIR}/people.online.new", f"{DIR}/people.online")


def send(nick, line):
    if isinstance(line, str):
        line = line.encode()
    log.write(f"{nick} -> {line.decode('utf-8', 'replace')}\n")
    try:
        socks[nick].sendall(line + b"\r\n")
    except OSError:
        disconnect(nick)


def disconnect(nick):
    if nick not in socks:
        return
    log.write(f"{nick} is offline\n")
    selector.unregister(socks[nick])
    socks.pop(nick).close()
    write_online()


def receive(nick):
    if nick not in socks:
        return
    try:
        data = socks[nick].recv(65536)
    except OSError:
        data = b""
    if not data:
        disconnect(nick)
        return
    *lines, buffers[nick] = (buffers[nick] + data).split(b"\r\n")
    for raw in lines:
        line = raw.decode("utf-8", "replace")
        log.write(f"{nick} <- {line}\n")
        if line.startswith("PING"):
            send(nick, "PONG" + line[4:])


def pump(seconds, until=None):
    """Handles traffic for a while. With `until`, stops once that is in the log and returns whether it came."""
    start = log.tell()
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        for key, _ in selector.select(0.05):
            key.data()
        if until:
            with open(log.name) as sofar:
                sofar.seek(start)
                if until in sofar.read():
                    return True
    return False


def connect(nick):
    """Connects someone and has them join their channels. Says in the log why it failed, if it did."""
    if nick in socks:
        return True
    try:
        socks[nick] = socket.create_connection(("127.0.0.1", PORTS.get(nick, TESTNET)), timeout=5)
    except OSError as error:
        log.write(f"{nick} could not connect: {error}\n")
        return False
    buffers[nick] = b""
    selector.register(socks[nick], selectors.EVENT_READ, lambda: receive(nick))
    send(nick, f"NICK {nick}")
    send(nick, f"USER {nick} 0 * :Test {nick}")
    if not pump(5, until=f" 001 {nick} "):
        log.write(f"{nick} was not let in\n")
        disconnect(nick)
        return False
    for line in SETUP.get(nick, []):
        send(nick, line)
    write_online()
    return nick in socks


def register_account():
    """Registers the account swirc logs in to with SASL. Services need a moment to link to the server."""
    if not connect("tester"):
        return False
    for _ in range(20):
        send("tester", "PRIVMSG NickServ :REGISTER test-password tester@example.test")
        if pump(0.5, until="tester <- :NickServ"):
            break
    else:
        return False
    disconnect("tester")
    return True


if not register_account() or not all([connect(nick) for nick in PORTS]):
    sys.exit(f"the test people could not get online, see {log.name}")
pump(0.5)

fifo_path = f"{DIR}/people.fifo"
if os.path.exists(fifo_path):
    os.unlink(fifo_path)
os.mkfifo(fifo_path)
fifo = os.open(fifo_path, os.O_RDWR)  # read-write, so it never reaches end of file
commands = []
pending = b""


def read_commands():
    global pending
    *lines, pending = (pending + os.read(fifo, 65536)).split(b"\n")
    commands.extend(lines)


selector.register(fifo, selectors.EVENT_READ, read_commands)
with open(f"{DIR}/people.pid", "w") as file:
    file.write(str(os.getpid()))
open(f"{DIR}/people.ready", "w").close()
while True:
    pump(0.05)
    while commands:
        name, _, text = commands.pop(0).partition(b" ")
        nick = name.decode("utf-8", "replace")
        if text == b"CONNECT":
            connect(nick)
        elif nick in socks:
            send(nick, text)
        else:
            log.write(f"{nick} is not online\n")
