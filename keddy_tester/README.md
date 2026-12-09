# KEDDY Peripheral Tester (phase 1)

Windows app that talks to the KEDDY board's Linux shell over the debug UART,
runs the ticked `sudo -E ./peripheral_test.sh --<test>` commands one by one, and shows
PASS / FAIL per row (decided from the script's `SUCCESS @@` / `FAIL @@` line).

## Run from source (Windows)
    pip install -r requirements.txt
    python app.py
Pick the COM port -> Connect -> Start Test. Close PuTTY first (one program per COM port).

## Build the .exe
Double-click `build_exe.bat`, then hand out the `dist\KeddyTester` folder.

## What to run (checkboxes)
- Tick **All** (both boosts + every test), or tick any mix of **Boost Keddy**, **Boost Kion** and the rows' own checkboxes. Start Test runs
  only what is ticked; the other rows show `NOT TESTED` (grey, "Not tested" in Details) and are not counted as failures.
  The summary reads `ALL TESTS PASSED`, or `SELECTED TESTS PASSED (3 of 8 run, 5 not tested)`, or `FAILED: ...`.
- Every test is one `peripheral_test.sh --<x>` run, in table order (there is no Auto / `--auto` mode any more).

## Boost
- Both boosts run at the same time and the tests wait for both. Each gets 40 s (`boost_timeout`) from sending its command.
  Keddy: `sudo -E ./peripheral_test.sh --boost` (done when it returns OK).
  Kion: `sudo ./agx-performance-tuning.sh` (done when it prints `Performance tuning complete.`, `kion.boost_done_pattern`).
- Stuck / failed: `Failed to boost the board (Keddy|Kion)` is shown in the console and the summary; the tests continue.

## Tests
- **HDMI** is a visual test: `--hdmi` shows a pattern, the app asks the operator Yes/No, then `--hdmi-off` runs.
- **LiDAR** is two-stage: after port A<->first partner passes, the script asks to connect A and the other port. The app shows an
  OK-only pop-up with that instruction; when you press OK (or Enter) the app sends Enter to the board and stage 2 runs.
  The test timeout pauses while the pop-up is open. On failure the row shows `No port detected` / `FAILED PORT(S): ...`.
- **Two boards (Keddy + Kion):** connect the Kion on its own COM port (second row, *Connect Kion*).
  The window shows the Keddy console on the left; the Kion console opens on the right only while the Kion works
  (boost, EtherCAT, 10G) and closes afterwards. *Show Kion console* reopens it by hand.
  - **EtherCAT:** the app starts `sudo ./demo` on the Kion, waits `demo_wait` s, runs `--ethercat` on the Keddy, then sends Ctrl+C to the Kion's demo.
  - **10G:** Keddy = iperf3 server (started first, Server role auto-answered), Kion = client (started once the server is waiting).
    PASS needs both sides to pass; Details show the client speed, e.g. `9.80 Gbps (min 9.0)`.
  - **Kion not connected:** the EtherCAT and 10G rows FAIL ("Kion board not connected"); everything else runs.
  - Scripts on the boards need execute rights (`chmod +x demo ...`), and `peripheral_test.sh` expects `ethercat_test.sh` to exist.
- **UFS wipes the UFS module** (the script is marked DESTRUCTIVE).

## Board serial numbers and logs
- Type the Keddy / Deserialiser serials, press **Submit** (a barcode scanner's Enter does the same), then **Start Test**.
  Serials are optional unless `require_keddy_serial` is `true` in config.json. **New board** resets for the next unit.
- After a run (pass or fail) **Get Logs** runs `get_logs.sh` on the board, receives the zip over the UART, checks size + sha256
  (retries up to 3 times) and saves it to `log_save_dir` (default `Documents\KeddyLogs`) as
  `<KEDDYSN>_<DD_MM_YYYY_HH_MM>_LOGS.zip`, or `<DD_MM_YYYY_HH_MM>_LOGS.zip` when no Keddy serial was submitted.
- **One zip per run:** if the Kion took part (boost, EtherCAT or 10G), its logs are fetched the same way and put in a folder
  `KION_<DD_MM_YYYY_HH_MM>_<ETHERCAT|10G|ETHERCAT_10G|BOOST>/` inside that same zip. If the Kion transfer fails the Keddy zip is still saved;
  clicking Get Logs again adds the Kion folder to it.
- Board layout: `<current>/SCRIPTS/` (all scripts + HEADER), `<current>/LOGS/CURRENT_LOGS/` (logs of the current run),
  `<current>/LOGS/<name>.zip` (kept on the board). `get_logs.sh` empties CURRENT_LOGS only after the zip is verified.
  Set `script_dir` in config.json to the board's SCRIPTS folder (`$HOME/KEDDY_Peripherals_Test_Scripts/` = the folder you reach with `cd KEDDY_Peripherals_Test_Scripts` after login; the app runs `cd "<script_dir>"`, so `$HOME` works for any user).

## config.json
- `baud_rate`, `script_dir` (folder on the board holding peripheral_test.sh)
- `login_user` / `login_password`: only needed if the console shows `login:`
- `sudo_password`: only needed if sudo asks for one
- `prompt_answers`: auto-answers to the scripts' questions (board = 1 -> Safety; 10G role `Enter choice [1/2]` = 1 -> Server)
- `operator_prompts`: regexes of "press Enter" prompts; the app shows an OK pop-up and then sends Enter
- `kion`: script_dir / login / sudo / prompt answers for the second board, `demo_command`, `demo_wait`, `boost_command`, `boost_done_pattern`
- `boost_command`, `boost_timeout` (40 s): the Keddy boost and the time limit of both boosts
- `tests`: id, name, command, timeout (seconds). Add a peripheral = add a row here.

## Tests without hardware
    python3 test_board_runner.py     # simulated board; log tests run the real get_logs.sh (needs zip, base64)

## SMCU board (its own screen)
Use the **Keddy | SMCU** switch at the top (locked while anything is running). The SMCU screen has its own
COM port (CN32 debug UART, 115200), the SMCU serial number, three tests and the SMCU console.
- **Safe input / output:** loop CN23 pins 1-5 to CN22 pins 1-5. The app sends `high` (all 5 inputs must go
  LOW -> HIGH), then `low` (HIGH -> LOW). If `high` shows no edge at all, it resets with `low` and tries once more.
- **ESTOP:** pop-up "Connect pin to ground"; passes as soon as `ESTOP_IN1` and `ESTOP_IN2` have both gone
  LOW -> HIGH (60 s limit).
- **Safe shutdown (always last):** the SMCU logs are saved first, then the pop-up, then "Did the board shut down?".
- **Logs:** folder `SMCU_<date_time>_LOGS/` inside the Keddy zip saved on the Keddy screen; without one, a
  separate `SMCU_..._LOGS.zip`. **New board** on either screen stops the old Keddy zip being reused.
- Commands, patterns, time limits and pop-up text are under `smcu` in `config.json`.

