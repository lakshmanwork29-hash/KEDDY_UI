"""KEDDY Peripheral Tester - simple UI. Run: python app.py"""
import json
import sys
import threading
from datetime import datetime
from pathlib import Path


from PySide6.QtCore import QObject, Qt, Signal
from PySide6.QtGui import QColor, QFont, QTextCursor
from PySide6.QtWidgets import (QApplication, QCheckBox, QComboBox, QFormLayout, QGroupBox, QHBoxLayout, QHeaderView,
                               QLabel, QLineEdit, QMainWindow, QMessageBox, QPlainTextEdit, QProgressBar,
                               QPushButton, QSplitter, QStackedWidget,
                               QTableWidget, QTableWidgetItem, QVBoxLayout, QWidget)

import board_runner as br

BASE_DIR = Path(sys.executable).parent if getattr(sys, "frozen", False) else Path(__file__).parent
COLORS = {"PASS": "#2e7d32", "FAIL": "#c62828", "RUNNING": "#f9a825", "-": "#757575", "NOT TESTED": "#757575"}


def load_config():
    with open(BASE_DIR / "config.json", encoding="utf-8") as f:
        return json.load(f)


class Worker(QObject):
    """Runs the suite on a background thread so the window never freezes."""
    status = Signal(str, str, str)   # test_id, state, detail
    log = Signal(str)                # Keddy console text
    kion_log = Signal(str)           # Kion console text
    split = Signal(bool)             # show (True) / hide (False) the Kion pane
    note = Signal(str)
    ask = Signal(str)                # operator question -> UI shows Yes/No box
    inform = Signal(str)             # operator instruction -> UI shows OK-only box
    finished = Signal(dict)

    def __init__(self, session, cfg, selection, kion=None):
        super().__init__()
        self.session, self.cfg, self.selection, self.kion = session, cfg, selection, kion
        self.stop_event = threading.Event()
        self._answer_ready = threading.Event()
        self._answer = False

    def answer(self, yes):           # called by the UI thread
        self._answer = yes
        self._answer_ready.set()

    def confirm(self, question):     # called on the worker thread; blocks until answered
        self._answer_ready.clear()
        self.ask.emit(question)
        while not self._answer_ready.wait(0.2):
            if self.stop_event.is_set():
                return False
        return self._answer

    def notify(self, message):       # worker thread; blocks until the operator clicks OK
        self._answer_ready.clear()
        self.inform.emit(message)
        while not self._answer_ready.wait(0.2):
            if self.stop_event.is_set():
                return False
        return True

    def start(self):
        threading.Thread(target=self._run, daemon=True).start()

    def _run(self):
        self.session.log = self.log.emit
        if self.kion is not None:
            self.kion.log = self.kion_log.emit
        try:
            results = br.run_suite(self.session, self.cfg, self.status.emit, self.stop_event,
                                   selected=self.selection["tests"], boost_keddy=self.selection["boost_keddy"],
                                   boost_kion=self.selection["boost_kion"],
                                   confirm=self.confirm, on_note=self.note.emit, notify=self.notify, kion=self.kion,
                                   on_split=self.split.emit)
        except Exception as exc:  # never let the thread die silently
            self.log.emit(f"\n[internal error] {exc}\n")
            results = {}
        self.finished.emit(results)


class LogsWorker(QObject):
    """Fetches the logs on a background thread: ONE zip, with the Kion logs in a folder inside it."""
    progress = Signal(int)
    finished = Signal(bool, str, str, bool)     # ok, message, keddy zip path ('' if none), kion folder added

    def __init__(self, session, cfg, serials, time_str, save_dir, kion=None, kion_tag="", keddy_path=None):
        super().__init__()
        self.session, self.cfg, self.serials = session, cfg, serials
        self.time_str, self.save_dir = time_str, save_dir
        self.kion, self.kion_tag, self.keddy_path = kion, kion_tag, keddy_path
        self.stop_event = threading.Event()

    def start(self):
        threading.Thread(target=self._run, daemon=True).start()

    def _run(self):
        try:
            path, kion_added, messages, ok = br.collect_logs(
                self.session, self.cfg, self.serials, self.time_str, self.save_dir, kion=self.kion,
                kion_tag=self.kion_tag, stop=self.stop_event, on_progress=self.progress.emit,
                keddy_path=self.keddy_path)
        except Exception as exc:
            path, kion_added, messages, ok = None, False, [f"Internal error: {exc}"], False
        self.finished.emit(ok, "\n".join(messages), path or "", kion_added)


def paint_row(self, test_id, state, detail):
    r = self.rows[test_id]
    item = self.table.item(r, 1)
    item.setText({"-": "-", "RUNNING": "RUNNING..."}.get(state, state))
    item.setForeground(QColor(COLORS[state]))
    f = item.font()
    f.setBold(True)
    item.setFont(f)
    item.setTextAlignment(Qt.AlignCenter)
    self.table.item(r, 2).setText(detail)


