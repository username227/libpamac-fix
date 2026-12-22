#!/usr/bin/env python3
"""Run only inside an isolated disposable build container (private D-Bus)."""
import os
import fcntl
import subprocess
import time
from pathlib import Path
from gi.repository import Gio, GLib

NAME = "org.manjaro.pamac.UpdateCoordinator1"
PATH = "/org/manjaro/pamac/UpdateCoordinator1"
ADDRESS = os.environ["DBUS_SESSION_BUS_ADDRESS"]
FLAGS = Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION

def connect():
    return Gio.DBusConnection.new_for_address_sync(ADDRESS, FLAGS, None, None)

def call(conn, method, signature="()", args=()):
    return conn.call_sync(NAME, PATH, NAME, method, GLib.Variant(signature, args),
                          None, Gio.DBusCallFlags.NONE, 3000, None).unpack()

def active(conn):
    return call(conn, "GetTransactionActive")[0]

def begin(conn):
    return call(conn, "BeginTransaction")[0]

def finish(conn, ident, success=True, full=True):
    call(conn, "FinishTransaction", "(tbb)", (ident, success, full))

def wait_until(predicate, timeout=30):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if predicate():
            return
        time.sleep(0.25)
    raise AssertionError("timed out waiting for recovery")

observer = connect()
def service_ready():
    return observer.call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus",
                              "org.freedesktop.DBus", "NameHasOwner",
                              GLib.Variant("(s)", (NAME,)), None,
                              Gio.DBusCallFlags.NONE, 1000, None).unpack()[0]
wait_until(service_ready)
a, b = connect(), connect()
first = begin(a)
assert active(observer)
finish(b, first)  # wrong owner cannot clear
assert active(observer)
second = begin(b)
finish(a, first)
assert active(observer)
finish(b, second)
assert not active(observer)
# An ordinary verified full upgrade still publishes the empty snapshot.
ident = begin(a)
finish(a, ident)
assert call(observer, "TryJoin", "(s)", ("default",))[0:2] == (True, False)
assert call(observer, "TryJoin", "(s)", ("default",))[3:] == (0, [])

# Simulate a vanished caller with a real held pacman db lock.
lock = Path("/var/lib/pacman/db.lck")
assert not lock.exists()
lock.touch(exist_ok=False)
try:
    ident = begin(a)
    a.close_sync(None)
    time.sleep(7)
    assert active(observer), "recovered while pacman held its lock"
    assert call(observer, "RequestCheck", "(sb)", ("default", True))[2] == 103
finally:
    lock.unlink()

wait_until(lambda: not active(observer))
# Worker fixture returns precisely one repo update; canceled operation is
# never assumed to be successful or to prove zero updates.
wait_until(lambda: call(observer, "TryJoin", "(s)", ("default",))[3] == 100)
assert call(observer, "TryJoin", "(s)", ("default",))[4] == ["sample  1 -> 2"]
print("PASS: ownership, concurrent clients, verified snapshot, lock-protected recovery")

# Root builds use the fixed /var/cache/pamac build directory.
# This file is inside a disposable Arch CI container.
with open("/var/cache/pamac.pamac-aur.lock", "w") as aur_lock:
    fcntl.flock(aur_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    client = connect()
    begin(client)
    client.close_sync(None)
    time.sleep(7)
    assert active(observer), "recovered while AUR flock was held"
    fcntl.flock(aur_lock, fcntl.LOCK_UN)
wait_until(lambda: not active(observer))
wait_until(lambda: call(observer, "TryJoin", "(s)", ("default",))[3] == 100)
print("PASS: AUR flock prevents abandoned transaction recovery")

# Exercise the real daemon shutdown path without doing a package refresh:
# a held pacman lock forces the worker to wait; cancel it while the lock is
# still held. The remembered quit must stop the daemon afterward.
DAEMON = "org.manjaro.pamac.daemon"
DAEMON_PATH = "/org/manjaro/pamac/daemon"
def daemon_call(method, signature="()", args=()):
    return b.call_sync(DAEMON, DAEMON_PATH, DAEMON, method, GLib.Variant(signature, args),
                       None, Gio.DBusCallFlags.NO_AUTO_START, 3000, None).unpack()

def daemon_ready():
    return observer.call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus",
                              "org.freedesktop.DBus", "NameHasOwner",
                              GLib.Variant("(s)", (DAEMON,)), None,
                              Gio.DBusCallFlags.NONE, 1000, None).unpack()[0]

lock.touch(exist_ok=False)
daemon = subprocess.Popen(["/usr/bin/pamac-daemon"])
try:
    wait_until(daemon_ready)
    time.sleep(1)
    daemon_call("StartTransRefresh", "(b)", (False,))
    wait_until(lambda: daemon_call("GetBusy")[0])
    quit_msg = Gio.DBusMessage.new_method_call(DAEMON, DAEMON_PATH, DAEMON, "Quit")
    quit_msg.set_flags(Gio.DBusMessageFlags.NO_REPLY_EXPECTED)
    b.send_message(quit_msg, Gio.DBusSendMessageFlags.NONE)
    b.flush_sync(None)
    time.sleep(2)
    assert daemon.poll() is None, "daemon quit while worker was active"
    daemon_call("TransCancel")
    wait_until(lambda: daemon.poll() is not None)
    assert daemon.returncode == 0
    print("PASS: daemon remembers shutdown and exits after canceled worker")
finally:
    if daemon.poll() is None:
        daemon.terminate()
        daemon.wait(timeout=10)
    lock.unlink()
