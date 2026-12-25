@echo off
cd /d "%~dp0"
where py >nul 2>nul
if %errorlevel%==0 (
    py -3 droiddeck_connector.py %*
) else (
    python droiddeck_connector.py %*
)
