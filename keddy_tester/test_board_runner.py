"""Tests board_runner.py against a simulated board (no hardware, no pyserial needed).
Run:  python3 test_board_runner.py
"""
import json
import os
import shutil
import subprocess
import tempfile
import queue
import re
import threading
import time
import zipfile

import board_runner as br


class FakeBoard:
    """Pretends to be the board's serial console: echo, login, prompts, scripts."""

    def __init__(self, scenarios, login=False):
        self.out = queue.Queue()
        self.line = b""
        self.scenarios = scenarios      # test flag (e.g. '--usb') -> list of steps
        self.answers = queue.Queue()
        self.cancel = threading.Event()
        self.busy = False
        self.state = "login_user" if login else "shell"
        self.cwd_ok = True
        self.out.put(b"nvidia login: " if login else b"nvidia@keddy:~$ ")

    def emit(self, s):
        self.out.put(s.replace("\n", "\r\n").encode())

    # pyserial-like API
    def read(self, n):
        try:
            return self.out.get(timeout=0.05)
        except queue.Empty:
            return b""

    def close(self):
        pass

    def write(self, data):
        for b in data:
            if b == 3:
                self.cancel.set()
                self.emit("^C\n")
                if not self.busy:
                    self.emit("nvidia@keddy:~$ ")
            elif b in (10, 13):
                line, self.line = self.line.decode(), b""
                self.emit("\n")
                self.on_line(line)
            else:
                self.line += bytes([b])
                if self.state != "password":
                    self.out.put(bytes([b]))  # tty echo

    def on_line(self, line):
        if self.state == "login_user":
            if not line.strip():
                self.emit("nvidia login: "); return
            self.state = "password"; self.emit("Password: "); return
        if self.state == "password":
            self.state = "shell"; self.emit("nvidia@keddy:~$ "); return
        if self.busy:
            self.answers.put(line); return
        if not line.strip():
            self.emit("nvidia@keddy:~$ "); return
        threading.Thread(target=self.run_cmd, args=(line,), daemon=True).start()

    def run_cmd(self, line):
        self.busy = True
        self.cancel.clear()
        cmd = line.split(";")[0].strip()
        rc = 0
        if cmd.startswith("cd "):
            rc = 0 if "KEDDY" in cmd else 1
        else:
            flag = cmd.split()[-1]
            for step in self.scenarios.get(flag, []):
                if self.cancel.is_set():
                    rc = 130; break
                kind = step[0]
                if kind == "out":
                    self.emit(step[1])
                elif kind == "prompt":
                    self.emit(step[1])
                    try:
                        ans = self.answers.get(timeout=3)
                    except queue.Empty:
                        self.emit("\nERROR: no answer\n"); rc = 1; break
                    if ans != step[2]:
                        self.emit(f"ERROR: Invalid selection '{ans}'\nperipheral_test.sh FAIL @@\n"); rc = 1; break
                elif kind == "sleep":
                    t_end = time.time() + step[1]
                    while time.time() < t_end and not self.cancel.is_set():
                        time.sleep(0.02)
                elif kind == "rc":
                    rc = step[1]
        self.emit(f"__KEDDY_RC_{rc}__\n")
        self.emit("nvidia@keddy:~$ ")
        self.busy = False


B = ("prompt", "Select Board [1-2]: ", "1")
LIDAR_PROMPT = [("out", "==========\n Test 1 PASS. Now CONNECT port enP2s1 (CN2)\n and port enP2s3 (CN29)\n==========\n"),
                ("prompt", "Press Enter once the cable is connected... ", "")]
KB = ("prompt", "Select Board [1-2]: ", "2")      # the Kion answers 2 (Perception)
TEN_G = [("prompt", "Enter choice [1/2]: ", "1"), ("sleep", 1.0), ("out", "Waiting for Client... (1/30)\n"), ("sleep", 1.5)]


def kion_client(ok, speed="9.80"):
    return [KB, ("prompt", "Enter choice [1/2]: ", "2"), ("out", f"Measured Throughput: {speed} Gbps\nMinimum Required   : 9.0 Gbps\n"),
            ("out", "ok\n" if ok else "FAIL @@ Throughput is below 9 Gbps\n"),
            ("out", f"peripheral_test.sh {'SUCCESS' if ok else 'FAIL'} @@\n"), ("rc", 0 if ok else 1)]


