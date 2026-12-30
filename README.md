# Machine Key Fleet Audit

Read-only tooling for the ASP.NET `machineKey` element across an IIS fleet: a probe that reports every key's state as hashes and words, an inspection runbook that baselines and drifts each server, a cloud dispatcher that fans the inspection out to one hybrid runbook worker group per server, and the workbook queries that read the results.

This is the public build of the tooling behind a December 2026 sweep of 119 IIS servers against Microsoft's published list of 3,711 known key pairs. The sweep found no disclosed pair in use and four servers with application-level static pairs. The Field Note is at <https://pshumov.dev/blog/machine-key-fleet-audit/>.

Nothing here writes a key. The probe and the inspection runbook read configuration and emit hashes and state words. Rotation is a separate step that is not in this repository.

## What the probe reports

`MachineKeyProbe.ps1` runs on one IIS server and prints lines. It reads the `machineKey` element in both .NET Framework root `web.config` files and in `machine.config`, enumerates site and application roots from `applicationHost.config` with no recursive directory walk, reads each application root's `web.config`, counts the application pools by identity and profile setting, and reads the rotation marker from the registry. Literal key values never leave the host. Each key is reported as the SHA-256 of its uppercased UTF-8 bytes, so a published pair can be matched by hash centrally.

| Line | Meaning |
|---|---|
| `W3SVC\|Running` | The IIS service state, or `ABSENT` when the query cannot run. |
| `ROOTFramework64\|<state>` | The 64-bit root `web.config` state: `NOKEY`, `AUTOGEN`, `ABSENT`, `UNREADABLE`, `PARSEFAIL`, or `EXPLICIT\|validation/decryption\|vk=<hash>\|dk=<hash>`. |
| `MCFGFramework64\|<state>` | The same for the 64-bit `machine.config`, which overrides the root `web.config`. |
| `MARKER\|<value>` | The rotation marker in the registry, or `NONE`. |
| `POOLS\|total\|lup=n\|customid=n` | Application pools total, with a loaded user profile, with a custom identity. |
| `OVR\|site\|/app\|vk=<hash>\|dk=<hash>` | An application-level `machineKey` with a literal key, or `OVR\|NONE`. At most 40 lines, then `OVR\|TRUNCATED\|total=n`. |
| `OVRSKIP\|site\|/app\|<reason>` | An application root the probe did not read: `UNRESOLVED` (an environment variable the probe cannot expand), `UNC`, `NOTFOUND`, `UNREADABLE` or `PARSEFAIL`. |
| `ROOTS\|total\|read=n\|skipped=n` | Application roots enumerated, read and skipped. |
| `DONE` | The probe completed. |

`AutoGenerate` and `AutoGenerate,IsolateApps` are declarations that the runtime should generate a key, so they are reported as `AUTOGEN` with no hash.

## Files

| File | Purpose |
|---|---|
| `MachineKeyProbe.ps1` | On-box read-only probe. PowerShell 5.1 compatible. |
| `MK-Inspect.ps1` | On-box inspection runbook for hybrid workers: reads the full key state, writes a baseline file, reports drift against the previous run, emits one JSON record. |
| `MK-Report-Fleet.ps1` | Cloud dispatcher runbook: lists the worker groups, starts one inspection job per group in batches, polls to completion, collects each job's record and posts the records to a Log Analytics custom table through a data collection endpoint. |
| `queries/machine-keys.kql` | Workbook queries: dispositions with one vote per host, drift after the latest-record step, roster-driven coverage gaps, ingestion health. |
| `tests/` | Two fixture suites, 33 checks: the probe against synthetic configuration files, and the dispatcher's REST helper against a local server that answers 429 and 403. `run-all.ps1` runs both. |

## Quick start

