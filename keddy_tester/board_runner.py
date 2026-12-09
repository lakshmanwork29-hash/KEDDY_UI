"""Serial talk-to-the-board logic. No GUI code here, so it can be tested alone.

Idea: we type commands into the board's Linux shell over the debug UART, exactly
like PuTTY would, and read the text that comes back.

Every command is sent as:   <command>; echo "__KEDDY_RC_$?__"
The shell echoes our typed line (contains the literal text `$?`), but only the
real run prints `__KEDDY_RC_<digits>__`, so that marker reliably means "finished".
"""
import base64
import codecs
import hashlib
import io
import os
import re
import threading
import time
import zipfile

ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b[()][A-Z0-9]|\x1b[=>]")
MARKER_RE = re.compile(r"__KEDDY_RC_(\d+)__")
VERDICT_RE = re.compile(r"\b(SUCCESS|FAIL)\s*@@")
SUDO_RE = re.compile(r"\[sudo\] password for [^\n:]*:")
CTRL_C = b"\x03"


class BoardError(Exception):
    pass


class BoardSession:
    """One open serial connection to the board's shell."""

    def __init__(self, serial_port, log=None):
        self.ser = serial_port  # anything with read/write/close (pyserial or a fake)
        self.log = log or (lambda text: None)
        self._decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")

    @classmethod
    def open(cls, port, baud, log=None):
        import serial  # imported late so tests run without pyserial installed

        try:
            ser = serial.Serial(port, baud, timeout=0.1)
        except serial.SerialException as exc:
            raise BoardError(f"Cannot open {port}: {exc}") from exc
        return cls(ser, log)

    def close(self):
        try:
            self.ser.close()
        except Exception:
            pass

    # -- low level -------------------------------------------------------
    def write(self, text):
        self.ser.write(text.encode("utf-8") if isinstance(text, str) else text)

    def read(self):
        """Return newly arrived text (cleaned), or '' if nothing yet."""
        try:
            data = self.ser.read(4096)
        except Exception as exc:
            raise BoardError(f"Serial read failed (cable unplugged?): {exc}") from exc
        if not data:
            return ""
        text = self._decoder.decode(data)
        return ANSI_RE.sub("", text).replace("\r", "")

    def drain(self, seconds=0.3):
        end = time.time() + seconds
        out = ""
        while time.time() < end:
            out += self.read()
        return out

    # -- shell handling --------------------------------------------------
    def ensure_shell(self, user, password, stop):
        """Get to a usable shell prompt, logging in if the board asks."""
        self.write(CTRL_C)
        self.drain(0.3)
        self.write("\n")
        buf = ""
        sent_user = sent_pw = False
        end = time.time() + 15
        quiet_since = time.time()
        while time.time() < end and not stop.is_set():
            chunk = self.read()
            if chunk:
                buf += chunk
                self.log(chunk)
                quiet_since = time.time()
            tail = buf.rstrip(" ")[-80:]
            if re.search(r"login:\s*$", tail):
                if not user:
                    raise BoardError("Board is at a login prompt but 'login_user' is not set in config.json")
                if sent_user:
                    raise BoardError("Login failed (wrong user/password?)")
                self.write(user + "\n")
                sent_user, buf = True, ""
            elif re.search(r"[Pp]assword:\s*$", tail) and sent_user and not sent_pw:
                if password is None:
                    raise BoardError("Board asked for a password but 'login_password' is not set")
                self.write(password + "\n")
                sent_pw, buf = True, ""
            elif re.search(r"[#$] ?$", tail):
                return
            elif time.time() - quiet_since > 1.5:
                self.write("\n")  # poke it again
                quiet_since = time.time()
        if stop.is_set():
            raise BoardError("Stopped")
        raise BoardError("No shell prompt from the board. Check COM port, cable, baud rate and that the board is booted.")

    def run(self, command, timeout, prompt_rules, sudo_password, stop, watch=None,
            operator_rules=(), on_operator=None, end_pattern=None):
        """Run one shell command. Returns (output, exit_code, reason).

        reason is None on normal finish, else 'timeout' or 'stopped'.
        prompt_rules: list of (compiled_regex, answer) - auto-answers interactive prompts.
        watch: optional callable(all_output_so_far), called whenever new text arrives.
        operator_rules: compiled regexes of "press Enter" style prompts. When one appears,
        on_operator(message) is called (blocks until the operator clicks OK; the timeout
        clock is paused meanwhile). It returns True -> we send Enter, False -> abort.
        end_pattern: compiled regex; when that text shows up the command counts as finished (used for
        scripts that print a "... complete" line). If the shell does not come back within 3 s, Ctrl+C is sent.
        """
        self.drain(0.2)
        self.write(f'{command}; echo "__KEDDY_RC_$?__"\n')
        buf, consumed = "", 0
        deadline = time.time() + timeout
        while True:
            if stop.is_set():
                return self._abort(buf, "stopped")
            if time.time() > deadline:
                return self._abort(buf, "timeout")
            chunk = self.read()
            if chunk:
                buf += chunk
                self.log(chunk)
                if watch:
                    watch(buf)
            m = MARKER_RE.search(buf)
            if m:
                return buf, int(m.group(1)), None
            if end_pattern is not None and end_pattern.search(buf):
                grace = time.time() + 3
                while time.time() < grace and not MARKER_RE.search(buf):
                    chunk = self.read()
                    if chunk:
                        buf += chunk
                        self.log(chunk)
                m = MARKER_RE.search(buf)
                if m:
                    return buf, int(m.group(1)), None
                buf, _, _ = self._abort(buf, "done")      # still running: Ctrl+C, we have what we need
                return buf, 0, None
            tail = buf[consumed:]
            if on_operator:
                for regex in operator_rules:
                    mm = regex.search(tail)
                    if mm:
                        message = operator_message(tail[:mm.start()])
                        consumed += mm.end()
                        waited = time.time()
                        proceed = on_operator(message)
                        deadline += time.time() - waited   # operator time does not count
                        if not proceed:
                            return self._abort(buf, "stopped")
                        self.write("\n")
                        break
                else:
                    mm = None
                if mm:
                    continue
            rules = list(prompt_rules) + [(SUDO_RE, sudo_password)]
            for regex, answer in rules:
                mm = regex.search(tail)
                if mm and answer is not None:
                    self.write(answer + "\n")
                    consumed += mm.end()
                    break

    def _abort(self, buf, reason):
        """Ctrl-C the running command and wait briefly for the shell to come back."""
        self.write(CTRL_C)
        end = time.time() + 8
        while time.time() < end:
            chunk = self.read()
            if chunk:
                buf += chunk
                self.log(chunk)
            if MARKER_RE.search(buf):
                break
        return buf, None, reason


