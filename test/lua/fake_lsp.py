#!/usr/bin/env python3
"""A language server for test_lsp.lua: keeps its own copy of every open document,
applying changes by its own arithmetic, and does what the test asks through
"fake/..." messages. --trace FILE records every method received."""

import json
import os
import re
import signal
import sys
import threading
import time
from urllib.parse import unquote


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
CR_LINES = "--cr-lines" in sys.argv
COMMAND_DELAY = float(option("--command-delay", "0")) / 1000
STALL_FILE = option("--stall-file")
NO_DOC = "--no-ui-doc" in sys.argv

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


def line_bounds(text):
    starts, ends = [0], []
    for m in re.finditer(r"\r\n|\r|\n", text):
        ends.append(m.start())
        starts.append(m.end())
    ends.append(len(text))
    return starts, ends


def offset(text, position):
    if CR_LINES:
        starts, ends = line_bounds(text)
        line = position["line"]
        if line >= len(starts):
            raise ValueError("position past the last line: %r" % position)
        start, stop = starts[line], ends[line]
        units, i = 0, start
        while units < position["character"]:
            if i >= stop:
                raise ValueError("position past the line: %r" % position)
            units += width(text[i])
            i += 1
        if units != position["character"]:
            raise ValueError("position inside a character: %r" % position)
        return i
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


# --ui: what the features show, computed from the open documents and lib.txt beside
# them. Words are [A-Za-z_]+; "def NAME" defines a symbol; ERR, WARN, INFO and HINT
# are what is wrong.
UI = "--ui" in sys.argv
PULL = "--pull" in sys.argv
UI_DELAY = float(option("--ui-delay", "0")) / 1000
SEVERITY = {"ERR": 1, "WARN": 2, "INFO": 3, "HINT": 4}
pending_commands = {}


def ui_capabilities(caps):
    caps.update(
        {
            "declarationProvider": True,
            "implementationProvider": True,
            "typeDefinitionProvider": True,
            "referencesProvider": True,
            "documentSymbolProvider": True,
            "workspaceSymbolProvider": True,
            "renameProvider": {"prepareProvider": True},
            "codeActionProvider": {"resolveProvider": True},
            "executeCommandProvider": {"commands": ["fake.wrap"]},
            "documentFormattingProvider": True,
            "documentRangeFormattingProvider": True,
            "signatureHelpProvider": {"triggerCharacters": ["(", ","]},
        }
    )
    if PULL:
        caps["diagnosticProvider"] = {"interFileDependencies": False, "workspaceDiagnostics": False}


def position(text, i):
    if CR_LINES:
        line, start = 0, 0
        for m in re.finditer(r"\r\n|\r|\n", text):
            if m.end() <= i:
                line += 1
                start = m.end()
            else:
                break
        return {"line": line, "character": sum(width(ch) for ch in text[start:i])}
    start = text.rfind("\n", 0, i) + 1
    return {"line": text.count("\n", 0, i), "character": sum(width(ch) for ch in text[start:i])}


def span(text, s, e):
    return {"start": position(text, s), "end": position(text, e)}


def texts(uri):
    out = {u: d[0] for u, d in docs.items()}
    base = uri.rsplit("/", 1)[0]
    lib = base + "/lib.txt"
    if lib not in out:
        try:
            with open(unquote(lib[len("file://") :]), encoding="utf-8") as f:
                out[lib] = f.read()
        except OSError:
            pass
    return out


def word_at(text, i):
    for m in re.finditer(r"[A-Za-z_]+", text):
        if m.start() <= i <= m.end():
            return m
    return None


def diagnose(text):
    return [
        {
            "range": span(text, m.start(), m.end()),
            "severity": SEVERITY[m.group()],
            "message": "%s found by %s" % (m.group(), NAME),
            "code": "c-" + m.group().lower(),
        }
        for m in re.finditer(r"\b(ERR|WARN|INFO|HINT)\b", text)
    ]


def publish(uri):
    if not UI or PULL:
        return
    text, version = docs[uri]
    send({"method": "textDocument/publishDiagnostics", "params": {"uri": uri, "version": version, "diagnostics": diagnose(text)}})
    for other, content in texts(uri).items():
        if other.endswith("/lib.txt") and other not in docs:
            send({"method": "textDocument/publishDiagnostics", "params": {"uri": other, "diagnostics": diagnose(content)}})


def symbols(text):
    for m in re.finditer(r"^( *)def ([A-Za-z_]+)", text, re.M):
        yield len(m.group(1)) // 2, m.group(2), span(text, m.start(2), m.end(2))


def edits_of(uri, word, new):
    changes = {}
    for u, content in texts(uri).items():
        found = [
            {"range": span(content, m.start(), m.end()), "newText": new}
            for m in re.finditer(r"\b%s\b" % word, content)
        ]
        if found:
            changes[u] = found
    return {"changes": changes}


def formatted(text):
    return re.sub(r" +$", "", text, flags=re.M)