KSCEN = {
    "./agx-performance-tuning.sh": [("out", "tuning...\nPerformance tuning complete.\n"), ("rc", 0)],
    "./demo": [("out", "demo running\n"), ("sleep", 30)],
    "--10g": kion_client(True),
}


def seq(ok, extra=()):
    return [B, *extra, ("out", f"peripheral_test.sh {'SUCCESS' if ok else 'FAIL'} @@\n"), ("rc", 0 if ok else 1)]


ALL_OK = dict(lidar=True, usb=True, gpio=True, ethercat=True, ssd=True, ufs=True, **{"10g": True})
SCEN = {
    "--usb": seq(True),
    "--ssd": seq(False, [("out", "disk error\n")]),
    "--ufs": seq(True),
    "--gpio": seq(True),
    "--lidar": seq(True, [*LIDAR_PROMPT, ("out", "\x1b[32mlidar ok\x1b[0m\n")]),
    "--10g": seq(True, TEN_G),
    "--ethercat": seq(True),
    "--boost": seq(True),
    "--lidar-fail": seq(False, [("out", "ERROR: No port detected. A is not connected\nFAILED PORT(S): enP2s3 (CN29)\n")]),
    "--hdmi": seq(True),
    "--hdmi-off": seq(True),
    "--hang": [("out", "working...\n"), ("sleep", 30)],
}


def run(cfg, board, label, selected=None, boost_keddy=False, boost_kion=False, confirm=None, notes=None,
        notify=None, kion="default", splits=None):
    """kion: 'default' = a healthy simulated Kion, None = Kion not connected, or a FakeBoard."""
    cfg = dict(cfg)
    events = []
    sess = br.BoardSession(board)
    if kion == "default":
        kion = FakeBoard(KSCEN)
    ksess = br.BoardSession(kion) if kion is not None else None
    run.kion_board = kion
    res = br.run_suite(sess, cfg, lambda i, s, d: events.append((i, s, d)), threading.Event(), selected=selected,
                       boost_keddy=boost_keddy, boost_kion=boost_kion, confirm=confirm,
                       on_note=(notes.append if notes is not None else None), notify=notify, kion=ksess,
                       on_split=(splits.append if splits is not None else None))
    print(f"[{label}] {res}")
    return res, events


# ---------------------------------------------------------------------------
# Log retrieval, tested against the REAL get_logs.sh running on this machine
# ---------------------------------------------------------------------------
REAL_SCRIPTS = next((d for d in ("/home/rvn01/agility_work/KEDDY_Peripherals_Test_Script/KEDDY_Peripherals_Test_Scripts",
                                 "/home/lxm02/agility/KEDDY_UI/KEDDY_Peripherals_Test_Scripts") if os.path.isdir(d)),
                   "/nonexistent")


class RealLogsBoard(FakeBoard):
    """FakeBoard whose get_logs.sh command runs the real script (root check disabled for the test)."""

    def __init__(self, root, corrupt_first=0):
        super().__init__(SCEN)
        self.root = root
        self.corrupt = corrupt_first
        self.calls = 0

    def run_cmd(self, line):
        cmd = line.split(";")[0].strip()
        if "get_logs.sh" not in cmd:
            return super().run_cmd(line)
        self.busy = True
        self.calls += 1
        args = cmd.split()[3:]            # drop: sudo -E ./get_logs.sh
        res = subprocess.run(["bash", "get_logs.sh", *args], cwd=os.path.join(self.root, "SCRIPTS"),
                             capture_output=True, text=True)
        text = res.stdout
        if self.calls <= self.corrupt:    # simulate a kernel message / noise breaking one data line
            lines = text.split("\n")
            k = [i for i, l in enumerate(lines) if l.startswith("B64 ")][3]
            lines[k] = lines[k][:10] + "!!KERNEL: usb 1-1 disconnect!!" + lines[k][10:]
            text = "\n".join(lines)
        self.emit(text)
        self.emit(f"__KEDDY_RC_{res.returncode}__\n")
        self.emit("nvidia@keddy:~$ ")
        self.busy = False