def operator_message(text):
    """The instruction lines printed just before an 'press Enter' prompt (banner bars removed)."""
    lines = [l.strip() for l in text.splitlines()]
    lines = [l for l in lines if l and set(l) - set("=-_ ")]
    return "\n".join(lines[-3:]) or "Follow the instruction on the board, then press OK."


HINT_RE = re.compile(r"^(FAILED PORT\(S\):.*|ERROR: No port detected.*|FAIL @@ (?!.*Validation Failed).+)$", re.M)


def failure_hint(output):
    """Most useful reason the script printed (failing port names / no port detected), or ''."""
    hints = HINT_RE.findall(output)
    if not hints:
        return ""
    return hints[-1].replace("ERROR: ", "").replace("FAIL @@ ", "").strip()


def evaluate(output, rc, reason, timeout):
    """Turn raw output into (state, detail). state is 'PASS' or 'FAIL'."""
    if reason == "timeout":
        return "FAIL", f"Timed out after {timeout}s"
    if reason == "stopped":
        return "FAIL", "Stopped by user"
    verdicts = VERDICT_RE.findall(output)
    verdict = verdicts[-1] if verdicts else None
    if verdict == "SUCCESS" and rc == 0:
        return "PASS", ""
    if verdict == "FAIL":
        return "FAIL", failure_hint(output) or "Script reported FAIL"
    if verdict is None:
        return "FAIL", f"No result line from script (exit code {rc})"
    return "FAIL", f"Script said SUCCESS but exit code was {rc}"


def prepare_shell(session, cfg, stop):
    """Get a shell prompt (log in if needed) and cd into the scripts folder."""
    session.ensure_shell(cfg.get("login_user"), cfg.get("login_password"), stop)
    out, rc, reason = session.run(f'cd "{cfg["script_dir"]}"', 15, [], None, stop)
    if rc != 0:
        raise BoardError(f"Cannot cd to {cfg['script_dir']} (exit code {rc})")


class AnyStop:
    """Looks like threading.Event: set as soon as any of the given events is set."""

    def __init__(self, *events):
        self.events = events

    def is_set(self):
        return any(e.is_set() for e in self.events)


class SplitControl:
    """Decides when the UI shows the second (Kion) console pane: during boost and during EtherCAT / 10G."""

    def __init__(self, on_split):
        self.cb = on_split or (lambda opened: None)
        self.lock = threading.Lock()
        self.is_open = False
        self.boost = False

    def _set(self, opened):
        if opened != self.is_open:
            self.is_open = opened
            self.cb(opened)

    def open_boost(self):
        with self.lock:
            self.boost = True
            self._set(True)

    def close_boost(self):
        with self.lock:
            if self.boost:                 # a later EtherCAT / 10G row may already have taken over
                self.boost = False
                self._set(False)

    def open_dual(self):
        with self.lock:
            self.boost = False
            self._set(True)

    def close_dual(self):
        with self.lock:
            self._set(False)

    def close_boost_after(self, stop, *events):
        """Close the boost split once every event is set (or the run is stopped)."""
        def work():
            for ev in events:
                while not ev.wait(0.2):
                    if stop.is_set():
                        break
            self.close_boost()
        threading.Thread(target=work, daemon=True).start()


def board_cfg(cfg, which):
    """cfg with the settings of cfg[which] ('kion') layered on top (script_dir, login, answers ...)."""
    merged = dict(cfg)
    merged.update(cfg.get(which, {}))
    return merged


READY_RE = re.compile(r"Waiting for Client\.\.\.")     # printed by test_10g.sh once the iperf3 server is up
THROUGHPUT_RE = re.compile(r"Measured Throughput:\s*([\d.]+)\s*Gbps")
MINIMUM_RE = re.compile(r"Minimum Required\s*:\s*([\d.]+)\s*Gbps")