class SmcuWorker(QObject):
    """Runs the SMCU tests on a background thread."""
    status = Signal(str, str, str)
    log = Signal(str)
    popup = Signal(str)              # non-blocking pop-up (ESTOP: closes by itself)
    popup_close = Signal()
    ask = Signal(str)
    inform = Signal(str)
    saved = Signal(str)              # zip written before the shutdown test
    finished = Signal(dict)

    confirm, notify, answer = Worker.confirm, Worker.notify, Worker.answer

    def __init__(self, session, cfg, selected, save_logs):
        super().__init__()
        self.session, self.cfg, self.selected, self.save_logs = session, cfg, selected, save_logs
        self.stop_event = threading.Event()
        self._answer_ready = threading.Event()
        self._answer = False

    def start(self):
        threading.Thread(target=self._run, daemon=True).start()

    def _run(self):
        try:
            results = br.run_smcu_suite(
                self.session, self.cfg, self.selected, self.status.emit, self.stop_event,
                show_popup=self.popup.emit, close_popup=self.popup_close.emit, notify=self.notify,
                confirm=self.confirm, save_logs=lambda r: self.saved.emit(self.save_logs(r)))
        except Exception as exc:
            self.log.emit(f"\n[internal error] {exc}\n")
            results = {}
        self.finished.emit(results)