def make_board_root(with_logs=True):
    root = tempfile.mkdtemp(prefix="keddy_gl_")
    os.makedirs(os.path.join(root, "SCRIPTS"))
    shutil.copy(os.path.join(REAL_SCRIPTS, "HEADER"), os.path.join(root, "SCRIPTS", "HEADER"))
    src = open(os.path.join(REAL_SCRIPTS, "get_logs.sh")).read()
    src = src.replace('if [ "$(id -u)" -ne 0 ]; then', "if false; then")
    open(os.path.join(root, "SCRIPTS", "get_logs.sh"), "w").write(src)
    cur = os.path.join(root, "LOGS", "CURRENT_LOGS")
    os.makedirs(cur)
    if with_logs:
        for n in ("usb_All.sh.log", "ssds.sh.log", "ufs.sh.log"):
            open(os.path.join(cur, n), "w").write(("line of log %d\n" % 1) * 3000)
        open(os.path.join(cur, "random.log"), "wb").write(os.urandom(40000))
    return root


def test_logs(cfg):
    import zipfile
    if not os.path.isdir(REAL_SCRIPTS):
        print("[logs] skipped (real scripts folder not found)"); return
    cfg = dict(cfg, script_dir=os.path.join("/", "x", "KEDDY", "SCRIPTS"))
    stop = threading.Event()

    def fetch(board, **kw):
        sess = br.BoardSession(board)
        # the fake 'cd' accepts paths that contain KEDDY
        return br.fetch_logs(sess, cfg, kw.get("keddy", ""), kw.get("deser", ""), kw.get("smcu", ""),
                             "24_11_2026_16_45", stop, on_progress=kw.get("progress"))

    # 1. normal transfer with all serials
    root = make_board_root(); prog = []
    name, data = fetch(RealLogsBoard(root), keddy="392721", deser="D77", smcu="S9", progress=prog.append)
    assert name == "392721_24_11_2026_16_45_LOGS.zip", name
    out = tempfile.mkdtemp()
    path = br.save_zip(out, name, data)
    z = zipfile.ZipFile(path); assert z.testzip() is None
    assert "usb_All.sh.log" in z.namelist() and "random.log" in z.namelist()
    info = z.read("info.txt").decode()
    assert "KEDDY_SN=392721" in info and "DESER_SN=D77" in info and "SMCU_SN=S9" in info, info
    assert not os.listdir(os.path.join(root, "LOGS", "CURRENT_LOGS")), "CURRENT_LOGS must be emptied"
    assert os.path.exists(os.path.join(root, "LOGS", name)), "zip must stay on the board"
    assert prog and prog[-1] == 100 and max(prog[:-1]) > 0, prog[:5]
    print("[logs] normal transfer OK:", path, f"({len(data)} bytes)")

    # 2. no serial -> timestamp-only name; second save never overwrites
    root = make_board_root()
    name, data = fetch(RealLogsBoard(root))
    assert name == "24_11_2026_16_45_LOGS.zip", name
    p1 = br.save_zip(out, name, data); p2 = br.save_zip(out, name, data)
    assert p1 != p2 and os.path.exists(p1) and os.path.exists(p2)
    print("[logs] no-serial name OK, no overwrite:", os.path.basename(p2))

    # 3. corrupted line on 2 attempts -> retried (script re-sends existing zip) -> succeeds
    root = make_board_root(); board = RealLogsBoard(root, corrupt_first=2)
    name, data = fetch(board, keddy="55")
    assert board.calls == 3 and zipfile.ZipFile(br.save_zip(out, name, data)).testzip() is None
    print("[logs] corruption retried OK (attempts: %d)" % board.calls)

    # 4. corrupted every time -> clear failure, board still has the zip
    root = make_board_root(); board = RealLogsBoard(root, corrupt_first=99)
    try:
        fetch(board, keddy="56"); raise SystemExit("should have failed")
    except br.BoardError as e:
        assert "3 attempts" in str(e), e
    assert os.path.exists(os.path.join(root, "LOGS", "56_24_11_2026_16_45_LOGS.zip"))
    print("[logs] persistent corruption -> clean failure, zip kept on board")

    # 5. nothing to fetch -> board refusal is reported, not retried
    root = make_board_root(with_logs=False); board = RealLogsBoard(root)
    try:
        fetch(board, keddy="57"); raise SystemExit("should have failed")
    except br.BoardError as e:
        assert "No logs" in str(e) and board.calls == 1, (e, board.calls)
        msg = str(e)[:60]
    print("[logs] no logs -> refused once:", msg, "...")

    # 6. serial validation in the app and the board script
    assert br.valid_serial("") and br.valid_serial("AB-12_x") and not br.valid_serial("a b") and not br.valid_serial("a;b")
    assert not br.valid_serial("x" * 33)
    try:
        br.get_logs_command("c", "a;rm", "", "", "t"); raise SystemExit("should fail")
    except br.BoardError:
        pass
    assert br.failed_names(cfg, {"usb": "PASS", "ssd": "FAIL", "ufs": "FAIL", "gpio": "PASS", "lidar": "PASS", "hdmi": "PASS",
                                 "ethercat": "NOT TESTED", "10g": "NOT TESTED"}) == ["SSD", "UFS"]
    print("[logs] validation + failed-names OK")

    # 7. Get Logs with a Kion: ONE zip, Kion logs inside a KION_... folder
    root_k, root_n = make_board_root(), make_board_root()
    for n in os.listdir(os.path.join(root_n, "LOGS", "CURRENT_LOGS")):
        os.remove(os.path.join(root_n, "LOGS", "CURRENT_LOGS", n))
    open(os.path.join(root_n, "LOGS", "CURRENT_LOGS", "test_10g.sh.log"), "w").write("Measured Throughput: 9.80 Gbps\n" * 50)
    out = tempfile.mkdtemp()
    kcfg = dict(cfg, kion=dict(cfg["kion"], script_dir=os.path.join("/", "x", "KEDDY", "SCRIPTS")))
    path, kion_added, msgs, ok = br.collect_logs(br.BoardSession(RealLogsBoard(root_k)), kcfg, ("SN9", "", ""),
                                                 "24_11_2026_16_45", out, kion=br.BoardSession(RealLogsBoard(root_n)),
                                                 kion_tag="10G", stop=stop)
    names = zipfile.ZipFile(path).namelist()
    assert ok and kion_added and os.path.basename(path) == "SN9_24_11_2026_16_45_LOGS.zip", (path, msgs)
    assert "KION_24_11_2026_16_45_10G/test_10g.sh.log" in names and "KION_24_11_2026_16_45_10G/info.txt" in names, names
    assert "usb_All.sh.log" in names and len(os.listdir(out)) == 1, os.listdir(out)
    # Kion fails (no logs) -> the Keddy zip is still saved, then a retry adds the folder to it
    root_k2, root_n2 = make_board_root(), make_board_root(with_logs=False)
    out2 = tempfile.mkdtemp()
    path2, kion_added, msgs, ok = br.collect_logs(br.BoardSession(RealLogsBoard(root_k2)), kcfg, ("SN8", "", ""),
                                                  "24_11_2026_16_46", out2, kion=br.BoardSession(RealLogsBoard(root_n2)),
                                                  kion_tag="10G", stop=stop)
    assert path2 and not kion_added and not ok and any("Kion logs FAILED" in m for m in msgs), msgs
    assert not any(n.startswith("KION_") for n in zipfile.ZipFile(path2).namelist())
    open(os.path.join(root_n2, "LOGS", "CURRENT_LOGS", "x.sh.log"), "w").write("late\n")
    p3, kion_added, msgs, ok = br.collect_logs(br.BoardSession(RealLogsBoard(root_k2)), kcfg, ("SN8", "", ""),
                                               "24_11_2026_16_47", out2, kion=br.BoardSession(RealLogsBoard(root_n2)),
                                               kion_tag="10G", stop=stop, keddy_path=path2)
    assert ok and kion_added and p3 == path2 and any(n.startswith("KION_24_11_2026_16_47_10G/") for n in zipfile.ZipFile(path2).namelist())
    print("[logs] one zip with KION folder OK; Kion failure keeps the Keddy zip; retry appends the folder")