def throughput_detail(output):
    """'9.80 Gbps (min 9.0)' from the Kion client output, or ''."""
    m = THROUGHPUT_RE.search(output or "")
    if not m:
        return ""
    low = MINIMUM_RE.search(output)
    return f"{m.group(1)} Gbps" + (f" (min {low.group(1)})" if low else "")


def run_boost(session, bcfg, rules, stop, name):
    """Boost one board. Returns (ok, message). Stuck after boost_timeout seconds -> 'Failed to boost the board (name)'.

    A board whose config has boost_done_pattern (the Kion) is done when that text is printed; otherwise
    (the Keddy) when the command returns with exit code 0.
    """
    pattern = bcfg.get("boost_done_pattern")
    end = re.compile(pattern, re.I) if pattern else None
    failed = f"Failed to boost the board ({name})"
    out, rc, reason = session.run(bcfg["boost_command"], bcfg.get("boost_timeout", 40), rules,
                                  bcfg.get("sudo_password"), stop, end_pattern=end)
    if reason == "stopped":
        return False, "Stopped by user"
    if reason == "timeout":
        return False, failed + f" - not finished in {bcfg.get('boost_timeout', 40)}s"
    ok = end.search(out) is not None if end else rc == 0
    return (True, "") if ok else (False, failed)


class KionLink:
    """The second board (Kion, Perception): boost, EtherCAT `demo`, and the 10G client.

    Everything that touches the Kion's serial session runs on its own thread, one at a time.
    """

    def __init__(self, session, cfg, stop, note):
        self.session, self.stop, self.note = session, stop, note
        self.cfg = board_cfg(cfg, "kion")
        self.rules = [(re.compile(p["pattern"]), p["answer"]) for p in self.cfg.get("prompt_answers", [])]
        self.sudo = self.cfg.get("sudo_password")
        self.ready, self.error = threading.Event(), None
        self.demo_stop, self.demo_done, self.demo_thread = threading.Event(), threading.Event(), None
        self.demo_result = None
        self.client_thread, self.client = None, None   # client = (output, rc, reason)

    # -- prepare shell (+ boost) -------------------------------------------
    def start(self, boost):
        """Thread: get a shell on the Kion, then (optionally) boost it. Sets `ready` when done."""
        def work():
            try:
                prepare_shell(self.session, self.cfg, self.stop)
                if boost:
                    ok, message = run_boost(self.session, self.cfg, self.rules, self.stop, "Kion")
                    if not ok:
                        self.note(message)
            except BoardError as exc:
                self.error = str(exc)
                if boost:
                    self.note(f"Failed to boost the board (Kion): {exc}")
            self.ready.set()
        threading.Thread(target=work, daemon=True).start()

    def wait_ready(self):
        while not self.ready.wait(0.2):
            if self.stop.is_set():
                return False
        return self.error is None

    # -- EtherCAT: `sudo ./demo` runs until we send Ctrl+C -----------------------
    def start_demo(self):
        self.demo_stop.clear()
        self.demo_done.clear()
        self.demo_result = None
        stopper = AnyStop(self.stop, self.demo_stop)

        def work():
            try:
                if self.wait_ready():
                    self.demo_result = self.session.run(self.cfg.get("demo_command", "sudo ./demo"),
                                                        self.cfg.get("demo_timeout", 900), self.rules, self.sudo, stopper)
            except BoardError as exc:
                self.demo_result = ("", None, "error")
                self.note(f"Kion demo: {exc}")
            self.demo_done.set()
        self.demo_thread = threading.Thread(target=work, daemon=True)
        self.demo_thread.start()

    def wait_demo_up(self):
        """Give demo a few seconds to start. False if it exited by itself or we were stopped."""
        end = time.time() + self.cfg.get("demo_wait", 5)
        while time.time() < end:
            if self.demo_done.is_set() or self.stop.is_set():
                return False
            time.sleep(0.2)
        return not self.demo_done.is_set()

    def stop_demo(self):
        """Ctrl+C the Kion demo (via the session's abort) and wait for its prompt."""
        if self.demo_thread is None:
            return
        self.demo_stop.set()
        self.demo_thread.join(25)
        self.demo_thread = None

    # -- 10G client ---------------------------------------------------------
    def start_client(self, command, timeout):
        self.client = None

        def work():
            try:
                if self.wait_ready():
                    demo = self.demo_thread            # one command at a time on the Kion's serial line:
                    if demo is not None:               # let a stopping `demo` finish (Ctrl+C) first
                        demo.join(30)
                    self.client = self.session.run(command, timeout, self.rules, self.sudo, self.stop)
            except BoardError as exc:
                self.client = (str(exc), None, "error")
        self.client_thread = threading.Thread(target=work, daemon=True)
        self.client_thread.start()

    def join_client(self, timeout):
        if self.client_thread is not None:
            self.client_thread.join(timeout)
            self.client_thread = None

    def client_verdict(self, timeout):
        """(state, detail, speed) of the Kion 10G client run."""
        if self.error:
            return "FAIL", f"Kion not ready: {self.error}", ""
        if self.client is None:
            return "FAIL", "Kion client did not run", ""
        out, rc, reason = self.client
        state, detail = evaluate(out, rc, reason, timeout)
        return state, detail, throughput_detail(out)