class SmcuPanel(QWidget):
    """The SMCU screen: one COM port, the SMCU serial, three tests and the SMCU console."""

    def __init__(self, main):
        super().__init__()
        self.main, self.cfg = main, main.cfg
        self.session = None
        self.worker = None
        self.busy = False
        self.popup_box = None
        self.reset_board_state()
        self.ignored_zip = ""          # a Keddy zip that belongs to an earlier board

        v = QVBoxLayout(self)
        bar = QHBoxLayout()
        bar.addWidget(QLabel("SMCU COM port:"))
        self.port_box = QComboBox()
        self.port_box.setMinimumWidth(260)
        bar.addWidget(self.port_box)
        self.refresh_btn = QPushButton("Refresh")
        self.refresh_btn.clicked.connect(self.refresh_ports)
        bar.addWidget(self.refresh_btn)
        self.connect_btn = QPushButton("Connect")
        self.connect_btn.clicked.connect(self.toggle_connection)
        bar.addWidget(self.connect_btn)
        bar.addStretch()
        self.conn_label = QLabel("Not connected")
        bar.addWidget(self.conn_label)
        v.addLayout(bar)

        form = QFormLayout()
        self.sn = QLineEdit()
        self.sn.setMaxLength(32)
        self.sn.setPlaceholderText("SMCU board serial number (optional)")
        form.addRow("SMCU SN:", self.sn)
        v.addLayout(form)

        self.all_box = QCheckBox("All")
        self.all_box.setStyleSheet("font-weight:bold;")
        self.all_box.setChecked(True)
        self.all_box.clicked.connect(self.all_clicked)
        v.addWidget(self.all_box)

        btns = QHBoxLayout()
        self.start_btn = QPushButton("Start Test")
        self.start_btn.setStyleSheet("font-size:16px;font-weight:bold;")
        self.stop_btn = QPushButton("Stop")
        self.logs_btn = QPushButton("Get Logs")
        self.newboard_btn = QPushButton("New board")
        for button, slot, stretch in ((self.start_btn, self.start_tests, 3), (self.stop_btn, self.stop_tests, 1),
                                      (self.logs_btn, self.get_logs, 2), (self.newboard_btn, self.new_board, 1)):
            button.setMinimumHeight(44)
            button.clicked.connect(slot)
            btns.addWidget(button, stretch)
        v.addLayout(btns)
        self.logs_msg = QLabel("")
        self.logs_msg.setWordWrap(True)
        v.addWidget(self.logs_msg)

        self.table = QTableWidget(len(br.SMCU_TESTS), 3)
        self.table.setHorizontalHeaderLabels(["SMCU test", "Result", "Details"])
        self.table.verticalHeader().setVisible(False)
        self.table.setEditTriggers(QTableWidget.NoEditTriggers)
        self.table.setSelectionMode(QTableWidget.NoSelection)
        hdr = self.table.horizontalHeader()
        hdr.setSectionResizeMode(0, QHeaderView.ResizeToContents)
        hdr.setSectionResizeMode(1, QHeaderView.ResizeToContents)
        hdr.setSectionResizeMode(2, QHeaderView.Stretch)
        self.rows = {}
        for r, (test_id, name) in enumerate(br.SMCU_TESTS):
            self.rows[test_id] = r
            item = QTableWidgetItem(name)
            item.setFlags(Qt.ItemIsEnabled | Qt.ItemIsUserCheckable)
            item.setCheckState(Qt.Checked)
            self.table.setItem(r, 0, item)
            self.table.setItem(r, 1, QTableWidgetItem())
            self.table.setItem(r, 2, QTableWidgetItem())
            self.table.setRowHeight(r, 36)
            self.set_row(test_id, "-", "")
        self.table.itemChanged.connect(self.row_checked)
        v.addWidget(self.table, 2)

        self.summary = QLabel("")
        self.summary.setAlignment(Qt.AlignCenter)
        v.addWidget(self.summary)
        v.addWidget(QLabel("SMCU console output:"))
        self.view = QPlainTextEdit()
        self.view.setReadOnly(True)
        self.view.setMaximumBlockCount(5000)
        mono = QFont("Consolas")
        mono.setStyleHint(QFont.Monospace)
        self.view.setFont(mono)
        v.addWidget(self.view, 3)
        self.refresh_ports()
        self.update_controls()

    def reset_board_state(self):
        self.transcript = []           # all SMCU console text of this board
        self.results = {}              # latest result of every test that ran
        self.time_str = ""             # names the SMCU folder
        self.own_zip = ""              # SMCU-only zip (used when there is no Keddy zip)
        self.run_done = self.logs_saved = False

    def refresh_ports(self):
        from serial.tools import list_ports
        self.port_box.clear()
        for p in sorted(list_ports.comports(), key=lambda p: p.device):
            self.port_box.addItem(f"{p.device} - {p.description}", p.device)

    set_row = paint_row

    def selected_ids(self):
        return {i for i, r in self.rows.items() if self.table.item(r, 0).checkState() == Qt.Checked}

    def all_clicked(self, checked):
        self.table.blockSignals(True)
        for r in self.rows.values():
            self.table.item(r, 0).setCheckState(Qt.Checked if checked else Qt.Unchecked)
        self.table.blockSignals(False)
        self.table.viewport().update()
        self.update_controls()

    def row_checked(self, item):
        if item.column() == 0:
            self.all_box.setChecked(len(self.selected_ids()) == len(br.SMCU_TESTS))
            self.update_controls()

    def update_controls(self):
        idle = not self.busy
        connected = self.session is not None
        self.start_btn.setEnabled(connected and idle and bool(self.selected_ids()))
        self.stop_btn.setEnabled(self.busy and not self.worker.stop_event.is_set())
        self.logs_btn.setEnabled(idle and self.run_done)
        self.newboard_btn.setEnabled(idle)
        self.connect_btn.setEnabled(idle)
        self.all_box.setEnabled(idle)
        self.sn.setEnabled(idle and not self.time_str)
        self.port_box.setEnabled(idle and not connected)
        self.refresh_btn.setEnabled(idle and not connected)
        self.table.blockSignals(True)
        for r in self.rows.values():
            self.table.item(r, 0).setFlags(Qt.ItemIsEnabled | (Qt.ItemIsUserCheckable if idle else Qt.NoItemFlags))
        self.table.blockSignals(False)
        self.main.update_switch()

    def toggle_connection(self):
        if self.session:
            self.session.close()
            self.session = None
            self.connect_btn.setText("Connect")
            self.conn_label.setText("Not connected")
            self.update_controls()
            return
        port = self.port_box.currentData()
        if not port:
            QMessageBox.warning(self, "No port", "No COM port selected. Plug in the SMCU debug UART and click Refresh.")
            return
        baud = self.cfg["smcu"].get("baud_rate", 115200)
        try:
            self.session = br.BoardSession.open(port, baud)
        except br.BoardError as exc:
            QMessageBox.critical(self, "SMCU connection failed", str(exc))
            return
        self.connect_btn.setText("Disconnect")
        self.conn_label.setText(f"Connected: {port} @ {baud}")
        self.update_controls()

    def keddy_zip(self):
        path = self.main.keddy_zip_path
        return "" if path == self.ignored_zip else path

    def make_saver(self):
        """A function (results -> zip path) that is safe to call from the worker thread."""
        keddy_zip, serial, earlier = self.keddy_zip(), self.sn.text().strip(), dict(self.results)
        save_dir = self.main.log_dir()

        def save(results):
            merged = dict(earlier)
            merged.update({k: v for k, v in results.items() if v[0] != br.NOT_TESTED or k not in merged})
            return br.save_smcu_logs(save_dir, keddy_zip, self.own_zip, f"SMCU_{self.time_str}_LOGS", serial,
                                     "".join(self.transcript), merged, self.time_str)
        return save

    def start_tests(self):
        serial = self.sn.text().strip()
        if not br.valid_serial(serial):
            QMessageBox.warning(self, "Serial number", "Use only letters, digits, - and _ (max 32).")
            return
        for test_id in self.rows:
            self.set_row(test_id, "-", "")
        self.summary.setText("")
        self.logs_msg.setText("")
        self.time_str = self.time_str or datetime.now().strftime("%d_%m_%Y_%H_%M")
        self.run_done = self.logs_saved = False
        self.worker = SmcuWorker(self.session, self.cfg, self.selected_ids(), self.make_saver())
        self.worker.log.connect(self.append_log)
        transcript, emit = self.transcript, self.worker.log.emit

        def log(text):                 # keep the text at once (logs may be saved mid-run), then show it
            transcript.append(text)
            emit(text)

        self.session.log = log
        self.worker.status.connect(self.set_row)
        self.worker.popup.connect(self.show_popup)
        self.worker.popup_close.connect(self.close_popup)
        self.worker.ask.connect(self.ask_operator)
        self.worker.inform.connect(self.inform_operator)
        self.worker.saved.connect(self.saved_to)
        self.worker.finished.connect(self.tests_done)
        self.busy = True
        self.update_controls()
        self.worker.start()

    def append_log(self, text):
        self.main._append(self.view, text)

    def show_popup(self, message):
        """Not modal, so the app keeps listening and Stop still works."""
        self.close_popup()
        self.popup_box = QMessageBox(QMessageBox.Information, "Operator action required", message,
                                     QMessageBox.Ok, self)
        self.popup_box.setModal(False)
        self.popup_box.show()

    def close_popup(self):
        if self.popup_box is not None:
            self.popup_box.close()
            self.popup_box = None

    def inform_operator(self, message):
        QMessageBox.information(self, "Operator action required", message)
        self.worker.answer(True)

    def ask_operator(self, question):
        answer = QMessageBox.question(self, "Operator check", question,
                                      QMessageBox.Yes | QMessageBox.No, QMessageBox.No)
        self.worker.answer(answer == QMessageBox.Yes)

    def stop_tests(self):
        if self.worker:
            self.worker.stop_event.set()
            self.update_controls()

    def saved_to(self, path):
        if path != self.keddy_zip():
            self.own_zip = path
        self.logs_msg.setText(f"Saved: {path}  (folder SMCU_{self.time_str}_LOGS/)")
        self.logs_msg.setStyleSheet(f"font-weight:bold;color:{COLORS['PASS']};")

    def get_logs(self):
        try:
            self.saved_to(self.make_saver()(self.results))
            self.logs_saved = True
        except Exception as exc:
            self.logs_msg.setText(f"Saving logs FAILED: {exc}")
            self.logs_msg.setStyleSheet(f"font-weight:bold;color:{COLORS['FAIL']};")
        self.update_controls()

    def tests_done(self, results):
        self.close_popup()
        for test_id, outcome in results.items():
            if outcome[0] != br.NOT_TESTED or test_id not in self.results:
                self.results[test_id] = outcome
        failed = [name for i, name in br.SMCU_TESTS if results.get(i, ("",))[0] == "FAIL"]
        ran = sum(1 for state, _ in results.values() if state != br.NOT_TESTED)
        if not results:
            text, color = "TEST RUN ERROR - see console output", COLORS["FAIL"]
        elif failed:
            text, color = "FAILED: " + ", ".join(failed), COLORS["FAIL"]
        else:
            text, color = f"PASSED ({ran} of {len(br.SMCU_TESTS)} run)", COLORS["PASS"]
        self.summary.setText(text)
        self.summary.setStyleSheet(f"font-size:18px;font-weight:bold;color:{color};")
        self.busy = False
        self.run_done = True
        # the shutdown test saved the logs before it started: add its result and the last console text
        if results.get("shutdown", ("",))[0] in ("PASS", "FAIL"):
            self.get_logs()
        self.update_controls()

    def new_board(self):
        if self.run_done and not self.logs_saved:
            if QMessageBox.question(self, "Logs not saved",
                                    "The SMCU logs have not been saved yet.\nStart a new board anyway?",
                                    QMessageBox.Yes | QMessageBox.No, QMessageBox.No) != QMessageBox.Yes:
                return
        self.ignored_zip = self.main.keddy_zip_path
        self.reset_board_state()
        self.sn.clear()
        for test_id in self.rows:
            self.set_row(test_id, "-", "")
        self.summary.setText("")
        self.logs_msg.setText("")
        self.view.clear()
        self.update_controls()

    def shutdown(self):
        if self.worker:
            self.worker.stop_event.set()
        if self.session:
            self.session.close()