class FakeSmcu:
    """NvShell on the SMCU UART. broken: pins whose loopback is open. high: outputs already HIGH."""

    def __init__(self, broken=(), high=False, dead=False):
        self.broken, self.high, self.dead = set(broken), high, dead
        self.out, self.sent = b"", []

    def write(self, data):
        cmd = data.decode().strip()
        self.sent.append(cmd)
        if self.dead or cmd not in ("high", "low"):
            return
        want = cmd == "high"
        text = f"NvShell>{cmd}\r\n[nfo: Executing cmd: {cmd}\r\nSMCU_SAFE_IO] All 5 SMCU_SAFE_DOx set\r\nCommand Executed\r\nNvShell>"
        if want != self.high:
            edge = "LOW -> HIGH" if want else "HIGH -> LOW"
            text += "".join(f"[SMCU_SAFE_IO] SMCU_SAFE_DIN{n}: edge detected, {edge}\r\n"
                            for n in range(1, 6) if n not in self.broken)
        self.high = want
        self.out += text.encode()

    def feed(self, text):
        self.out += text.encode()

    def read(self, n):
        chunk, self.out = self.out[:37], self.out[37:]     # arrives in small pieces
        if not chunk:
            time.sleep(0.01)
        return chunk

    def close(self):
        pass