def combine_10g(keddy_state, keddy_detail, link, timeout, took):
    """Row result of the 10G pair: PASS only if the Keddy server AND the Kion client pass."""
    c_state, c_detail, speed = link.client_verdict(timeout)
    if keddy_state == "PASS" and c_state == "PASS":
        return "PASS", f"{speed} ({took})" if speed else took
    parts = []
    if keddy_state != "PASS":
        parts.append(f"Keddy server: {keddy_detail}")
    if c_state != "PASS":
        parts.append(f"Kion client: {c_detail}")
    if speed:
        parts.append(speed)
    return "FAIL", "; ".join(parts) + f" ({took})"


def ask_operator(on_status, test_id, message, notify):
    """Show the operator message (blocks until OK). Returns False if the run was stopped meanwhile."""
    first = message.splitlines()[-1] if message else ""
    on_status(test_id, "RUNNING", f"Waiting for operator: {first}")
    ok = notify(message)
    on_status(test_id, "RUNNING", "")
    return ok


def _run_single(session, t, cfg, rules, on_status, stop, confirm, op_rules, notify):
    """Sequential mode: one test = one script run (+ optional operator check)."""
    on_status(t["id"], "RUNNING", "")
    started = time.time()
    timeout = t.get("timeout", 90)
    try:
        def on_operator(message):
            return ask_operator(on_status, t["id"], message, notify)

        out, rc, reason = session.run(t["command"], timeout, rules, cfg.get("sudo_password"), stop,
                                      operator_rules=op_rules, on_operator=on_operator if notify else None)
        state, detail = evaluate(out, rc, reason, timeout)
        if t.get("confirm") and state == "PASS" and confirm is not None:
            on_status(t["id"], "RUNNING", "Waiting for operator...")
            if not confirm(t["confirm"]):
                state, detail = "FAIL", "Operator did not confirm"
        if t.get("cleanup"):
            out2, rc2, reason2 = session.run(t["cleanup"], 30, rules, cfg.get("sudo_password"), threading.Event())
            if evaluate(out2, rc2, reason2, 30)[0] != "PASS":
                detail = (detail + "; " if detail else "") + "cleanup failed"
    except BoardError as exc:
        state, detail = "FAIL", str(exc)
    took = f"{time.time() - started:.0f}s"
    on_status(t["id"], state, f"{detail} ({took})" if detail else took)
    return state


def _run_ethercat(session, t, cfg, rules, on_status, stop, confirm, op_rules, notify, link, ctl):
    """EtherCAT needs `sudo ./demo` running on the Kion while the Keddy test runs."""
    if link is None:
        on_status(t["id"], "FAIL", "Kion board not connected")
        return "FAIL"
    ctl.open_dual()
    on_status(t["id"], "RUNNING", "Preparing Kion...")
    try:
        if not link.wait_ready():
            on_status(t["id"], "FAIL", f"Kion not ready: {link.error or 'stopped'}")
            return "FAIL"
        on_status(t["id"], "RUNNING", "Starting demo on Kion...")
        link.start_demo()
        if not link.wait_demo_up():
            on_status(t["id"], "FAIL", "Kion demo did not stay running" if not stop.is_set() else "Stopped by user")
            return "FAIL"
        return _run_single(session, t, cfg, rules, on_status, stop, confirm, op_rules, notify)
    finally:
        link.stop_demo()
        ctl.close_dual()


def _run_10g(session, t, cfg, rules, on_status, stop, link, ctl):
    """Keddy = iperf3 server (starts first), Kion = client (starts when the server is waiting)."""
    if link is None:
        on_status(t["id"], "FAIL", "Kion board not connected")
        return "FAIL"
    ctl.open_dual()
    try:
        return _run_10g_pair(session, t, cfg, rules, on_status, stop, link)
    finally:
        ctl.close_dual()


def _run_10g_pair(session, t, cfg, rules, on_status, stop, link):
    on_status(t["id"], "RUNNING", "Preparing Kion...")
    if not link.wait_ready():
        on_status(t["id"], "FAIL", f"Kion not ready: {link.error or 'stopped'}")
        return "FAIL"
    started, timeout = time.time(), t.get("timeout", 150)
    ready, done, res = threading.Event(), threading.Event(), {}

    def watch(buf):
        if READY_RE.search(buf):
            ready.set()

    def keddy_side():
        try:
            res["k"] = session.run(t["command"], timeout, rules, cfg.get("sudo_password"), stop, watch=watch)
        except BoardError as exc:
            res["err"] = str(exc)
        done.set()

    on_status(t["id"], "RUNNING", "Starting server on Keddy...")
    kt = threading.Thread(target=keddy_side, daemon=True)
    kt.start()
    end = time.time() + 60
    while not (ready.is_set() or done.is_set() or stop.is_set() or time.time() > end):
        time.sleep(0.2)
    if ready.is_set():
        on_status(t["id"], "RUNNING", "Server up - running client on Kion...")
        link.start_client(t.get("client_command", "sudo -E ./peripheral_test.sh --10g"), timeout)
        link.join_client(timeout + 20)
    kt.join(timeout + 20)
    if "err" in res:
        k_state, k_detail = "FAIL", res["err"]
    elif "k" not in res:
        k_state, k_detail = "FAIL", "No result from Keddy server"
    else:
        k_state, k_detail = evaluate(*res["k"], timeout)
    state, detail = combine_10g(k_state, k_detail, link, timeout, f"{time.time() - started:.0f}s")
    on_status(t["id"], state, detail)
    return state


