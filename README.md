# PrinterDeploy

One-click network printer binding for Windows 11 clients. A user double-clicks a `.cmd`
file, approves one UAC prompt, and the workstation ends up with the correct print driver
(installed from a local driver package, never from Windows Update) bound to a Standard
TCP/IP port pointing at a known printer IP.

Built for a campus environment where the users and the printers sit on the same subnet
and the printer IP is known in advance.

## Why

The GUI route (Settings > Bluetooth & devices > Printers & scanners > Add manually >
Add a printer using a TCP/IP address or hostname > pick a driver) is slow, error prone
and impossible to hand to a non-technical user. This package reduces it to one
double-click, is idempotent, and writes an auditable log next to itself.

## Repository layout

```
PrinterDeploy/
  Install-Printer_<build>.cmd          launcher, the only file a user touches
  Install-CampusPrinter_<build>.ps1    engine, never edited in the field
  printer_<build>.json                 the only file an admin edits
  Driver/
    HP-ip-upd-pcl6-x64-6.7.0.23989/    complete vendor package, original folder name
      hpcu225u.inf, hpcu225u.cab, hpcu225u.cat, ...
    <next vendor package>/
  <queue>_<timestamp>.log              produced at runtime, next to the scripts
```

File names carry a build stamp (`yyyyMMdd-HHmm`). The launcher automatically picks the
newest `Install-CampusPrinter*.ps1` and the newest `printer*.json` in its folder, so
dropping in a new build needs no path edits and older builds can stay as backups.

## Requirements

- Windows 11 (tested on 10.0.26200) with Windows PowerShell 5.1
- Administrator rights, obtained through the launcher's UAC prompt or by running as SYSTEM
- The complete vendor driver package on disk (INF plus its CAT, CAB and DLL files)
- All script and config files kept ASCII only. Windows PowerShell 5.1 misreads BOM-less
  non-ASCII scripts as ANSI, which produces a cascade of parser errors

## Usage

```cmd
Install-Printer_<build>.cmd              install the driver, then bind the printer
Install-Printer_<build>.cmd /diagnose    dump folders, INF files and parse results
Install-Printer_<build>.cmd /packages    list the vendor packages under Driver\
Install-Printer_<build>.cmd /check       validate the selected package only
Install-Printer_<build>.cmd /driveronly  install the local driver, touch nothing else
Install-Printer_<build>.cmd /drivers     list model names declared by each package
Install-Printer_<build>.cmd /show        show the parsed config and selected package
Install-Printer_<build>.cmd /detect      exit 0 when already bound correctly
Install-Printer_<build>.cmd /uninstall   remove the queue and its port
```

An optional second argument overrides the package for a single run:

```cmd
Install-Printer_<build>.cmd /check "HP-ip-upd-pcl6-*"
```

Running the PowerShell engine directly uses normal parameters instead of slashes:
`-Diagnose`, `-ListPackages`, `-CheckDriverPackage`, `-InstallDriverOnly`,
`-ListLocalDrivers`, `-ShowConfig`, `-Detect`, `-Uninstall`, `-ConfigPath`,
`-LogFolder`, `-DriverPackage`.

## Configuration

Only `printer_<build>.json` is edited. Minimum viable config:

```json
{
  "PrinterIP": "172.26.122.216",
  "PrinterName": "MPU-A302-HP-M404",
  "DriverFolder": "Driver",
  "DriverPackage": "HP-ip-upd-pcl6-x64-6.7.0.23989",
  "DriverName": "",
  "DriverNameMatch": "PCL 6"
}
```