def test_smcu(cfg):
    cfg = dict(cfg, smcu=dict(cfg["smcu"], edge_timeout=0.4, estop_timeout=1.0))

    def go(board, selected, ground=(), yes=True, save=None):
        events = []

        def popup(message):
            events.append(("popup", message))
            for pin in ground:
                board.feed(f"NvShell>[SMCU_SAFE_IO] CARR_SMCU_ESTOP_IN{pin}: edge detected, LOW -> HIGH\r\n"
                           f"[SMCU_SAFE_IO] CARR_SMCU_ESTOP_IN{pin}: edge detected, HIGH -> LOW\r\n")

        results = br.run_smcu_suite(
            br.BoardSession(board), cfg, selected, lambda *a: None, threading.Event(), show_popup=popup,
            close_popup=lambda: events.append(("close",)), notify=lambda m: events.append(("notify", m)) or True,
            confirm=lambda q: events.append(("ask", q)) or yes,
            save_logs=save or (lambda r: events.append(("save", r))))
        return results, events

    board = FakeSmcu()
    res, _ = go(board, {"safe_io"})
    assert res["safe_io"] == ("PASS", "Test passed") and board.sent == ["high", "low"], (res, board.sent)
    assert res["estop"][0] == br.NOT_TESTED
    board = FakeSmcu(high=True)                       # left HIGH by an earlier run
    res, _ = go(board, {"safe_io"})
    assert res["safe_io"][0] == "PASS" and board.sent == ["high", "low", "high", "low"], (res, board.sent)
    res, _ = go(FakeSmcu(broken={3}), {"safe_io"})
    assert res["safe_io"] == ("FAIL", "DIN3: no LOW -> HIGH; DIN3: no HIGH -> LOW"), res
    res, _ = go(FakeSmcu(broken={1, 2, 3, 4, 5}), {"safe_io"})
    assert res["safe_io"][0] == "FAIL" and "DIN5" in res["safe_io"][1], res
    res, _ = go(FakeSmcu(dead=True), {"safe_io"})
    assert "No response" in res["safe_io"][1], res

    started = time.time()
    res, events = go(FakeSmcu(), {"estop"}, ground=("1", "2"))
    assert res["estop"] == ("PASS", "Test passed") and time.time() - started < 1.0, res
    assert events == [("popup", "Connect pin to ground"), ("close",)], events
    res, _ = go(FakeSmcu(), {"estop"}, ground=("1",))
    assert res["estop"] == ("FAIL", "ESTOP_IN2 not detected in 1.0s"), res

    res, events = go(FakeSmcu(), {"safe_io", "estop", "shutdown"}, ground=("1", "2"))
    assert [e[0] for e in events] == ["popup", "close", "save", "notify", "ask"], events
    assert set(events[2][1]) == {"safe_io", "estop"} and res["shutdown"][0] == "PASS"
    res, _ = go(FakeSmcu(), {"shutdown"}, yes=False)
    assert res["shutdown"][0] == "FAIL", res

    def broken_save(r):
        raise OSError("disk full")
    res, events = go(FakeSmcu(), {"shutdown"}, save=broken_save)
    assert res["shutdown"][0] == "FAIL" and not events, (res, events)

    with tempfile.TemporaryDirectory() as d:
        keddy = br.save_zip(d, "K1_LOGS.zip", make_zip({"usb.log": "ok"}))
        args = ("SMCU_01_12_2026_10_00_LOGS", "S9")
        done = {"safe_io": ("PASS", "Test passed")}
        assert br.save_smcu_logs(d, keddy, "", *args, "first", done, "01_12_2026_10_00") == keddy
        br.save_smcu_logs(d, keddy, "", *args, "second", done, "01_12_2026_10_00")
        with zipfile.ZipFile(keddy) as z:
            assert sorted(z.namelist()) == sorted(["usb.log"] + [f"{args[0]}/{n}" for n in
                                                  ("smcu_console.txt", "results.txt", "info.txt")]), z.namelist()
            assert z.read(f"{args[0]}/smcu_console.txt") == b"second"
        own = br.save_smcu_logs(d, "", "", *args, "x", done, "01_12_2026_10_00")
        assert own.endswith("SMCU_S9_01_12_2026_10_00_LOGS.zip")
        assert br.save_smcu_logs(d, "", own, *args, "y", done, "01_12_2026_10_00") == own
    print("SMCU tests OK")