NOT_TESTED = "NOT TESTED"


def run_suite(session, cfg, on_status, stop, selected=None, boost_keddy=True, boost_kion=True,
              confirm=None, on_note=None, notify=None, kion=None, on_split=None):
    """Run the ticked boosts and tests (always one script run per row, in table order).

    selected: set of test ids to run (None = all). Unticked rows are reported as NOT TESTED.
    boost_keddy / boost_kion: boost that board first; both boosts run in parallel and are awaited.
    on_status(test_id, state, detail): state is RUNNING / PASS / FAIL / NOT TESTED.
    confirm(question) -> bool: asks the operator (used by HDMI).
    notify(message) -> bool: shows a message with one OK button (LiDAR "connect port A and C").
    on_split(opened): the UI should show (True) or hide (False) the Kion console pane.
    kion: serial session of the second board (None = not connected -> EtherCAT and 10G rows FAIL).
    Returns dict test_id -> state.
    """
    results = {}
    tests = cfg["tests"]
    chosen = [t for t in tests if selected is None or t["id"] in selected]
    note = on_note or (lambda text: None)
    rules = [(re.compile(p["pattern"]), p["answer"]) for p in cfg.get("prompt_answers", [])]
    op_rules = [re.compile(p["pattern"]) for p in cfg.get("operator_prompts", [])]

    for t in tests:
        if t not in chosen:
            results[t["id"]] = NOT_TESTED
            on_status(t["id"], NOT_TESTED, "Not tested")

    def fail_chosen(msg):
        for t in chosen:
            results[t["id"]] = "FAIL"
            on_status(t["id"], "FAIL", msg)
        return results

    if boost_kion and kion is None:
        note("WARNING: Kion boost skipped - Kion board not connected.")
    kion_needed = kion is not None and (boost_kion or any(t.get("kion") for t in chosen))
    if boost_keddy or chosen:
        try:
            prepare_shell(session, cfg, stop)
        except BoardError as exc:
            if boost_keddy:
                note(f"Failed to boost the board (Keddy): {exc}")
            return fail_chosen(str(exc))

    link = KionLink(kion, cfg, stop, note) if kion_needed else None
    ctl = SplitControl(on_split if link else None)
    try:
        # ---- boost both boards at the same time, then wait for both ----------
        if link:
            if boost_kion:
                ctl.open_boost()
            link.start(boost_kion)
        if boost_keddy:
            try:
                ok, message = run_boost(session, cfg, rules, stop, "Keddy")
            except BoardError as exc:
                ok, message = False, f"Failed to boost the board (Keddy): {exc}"
            if not ok:
                note(message)
        if link:
            link.wait_ready()                         # Kion prepared / boosted (or failed: already noted)
            ctl.close_boost()

        # ---- the ticked tests ---------------------------------------------------
        for t in chosen:
            if stop.is_set():
                results[t["id"]] = "FAIL"
                on_status(t["id"], "FAIL", "Not run (stopped)")
            elif t.get("kion") == "ethercat":
                results[t["id"]] = _run_ethercat(session, t, cfg, rules, on_status, stop, confirm, op_rules, notify, link, ctl)
            elif t.get("kion") == "10g":
                results[t["id"]] = _run_10g(session, t, cfg, rules, on_status, stop, link, ctl)
            else:
                results[t["id"]] = _run_single(session, t, cfg, rules, on_status, stop, confirm, op_rules, notify)
    finally:
        if link:
            link.stop_demo()
            ctl.close_dual()
    return results


# ----------------------------------------------------------------------------
# Serial numbers and log retrieval  (board side: get_logs.sh)
# ----------------------------------------------------------------------------
SERIAL_RE = re.compile(r"^[A-Za-z0-9_-]{1,32}$")
ZIP_BEGIN_RE = re.compile(r"^@@ZIP_BEGIN name=(\S+) size=(\d+) sha256=([0-9a-f]{64})\s*$", re.M)
LINE_B64_RE = re.compile(r"^B64 ([A-Za-z0-9+/=]+)\s*$", re.M)


def valid_serial(text):
    """Empty is allowed (optional serials); otherwise letters, digits, - and _ only."""
    return text == "" or bool(SERIAL_RE.match(text))


def zip_name(keddy, time_str):
    """Same naming rule as get_logs.sh."""
    return f"{keddy}_{time_str}_LOGS.zip" if keddy else f"{time_str}_LOGS.zip"


def kion_folder_name(time_str, tag):
    """Folder (inside the Keddy zip) holding the Kion logs, e.g. KION_01_12_2026_14_30_ETHERCAT_10G."""
    return f"KION_{time_str}_{tag}" if tag else f"KION_{time_str}"