class MainWindow(QMainWindow):
    def __init__(self):
        super().__init__()
        self.setWindowTitle("KEDDY Peripheral Tester-v1.0")
        self.resize(800, 860)
        try:
            self.cfg = load_config()
        except Exception as exc:
            QMessageBox.critical(self, "config.json", f"Cannot read config.json:\n{exc}")
            raise SystemExit(1)
        self.session = None
        self.kion = None           # serial session of the second board (Kion); optional
        self.kion_used = False     # the last run had the Kion connected (its logs are worth fetching)
        self.keddy_zip_path = ""   # the saved zip of the last run ('' = not saved yet)
        self.kion_logs_saved = False
        self.kion_tag = ""         # which Kion parts ran (ETHERCAT / 10G / BOOST): names the Kion folder in the zip
        self._syncing = False
        self.worker = None
        self.logs_worker = None
        self.rows = {}
        self.board = None          # submitted serials: {"keddy":..., "deser":..., "smcu":...}
        self.run_done = False      # a test run has finished (logs can be fetched)
        self.logs_saved = False    # logs of that run were saved on this PC
        self.busy = False          # tests running or logs transferring

        central = QWidget()
        self.setCentralWidget(central)
        outer = QVBoxLayout(central)
        switch = QHBoxLayout()
        self.keddy_btn = QPushButton("Keddy")
        self.smcu_btn = QPushButton("SMCU")
        for index, button in enumerate((self.keddy_btn, self.smcu_btn)):
            button.setCheckable(True)
            button.setAutoExclusive(True)
            button.setMinimumWidth(140)
            button.setStyleSheet("QPushButton{padding:6px;font-weight:bold;}"
                                 "QPushButton:checked{background:#1565c0;color:white;}")
            button.clicked.connect(lambda _=False, i=index: self.stack.setCurrentIndex(i))
            switch.addWidget(button)
        self.keddy_btn.setChecked(True)
        switch.addStretch()
        outer.addLayout(switch)
        self.stack = QStackedWidget()
        outer.addWidget(self.stack)
        root = QWidget()
        self.stack.addWidget(root)
        v = QVBoxLayout(root)
        v.setContentsMargins(0, 0, 0, 0)
        self.smcu = None

        # connection bar
        bar = QHBoxLayout()
        bar.addWidget(QLabel("COM port:"))
        self.port_box = QComboBox()
        self.port_box.setMinimumWidth(260)
        bar.addWidget(self.port_box)
        self.refresh_btn = QPushButton("Refresh")
        self.refresh_btn.clicked.connect(self.refresh_ports)
        bar.addWidget(self.refresh_btn)
        self.connect_btn = QPushButton("Connect")
        self.connect_btn.clicked.connect(self.toggle_connection)
        bar.addWidget(self.connect_btn)
        bar.addStretch()
        self.conn_label = QLabel("Not connected")
        bar.addWidget(self.conn_label)
        v.addLayout(bar)

        kbar = QHBoxLayout()
        kbar.addWidget(QLabel("Kion COM port:"))
        self.kion_port_box = QComboBox()
        self.kion_port_box.setMinimumWidth(260)
        kbar.addWidget(self.kion_port_box)
        self.kion_connect_btn = QPushButton("Connect Kion")
        self.kion_connect_btn.clicked.connect(self.toggle_kion)
        kbar.addWidget(self.kion_connect_btn)
        kbar.addStretch()
        self.kion_label = QLabel("Kion not connected (EtherCAT and 10G will FAIL)")
        kbar.addWidget(self.kion_label)
        v.addLayout(kbar)

        # board serial numbers
        box = QGroupBox("Board under test")
        bl = QVBoxLayout(box)
        form = QFormLayout()
        self.sn_keddy = QLineEdit()
        self.sn_keddy.setPlaceholderText("Keddy carrier board serial number" + (" (required)" if self.cfg.get("require_keddy_serial") else ""))
        self.sn_deser = QLineEdit()
        self.sn_deser.setPlaceholderText("Deserialiser board serial number (optional)")
        for edit in (self.sn_keddy, self.sn_deser):
            edit.setMaxLength(32)
            edit.returnPressed.connect(self.submit_board)
        form.addRow("Keddy SN:", self.sn_keddy)
        form.addRow("Deserialiser SN:", self.sn_deser)
        bl.addLayout(form)
        sb = QHBoxLayout()
        self.submit_btn = QPushButton("Submit")
        self.submit_btn.clicked.connect(self.submit_board)
        self.newboard_btn = QPushButton("New board")
        self.newboard_btn.clicked.connect(self.new_board)
        sb.addWidget(self.submit_btn)
        sb.addWidget(self.newboard_btn)
        sb.addStretch()
        bl.addLayout(sb)
        self.banner = QLabel("")
        self.banner.setStyleSheet("font-size:15px;font-weight:bold;")
        bl.addWidget(self.banner)
        v.addWidget(box)

        # what to run
        selbar = QHBoxLayout()
        self.all_box = QCheckBox("All")
        self.all_box.setStyleSheet("font-weight:bold;")
        self.boost_keddy_box = QCheckBox("Boost Keddy")
        self.boost_kion_box = QCheckBox("Boost Kion")
        for box in (self.all_box, self.boost_keddy_box, self.boost_kion_box):
            box.setChecked(True)
            selbar.addWidget(box)
        selbar.addWidget(QLabel("(tick what to run; unticked rows are reported as NOT TESTED)"))
        selbar.addStretch()
        self.all_box.clicked.connect(self.all_clicked)
        self.boost_keddy_box.clicked.connect(self.selection_changed)
        self.boost_kion_box.clicked.connect(self.selection_changed)
        v.addLayout(selbar)

        # start / stop
        btns = QHBoxLayout()
        self.start_btn = QPushButton("Start Test")
        self.start_btn.setMinimumHeight(44)
        self.start_btn.setStyleSheet("font-size:16px;font-weight:bold;")
        self.start_btn.setEnabled(False)
        self.start_btn.clicked.connect(self.start_tests)
        btns.addWidget(self.start_btn, 3)
        self.stop_btn = QPushButton("Stop")
        self.stop_btn.setMinimumHeight(44)
        self.stop_btn.setEnabled(False)
        self.stop_btn.clicked.connect(self.stop_tests)
        btns.addWidget(self.stop_btn, 1)
        self.logs_btn = QPushButton("Get Logs")
        self.logs_btn.setMinimumHeight(44)
        self.logs_btn.setEnabled(False)
        self.logs_btn.clicked.connect(self.get_logs)
        btns.addWidget(self.logs_btn, 2)
        v.addLayout(btns)
        self.progress = QProgressBar()
        self.progress.setVisible(False)
        v.addWidget(self.progress)
        self.logs_msg = QLabel("")
        self.logs_msg.setWordWrap(True)
        v.addWidget(self.logs_msg)

        # result rows
        self.table = QTableWidget(len(self.cfg["tests"]), 3)
        self.table.setHorizontalHeaderLabels(["Peripheral", "Result", "Details"])
        self.table.verticalHeader().setVisible(False)
        self.table.setEditTriggers(QTableWidget.NoEditTriggers)
        self.table.setSelectionMode(QTableWidget.NoSelection)
        hdr = self.table.horizontalHeader()
        hdr.setSectionResizeMode(0, QHeaderView.ResizeToContents)
        hdr.setSectionResizeMode(1, QHeaderView.ResizeToContents)
        hdr.setSectionResizeMode(2, QHeaderView.Stretch)
        for r, t in enumerate(self.cfg["tests"]):
            self.rows[t["id"]] = r
            name_item = QTableWidgetItem(t["name"])
            name_item.setFlags(Qt.ItemIsEnabled | Qt.ItemIsUserCheckable)
            name_item.setCheckState(Qt.Checked)
            self.table.setItem(r, 0, name_item)
            self.table.setItem(r, 1, QTableWidgetItem())
            self.table.setItem(r, 2, QTableWidgetItem())
            self.table.setRowHeight(r, 36)
            self.set_row(t["id"], "-", "")
        self.table.itemChanged.connect(self.row_checked)
        v.addWidget(self.table, 2)

        self.summary = QLabel("")
        self.summary.setAlignment(Qt.AlignCenter)
        self.summary.setStyleSheet("font-size:18px;font-weight:bold;")
        v.addWidget(self.summary)

        head = QHBoxLayout()
        head.addWidget(QLabel("Board console output:"))
        head.addStretch()
        self.kion_pane_btn = QPushButton("Show Kion console")
        self.kion_pane_btn.clicked.connect(lambda: self.show_kion_pane(not self.kion_view_box.isVisible()))
        head.addWidget(self.kion_pane_btn)
        v.addLayout(head)
        mono = QFont("Consolas")
        mono.setStyleHint(QFont.Monospace)

        def console(title):
            box = QWidget()
            lay = QVBoxLayout(box)
            lay.setContentsMargins(0, 0, 0, 0)
            lay.addWidget(QLabel(title))
            view = QPlainTextEdit()
            view.setReadOnly(True)
            view.setMaximumBlockCount(5000)
            view.setFont(mono)
            lay.addWidget(view)
            return box, view

        self.keddy_view_box, self.log_view = console("KEDDY")
        self.kion_view_box, self.kion_view = console("KION")
        self.console_split = QSplitter(Qt.Horizontal)
        self.console_split.addWidget(self.keddy_view_box)
        self.console_split.addWidget(self.kion_view_box)
        self.console_split.setSizes([1, 1])
        self.kion_view_box.setVisible(False)     # only shown while both boards work
        v.addWidget(self.console_split, 3)

        self.refresh_ports()
        self.update_banner()
        self.smcu = SmcuPanel(self)
        self.stack.addWidget(self.smcu)
        self.update_controls()

    def update_switch(self):
        """No screen change while tests or a log transfer are running."""
        running = self.busy or (self.smcu is not None and self.smcu.busy)
        self.keddy_btn.setEnabled(not running)
        self.smcu_btn.setEnabled(not running)

    def log_dir(self):
        return self.cfg.get("log_save_dir") or str(Path.home() / "Documents" / "KeddyLogs")

    # -- helpers ---------------------------------------------------------
    def refresh_ports(self):
        from serial.tools import list_ports
        ports = sorted(list_ports.comports(), key=lambda p: p.device)
        for box in (self.port_box, self.kion_port_box):
            box.clear()
            for p in ports:
                box.addItem(f"{p.device} - {p.description}", p.device)
        if self.kion_port_box.count() > 1:      # second entry by default: the Kion is usually the other port
            self.kion_port_box.setCurrentIndex(1)

    set_row = paint_row

    @staticmethod
    def _append(view, text):
        view.moveCursor(QTextCursor.End)
        view.insertPlainText(text)
        view.ensureCursorVisible()

    def append_log(self, text):
        self._append(self.log_view, text)

    def append_kion_log(self, text):
        self._append(self.kion_view, text)

    def show_kion_pane(self, opened):
        """Left = Keddy, right = Kion. The right pane is only shown while both boards work (or on request)."""
        self.kion_view_box.setVisible(opened)
        self.kion_pane_btn.setText("Hide Kion console" if opened else "Show Kion console")
        if opened:
            self.console_split.setSizes([1, 1])

    # -- board serial numbers ----------------------------------------------
    def typed_serials(self):
        return self.sn_keddy.text().strip(), self.sn_deser.text().strip()

    def submit_board(self):
        if self.board is not None or self.busy:
            return
        keddy, deser = self.typed_serials()
        for label, value in (("Keddy", keddy), ("Deserialiser", deser)):
            if not br.valid_serial(value):
                QMessageBox.warning(self, "Serial number",
                                    f"{label} serial number '{value}' is not valid.\nUse only letters, digits, - and _ (max 32).")
                return
        if self.cfg.get("require_keddy_serial") and not keddy:
            QMessageBox.warning(self, "Serial number", "The Keddy serial number is required.")
            return
        self.board = {"keddy": keddy, "deser": deser}
        self.update_banner()
        self.update_controls()

    def new_board(self):
        if self.busy:
            return
        if self.run_done and not self.logs_saved:
            ans = QMessageBox.question(self, "Logs not saved",
                                       "The logs of the current board have not been saved yet.\nStart a new board anyway?",
                                       QMessageBox.Yes | QMessageBox.No, QMessageBox.No)
            if ans != QMessageBox.Yes:
                return
        self.board = None
        self.run_done = self.logs_saved = False
        self.keddy_zip_path, self.kion_logs_saved = "", False
        for edit in (self.sn_keddy, self.sn_deser):
            edit.clear()
        for t in self.cfg["tests"]:
            self.set_row(t["id"], "-", "")
        self.summary.setText("")
        self.logs_msg.setText("")
        self.log_view.clear()
        self.kion_view.clear()
        self.show_kion_pane(False)
        self.update_banner()
        self.update_controls()

    def update_banner(self):
        if self.board is None:
            self.banner.setText("No board submitted (tests can still be run; logs will be named by date/time only)")
            self.banner.setStyleSheet("font-size:13px;color:#757575;")
        else:
            b = self.board
            self.banner.setText(f"Current board:  Keddy {b['keddy'] or '-'}   |   Deserialiser {b['deser'] or '-'}")
            self.banner.setStyleSheet("font-size:15px;font-weight:bold;")

    # -- what to run (checkboxes) --------------------------------------------
    def selected_ids(self):
        return {t["id"] for t in self.cfg["tests"] if self.table.item(self.rows[t["id"]], 0).checkState() == Qt.Checked}

    def selection(self):
        return {"tests": self.selected_ids(), "boost_keddy": self.boost_keddy_box.isChecked(),
                "boost_kion": self.boost_kion_box.isChecked()}

    def has_selection(self):
        sel = self.selection()
        return bool(sel["tests"] or sel["boost_keddy"] or sel["boost_kion"])

    def all_clicked(self, checked):
        self._syncing = True
        state = Qt.Checked if checked else Qt.Unchecked
        for box in (self.boost_keddy_box, self.boost_kion_box):
            box.setChecked(checked)
        for t in self.cfg["tests"]:
            self.table.item(self.rows[t["id"]], 0).setCheckState(state)
        self._syncing = False
        self.update_controls()

    def row_checked(self, item):
        if item.column() == 0 and not self._syncing:
            self.selection_changed()

    def selection_changed(self):
        if self._syncing:
            return
        sel = self.selection()
        everything = sel["boost_keddy"] and sel["boost_kion"] and len(sel["tests"]) == len(self.cfg["tests"])
        self._syncing = True
        self.all_box.setChecked(everything)
        self._syncing = False
        self.update_controls()

    def update_controls(self):
        """One place that decides which buttons are usable."""
        connected = self.session is not None
        idle = not self.busy
        editing = self.board is None and idle
        for edit in (self.sn_keddy, self.sn_deser):
            edit.setEnabled(editing)
        self.submit_btn.setEnabled(editing)
        self.newboard_btn.setEnabled(idle)
        self.start_btn.setEnabled(connected and idle and self.has_selection())
        for box in (self.all_box, self.boost_keddy_box, self.boost_kion_box):
            box.setEnabled(idle)
        self._syncing = True                              # setFlags fires itemChanged: must not re-enter
        try:
            for t in self.cfg["tests"]:                   # row checkboxes are locked while a run is active
                it = self.table.item(self.rows[t["id"]], 0)
                flags = Qt.ItemIsEnabled | (Qt.ItemIsUserCheckable if idle else Qt.NoItemFlags)
                if it.flags() != flags:
                    it.setFlags(flags)
        finally:
            self._syncing = False
        self.logs_btn.setEnabled(connected and idle and self.run_done)
        self.connect_btn.setEnabled(idle)
        self.port_box.setEnabled(not connected and idle)
        self.refresh_btn.setEnabled(not connected and self.kion is None and idle)
        self.kion_connect_btn.setEnabled(idle)
        self.kion_pane_btn.setEnabled(self.kion is not None or self.kion_used)
        self.kion_port_box.setEnabled(self.kion is None and idle)
        self.stop_btn.setEnabled(self.busy and self.worker is not None and not self.worker.stop_event.is_set()
                                 and self.logs_worker is None)
        self.update_switch()

    def check_board_ready(self):
        """Typed-but-not-submitted serials, or a missing required serial, block Start/Get Logs."""
        if self.board is None and any(self.typed_serials()):
            QMessageBox.warning(self, "Serial number", "Serial numbers were typed but not submitted.\nPress Submit first (or clear the fields).")
            return False
        if self.cfg.get("require_keddy_serial") and (self.board is None or not self.board["keddy"]):
            QMessageBox.warning(self, "Serial number", "Enter and submit the Keddy serial number first.")
            return False
        return True

    # -- connection ------------------------------------------------------
    def toggle_connection(self):
        if self.session:
            self.session.close()
            self.session = None
            self.connect_btn.setText("Connect")
            self.conn_label.setText("Not connected")
            self.update_controls()
            return
        port = self.port_box.currentData()
        if not port:
            QMessageBox.warning(self, "No port", "No COM port selected. Plug in the debug UART and click Refresh.")
            return
        try:
            self.session = br.BoardSession.open(port, self.cfg.get("baud_rate", 115200))
        except br.BoardError as exc:
            QMessageBox.critical(self, "Connection failed", str(exc))
            return
        self.connect_btn.setText("Disconnect")
        self.conn_label.setText(f"Connected: {port} @ {self.cfg.get('baud_rate', 115200)}")
        self.update_controls()

    def toggle_kion(self):
        if self.kion:
            self.kion.close()
            self.kion = None
            self.kion_connect_btn.setText("Connect Kion")
            self.kion_label.setText("Kion not connected (EtherCAT and 10G will FAIL)")
            self.update_controls()
            return
        port = self.kion_port_box.currentData()
        if not port:
            QMessageBox.warning(self, "No port", "No COM port selected for the Kion. Plug in its debug UART and click Refresh.")
            return
        if self.session is not None and port == self.port_box.currentData():
            QMessageBox.warning(self, "Same port", "The Kion needs its own COM port (different from the Keddy's).")
            return
        try:
            self.kion = br.BoardSession.open(port, self.cfg.get("kion", {}).get("baud_rate", self.cfg.get("baud_rate", 115200)))
        except br.BoardError as exc:
            QMessageBox.critical(self, "Kion connection failed", str(exc))
            return
        self.kion_connect_btn.setText("Disconnect Kion")
        self.kion_label.setText(f"Kion connected: {port}")
        self.update_controls()

    # -- running tests ---------------------------------------------------
    def start_tests(self):
        if not self.check_board_ready():
            return
        for t in self.cfg["tests"]:
            self.set_row(t["id"], "-", "")
        self.summary.setText("")
        self.logs_msg.setText("")
        self.log_view.clear()
        self.kion_view.clear()
        self.show_kion_pane(False)
        sel = self.selection()
        self.notes = []
        self.run_done = self.logs_saved = False
        self.keddy_zip_path, self.kion_logs_saved = "", False
        parts = [t["id"].upper() for t in self.cfg["tests"] if t.get("kion") and t["id"] in sel["tests"]]
        if not parts and sel["boost_kion"]:
            parts = ["BOOST"]
        self.kion_tag = "_".join(parts)                  # names the Kion folder inside the zip
        self.kion_used = self.kion is not None and bool(parts)
        self.worker = Worker(self.session, self.cfg, sel, self.kion)
        self.worker.status.connect(self.set_row)
        self.worker.log.connect(self.append_log)
        self.worker.kion_log.connect(self.append_kion_log)
        self.worker.split.connect(self.show_kion_pane)
        self.worker.note.connect(self.notes.append)
        self.worker.ask.connect(self.ask_operator)
        self.worker.inform.connect(self.inform_operator)
        self.worker.finished.connect(self.tests_done)
        self.busy = True
        self.update_controls()
        self.worker.start()

    def ask_operator(self, question):
        box = QMessageBox(self)
        box.setWindowTitle("Operator check")
        box.setText(question)
        box.setStandardButtons(QMessageBox.Yes | QMessageBox.No)
        box.setDefaultButton(QMessageBox.No)
        self.worker.answer(box.exec() == QMessageBox.Yes)

    def inform_operator(self, message):
        """OK-only box: the test continues (the app sends Enter to the board) once OK / Enter is pressed."""
        box = QMessageBox(self)
        box.setWindowTitle("Operator action required")
        box.setIcon(QMessageBox.Information)
        box.setText(message)
        box.setInformativeText("Press OK (or Enter) when done.")
        box.setStandardButtons(QMessageBox.Ok)
        box.setDefaultButton(QMessageBox.Ok)
        box.exec()
        self.worker.answer(True)

    def stop_tests(self):
        if self.worker:
            self.worker.stop_event.set()
            self.update_controls()

    def tests_done(self, results):
        failed = br.failed_names(self.cfg, results) if results else []
        total = len(self.cfg["tests"])
        not_tested = sum(1 for v in results.values() if v == br.NOT_TESTED)
        ran = total - not_tested
        if not results:
            text, color = "TEST RUN ERROR - see console output", COLORS["FAIL"]
        elif failed:
            text, color = "FAILED: " + ", ".join(failed), COLORS["FAIL"]
        elif ran == 0:
            text, color = "NO TESTS RUN (boost only)", COLORS["-"]
        elif not_tested == 0:
            text, color = "ALL TESTS PASSED", COLORS["PASS"]
        else:
            text, color = f"SELECTED TESTS PASSED ({ran} of {total} run, {not_tested} not tested)", COLORS["PASS"]
        if self.notes:
            text += "\n" + "\n".join(self.notes)
        self.summary.setText(text)
        self.summary.setStyleSheet(f"font-size:18px;font-weight:bold;color:{color};")
        self.busy = False
        self.run_done = True
        self.update_controls()

    # -- logs --------------------------------------------------------------
    def get_logs(self):
        if not self.check_board_ready():
            return
        kion = self.kion if (self.kion_used and self.kion is not None and not self.kion_logs_saved) else None
        if self.keddy_zip_path and kion is None:
            self.logs_msg.setText(f"Logs already saved: {self.keddy_zip_path}")
            return
        b = self.board or {"keddy": "", "deser": ""}
        save_dir = self.log_dir()
        time_str = datetime.now().strftime("%d_%m_%Y_%H_%M")
        self.logs_msg.setText("Getting logs from the board(s)...")
        self.logs_msg.setStyleSheet("")
        self.progress.setValue(0)
        self.progress.setVisible(True)
        self.logs_worker = LogsWorker(self.session, self.cfg, (b["keddy"], b["deser"], ""), time_str, save_dir,
                                      kion=kion, kion_tag=self.kion_tag, keddy_path=self.keddy_zip_path or None)
        self.logs_worker.progress.connect(self.progress.setValue)
        self.logs_worker.finished.connect(self.logs_done)
        self.busy = True
        self.update_controls()
        self.logs_worker.start()

    def logs_done(self, ok, message, keddy_path, kion_added):
        self.progress.setVisible(False)
        self.logs_worker = None
        self.busy = False
        self.keddy_zip_path = keddy_path or self.keddy_zip_path
        self.kion_logs_saved = self.kion_logs_saved or kion_added
        self.logs_saved = bool(self.keddy_zip_path) and (self.kion_logs_saved or not self.kion_used)
        self.logs_msg.setText(message if ok else f"Getting logs FAILED:\n{message}")
        self.logs_msg.setStyleSheet(f"font-weight:bold;color:{COLORS['PASS' if ok else 'FAIL']};")
        self.update_controls()

    def closeEvent(self, event):
        if self.worker:
            self.worker.stop_event.set()
        if self.logs_worker:
            self.logs_worker.stop_event.set()
        if self.session:
            self.session.close()
        if self.kion:
            self.kion.close()
        self.smcu.shutdown()
        event.accept()


if __name__ == "__main__":
    app = QApplication(sys.argv)
    win = MainWindow()
    win.show()
    sys.exit(app.exec())