| Key | Default | Meaning |
| --- | --- | --- |
| `PrinterIP` | required | Printer IP address |
| `PrinterName` | required | Queue name shown to the user, no `\` `,` `!` |
| `DriverFolder` | `Driver` | Root holding one sub-folder per vendor package |
| `DriverPackage` | empty | Sub-folder to use, wildcards allowed. Empty picks the only package present |
| `DriverName` | empty | Leave empty; the model name is parsed out of the INF |
| `DriverNameMatch` | empty | Preference filter when an INF declares several models, e.g. `PCL 6`, `PS`, `V4` |
| `InfFile` | empty | Pin a single INF instead of scanning the package |
| `StrictLocal` | `true` | Refuse any driver that cannot be traced to the local package |
| `PrinterClassInfOnly` | `true` | Use only `Class=Printer` INF files, ignoring bus and port-monitor INFs |
| `ForceStage` | `false` | Re-run pnputil and re-register even when already correct |
| `ReplaceForeignDriver` | `false` | Unregister a same-named driver from another package first |
| `PortName` | empty | Empty uses the IP itself as the port name |
| `TcpPort` | `9100` | RAW printing port |
| `Protocol` | `RAW` | `RAW` or `LPR` (LPR probes 515 and uses `LprQueueName`) |
| `SetDefault` | `false` | Set as the running user's default printer, skipped under SYSTEM |
| `DisableSnmp` | `false` | Turn off SNMP status polling on the port |
| `FailIfUnreachable` | `false` | Abort with exit 3 instead of creating settings for an unreachable printer |
| `LogFolder` | empty | Empty writes the log next to the script |

Keys prefixed with `_help_` are documentation only and are ignored by the engine.

## How it works

Phase 1, driver:

1. Discover every sub-folder of `Driver/` that contains at least one INF, parse each INF
   for class, provider, version, catalog file, source file list and model names
2. Select one package via `DriverPackage`, `InfFile`, or automatically when only one exists
3. Preflight the package: catalog present and Authenticode valid, source files either
   loose on disk or inside a cabinet
4. `pnputil /add-driver <local inf> /install` stages the package into the DriverStore
5. Map the original INF name to its published `oemNN.inf` via `pnputil /enum-drivers`
6. `Add-PrinterDriver -Name <model from INF> -InfPath C:\Windows\INF\oemNN.inf`
7. Verify the registered driver's `InfPath` belongs to the staged package. Under
   `StrictLocal` a driver that cannot be traced this way is refused with exit 4

Phase 2, binding:

1. Probe TCP 9100 (or 515 for LPR) on the target IP
2. Create the Standard TCP/IP port, or correct `HostName` / `IPAddress` / `PortNumber` in
   the registry and restart the spooler when an existing port points somewhere else
3. Create the queue, or rebind and re-driver an existing queue with the same name
4. Optionally set it as the default printer
5. Log a single `RESULT` line with queue, driver, package, port, address and status

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Success |
| 1 | Unhandled error, see the stack trace in the log |
| 2 | Administrator rights not obtained |
| 3 | Printer unreachable and `FailIfUnreachable` is true |
| 4 | Driver staging, registration or local-origin policy failure |
| 5 | Port creation failure |
| 6 | Queue creation or rebind failure |
| 7 | `printer.json` missing or invalid |
| 8 | Driver package missing or incomplete |
| 9 | Driver package selection failed or ambiguous |

## Logging

A PowerShell transcript is written to `<PrinterName>_<yyyyMMdd-HHmmss>.log` in the script
folder (`driver_<timestamp>.log` for `/driveronly`). If that folder is read-only the log
falls back to `%TEMP%` and says so. Useful lines:

```
Selected package 'HP-ip-upd-pcl6-x64-6.7.0.23989' (1 usable INF of 12 found)
catalog hpcu225u.cat signed by CN=Microsoft Windows Hardware Compatibility Publisher
DriverStore: hpcu225u.inf -> oem52.inf (provider 'HP', class 'Printer')
DRIVER READY package='HP-ip-upd-pcl6-x64-6.7.0.23989' name='HP Universal Printing PCL 6' fromLocalPackage=True
RESULT queue='MPU-A302-HP-M404' driver='HP Universal Printing PCL 6' port='172.26.122.216' address=172.26.122.216:9100 status=Normal
```

## Mass deployment

Intune Win32 app, package the whole folder with `IntuneWinAppUtil.exe`, install behaviour
System:

```
Install:   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Install-CampusPrinter_<build>.ps1
Uninstall: powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Install-CampusPrinter_<build>.ps1 -Uninstall
Detection: powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Install-CampusPrinter_<build>.ps1 -Detect
```

`-Detect` returns 0 only when the queue exists and its port really points at the
configured IP, so a printer someone re-pointed elsewhere is detected as not installed and
gets repaired on the next evaluation. GPO computer startup scripts, PDQ and PsExec work
too; add `-NoElevate` when already running as SYSTEM.

Two constraints worth knowing:

- Non-administrators cannot install print drivers since the PrintNightmare mitigations,
  so driver staging needs UAC elevation or a SYSTEM context. Do not relax
  `RestrictDriverInstallationToAdministrators` for this
- The default printer is a per-user setting, so `SetDefault` is skipped under SYSTEM. Use
  a user logon script if the default must be set

## Adding another vendor package

1. Copy the extracted vendor folder into `Driver/`, keeping its original name
2. `Install-Printer_<build>.cmd /packages` to confirm it is discovered
3. `Install-Printer_<build>.cmd /drivers` to see the model names it declares
4. Copy `printer_<build>.json`, set `PrinterIP`, `PrinterName`, `DriverPackage` and, if the
   INF declares both PCL and PostScript models, `DriverNameMatch`
5. `Install-Printer_<build>.cmd /check` then `/driveronly` then a full run

If a package ships only an INF without its CAT, CAB and DLL files, staging fails with
"the system cannot find the file specified". Export a complete package from a machine that
already has the driver with `pnputil /export-driver oemNN.inf <folder>`.

## Troubleshooting

| Symptom | Cause | Fix |
| --- | --- | --- |
| `is not digitally signed` / `cannot be loaded` | Execution policy is AllSigned or RemoteSigned and the file carries the mark of the web | Use the `.cmd` launcher, which unblocks the folder and runs with `-ExecutionPolicy Bypass`. Per-process policy resets when the window closes, and Group Policy cannot be overridden by `Set-ExecutionPolicy` |
| Cascade of `Unexpected token` / `Missing closing '}'` | Non-ASCII characters in a BOM-less script read as ANSI by PowerShell 5.1 | Keep files ASCII, or save as UTF-8 with BOM |
| Exit 4, `The specified driver does not exist in the driver store` | `DriverName` was set to an INF file name instead of a model name | Leave `DriverName` empty and let the engine parse the INF |
| Exit 9, packages listed but "no usable package" | Older builds unrolled a single-element array so `.Count` was empty | Use build 20260819-0925 or newer |
| Printer shows offline but prints | SNMP status polling blocked by an ACL | Set `"DisableSnmp": true` |
| Port cannot be deleted | A queue still references it, or a job is stuck | Remove or rebind the queue first; the engine restarts the spooler and retries automatically |
| `Added driver packages: 0` with `Already exists in the system` | The same package version is already in the DriverStore | Expected. To prove a clean install, run `pnputil /delete-driver oemNN.inf /uninstall /force` first, or test on a clean machine |

Do not enable Windows protected print mode on machines using this package: after a reboot
it removes all non-IPP drivers and Standard TCP/IP ports, and the change is irreversible.

## Build history

| Build | Change |
| --- | --- |
| 20260819-0940 | Driver-origin check understands the DriverStore FileRepository path, so no false "came from another package" warning and no needless re-registration; fixed a blank usable-INF counter |
| 20260819-0925 | Fixed single-element array unrolling that made package discovery report zero packages |
| 20260818-2005 | Multi-encoding INF reading, no silent parse failures, `/diagnose` |
| 20260818-1952 | Timestamped file names, launcher auto-selects the newest engine and config |
| 20260818-1946 | One vendor package per sub-folder under `Driver/`, `DriverPackage` selector |
| 20260818-1941 | Strict local driver policy with staging verification |
| 20260818-1903 | Log written next to the script instead of `%ProgramData%` |
| 20260818-1902 | Model name parsed from the INF, `DriverName` no longer required |
| 20260818-1857 | Driver always installed from the bundled package |
| 20260818-1841 | Configuration moved out of the script into `printer.json` |
```
