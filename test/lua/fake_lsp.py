#!/usr/bin/env python3
"""A language server for test_lsp.lua: keeps its own copy of every open document,
applying changes by its own arithmetic, and does what the test asks through
"fake/..." messages. --trace FILE records every method received."""

import json
import os
import signal
import sys
import threading
import time


def option(name, default=None):
    if name in sys.argv:
        return sys.argv[sys.argv.index(name) + 1]
    return default


ENCODING = option("--encoding", "utf-16")
SYNC = int(option("--sync", "2"))
TRACE = option("--trace")
NAME = option("--name", "fake")
INIT_DELAY = float(option("--init-delay", "0")) / 1000
HOVER_DELAY = float(option("--hover-delay", "0")) / 1000
IGNORE_SHUTDOWN = "--ignore-shutdown" in sys.argv
NO_HOVER = "--no-hover" in sys.argv

docs = {}  # uri -> [text, version]
errors = []
responses = []  # answers to what we asked
log = []
delayed = {}  # request id -> timer
lock = threading.Lock()


def trace(line):
    if TRACE:
        with open(TRACE, "a") as f:
            f.write(line + "\n")


def frame(message):
    body = json.dumps(message, ensure_ascii=False).encode()
    return b"Content-Length: %d\r\n\r\n" % len(body) + body


def write(data):
    with lock:
        sys.stdout.buffer.write(data)
        sys.stdout.buffer.flush()


def send(message):
    message["jsonrpc"] = "2.0"
    write(frame(message))


def reply(rid, result):
    send({"id": rid, "result": result})


def width(ch):
    if ENCODING == "utf-8":
        return len(ch.encode())
    return 2 if ord(ch) > 0xFFFF else 1


def offset(text, position):
    start = 0
    for _ in range(position["line"]):
        start = text.index("\n", start) + 1
    units, i = 0, start
    while units < position["character"]:
        if i >= len(text) or text[i] == "\n":
            raise ValueError("position past the line: %r" % position)
        units += width(text[i])
        i += 1
    if units != position["character"]:
        raise ValueError("position inside a character: %r" % position)
    return i


def change(uri, changes, version):
    doc = docs[uri]
    if version != doc[1] + 1:
        errors.append("version %d after %d" % (version, doc[1]))
    for c in changes:
        if "range" in c:
            if SYNC != 2:
                errors.append("incremental change to a full-sync server")
            try:
                s, e = offset(doc[0], c["range"]["start"]), offset(doc[0], c["range"]["end"])
            except ValueError as err:
                errors.append(str(err))
                continue
            doc[0] = doc[0][:s] + c["text"] + doc[0][e:]
        else:
            doc[0] = c["text"]
    doc[1] = version


def pieces(data, size):
    for i in range(0, len(data), size):
        yield data[i : i + size]


# Completion (test_lsp_completion.lua, --completion): what is answered is set with
# "fake/completion-answer"; every request is kept for "fake/completion-log".
COMPLETION = "--completion" in sys.argv
RESOLVES = "--resolve" in sys.argv
answer = {"items": [], "isIncomplete": False, "delay": 0, "resolved": {}, "resolveDelay": 0}
asked = []


def completion_capability(caps):
    if COMPLETION:
        caps["completionProvider"] = {"triggerCharacters": [".", ">", ":"], "resolveProvider": RESOLVES}


def later(rid, result, milliseconds):
    if not milliseconds:
        reply(rid, result)
        return
    timer = threading.Timer(milliseconds / 1000, reply, (rid, result))
    timer.daemon = True
    delayed[rid] = timer
    timer.start()


def completion(rid, method, params):
    if method == "fake/completion-answer":
        answer.update({"items": [], "isIncomplete": False, "delay": 0, "resolved": {}, "resolveDelay": 0})
        answer.update(params)
        asked.clear()
        reply(rid, None)
    elif method == "fake/completion-log":
        reply(rid, asked)
    elif method == "textDocument/completion":
        asked.append({"method": method, "position": params["position"], "context": params["context"]})
        later(rid, {"isIncomplete": answer["isIncomplete"], "items": answer["items"]}, answer["delay"])
    else:
        asked.append({"method": method, "label": params["label"]})
        item = dict(params)
        item.update(answer["resolved"].get(params["label"], {}))
        later(rid, item, answer["resolveDelay"])