def get_logs_command(base, keddy, deser, smcu, time_str):
    for label, value in (("Keddy", keddy), ("Deserialiser", deser), ("SMCU", smcu)):
        if not valid_serial(value):
            raise BoardError(f"Invalid {label} serial number '{value}'")
    parts = [base]
    for key, value in (("KEDDY", keddy), ("DESER", deser), ("SMCU", smcu)):
        if value:
            parts.append(f"{key}={value}")
    parts.append(f"TIME={time_str}")
    return " ".join(parts)


def parse_zip_output(output, expected_name):
    """Rebuild and verify the zip from get_logs.sh output. Returns the zip bytes."""
    m = ZIP_BEGIN_RE.search(output)
    if not m:
        errors = [l.strip() for l in output.splitlines() if l.startswith("ERROR")]
        raise BoardError(errors[-1] if errors else "No @@ZIP_BEGIN from board (get_logs.sh missing or failed?)")
    name, size, sha = m.group(1), int(m.group(2)), m.group(3)
    if name != expected_name:
        raise BoardError(f"Board sent '{name}' but '{expected_name}' was expected")
    end = output.find("@@ZIP_END", m.end())
    if end < 0:
        raise BoardError("Transfer incomplete (no @@ZIP_END)")
    b64 = "".join(LINE_B64_RE.findall(output[m.end():end]))
    try:
        data = base64.b64decode(b64, validate=True)
    except Exception:
        raise BoardError("Corrupted data (bad base64)")
    if len(data) != size:
        raise BoardError(f"Size mismatch: got {len(data)} bytes, expected {size}")
    if hashlib.sha256(data).hexdigest() != sha:
        raise BoardError("Checksum mismatch")
    return data


def fetch_logs(session, cfg, keddy, deser, smcu, time_str, stop, on_progress=None, attempts=3):
    """Run get_logs.sh on the board and return (zip_name, zip_bytes). Retries on bad transfers."""
    prepare_shell(session, cfg, stop)
    command = get_logs_command(cfg.get("get_logs_command", "sudo -E ./get_logs.sh"), keddy, deser, smcu, time_str)
    name = zip_name(keddy, time_str)
    timeout = cfg.get("get_logs_timeout", 180)
    last_error = "unknown error"
    quiet_log, session.log = session.log, (lambda text: None)   # don't flood the console pane with base64
    try:
        for attempt in range(1, attempts + 1):
            if on_progress:
                on_progress(0)

            def watch(buf):
                if on_progress:
                    m = ZIP_BEGIN_RE.search(buf)
                    if m and int(m.group(2)) > 0:
                        got = buf.count("\nB64 ") * 57
                        on_progress(min(99, int(100 * got / int(m.group(2)))))

            out, rc, reason = session.run(command, timeout, [], cfg.get("sudo_password"), stop, watch=watch)
            if reason == "stopped":
                raise BoardError("Stopped")
            if reason == "timeout":
                last_error = f"Timed out after {timeout}s"
                continue
            try:
                data = parse_zip_output(out, name)
            except BoardError as exc:
                last_error = str(exc)
                if "get_logs.sh FAIL @@" in out:
                    raise                     # the board refused (no logs, bad argument): retrying won't help
                continue
            if on_progress:
                on_progress(100)
            return name, data
        raise BoardError(f"Log transfer failed after {attempts} attempts: {last_error}")
    finally:
        session.log = quiet_log


def save_zip(folder, name, data):
    """Save to folder/name (never overwrites: adds _2, _3 ... if the name exists). Returns the path."""
    os.makedirs(folder, exist_ok=True)
    base, ext = os.path.splitext(name)
    path, n = os.path.join(folder, name), 1
    while os.path.exists(path):
        n += 1
        path = os.path.join(folder, f"{base}_{n}{ext}")
    tmp = path + ".part"
    with open(tmp, "wb") as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
    return path


def failed_names(cfg, results):
    """Short names of failed rows, in row order."""
    return [t.get("short", t["name"]) for t in cfg["tests"] if results.get(t["id"]) not in ("PASS", NOT_TESTED)]


# ----------------------------------------------------------------------------
# One zip per run: the Kion logs go into a folder inside the Keddy zip
# ----------------------------------------------------------------------------
def _safe_member(name):
    parts = name.replace("\\", "/").split("/")
    return bool(name) and not name.startswith(("/", "\\")) and ".." not in parts and ":" not in parts[0]


def merge_kion_zip(keddy_bytes, kion_bytes, folder):
    """Return the Keddy zip with every file of the Kion zip added under `folder/`."""
    out = io.BytesIO()
    with zipfile.ZipFile(io.BytesIO(keddy_bytes)) as zk, zipfile.ZipFile(io.BytesIO(kion_bytes)) as zn, \
            zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as zo:
        existing = set()
        for info in zk.infolist():
            zo.writestr(info, zk.read(info))
            existing.add(info.filename)
        if any(n.startswith(folder + "/") for n in existing):
            raise BoardError(f"The zip already contains a '{folder}' folder")
        for info in zn.infolist():
            if info.is_dir() or not _safe_member(info.filename):
                continue
            zo.writestr(f"{folder}/{info.filename.replace(chr(92), '/')}", zn.read(info))
    data = out.getvalue()
    with zipfile.ZipFile(io.BytesIO(data)) as z:
        if z.testzip() is not None:
            raise BoardError("Merged zip failed its integrity check")
    return data