def main():
    cfg = json.load(open("config.json"))
    cfg["login_user"], cfg["login_password"] = "nvidia", "pw"
    cfg["kion"]["demo_wait"] = 0.5      # the real 5 s would make this suite very slow
    cfg["boost_timeout"] = 2            # the real 40 s likewise
    yes = lambda q: True
    shown = []
    ok_box = lambda m: shown.append(m) or True
    ALL = None
    NT = "NOT TESTED"
    detail = lambda ev, tid: [e for e in ev if e[0] == tid][-1][2]

    # --- everything ticked (All) ----------------------------------------------
    notes = []
    res, ev = run(cfg, FakeBoard(SCEN, login=True), "ALL (both boosts + all tests)", boost_keddy=True, boost_kion=True,
                  confirm=yes, notify=ok_box, notes=notes)
    assert res == {t["id"]: "PASS" for t in cfg["tests"]} | {"ssd": "FAIL"}, res
    assert not notes, notes
    assert len(shown) == 1 and "CONNECT port enP2s1" in shown[0] and "====" not in shown[0], shown
    assert not run.kion_board.busy, "Kion demo must be stopped with Ctrl+C"
    ten = [e for e in ev if e[0] == "10g" and e[1] == "PASS"][-1]
    assert ten[2].startswith("9.80 Gbps (min 9.0)"), ten
    assert br.failed_names(cfg, res) == ["SSD"]

    # --- 10G order: the Keddy becomes the server first, the Kion client is only started after that ---------
    stamps = {}

    class StampKion(FakeBoard):
        def run_cmd(self, line):
            if "--10g" in line:
                stamps["kion_cmd"] = time.time()
            super().run_cmd(line)

    class StampKeddy(FakeBoard):
        def run_cmd(self, line):
            if "--10g" in line:
                stamps["keddy_cmd"] = time.time()
            super().run_cmd(line)

        def emit(self, s):
            if "Waiting for Client" in s:
                stamps.setdefault("waiting", time.time())
            super().emit(s)

    res, _ = run(cfg, StampKeddy(SCEN), "10G order", selected={"10g"}, kion=StampKion(KSCEN))
    assert res["10g"] == "PASS" and stamps["keddy_cmd"] < stamps["waiting"] <= stamps["kion_cmd"], stamps
    assert stamps["kion_cmd"] - stamps["keddy_cmd"] >= 1.0, stamps

    # --- only some ticked: the rest is NOT TESTED, nothing else runs -----------------
    res, ev = run(cfg, FakeBoard(SCEN), "HDMI only", selected={"hdmi"}, confirm=yes, notify=ok_box)
    assert res["hdmi"] == "PASS" and all(v == NT for k, v in res.items() if k != "hdmi"), res
    assert detail(ev, "usb") == "Not tested" and ("usb", "RUNNING", "") not in ev
    assert br.failed_names(cfg, res) == []
    res, _ = run(cfg, FakeBoard(SCEN), "HDMI, operator says NO", selected={"hdmi"}, confirm=lambda q: False)
    assert res["hdmi"] == "FAIL" and br.failed_names(cfg, res) == ["HDMI"]

    kb = FakeBoard(KSCEN)
    res, ev = run(cfg, FakeBoard(SCEN), "EtherCAT only", selected={"ethercat"}, kion=kb)
    assert res["ethercat"] == "PASS" and res["10g"] == NT and not kb.busy
    res, ev = run(cfg, FakeBoard(SCEN), "10G only", selected={"10g"})
    assert res["10g"] == "PASS" and res["ethercat"] == NT and detail(ev, "10g").startswith("9.80 Gbps")
    res, _ = run(cfg, FakeBoard(SCEN), "three tests", selected={"usb", "gpio", "ufs"})
    assert [k for k, v in res.items() if v != NT] == ["usb", "ufs", "gpio"] and set(res.values()) == {"PASS", NT}, res
    res, _ = run(cfg, FakeBoard(SCEN), "nothing ticked but a boost", selected=set(), boost_keddy=True)
    assert set(res.values()) == {NT}

    # --- Kion not connected --------------------------------------------------------------
    notes = []
    res, ev = run(cfg, FakeBoard(SCEN), "no Kion: EtherCAT+10G+USB", selected={"ethercat", "10g", "usb"}, kion=None,
                  boost_kion=True, notes=notes)
    assert res["ethercat"] == res["10g"] == "FAIL" and res["usb"] == "PASS", res
    assert detail(ev, "10g") == "Kion board not connected" and any("Kion boost skipped" in n for n in notes), notes

    # --- boosts ---------------------------------------------------------------------------------
    notes = []
    res, _ = run(cfg, FakeBoard(SCEN), "both boosts ok", selected={"usb"}, boost_keddy=True, boost_kion=True, notes=notes)
    assert res["usb"] == "PASS" and not notes, notes
    stuck = dict(KSCEN, **{"./agx-performance-tuning.sh": [("out", "tuning...\n"), ("sleep", 30)]})
    notes = []
    t0 = time.time()
    res, _ = run(cfg, FakeBoard(SCEN), "Kion boost stuck", selected={"usb"}, boost_kion=True, kion=FakeBoard(stuck), notes=notes)
    assert res["usb"] == "PASS" and any("Failed to boost the board (Kion)" in n for n in notes), notes
    assert time.time() - t0 < 25
    bad = dict(KSCEN, **{"./agx-performance-tuning.sh": [("out", "bash: ./agx: command not found\n"), ("rc", 127)]})
    notes = []
    run(cfg, FakeBoard(SCEN), "Kion boost errors quickly", selected={"usb"}, boost_kion=True, kion=FakeBoard(bad), notes=notes)
    assert notes == ["Failed to boost the board (Kion)"], notes
    lingering = dict(KSCEN, **{"./agx-performance-tuning.sh": [("out", "Performance tuning complete.\n"), ("sleep", 30)]})
    notes = []
    kb = FakeBoard(lingering)
    t0 = time.time()
    res, _ = run(cfg, FakeBoard(SCEN), "Kion boost: marker printed, script lingers", selected={"usb"}, boost_kion=True, kion=kb, notes=notes)
    assert not notes and time.time() - t0 < 15 and not kb.busy, (notes, time.time() - t0)
    bad_keddy = dict(SCEN, **{"--boost": seq(False)})
    notes = []
    res, _ = run(cfg, FakeBoard(bad_keddy), "Keddy boost fails -> warning, tests continue", selected={"usb"}, boost_keddy=True, notes=notes)
    assert res["usb"] == "PASS" and notes == ["Failed to boost the board (Keddy)"], notes
    hang_boost = dict(SCEN, **{"--boost": [B, ("sleep", 30)]})
    notes = []
    res, _ = run(cfg, FakeBoard(hang_boost), "Keddy boost stuck", selected={"usb"}, boost_keddy=True, notes=notes)
    assert res["usb"] == "PASS" and "Failed to boost the board (Keddy)" in notes[0], notes

    # --- other behaviour ---------------------------------------------------------------------------------
    res, ev = run(cfg, FakeBoard(SCEN), "kion client slow", selected={"10g"},
                  kion=FakeBoard(dict(KSCEN, **{"--10g": kion_client(False, "6.10")})))
    d = detail(ev, "10g")
    assert res["10g"] == "FAIL" and "Kion client" in d and "6.10 Gbps" in d and "below 9 Gbps" in d, d
    res, ev = run(cfg, FakeBoard(SCEN), "kion demo dies", selected={"ethercat"},
                  kion=FakeBoard(dict(KSCEN, **{"./demo": [("out", "demo: cannot open device\n"), ("rc", 1)]})))
    assert res["ethercat"] == "FAIL" and "demo" in detail(ev, "ethercat")
    res, ev = run(dict(cfg, script_dir="/nope/"), FakeBoard(SCEN), "bad path", selected={"usb", "ssd"})
    assert res["usb"] == res["ssd"] == "FAIL" and "Cannot cd" in detail(ev, "usb") and res["hdmi"] == NT
    res, ev = run(dict(cfg, login_user=None), FakeBoard(SCEN, login=True), "login without creds", selected={"usb"})
    assert res["usb"] == "FAIL" and "login_user" in detail(ev, "usb")
    hang = dict(cfg, tests=[{"id": "h", "name": "H", "command": "./x --hang", "timeout": 2}])
    res, ev = run(hang, FakeBoard(SCEN), "timeout")
    assert res == {"h": "FAIL"} and "Timed out" in ev[-1][2]

    # operator prompt: timeout clock paused while waiting; abort fails the test
    slow = dict(cfg, tests=[dict(cfg["tests"][4], timeout=1)])
    res, _ = run(slow, FakeBoard(SCEN), "lidar, slow operator", notify=lambda m: time.sleep(2) or True)
    assert res == {"lidar": "PASS"}, res
    res, _ = run(slow, FakeBoard(SCEN), "lidar, operator aborts", notify=lambda m: False)
    assert res == {"lidar": "FAIL"}, res
    one = dict(cfg, tests=[dict(cfg["tests"][4], command="./x --lidar-fail")])
    res, ev = run(one, FakeBoard(SCEN), "lidar fail hint", notify=ok_box)
    assert "FAILED PORT(S): enP2s3" in detail(ev, "lidar"), ev

    # --- Kion console pane: open for boost, closed, open for EtherCAT, closed, open for 10G, closed ---
    sp = []
    run(cfg, FakeBoard(SCEN), "split: All", boost_keddy=True, boost_kion=True, confirm=yes, notify=ok_box, splits=sp)
    assert sp == [True, False, True, False, True, False], sp
    sp = []
    run(cfg, FakeBoard(SCEN), "split: USB only", selected={"usb"}, splits=sp)
    assert sp == [], sp
    sp = []
    run(cfg, FakeBoard(SCEN), "split: no Kion", boost_kion=True, kion=None, confirm=yes, notify=ok_box, splits=sp)
    assert sp == [], sp
    sp = []
    run(cfg, FakeBoard(SCEN), "split: EtherCAT only", selected={"ethercat"}, splits=sp)
    assert sp == [True, False], sp
    sp = []
    run(cfg, FakeBoard(SCEN), "split: demo dies", selected={"ethercat"}, splits=sp,
        kion=FakeBoard(dict(KSCEN, **{"./demo": [("rc", 1)]})))
    assert sp == [True, False], sp

    # silent board (cable/baud problem)
    class Dead(FakeBoard):
        def __init__(self): super().__init__(SCEN); self.out = queue.Queue()
        def write(self, data): pass
    try:
        br.BoardSession(Dead()).ensure_shell(None, None, threading.Event()); raise SystemExit("should fail")
    except br.BoardError as e:
        print("[dead board]", e)

    test_logs(cfg)
    test_merged_logs()
    test_smcu(cfg)
    print("ALL TESTS PASSED")


