"""The other people on the test servers: they join channels, talk, and say what they are told to.

Usage: people.py <verify dir>. Lines written to <dir>/people.fifo look like
"alice PRIVMSG #swift :hello" and go out as that person. Everything anyone receives is in
<dir>/people.log, so it also shows what swirc really sent.
"""
import os
import selectors
import socket
import sys
import time

DIR = sys.argv[1]
PEOPLE = {"alice": 16667, "bob": 16667, "dave": 26667}

log = open(f"{DIR}/people.log", "w", buffering=1)
socks, buffers = {}, {}
selector = selectors.DefaultSelector()


def send(nick, line):
    log.write(f"{nick} -> {line}\n")
    socks[nick].sendall(line.encode() + b"\r\n")


def receive(nick):
    data = socks[nick].recv(65536)
    if not data:
        log.write(f"{nick} was disconnected\n")
        selector.unregister(socks.pop(nick))
        return
    *lines, buffers[nick] = (buffers[nick] + data).split(b"\r\n")
    for raw in lines:
        line = raw.decode("utf-8", "replace")
        log.write(f"{nick} <- {line}\n")
        if line.startswith("PING"):
            send(nick, "PONG" + line[4:])


def pump(seconds, until=None):
    """Handles traffic for a while, or until some text is in the log."""
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        for key, _ in selector.select(0.05):
            key.data()
        if until and until in open(log.name).read():
            return
    if until:
        sys.exit(f"never saw {until!r}, see {log.name}")


def connect(nick, port):
    socks[nick] = socket.create_connection(("127.0.0.1", port))
    buffers[nick] = b""
    selector.register(socks[nick], selectors.EVENT_READ, lambda: receive(nick))
    send(nick, f"NICK {nick}")
    send(nick, f"USER {nick} 0 * :Test {nick}")
    pump(10, until=f" 001 {nick} ")


for nick, port in PEOPLE.items():
    connect(nick, port)

# The account swirc logs in to with SASL. Services need a moment to link to the server.
connect("tester", 16667)
for _ in range(20):
    send("tester", "PRIVMSG NickServ :REGISTER test-password tester@example.test")
    pump(0.5)
    if "tester <- :NickServ" in open(log.name).read():
        break
else:
    sys.exit("NickServ never answered")
send("tester", "QUIT")

send("alice", "JOIN #swift,#ops")
send("dave", "JOIN #debian")
pump(5, until="End of /NAMES")
send("bob", "JOIN #swift,#ops")
send("alice", "TOPIC #swift :Test channel: Swift 6.4 and friends")
# Channels for /list to sort and filter.
send("bob", "JOIN " + ",".join(f"#room{n:02}" for n in range(1, 31)))
send("bob", "TOPIC #room07 :Lucky room")
pump(1)

fifo_path = f"{DIR}/people.fifo"
if os.path.exists(fifo_path):
    os.unlink(fifo_path)
os.mkfifo(fifo_path)
fifo = os.open(fifo_path, os.O_RDWR)  # read-write, so it never reaches end of file
pending = b""


def command():
    global pending
    *lines, pending = (pending + os.read(fifo, 65536)).split(b"\n")
    for line in lines:
        nick, _, text = line.decode().partition(" ")
        if nick not in socks and text == "CONNECT":
            connect(nick, PEOPLE.get(nick, 16667))
        elif nick in socks:
            send(nick, text)
        else:
            log.write(f"nobody is called {nick}\n")


selector.register(fifo, selectors.EVENT_READ, command)
open(f"{DIR}/people.pid", "w").write(str(os.getpid()))
open(f"{DIR}/people.ready", "w").close()
while True:
    pump(3600)