def ui_answer(rid, method, params):
    uri = params.get("textDocument", {}).get("uri")
    text = docs[uri][0] if uri in docs else ""
    at = offset(text, params["position"]) if "position" in params else None
    word = word_at(text, at) if at is not None else None
    word = word and word.group()
    if method in ("textDocument/definition", "textDocument/declaration",
                  "textDocument/implementation", "textDocument/typeDefinition"):
        out = []
        for u, content in texts(uri).items():
            for m in re.finditer(r"\bdef (%s)\b" % word, content):
                out.append({"uri": u, "range": span(content, m.start(1), m.end(1))})
        return out
    if method == "textDocument/references":
        return edits_to_locations(edits_of(uri, word, ""))
    if method == "textDocument/documentSymbol":
        out, parents = [], []
        for depth, name, where in symbols(text):
            item = {"name": name, "kind": 12, "range": where, "selectionRange": where, "children": []}
            del parents[depth:]
            (parents[-1]["children"] if parents else out).append(item)
            parents.append(item)
        return out
    if method == "workspace/symbol":
        query = ".*".join(map(re.escape, params["query"]))
        out = []
        for u, content in texts(next(iter(docs))).items():
            for _, name, where in symbols(content):
                if params["query"] and re.search(query, name):
                    out.append({"name": name, "kind": 12, "location": {"uri": u, "range": where}})
        return out
    if method == "textDocument/hover":
        if NO_DOC:
            return None
        more = "".join("line %d\n\n" % i for i in range(1, 30))
        return {"contents": {"kind": "markdown", "value": "# %s\n```c\nint %s;\n```\nThe `%s` of **%s**, see [docs](http://x).\n\n%s" % (word, word, word, NAME, more)}}
    if method == "textDocument/signatureHelp":
        line = text[text.rfind("\n", 0, at) + 1 : at]
        if "(" not in line or ")" in line[line.rfind("(") :]:
            return None
        return {"signatures": [{"label": "f(int a, int b)", "parameters": [{"label": "int a"}, {"label": [9, 14]}]}],
                "activeParameter": line[line.rfind("(") :].count(",")}
    if method == "textDocument/prepareRename":
        m = word_at(text, at)
        if not m or m.group() == "def":
            return None
        return {"range": span(text, m.start(), m.end()), "placeholder": m.group()}
    if method == "textDocument/rename":
        return edits_of(uri, word, params["newName"])
    if method == "textDocument/codeAction":
        out = []
        for d in params["context"]["diagnostics"]:
            if d["message"].startswith("ERR"):
                out.append({"title": "Fix " + d["code"], "kind": "quickfix",
                            "edit": {"changes": {uri: [{"range": d["range"], "newText": "ok"}]}}})
        out.append({"title": "Wrap it", "command": {"title": "wrap", "command": "fake.wrap", "arguments": [uri]}})
        out.append({"title": "Lazy", "data": uri})
        out.append({"title": "Never", "disabled": {"reason": "no"}})
        return out
    if method == "codeAction/resolve":
        start = {"line": 0, "character": 0}
        params["edit"] = {"changes": {params["data"]: [{"range": {"start": start, "end": start}, "newText": "resolved\n"}]}}
        return params
    if method == "workspace/executeCommand":
        if COMMAND_DELAY:
            time.sleep(COMMAND_DELAY)
        target = params["arguments"][0]
        content = docs[target][0]
        end = position(content, len(content))
        send({"id": "wrap", "method": "workspace/applyEdit", "params": {"edit": {"changes": {target: [{"range": {"start": end, "end": end}, "newText": "wrapped\n"}]}}}})
        return None
    if method == "textDocument/formatting":
        return [{"range": span(text, 0, len(text)), "newText": formatted(text)}]
    if method == "textDocument/rangeFormatting":
        s, e = offset(text, params["range"]["start"]), offset(text, params["range"]["end"])
        return [{"range": params["range"], "newText": formatted(text[s:e] + "\n")[:-1]}]
    if method == "textDocument/diagnostic":
        items = diagnose(text)
        result = str(hash(json.dumps(items)))
        if params.get("previousResultId") == result:
            log.append({"method": "unchanged", "params": {}})
            return {"kind": "unchanged", "resultId": result}
        return {"kind": "full", "resultId": result, "items": items}
    raise KeyError(method)


def edits_to_locations(edit):
    return [{"uri": u, "range": e["range"]} for u, edits in edit["changes"].items() for e in edits]


def ui_request(rid, method, params):
    """Answers what --ui covers; False for the rest."""
    if not UI or not method.startswith(("textDocument/", "workspace/", "codeAction/")):
        return False
    result = ui_answer(rid, method, params)
    if UI_DELAY:
        timer = threading.Timer(UI_DELAY, reply, (rid, result))
        timer.daemon = True
        delayed[rid] = timer
        timer.start()
    else:
        reply(rid, result)
    return True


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
        if UI:
            ui_capabilities(caps)
        reply(rid, {"capabilities": caps, "serverInfo": {"name": NAME, "version": "1.0"}})
    elif method in ("textDocument/completion", "completionItem/resolve") or method.startswith("fake/completion-"):
        completion(rid, method, params)
    elif ui_request(rid, method, params):
        pass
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
        publish(d["uri"])
        if STALL_FILE and not os.path.exists(STALL_FILE):
            with open(STALL_FILE, "w") as f:
                f.write("stalled")
            time.sleep(100000)
    elif method == "textDocument/didChange":
        change(params["textDocument"]["uri"], params["contentChanges"], params["textDocument"]["version"])
        publish(params["textDocument"]["uri"])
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