def make_zip(files):
    import io, zipfile
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
        for name, data in files.items():
            z.writestr(name, data)
    return buf.getvalue()


def test_merged_logs():
    """Kion logs go into ONE folder inside the Keddy zip (no separate Kion zip)."""
    import io, zipfile
    keddy = make_zip({"peripheral_test.sh.log": "k1", "info.txt": "keddy info"})
    kion = make_zip({"test_10g.sh.log": "gbps", "info.txt": "kion info", "../evil.txt": "x", "/abs.txt": "y"})
    folder = br.kion_folder_name("01_12_2026_14_30", "ETHERCAT_10G")
    assert folder == "KION_01_12_2026_14_30_ETHERCAT_10G"
    merged = br.merge_kion_zip(keddy, kion, folder)
    z = zipfile.ZipFile(io.BytesIO(merged))
    assert sorted(z.namelist()) == sorted(["peripheral_test.sh.log", "info.txt", f"{folder}/test_10g.sh.log", f"{folder}/info.txt"]), z.namelist()
    assert z.read("info.txt") == b"keddy info" and z.read(f"{folder}/info.txt") == b"kion info"
    try:
        br.merge_kion_zip(merged, kion, folder); raise SystemExit("duplicate folder must be refused")
    except br.BoardError:
        pass
    tmp = tempfile.mkdtemp()
    try:                                    # retry: add the folder to a zip that is already saved
        path = br.save_zip(tmp, "SN1_01_12_2026_14_30_LOGS.zip", keddy)
        br.append_kion_to_zip(path, kion, folder)
        assert f"{folder}/test_10g.sh.log" in zipfile.ZipFile(path).namelist() and not os.path.exists(path + ".part")
        assert br.kion_folder_name("t", "") == "KION_t"
    finally:
        shutil.rmtree(tmp)
    print("[merged logs] OK")


if __name__ == "__main__":
    main()
