@echo off
REM =====================================================================
REM BUILD 20260818-2005
REM One-click printer binding launcher. The print driver ALWAYS comes from
REM a local package under Driver\, vendor folder names kept as shipped.
REM
REM Auto-selects the NEWEST Install-CampusPrinter*.ps1 and printer*.json
REM in this folder, so timestamped file names need no editing here.
REM
REM Usage:
REM   Install-Printer_<build>.cmd              install driver + bind printer
REM   Install-Printer_<build>.cmd /diagnose    dump folders, INF files, parse results
REM   Install-Printer_<build>.cmd /packages    list vendor packages under Driver\
REM   Install-Printer_<build>.cmd /check       validate the selected package
REM   Install-Printer_<build>.cmd /driveronly  install the local driver only
REM   Install-Printer_<build>.cmd /drivers     list model names per package
REM   Install-Printer_<build>.cmd /show        show config and selected package
REM   Install-Printer_<build>.cmd /detect      exit 0 if already bound correctly
REM   Install-Printer_<build>.cmd /uninstall   remove the queue and its port
REM
REM Optional second argument overrides DriverPackage for this run:
REM   Install-Printer_<build>.cmd /check "HP-ip-upd-pcl6-*"
REM =====================================================================

setlocal
set "HERE=%~dp0"
set "PSARGS="
set "PKGARG="
set "SCRIPTNAME="
set "CONFIGNAME="

for /f "delims=" %%F in ('dir /b /a-d /o-d "%HERE%Install-CampusPrinter*.ps1" 2^>nul') do (
    if not defined SCRIPTNAME set "SCRIPTNAME=%%F"
)
for /f "delims=" %%F in ('dir /b /a-d /o-d "%HERE%printer*.json" 2^>nul') do (
    if not defined CONFIGNAME set "CONFIGNAME=%%F"
)

if not defined SCRIPTNAME (
    echo [ERR ] No Install-CampusPrinter*.ps1 found in "%HERE%".
    pause
    exit /b 1
)
if not defined CONFIGNAME (
    echo [ERR ] No printer*.json found in "%HERE%".
    pause
    exit /b 7
)
if not exist "%HERE%Driver\" (
    echo [ERR ] Driver folder not found in "%HERE%".
    pause
    exit /b 8
)

set "SCRIPT=%HERE%%SCRIPTNAME%"
set "CONFIG=%HERE%%CONFIGNAME%"

if /i "%~1"=="/diagnose"   set "PSARGS=-Diagnose"
if /i "%~1"=="/packages"   set "PSARGS=-ListPackages"
if /i "%~1"=="/check"      set "PSARGS=-CheckDriverPackage"
if /i "%~1"=="/driveronly" set "PSARGS=-InstallDriverOnly"
if /i "%~1"=="/drivers"    set "PSARGS=-ListLocalDrivers"
if /i "%~1"=="/show"       set "PSARGS=-ShowConfig"
if /i "%~1"=="/detect"     set "PSARGS=-Detect"
if /i "%~1"=="/uninstall"  set "PSARGS=-Uninstall"
if not "%~2"=="" set "PKGARG=-DriverPackage '%~2'"

echo Launcher build 20260818-2005
echo Engine : %SCRIPTNAME%
echo Config : %CONFIGNAME%
echo.
echo If a User Account Control prompt appears, choose Yes.
echo.

powershell.exe -NoProfile -ExecutionPolicy Bypass -Command ^
 "Get-ChildItem -LiteralPath '%HERE%' -Recurse -File -Include *.ps1,*.json,*.cmd,*.inf,*.cat,*.cab,*.dll,*.sys,*.gpd,*.xml | Unblock-File -ErrorAction SilentlyContinue; & '%SCRIPT%' -ConfigPath '%CONFIG%' %PSARGS% %PKGARG%"

set RC=%ERRORLEVEL%
echo.
if "%RC%"=="0" (
    echo [ OK ] Done. Exit code 0.
) else (
    echo [ERR ] Failed with exit code %RC%.
    echo        1 = generic error        2 = not elevated
    echo        3 = printer unreachable  4 = local driver policy/install failure
    echo        5 = port failure         6 = queue failure
    echo        7 = printer.json invalid 8 = package missing or incomplete
    echo        9 = package selection failed, run /diagnose
)
echo        Log file is in this folder: %HERE%

echo.
pause
endlocal
exit /b %RC%