def append_kion_to_zip(path, kion_bytes, folder):
    """Add the Kion folder to a Keddy zip that is already saved on disk (atomic replace)."""
    with open(path, "rb") as f:
        merged = merge_kion_zip(f.read(), kion_bytes, folder)
    tmp = path + ".part"
    with open(tmp, "wb") as f:
        f.write(merged)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


def collect_logs(session, cfg, serials, time_str, save_dir, kion=None, kion_tag="", stop=None,
                 on_progress=None, keddy_path=None):
    """Fetch the Keddy logs (unless keddy_path says they are already saved) and, if `kion` is given,
    the Kion logs, and store them as ONE zip: the Kion logs live in a KION_... folder inside it.

    Returns (keddy_zip_path_or_None, kion_added, messages, ok). A Kion failure never loses the Keddy zip.
    """
    stop = stop or threading.Event()
    messages, ok, name, keddy_bytes = [], True, None, None
    if keddy_path is None:
        try:
            name, keddy_bytes = fetch_logs(session, cfg, *serials, time_str, stop, on_progress=on_progress)
        except Exception as exc:
            return None, False, [f"Keddy logs FAILED: {exc}"], False
    kion_bytes = None
    if kion is not None:
        try:
            _, kion_bytes = fetch_logs(kion, board_cfg(cfg, "kion"), "KION", "", "", time_str, stop, on_progress=on_progress)
        except Exception as exc:
            ok = False
            messages.append(f"Kion logs FAILED: {exc}")
    folder = kion_folder_name(time_str, kion_tag)
    try:
        if keddy_path is None:
            data = merge_kion_zip(keddy_bytes, kion_bytes, folder) if kion_bytes else keddy_bytes
            keddy_path = save_zip(save_dir, name, data)
            messages.insert(0, f"Saved: {keddy_path}  ({len(data) // 1024 + 1} KB, checksum OK)"
                            + (f"  incl. folder {folder}/" if kion_bytes else ""))
        elif kion_bytes:
            append_kion_to_zip(keddy_path, kion_bytes, folder)
            messages.insert(0, f"Added folder {folder}/ to {keddy_path}")
    except (OSError, BoardError, zipfile.BadZipFile) as exc:
        if keddy_path is None and keddy_bytes is not None:       # merge failed: still keep the Keddy zip
            keddy_path = save_zip(save_dir, name, keddy_bytes)
            messages.insert(0, f"Saved (without Kion folder): {keddy_path}")
        messages.append(f"Kion folder could not be added: {exc}")
        return keddy_path, False, messages, False
    return keddy_path, kion_bytes is not None, messages, ok


# ----------------------------------------------------------------------------
# SMCU board: its own debug UART with an NvShell console (no Linux, no login)
# ----------------------------------------------------------------------------
SMCU_TESTS = (("safe_io", "Safe input / output"), ("estop", "ESTOP"), ("shutdown", "Safe shutdown"))
SMCU_PINS = ("1", "2", "3", "4", "5")


def smcu_listen(session, timeout, stop, done=None, on_text=None):
    """Read the SMCU console until done(text) is true, `timeout` seconds pass or stop is set."""
    buf, end = "", time.time() + timeout
    while time.time() < end and not stop.is_set():
        chunk = session.read()
        if chunk:
            buf += chunk
            session.log(chunk)
            if on_text:
                on_text(buf)
        if done and done(buf):
            break
    return buf


def smcu_command(session, scfg, command, pattern, stop):
    """Type a command and wait for an edge on all 5 inputs. Returns (output, set of pins that reported)."""
    session.log(smcu_listen(session, 0.3, stop))           # older messages must not count
    session.write(command + scfg.get("line_ending", "\r"))
    regex = re.compile(pattern)
    out = smcu_listen(session, scfg.get("edge_timeout", 5), stop,
                      done=lambda text: set(regex.findall(text)) >= set(SMCU_PINS))
    return out, set(regex.findall(out))


def smcu_safe_io(session, scfg, stop):
    """high -> all 5 inputs LOW->HIGH, then low -> all 5 inputs HIGH->LOW. Returns (state, detail)."""
    high, low = scfg.get("high_command", "high"), scfg.get("low_command", "low")
    out, rose = smcu_command(session, scfg, high, scfg["rise_pattern"], stop)
    if not out.strip() and not stop.is_set():
        return "FAIL", "No response from the SMCU (check port and cable)"
    if not rose and not stop.is_set():        # outputs may have been left HIGH: reset once and try again
        smcu_command(session, scfg, low, scfg["fall_pattern"], stop)
        out, rose = smcu_command(session, scfg, high, scfg["rise_pattern"], stop)
    _, fell = smcu_command(session, scfg, low, scfg["fall_pattern"], stop)   # also restores the default (LOW)
    if stop.is_set():
        return "FAIL", "Stopped by user"
    problems = []
    for seen, edge in ((rose, "LOW -> HIGH"), (fell, "HIGH -> LOW")):
        missing = [f"DIN{p}" for p in SMCU_PINS if p not in seen]
        if missing:
            problems.append(f"{', '.join(missing)}: no {edge}")
    return ("FAIL", "; ".join(problems)) if problems else ("PASS", "Test passed")


