# NinjaOne

Written from NinjaOne's public documentation (December 2026; the pages are
linked below) and **not tested in a NinjaOne tenant**: try it on one device
per operating system before you widen the scope. Menu names are those of the
NinjaOne documentation.

## What the NinjaOne agent does, and what needs NinjaOne MDM

| | NinjaOne agent alone | Needs NinjaOne MDM enrollment |
|---|---|---|
| Posture on Windows and Linux: install, Hub enrollment, LLM, updates | yes | no |
| Posture on macOS: install, Hub enrollment, LLM, updates | yes | only for the profile below |
| App + Helper on Windows: install, managed settings, secrets file | yes | no |
| App + Helper on macOS: install, updates | yes | no |
| App managed settings on macOS (Hub account, LLM, protection, locks) | **no** | yes: a configuration profile |
| Full Disk Access and managed login items on macOS | **no**: by hand on each Mac | yes: a configuration profile |

A Mac is in NinjaOne MDM when it was
[enrolled](https://www.ninjaone.com/docs/mdm/apple-macos-enrollment-and-policies/manage-macos-devices-mdm/),
with the enrollment profile or through Automated Device Enrollment; the
NinjaOne agent alone does not enroll it. A device has
[one MDM](https://www.ninjaone.com/docs/mdm/ninjaone-mobile-device-management-mdm-faq/):
if another one manages your Macs, deploy the two profiles from it and use
NinjaOne for the scripts.

Install Posture **or** the app on a macOS or Windows device, not both
([why](../configuration-reference.md#one-edamame-core-per-host)).

## 1. Custom fields

The settings are NinjaOne custom fields. Two are secrets and use the
**Secure** type, which NinjaOne
[encrypts](https://www.ninjaone.com/docs/custom-fields/custom-fields-faq/)
and serves
[only to scripts it runs from the Automation Library](https://www.ninjaone.com/docs/endpoint-management/scripting-and-automation/command-line-interface-cli/cli-custom-fields-documentation-scripting/),
not to a terminal on the device.

| Name | Type | Value |
|---|---|---|
| `edamameuser` | Text | Hub account, `user@example.com` |
| `edamamepin` | **Secure** | Hub PIN of that account |
| `edamamellmprovider` | Text | `portal`, `claude`, `openai`, `ollama` or `none`. `mistral` exists for the app only, as `LLMProvider` in its policy |
| `edamamellmkey` | **Secure** | Portal API key or provider API key |
| `edamamellmmodel` | Text | model, for `claude`, `openai`, `ollama` |
| `edamamellmbaseurl` | Text | Ollama URL or API base URL |
| `edamameagenticmode` | Text | `analyze`, `auto` or `disabled` |
| `edamamedeviceid` | Text | optional device id suffix (CI runners) |
| `edamameversion` | Text | `latest`, or an exact version such as `2.3.6`. Linux: the package repository holds the current release only; a device that has an earlier exact version keeps it |

Create `edamameversion` and the ones you use. The script stops when it does
not find `edamameversion` (exit code 9): a field that was renamed, or that
automations may no longer read, must not install another version than yours.

1. **Administration > Devices > Device Custom Fields**, **+ Add custom
   field**, choose the type
   ([NinjaOne's article](https://www.ninjaone.com/docs/custom-fields/creating-custom-fields/)).
2. **Label**: the name of the table. NinjaOne fills in **Name** from the
   label; check that it is exactly the name of the table, because the scripts
   read the field by it.
3. **Inheritance**: select where you want to set the value (device, end user,
   location, organization). A device reads
   [the closest value](https://www.ninjaone.com/docs/endpoint-management/scripting-and-automation/command-line-interface-cli/cli-supported-fields-functionality/):
   its own, then its assigned user's, its location's, its organization's.
4. **Permissions**: **Automations** = Read Only; **API** = None; technicians =
   None, or only the roles that maintain the values.
5. For the two Secure fields, leave the complexity rules of **Advanced
   Settings** off (a PIN has digits only). For a provider key longer than 200
   characters, raise the
   [maximum length](https://www.ninjaone.com/docs/custom-fields/custom-field-types-functionality/)
   there (up to 10,000), and test it on one device: NinjaOne's scripting
   article mentions 200 only.
6. Select **Add custom field to default tab**. A device field is on the
   **Custom** tab of the device without it; on the organization, the location
   and the end user a field shows only once it is on a tab, with this checkbox
   or later with
   [**Edit custom tabs**](https://www.ninjaone.com/docs/custom-fields/mapping-custom-fields-to-dashboard/).

Then enter the values in the **Custom** tab of the organization, the location,
the end user or the device.

- **Servers and CI**: one Hub user per fleet, so set `edamameuser` and
  `edamamepin` on the organization or the location.
- **Desktops with the app**: the PIN belongs to one Hub user, so set it on
  the device, or on the end user assigned to it. NinjaOne does not say
  whether a Secure field inherits like the others: check on one device that
  the script reports `edamamepin: set` (start it with **Run Automation**, and
  read its output in the activities of the device).

What a field **without a value** does (also when it does not exist, except
`edamameversion`):

| Field | Posture on any system, app on Linux | App on macOS and Windows |
|---|---|---|
| `edamameuser`, `edamamepin` | both empty: the Hub enrollment stays. Only one of them empty: exit code 2 | `edamamepin`: the PIN on the device stays. `edamameuser` is not read |
| `edamamedeviceid` | the device id stays | not read |
| `edamamellmprovider` | provider, key, model and base URL stay, and the fields for the last three are not used | nothing: only `none` has an effect |
| `edamamellmkey` | the key stays while the provider is the same. Give a new provider its key in the same change: without it, exit code 2 and nothing changes | the key on the device stays |
| `edamamellmmodel`, `edamamellmbaseurl` | with `edamamellmprovider` set. macOS, Windows: they stay while the provider is the same. Linux: they are removed, except the URL of `ollama` | not read |
| `edamameagenticmode` | with `edamamellmprovider` set: **`analyze`**, on every run. Otherwise the mode stays | not read |
| `edamameversion` | **the latest version is installed** | the same |

A field that **cannot be read** (an error of the NinjaOne agent) stops the
script with exit code 9 before it downloads or changes anything.

To remove what is on a device:

- **The LLM and its key**: set `edamamellmprovider` to `none`. Posture then
  runs in mode `disabled`, whatever `edamameagenticmode` holds. For the app,
  the key is taken out of `secrets.json`; set `LLMProvider` to `none` in its
  policy too, so that it stops using the key it has already applied.
- **The PIN and the key**: `posture uninstall`, or `app uninstall`, which
  deletes `secrets.json`. On macOS the settings the app saved for each user
  stay.

Emptying `edamamepin` or `edamamellmkey` removes nothing, and there is no other
way with these scripts.

## 2. Scripts

NinjaOne has no secret type for script parameters and
[variables](https://www.ninjaone.com/docs/endpoint-management/scripting-and-automation/automation-script-variable-types/),
shows their values in the device's activities, and chooses the environment
name of a variable itself; Secure fields have to be read by the script. So a
small script reads the custom fields and starts the installers of this
repository:
[edamame-ninjaone.sh](../../scripts/ninjaone/edamame-ninjaone.sh) (macOS,
Linux) and
[Invoke-EdamameNinjaOne.ps1](../../scripts/ninjaone/Invoke-EdamameNinjaOne.ps1)
(Windows). It downloads the installer from this repository at a fixed commit,
checks its SHA-256 and runs it. It holds no secret: upload it unmodified.

**Administration > Library > Automation**, **Add automation > New Script**
([NinjaOne's article](https://www.ninjaone.com/docs/endpoint-management/scripting-and-automation/getting-started-automation-scripting/)),
once per operating system:

| Field | Windows | macOS | Linux |
|---|---|---|---|
| Script | `Invoke-EdamameNinjaOne.ps1` | `edamame-ninjaone.sh` | `edamame-ninjaone.sh` |
| Language | PowerShell | ShellScript | ShellScript |
| Operating system | Windows | macOS | Linux |
| Architecture | 64-bit | All | All |
| Run as | System | System | System |
| Script variables | none | none | none |
| Parameters (presets) | `posture install`, `posture uninstall`, `app install`, `app uninstall` | the same | the same |

The [parameters](https://www.ninjaone.com/docs/scripting-and-automation/automation-parameters/)
are positional: the product, then the action. Without parameters the script
installs Posture. **Never put the PIN or the key in a parameter or a script
variable.** Keep the line endings of `edamame-ninjaone.sh` as they are (LF):
NinjaOne does not
[convert them](https://www.ninjaone.com/docs/administration/script-library/).

Network egress: `raw.githubusercontent.com` (the installer script), and the
hosts listed in the [README](../../README.md#prerequisites). The scripts run
as root / SYSTEM and do not see the proxy setting of a user: behind a proxy
the device needs a machine-wide proxy that applies to these accounts too, or
the run stops with exit code 4. Linux needs `curl` or `wget`.

## 3. Posture (Windows, macOS, Linux)

1. macOS: deploy the profile of [section 5](#5-macos-profiles-ninjaone-mdm)
   first, or plan the manual step described there.
2. **Administration > Policies**, open the policy of the devices, then
   **Scheduled Automations > +Add automation**
   ([NinjaOne's article](https://www.ninjaone.com/docs/policies-and-conditions/policies/scheduled-automations-under-policy/)):
   - **Add Automation**: the script, parameters `posture install`, run as
     **System**.
   - **Settings**: a name, and the schedule **Run once immediately**: online
     devices at once, offline devices when they are back, new devices when
     they join the policy.
   - **Notifications**: a notification channel with its severity and priority,
     or a ticketing rule. NinjaOne
     [does not record](https://www.ninjaone.com/docs/endpoint-management/scripting-and-automation/automation-library-faq/)
     a routine run of a scheduled automation unless it is set to notify or to
     create a ticket, so without this you do not see that a run failed.
3. Add a second scheduled automation with the same script and the schedule
   **Daily**, and its **Notifications** too. It applies changed fields,
   installs the version of `edamameversion` and starts a stopped service; a
   run without a change restarts nothing. NinjaOne does not
   [catch up](https://www.ninjaone.com/docs/endpoint-management/ninjaone-endpoint-management-automation-frequently-asked-questions-faq/)
   a scheduled run a device missed while offline; the next day's run does.

To try it on one device first, or to read the output of the script: the action
button of the device, **Run Automation**
([NinjaOne's article](https://www.ninjaone.com/docs/endpoint-management/scripting-and-automation/running-automation-scripts-on-demand/)).

Linux: of the distributions
[NinjaOne's agent](https://www.ninjaone.com/docs/new-to-ninjaone/agent-installation/linux-device-agent-installation/)
lists, EDAMAME has packages for Debian and Ubuntu. On RHEL, Fedora and CentOS
the script stops with exit code 3. `app install` on Linux installs Posture and
its desktop GUI (amd64), with the same fields.

NinjaOne's documentation gives no time limit for a scheduled script. If yours
has one, allow 10 minutes: the script downloads and installs a package.

## 4. App with its Helper

### Windows

1. **Managed settings** (EDAMAME >= 2.0.2). The app reads its policy from
   `HKLM\SOFTWARE\Policies\EDAMAME\EDAMAME Security`. If a Group Policy or
   Intune already manages the devices, use the
   [ADMX](../../profiles/windows/admx) there. Otherwise add a second
   PowerShell script to the Automation Library (Run as **System**, 64-bit)
   with the keys you want, all described in
   [app-configuration.md](../app-configuration.md#keys):

   ```powershell
   # No secret here: every local user can read this registry key.
   $key = 'HKLM:\SOFTWARE\Policies\EDAMAME\EDAMAME Security'
   $values = @{
       OrganizationName  = 'Example Corp'
       HubEmailSource    = 'upn'      # the signed-in Entra ID / AD user
       LockHubEnrollment = 1
       LLMProvider       = 'portal'
       LockLLM           = 1
       ProtectionEnabled = 1
       AssistantLevel    = 'review'
       LockProtection    = 1
       UpdateChannel     = 'stable'   # EDAMAME Security 2.3.6 or later
   }
   if (-not (Test-Path -Path $key)) { New-Item -Path $key -Force | Out-Null }
   foreach ($name in $values.Keys) {
       $type = if ($values[$name] -is [int]) { 'DWord' } else { 'String' }
       New-ItemProperty -Path $key -Name $name -Value $values[$name] -PropertyType $type -Force | Out-Null
   }
   ```

   Devices without an Entra ID / AD user: replace the `HubEmailSource` line
   with `HubEmail = $hubEmail`, and put these lines before `$values`:

   ```powershell
   $hubEmail = [string](Get-NinjaProperty -Name 'edamameuser')
   if ($hubEmail -notmatch '^[^\s@]+@[^\s@]+$') { 'edamameuser holds no Hub account'; exit 1 }
   ```

   A key you take out of the script stays in the registry: remove it with
   `Remove-ItemProperty -Path $key -Name <key>`.
2. **Secrets and installation**: `Invoke-EdamameNinjaOne.ps1` with the
   parameters `app install`. It writes `edamamepin` and `edamamellmkey` to
   `%ProgramData%\EDAMAME\Managed\secrets.json` (SYSTEM and Administrators
   only), then installs the app and the Helper. An empty field keeps the
   secret that is already in the file. The other `edamame...` fields, except
   `edamameversion`, and `edamamellmprovider` when it is `none`, are for
   Posture: the app takes those settings from the policy.
3. Schedule both in the policy as in section 3, the managed settings first:
   several automations of one entry
   [run in the order listed](https://www.ninjaone.com/docs/policies-and-conditions/policies/scheduled-automations-under-policy/).
   With `UpdateChannel` = `beta`, run `app install` once and not daily
   ([why](#7-detection-update-removal)).
4. A new version can need a restart. The script reports it in its output only;
   add NinjaOne's **Reboot Pending**
   [condition](https://www.ninjaone.com/docs/policies-and-conditions/conditions/policy-condition-types-explained/)
   (Windows, macOS, Linux) to the policy to see the devices NinjaOne finds
   waiting for one.

### macOS

With NinjaOne MDM:

1. Deploy both profiles of [section 5](#5-macos-profiles-ninjaone-mdm).
2. `edamame-ninjaone.sh` with the parameters `app install`, scheduled as in
   section 3. It writes `edamamepin` and `edamamellmkey` to
   `/Library/Application Support/EDAMAME/Managed/secrets.json` (`root:wheel`,
   `0600`), then installs the app and the Helper. An empty field keeps the
   secret that is already in the file. With `UpdateChannel` = `beta`, run it
   once and not daily ([why](#7-detection-update-removal)).

Without MDM the same script installs the app and the Helper, but:

- **No managed settings.** The app accepts only values delivered by a
  configuration profile; a script that writes them with `defaults` changes
  nothing. Users enroll in the app and choose their settings there. Leave
  `edamamepin` and `edamamellmkey` empty for these Macs: nothing would read
  the secrets file.
- **Full Disk Access by hand** (section 5).

### Without the scripts

NinjaOne can also install the packages itself with an
[Install Application automation](https://www.ninjaone.com/docs/endpoint-management/scripting-and-automation/install-application-automations/)
(PKG on macOS, EXE on Windows, Run as **System**): `edamame-macos-<ver>.pkg`,
or `edamame-windows-<ver>-setup.exe` with the parameters `/quiet /norestart`,
from the
[edamame_security release](https://github.com/edamametechnologies/edamame_security/releases).
Its article does not say how it reads the installer's exit code 3010, and you
upload each new version. The secrets file then needs a script of its own.

## 5. macOS profiles (NinjaOne MDM)

| Profile | For | Content |
|---|---|---|
| [edamame-pppc-login-items.mobileconfig](../../profiles/macos/edamame-pppc-login-items.mobileconfig) | Posture and app | Full Disk Access, managed login items. Keep only the entry of what you install |
| [edamame-managed-settings.mobileconfig](../../profiles/macos/edamame-managed-settings.mobileconfig) | app | Managed settings. Edit the values first ([keys](../app-configuration.md#keys)) |

In the agent policy with the role **Mac Desktops and Laptops** (or **Mac
Servers**), in its MDM section, open **Custom payload > Add payload**, once
per profile
([macOS](https://www.ninjaone.com/docs/mdm/apple-macos-enrollment-and-policies/manage-macos-devices-mdm/),
[custom payloads](https://www.ninjaone.com/docs/mdm/apple-ios-device-enrollment-and-policies/apple-ios-mdm-policy-management/apple-mdm-custom-payload-policy-settings/)):

1. Give the payload a name and paste the profile in **Content**, from
   `<plist version="1.0">` to `</plist>`, as in
   [NinjaOne's examples](https://www.ninjaone.com/docs/mdm/apple-ios-device-enrollment-and-policies/apple-ios-mdm-policy-management/apple-mdm-custom-payload-examples/).
2. Managed settings: `HubEmail` = `${device.owner.email}` uses the email of
   the user assigned to the device in NinjaOne (**Edit > Assigned user**).
   Assign one first: without it the app has no Hub account to enroll with (it
   refuses a value that still holds `$`).
3. **Update**, then save the policy.

When you change a payload later, keep its `PayloadIdentifier` and
`PayloadUUID`: NinjaOne refuses the change otherwise. It checks the structure
of the plist, not the keys: check the result on a Mac (section 8). For Full
Disk Access you can also use NinjaOne's
[Privacy Preferences](https://www.ninjaone.com/docs/mdm/apple-macos-enrollment-and-policies/privacy-preferences/)
screen with the bundle ids and code requirements of the first profile.

**Without MDM**, an administrator does this on each Mac after the
installation: **System Settings > Privacy & Security > Full Disk Access**,
**+**, choose

- app: `/Library/Application Support/EDAMAME/EDAMAME-Helper/edamame_helper.app`
- Posture: `/Library/Application Support/EDAMAME/EDAMAME-Posture/edamame_posture.app`

and turn it on. macOS lets neither a script nor a profile installed by hand
grant it. Users can also turn the EDAMAME background items off in **System
Settings > General > Login Items**, which the managed profile prevents.

## 6. Exit codes

NinjaOne counts
[any exit code other than 0 as a failure](https://www.ninjaone.com/docs/endpoint-management/scripting-and-automation/automation-library-faq/).

| Code | Meaning |
|---|---|
| 0 | Done, or nothing to do. On Windows with the app, also "installed, restart required": the installer's 3010 becomes 0 and the output has a line `RESTART REQUIRED` (see **Reboot Pending** in section 4) |
| 1 | Unexpected error |
| 2 | Invalid setting: an incomplete Hub enrollment, a field value with spaces, a wrong parameter, or the script was not started by NinjaOne |
| 3 | Unsupported system |
| 4 | Download failed. With `latest`, or a new version, a site with many devices can reach GitHub's hourly limit: set an exact `edamameversion` and spread the schedule. On Linux also: the exact version is neither on the device nor the current release |
| 5 | Integrity check failed; nothing was installed |
| 6 | Installation or removal failed. On Linux the script waits up to five minutes when another program, such as the automatic updates, uses the package manager |
| 7 | Configuration failed. App, to correct on the device: `secrets.json` is not a JSON object (the script leaves it as it is) |
| 8 | Service not started |
| 9 | A custom field could not be read, or `edamameversion` was not found; nothing was downloaded or changed |
| 10 | Windows: `%ProgramData%\EDAMAME`, or a file the scripts use in it, cannot be used: a link, a file in the place of a folder, the property of an account that is not an administrator, or access that cannot be set. The output names the path and the reason: [what to do](../security.md#files-and-permissions) |

The output names each field as `set` or `not set`; a field that does not
exist, has another **Name**, or that automations may not read is `not set (no
such field, or automations may not read it)`. The PIN and the key are never in
the output; the installers also print the Hub account, the provider, the mode
and the version. The installers' logs on the device:
`%ProgramData%\EDAMAME\Provisioning\Logs\` (Windows),
`/Library/Logs/EDAMAME/provisioning.log` (macOS),
`/var/log/edamame-provisioning.log` (Linux).

## 7. Detection, update, removal

**Detection.** In the policy, **Conditions > +Add condition**
([condition types](https://www.ninjaone.com/docs/policies-and-conditions/conditions/policy-condition-types-explained/)):

- Posture on Windows: **Windows Service**, service `edamame_posture`, down or
  does not exist. The app's Helper: service `edamame_helper`. Type the name if
  the list does not have it.
- Posture on Linux: **Daemon**, `edamame_posture`.
- Any system: **Script Result** with one of the scripts below (add it to the
  Automation Library, Run as **System**), result code `1`. For a condition on
  the code alone, leave **With Output** empty with *Does Not Contain*.

In the condition's **Automations**, add the EDAMAME script with the same
parameters as the schedule to repair the device. Add the condition after the
first installation has succeeded: before that the service does not exist, and
the condition would start a second installer beside the first. An update stops
the service for a moment too: on Linux, set the duration of the **Daemon**
condition. The other two have no such setting, so a repair run can start
during an update; if it fails, the next one repairs the device.

```powershell
# Windows. Posture: $service = 'edamame_posture'. App: 'edamame_helper'.
$service = 'edamame_posture'
$s = Get-Service -Name $service -ErrorAction SilentlyContinue
if ($s -and $s.Status -eq 'Running') { "$service is running"; exit 0 }
"$service is not running"
exit 1
```

```sh
#!/bin/sh
# macOS. Posture: edamame-posture. App: edamame-helper.
label=com.edamametechnologies.edamame-posture
if launchctl print "system/$label" 2>/dev/null | grep -q "state = running"; then
    echo "$label is running"
    exit 0
fi
echo "$label is not running"
exit 1
```

```sh
#!/bin/sh
# Linux.
if systemctl is-active --quiet edamame_posture; then
    echo "edamame_posture is running"
    exit 0
fi
echo "edamame_posture is not running"
exit 1
```

**Update.** Change `edamameversion` (or keep `latest`); the daily run installs
it. The app's installers know the latest released version and exact versions,
not the beta channel, and install whenever the device has another version. So
with `UpdateChannel` = `beta`, or an exact version on devices whose users
update in the app, a daily `app install` would put the other version back:
schedule it once. When this repository changes an installer, take the new version of the
NinjaOne script too: it names the installers it accepts by their SHA-256.

**Removal.** First take the devices out of the scheduled automations and the
repair condition, or the next run installs EDAMAME again. Then run the script
with `posture uninstall` or `app uninstall`; it reads no custom field.
`app uninstall` also deletes `secrets.json`. On Windows remove the policy key
as well
(`Remove-Item -Path 'HKLM:\SOFTWARE\Policies\EDAMAME\EDAMAME Security' -Recurse`),
on macOS the custom payloads.

## 8. Checks on the device

| | Command (root / elevated) | Expected |
|---|---|---|
| Posture, macOS and Linux | `edamame_posture status` | connected to the Hub, the protection mode |
| Posture, Windows | `& "$env:ProgramFiles\EDAMAME\Posture\edamame_posture.exe" status` | the same |
| Posture, Windows | `Get-Service edamame_posture` | Running |
| Posture, macOS | `launchctl print system/com.edamametechnologies.edamame-posture` | `state = running` |
| Posture, Linux | `systemctl status edamame_posture` | active |
| App, Windows | `(Get-ItemProperty HKLM:\SOFTWARE\EDAMAME).EdamameMsixInstalledVersion`; `Get-Service edamame_helper` | the version; Running |
| App, macOS | `defaults read "/Applications/EDAMAME Security.app/Contents/Info" CFBundleShortVersionString`; `launchctl print system/com.edamametechnologies.edamame-helper` | the version; `state = running` |
| Managed settings | in the app, Config > Info, "Managed configuration" | your organization, the locks, no problem listed |
| macOS profiles | `sudo profiles show -type configuration` | the two EDAMAME profiles |

The posture service names need EDAMAME >= 2.0.2.

## What NinjaOne exposes

| Where | What it can show | So |
|---|---|---|
| Parameters and script variables | the values, in the [Activities](https://www.ninjaone.com/docs/endpoint-management/scripting-and-automation/running-automation-scripts-on-demand/) of the device | only `posture` / `app` and `install` / `uninstall` go there |
| Script text | everything, to technicians who can open the library | it holds no setting and no secret |
| Script output | what the script prints | field names with `set` / `not set`, the Hub account, the provider, the mode and the version; never the PIN or the key |
| Custom field changes | [logged in the activity feed](https://www.ninjaone.com/docs/custom-fields/custom-fields-faq/); NinjaOne does not say what it records for a Secure field | check with a test value before you enter the real one |
| Secure fields | any script run from the Automation Library on the device can read them | limit who may add, edit and run automations, as well as who may see the fields |
| The device | the PIN and the key in root / SYSTEM-only files, see [security.md](../security.md#files-and-permissions) | |

During the run the values are in the environment of the script and of the
installer it starts, both running as root / SYSTEM, and never on a command
line.
