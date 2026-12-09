@echo off
REM Run on Windows. Creates dist\KeddyTester\KeddyTester.exe (config.json is copied next to it).
python -m pip install -r requirements.txt || exit /b 1
python -m PyInstaller --noconfirm --windowed --name KeddyTester app.py || exit /b 1
copy /Y config.json dist\KeddyTester\config.json
echo.
echo Done. Give the whole dist\KeddyTester folder to the operator.