def request(rid, method, params):
    if method == "initialize":
        time.sleep(INIT_DELAY)
        log.append({"method": "initialize-params", "params": params})
        caps = {
            "positionEncoding": ENCODING,
            "textDocumentSync": {"openClose": True, "change": SYNC, "save": {"includeText": True}},
            "definitionProvider": True,
            "documentFormattingProvider": True,
        }
        if not NO_HOVER:
            caps["hoverProvider"] = True
        completion_capability(caps)
        reply(rid, {"capabilities": caps, "serverInfo": {"name": NAME, "version": "1.0"}})
    elif method in ("textDocument/completion", "completionItem/resolve") or method.startswith("fake/completion-"):
        completion(rid, method, params)
    elif method == "shutdown":
        if not IGNORE_SHUTDOWN:
            reply(rid, None)
    elif method in ("textDocument/hover", "textDocument/definition"):
        position = params["position"]
        result = {"contents": "%s %d:%d" % (NAME, position["line"], position["character"])}
        if method == "textDocument/definition":
            result = [{"uri": params["textDocument"]["uri"], "range": {"start": position, "end": position}}]
        if HOVER_DELAY:
            timer = threading.Timer(HOVER_DELAY, reply, (rid, result))
            timer.daemon = True
            delayed[rid] = timer
            timer.start()
        else:
            reply(rid, result)
    elif method == "fake/text":
        doc = docs.get(params["uri"])
        reply(rid, {"open": doc is not None, "text": doc and doc[0], "version": doc and doc[1], "errors": errors})
    elif method == "fake/log":
        reply(rid, log)
    elif method == "fake/responses":
        reply(rid, responses)
    elif method == "fake/send":
        for m in params["messages"]:
            send(m)
        reply(rid, None)
    elif method == "fake/pieces":
        # Two answers and a notification in one stream, cut into small pieces.
        data = frame({"jsonrpc": "2.0", "method": "window/logMessage", "params": {"type": 3, "message": "joined"}})
        data += frame({"jsonrpc": "2.0", "id": rid, "result": {"blob": "é€𝄞" * params["count"]}})
        for piece in pieces(data, params["size"]):
            write(piece)
            time.sleep(params.get("pause", 0) / 1000)
    elif method == "fake/error":
        send({"id": rid, "error": {"code": params["code"], "message": params["message"]}})
    elif method == "fake/never":
        pass
    else:
        send({"id": rid, "error": {"code": -32601, "message": "unknown " + method}})


def notification(method, params):
    if method == "textDocument/didOpen":
        d = params["textDocument"]
        if d["uri"] in docs:
            errors.append("opened twice")
        docs[d["uri"]] = [d["text"], d["version"]]
        log.append({"method": method, "params": {"uri": d["uri"], "languageId": d["languageId"]}})
    elif method == "textDocument/didChange":
        change(params["textDocument"]["uri"], params["contentChanges"], params["textDocument"]["version"])
    elif method == "textDocument/didSave":
        log.append({"method": method, "params": params})
    elif method == "textDocument/didClose":
        uri = params["textDocument"]["uri"]
        if docs.pop(uri, None) is None:
            errors.append("closed what was not open")
        log.append({"method": method, "params": {"uri": uri}})
    elif method == "$/cancelRequest":
        log.append({"method": method, "params": params})
        timer = delayed.pop(params["id"], None)
        if timer:
            timer.cancel()
            send({"id": params["id"], "error": {"code": -32800, "message": "cancelled"}})
    elif method == "fake/crash":
        sys.stderr.write("fake: crashing as asked\n")
        sys.stderr.flush()
        os._exit(3)
    elif method == "fake/garbage":
        write(b"this is not a message\r\n")
    elif method == "exit":
        if not IGNORE_SHUTDOWN:
            sys.exit(0)
    else:
        log.append({"method": method, "params": params})


def main():
    if IGNORE_SHUTDOWN:
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
    trace("start %d" % os.getpid())
    stdin = sys.stdin.buffer
    while True:
        length = None
        while True:
            line = stdin.readline()
            if not line:
                while IGNORE_SHUTDOWN:
                    time.sleep(1)
                return
            if line == b"\r\n":
                break
            key, _, value = line.partition(b":")
            if key.lower() == b"content-length":
                length = int(value)
        message = json.loads(stdin.read(length))
        method, rid = message.get("method"), message.get("id")
        if method is None:
            responses.append(message)
            continue
        trace(method)
        if rid is None:
            notification(method, message.get("params"))
        else:
            request(rid, method, message.get("params"))


main()
