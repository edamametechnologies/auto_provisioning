# EDAMAME Security app: managed configuration

Requires **EDAMAME >= 2.0.2** on macOS and Windows. On Linux the app is a GUI
for the posture service: configure `/etc/edamame_posture.conf` instead
([linux-fleet.md](linux-fleet.md)). iOS and Android are not covered yet.

| Setting | Linux | macOS / Windows (>= 2.0.2) |
|---|---|---|
| Silent install | yes (APT) | yes (`installer -pkg`, bundle `/quiet`) |
| Helper Full Disk Access (macOS) | n/a | yes, PPPC profile ([profiles/macos](../profiles/macos/edamame-pppc-login-items.mobileconfig)) |
| Hub user / domain / PIN | `/etc/edamame_posture.conf` | policy + secrets file |
| EDAMAME Portal key / own LLM | same file | policy + secrets file |
| Protection on (Assistant + detectors) | `agentic_mode` | policy |
| Network monitoring consent | n/a (service configuration) | policy |
| Lock settings against user changes | root-only file | policy `Lock*` keys |

## Where the app reads it

| OS | Non-secret keys | Secrets (Hub PIN, LLM / Portal key) |
|---|---|---|
| macOS | Configuration profile, preference domain `com.edamametechnologies.edamame` (the app's bundle identifier), device or user scope. Only profile-delivered (forced) values count | `/Library/Application Support/EDAMAME/Managed/secrets.json`, owner `root`, mode `0600` (refused otherwise), read by the EDAMAME Helper |
| Windows | `HKLM\SOFTWARE\Policies\EDAMAME\EDAMAME Security` (GPO, [ADMX](../profiles/windows/admx), Intune ADMX import or registry) | `%ProgramData%\EDAMAME\Managed\secrets.json`, ACL SYSTEM + Administrators only (set it yourself; the app does not inspect the ACL), read by the EDAMAME Helper service |

Secrets never go in the profile or the policy key: managed preferences and
`HKLM\SOFTWARE\Policies` are readable by every local user. The helper runs as
root / SYSTEM, reads the file and hands it to the app over its authenticated
local channel. Without the helper (not installed, not running, Store build
without it) the status says `secrets: unavailable` and the secret-bearing
settings wait; nothing reads as "no secrets".

Templates: [profiles/macos/edamame-managed-settings.mobileconfig](../profiles/macos/edamame-managed-settings.mobileconfig),
[profiles/windows/edamame-managed-settings.reg](../profiles/windows/edamame-managed-settings.reg),
[profiles/windows/admx](../profiles/windows/admx).

## Keys

| Key | Type | Meaning |
|---|---|---|
| `OrganizationName` | string | Shown as "Managed by <org>" in the app and its notice |
| `HubEmail` | string | Hub account `user@domain`; accepts MDM variables (Jamf / Kandji `$EMAIL`, Intune `{{mail}}`, NinjaOne `${device.owner.email}` in macOS custom profiles). A value still holding `$`, `{{` or `%` is rejected |
| `HubEmailSource` | `policy` / `upn` | Windows: `upn` enrolls with the signed-in user's user principal name (Entra ID / AD) |
| `LockHubEnrollment` | bool | The user cannot change or disconnect the Hub account |
| `LLMProvider` | `portal` / `claude` / `openai` / `ollama` / `mistral` / `none` | The model the Assistant and detection adjudication use. `mistral` needs EDAMAME Security 2.3.4 or later; an earlier version reports the value as an error and leaves the AI configuration as it is |
| `LLMModel` | string | Claude / OpenAI / Ollama / Mistral model (Mistral: an id the key can call; without one, `mistral-medium-latest`). Ignored for `portal`. A new provider or model resets the reasoning level to the model's default |
| `LLMBaseURL` | string | `https://` or `http://` (Ollama, compatible APIs). Ignored for `mistral`: its key goes to Mistral's API only |
| `LockLLM` | bool | The user cannot change the values the policy sets (provider, model, base URL, and the key when the secrets file carries one). Notification settings stay the user's |
| `ProtectionEnabled` | bool | Turns the protection switch on (or off): the Assistant, attack pattern detection and intent divergence detection |
| `AssistantLevel` | `review` / `auto` | The Assistant's level |
| `AgentKillSwitchPolicy` | `off` / `warn` / `enforce` / `quarantine` | The agent kill switch for the AI policy: what the app does with an AI agent that the organization's AI allow list (set in the Hub) does not permit on the device. `off`: nothing. `warn`: the user is told what would be stopped; nothing is stopped. `enforce`: the user is given a notice, then the agent's programs are stopped, and again each time it starts, until the cause is fixed. `quarantine`: as `enforce`, and the agent's own programs are locked, so that it cannot be started, until the cause is fixed. Needs EDAMAME Security 2.4.1 or later, protection on and the helper; an earlier version ignores the key. `quarantine` needs 2.4.2 or later on every device the profile reaches: 2.4.1 reports the value as an error and sets nothing. Any other value is reported and sets nothing |
| `AgentKillSwitchAttacks` | `off` / `warn` / `enforce` | The agent kill switch for attacks: what the app does with an AI agent that shows a confirmed critical attack pattern. `off`: nothing. `warn`: the user is told what would be stopped; nothing is stopped. `enforce`: that run of the agent is stopped, at once or, when stopping it closes the application it runs in, after the same notice; the user can start it again. Needs EDAMAME Security 2.4.1 or later, protection on with attack pattern detection and an AI model, and the helper; an earlier version ignores the key. Any other value is reported and sets nothing |
| `LockProtection` | bool | The user cannot change protection, the Assistant level or an agent kill switch trigger the policy sets away from the policy, nor let an agent the AI policy blocks run again |
| `NetworkMonitoringConsent` | bool | The organization consents to LAN scanning on the user's behalf, on every network the device joins |
| `ShareAIFailureDetails` | bool | `true`: AI failure details are added to score reports; `false`: never. The user cannot change a set value |
| `CaptureEnabled` | bool | Starts / stops network session capture (needs the helper) |
| `FileMonitorEnabled` | bool | Starts / stops file event monitoring (needs the helper) |
| `LanAutoScan` | bool | Turns automatic LAN scanning on / off (2.0.5). It scans only the networks with LAN consent: the user's, or `NetworkMonitoringConsent` |
| `LockMonitoring` | bool | The user cannot change capture / file monitoring / LAN auto-scan away from the policy; turning protection off leaves them running |
| `HideAISettings` | bool | Hides the model connection section of Config > AI |
| `UpdateChannel` | `stable` / `beta` | The versions the app offers the device: released versions only, or beta versions too. Needs EDAMAME Security 2.4.0 or later; an earlier version ignores the key. While it is set, the user cannot change it (there is no separate lock key); any other value keeps the device on `stable` and is reported. It applies to the app installed from the EDAMAME download (PKG, bundle), not to a store build |

Booleans: plist `<true/>` / `<false/>`, registry `REG_DWORD` 0 / 1, or the
strings `true` / `false` / `1` / `0`. A lock without the value it locks is
ignored and reported.

### Secrets file

```json
{
  "hub_pin": "123456",
  "llm_api_key": "edm_... or sk-...",
  "hub_enrollment_token": null
}
```

Every field is optional; unknown fields are an error (a typo would otherwise
drop a secret silently). `llm_api_key` is the EDAMAME Portal API key when
`LLMProvider` is `portal`, else the provider's API key. `hub_enrollment_token`
is reserved for Hub enrollment tokens (not used yet; the Hub PIN is per user,
so a device-wide file fits one user per device). The app keeps what it
applied: the LLM key in its OS secret store (Keychain on macOS, DPAPI on
Windows), the Hub PIN in its per-user settings. You may remove the file after
enrollment, but then a rotated secret can no longer be re-applied.

macOS:

```sh
sudo install -d -o root -g wheel -m 0755 "/Library/Application Support/EDAMAME/Managed"
sudo install -o root -g wheel -m 0600 secrets.json "/Library/Application Support/EDAMAME/Managed/secrets.json"
```

Windows (elevated PowerShell):

```powershell
$dirs = "$env:ProgramData\EDAMAME", "$env:ProgramData\EDAMAME\Managed"
foreach ($dir in $dirs) {
    New-Item -ItemType Directory -Force $dir | Out-Null
    # SYSTEM and Administrators only
    icacls $dir /inheritance:r /grant:r "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F"
}
Get-Item -Force $dirs | Format-List FullName, LinkType, @{ n = 'Owner'; e = { (Get-Acl $_.FullName).Owner } }
```

Both folders must show SYSTEM, Administrators or one of your administrators as
`Owner` and no `LinkType`; otherwise see
[security.md](security.md#files-and-permissions) first. Then:

```powershell
Copy-Item secrets.json "$env:ProgramData\EDAMAME\Managed\secrets.json"
```

## When settings apply, and who wins

- The app applies the policy about 5 seconds after it starts, every 15
  minutes, and when the helper becomes available; Config > Info has an
  "Apply again" button. No restart is needed after a profile or GPO change.
- **Locked** values are enforced: re-applied whenever they drift, and the
  app (and any local program calling its interface) is refused a change.
- **Unlocked** values are defaults: applied the first time and whenever the
  organization changes them; a user change in between is kept.
- **Removed** keys: the last applied value stays, the lock is released.
  `UpdateChannel` is the exception: the user's own choice applies again
  (stable unless the user asked for beta versions). So are
  `AgentKillSwitchPolicy` and `AgentKillSwitchAttacks`: a trigger the
  organization stops setting returns to the mode the user had chosen
  (`off` unless the user chose another).
- Problems (invalid key, secrets file refused, Hub refused the PIN) are listed
  in Config > Info and raise one notification.

## What the user sees

Organization consent does not remove the duty to inform the user. When the
organization turns something on (Hub enrollment, a model, protection, network
monitoring consent, AI failure sharing, capture / file monitoring), the app
shows once a notice "This device is managed by <org>" listing each item, and
whether it is locked, with a link to the privacy policy; the user
acknowledges it. The notice is shown again when the list changes, and stays
available from the "Managed configuration" card in Config > Info. Locked
controls are disabled with a "Set by <org>" explanation.

With an agent kill switch trigger on `enforce`, the user is notified before
an agent is stopped for the AI policy: the notification names the agent and
the reason, gives the time left to save work, and says so when stopping the
agent closes the whole application it runs in. The user is notified again
after each stop. On `warn`, the user is notified of what would have been
stopped. Stops are listed in Security > History, and Config > AI shows the
agents concerned and why. An agent is not kept from starting: it is stopped
shortly after it starts.

On `quarantine` (the AI policy only) the agent's own programs are also
locked once the agent is stopped: starting it fails with "permission denied"
or "access is denied". A runtime other programs share, a shell or a program
of the system is never locked. The programs are looked at every 30 seconds
and locked again when they were unlocked by hand or replaced by an update;
the user is told, and an administrator of the computer can undo it for that
long only. They get back the permissions they had when the device complies
with the policy, the agent is allowed again, the trigger is set to another
value, protection is turned off, or EDAMAME is uninstalled. Config > AI says
for each agent whether it is in quarantine, and why when it is not in force.

On macOS the lock of an application the user has opened needs Full Disk
Access for the EDAMAME Helper: deploy the
[privacy profile](../profiles/macos/edamame-pppc-login-items.mobileconfig)
with it. Without it macOS refuses the lock, Config > AI says so, and the agent
is stopped each time it starts, as on `enforce`.

`enforce` stops an agent only on a system where EDAMAME has measured the stop
of that agent on real installs. For another agent or system it behaves as
`warn` and Config > AI says so. The list of measured agents and systems is
part of the settings EDAMAME publishes and grows without an update of the
app; the release notes give it at each release. The quarantine has a list of
its own: where it was not measured, `quarantine` does what `enforce` does. An agent that runs as root or
SYSTEM is not stopped.

Analytics and crash-report preferences stay the user's. In France and
Germany, employee monitoring tools also involve the CSE / works council:
check with your data protection officer before enabling
`NetworkMonitoringConsent`.

## Checking

```sh
edamame_cli rpc get_managed_configuration_status --pretty
```

reports the source, the managed keys, the locks, `secrets_status` and the
problems (never a secret).