Run the probe on one server, report-only, and read the lines:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\MachineKeyProbe.ps1
```

Pass `-WinDir` when the Windows directory is not `%SystemRoot%`, and `-MarkerPath` and `-MarkerValue` when the rotation marker lives somewhere other than `HKLM:\SOFTWARE\MachineKeyRotation`.

To compare against the published list, collect the `EXPLICIT` and `OVR` hashes centrally and match them against SHA-256 digests of the list's uppercased key strings. The list is at <https://github.com/microsoft/mstic/blob/master/RapidReleaseTI/MachineKeys.csv>.

The inspection runbook is meant to run as a hybrid runbook worker job. It writes its baseline to `C:\ProgramData\MachineKeyRotation\baseline.json` by default; pass `-BaselinePath` to place it elsewhere. The dispatcher takes the Azure Automation account and the ingestion endpoint as parameters and holds no defaults:

```powershell
.\MK-Report-Fleet.ps1 -SubscriptionId <guid> -ResourceGroup <name> -AccountName <name> `
  -GroupPrefix 'server-' -DceEndpoint 'https://<your-endpoint>' -DcrImmutableId 'dcr-<id>' -Stream 'Custom-MachineKeys'
```

The dispatcher follows the group list's continuation link to the end, because the API paginates at around 100 results. It exits if another dispatcher run is already in progress. It starts jobs in batches of 20 with a 30-second pause, retries a 429 once after the server's retry delay and records a second failure as not started. Output appears only at the summary, so a job that looks stuck is usually polling. The poll deadline defaults to 90 minutes, because a 119-group dispatch takes 30 to 50 or more minutes end to end.

Every group that produced no inspection record gets one `FleetStatus` row in the table: `NOT_STARTED-<reason>`, `FAILED`, `TIMEOUT`, `POLL_ERROR` or `UNPARSED`, with the host derived from the group name by removing the group prefix. The coverage query treats `Inspect` and `FleetStatus` rows alike, so a missing server appears as a gap with its job state instead of vanishing.

## Tests

```powershell
pwsh -NoProfile -File tests/run-all.ps1
```

Last result: 33 of 33 checks pass (PowerShell 7.7 on Linux). The probe suite loads the probe's functions, checks the hash rule against a known vector, checks every state word against synthetic configuration files including an unreadable and a malformed one, then runs the whole probe against fixture trees: one with three application pools, one application-level override, an unresolvable environment variable and a UNC path, and one with 45 overrides to prove the truncation marker. The dispatcher suite starts a local HTTP server and checks that a 429 carries its `Retry-After` value and body, and that a 403 carries its body, on both PowerShell editions. The fixtures use synthetic keys; the expected digests ship with them. CI runs both suites on `windows-latest` and `ubuntu-latest`.

The dispatcher is parser-checked only. It needs an Azure Automation account to do anything.

## Differences from the deployed build

The deployed dispatcher lists groups without a record in its summary and posts one fleet summary row; this build also posts the per-group `FleetStatus` rows the coverage grid is designed around. The deployed probe reports an unreadable `web.config` as `NOKEY`; this build reports `UNREADABLE` and lists every application root it could not read. The deployed inspection derives its disposition from the two root `web.config` files; this build also weighs `machine.config`, which overrides them, and records the IIS state instead of writing a zeroed pool census into the baseline. The dispatcher's error handling here reads the response body and `Retry-After` on both Windows PowerShell 5.1 and PowerShell 7. The overlap guard here pages the running-jobs list and ignores the current job.

## Known limits

- The inspection reports dispositions and counts, not fingerprints. Substituting one explicit key pair for another leaves the disposition unchanged and the drift count at zero.
- Drift is reported once. The baseline is rewritten each run, so a drift record that fails to post is lost for that run.
- Coverage is only as good as the roster. The workbook reads the server list from an Azure Resource Graph query, not from the posted records, so the roster has to be maintained.
- The dispatcher lists groups by a prefix. One group per server keeps one job per server deterministic.
- A worker extension on a server that reaches Azure only through a web proxy fails registration with a socket error, because the extension ignores the agent's proxy setting. The fix is the .NET Framework `machine.config` `defaultProxy` element on both the 64-bit and 32-bit files, applied inside a change window, followed by deleting and recreating the extension.

## License

MIT. Not affiliated with Microsoft.