def smcu_estop(session, scfg, stop, show_popup, close_popup, on_status):
    """Pop-up 'connect pin to ground'; PASS as soon as ESTOP_IN1 and IN2 have both gone LOW -> HIGH."""
    regex = re.compile(scfg["estop_pattern"])
    timeout = scfg.get("estop_timeout", 60)
    session.log(smcu_listen(session, 0.3, stop))
    shown = []

    def progress(text):
        waiting = [f"ESTOP_IN{p}" for p in ("1", "2") if p not in regex.findall(text)]
        if waiting and waiting != shown:
            shown[:] = waiting
            on_status("estop", "RUNNING", "Waiting for " + ", ".join(waiting))

    progress("")
    show_popup(scfg.get("popup", "Connect pin to ground"))
    try:
        out = smcu_listen(session, timeout, stop, done=lambda t: set(regex.findall(t)) >= {"1", "2"},
                          on_text=progress)
    finally:
        close_popup()
    if stop.is_set():
        return "FAIL", "Stopped by user"
    missing = [f"ESTOP_IN{p}" for p in ("1", "2") if p not in regex.findall(out)]
    if missing:
        return "FAIL", f"{', '.join(missing)} not detected in {timeout}s"
    return "PASS", "Test passed"


def smcu_shutdown(session, scfg, stop, notify, confirm, save_logs, on_status):
    """Logs are saved FIRST, then the operator grounds the pin and answers Yes / No."""
    on_status("shutdown", "RUNNING", "Saving logs before shutdown...")
    try:
        save_logs()
    except Exception as exc:
        return "FAIL", f"Logs could not be saved, shutdown not started: {exc}"
    on_status("shutdown", "RUNNING", "Waiting for operator")
    if not notify(scfg.get("popup", "Connect pin to ground")):
        return "FAIL", "Stopped by user"
    yes = confirm(scfg.get("shutdown_question", "Did the board shut down?"))
    session.log(smcu_listen(session, 0.5, stop))
    if stop.is_set():
        return "FAIL", "Stopped by user"
    return ("PASS", "Test passed") if yes else ("FAIL", "Operator: board did not shut down")


def run_smcu_suite(session, cfg, selected, on_status, stop, show_popup, close_popup, notify, confirm, save_logs):
    """Run the ticked SMCU tests (shutdown always last). save_logs(results) writes the SMCU logs.

    Returns dict test_id -> (state, detail).
    """
    scfg = cfg["smcu"]
    results = {}

    def report(test_id, state, detail):
        if state != "RUNNING":
            results[test_id] = (state, detail)
        on_status(test_id, state, detail)

    for test_id, _ in SMCU_TESTS:
        if test_id not in selected:
            report(test_id, NOT_TESTED, "Not tested")
    for test_id, name in SMCU_TESTS:
        if test_id not in selected:
            continue
        if stop.is_set():
            report(test_id, "FAIL", "Stopped by user")
            continue
        report(test_id, "RUNNING", "")
        session.log(f"\n===== SMCU {name} =====\n")
        try:
            if test_id == "safe_io":
                outcome = smcu_safe_io(session, scfg, stop)
            elif test_id == "estop":
                outcome = smcu_estop(session, scfg, stop, show_popup, close_popup, on_status)
            else:
                outcome = smcu_shutdown(session, scfg, stop, notify, confirm,
                                        lambda: save_logs(dict(results)), on_status)
        except BoardError as exc:
            outcome = "FAIL", str(exc)
        report(test_id, *outcome)
        session.log(f"\n[{name}: {outcome[0]} - {outcome[1]}]\n")
    return results


def save_smcu_logs(save_dir, keddy_zip, own_zip, folder, serial, console, results, time_str):
    """Write folder/ (console, results, info) into the Keddy zip, or into a zip of its own.

    keddy_zip: saved Keddy zip, or '' if there is none. own_zip: the SMCU-only zip written earlier for
    this board, or ''. Re-saving replaces the folder. Returns the path of the zip written.
    """
    if not valid_serial(serial):
        raise BoardError(f"Invalid SMCU serial number '{serial}'")
    names = dict(SMCU_TESTS)
    files = {
        "smcu_console.txt": console,
        "results.txt": "".join(f"{names[i]}: {results[i][0]} - {results[i][1]}\n" for i in names if i in results),
        "info.txt": f"SMCU_SN={serial or 'none'}\nTIME={time_str}\n",
    }
    target = keddy_zip if keddy_zip and os.path.exists(keddy_zip) else own_zip
    out = io.BytesIO()
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as zo:
        if target and os.path.exists(target):
            with zipfile.ZipFile(target) as zi:
                for info in zi.infolist():
                    if not info.filename.startswith(folder + "/"):
                        zo.writestr(info, zi.read(info))
        for name, text in files.items():
            zo.writestr(f"{folder}/{name}", text)
    if not (target and os.path.exists(target)):
        name = f"SMCU_{serial}_{time_str}_LOGS.zip" if serial else f"SMCU_{time_str}_LOGS.zip"
        return save_zip(save_dir, name, out.getvalue())
    tmp = target + ".part"
    with open(tmp, "wb") as f:
        f.write(out.getvalue())
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, target)
    return target
