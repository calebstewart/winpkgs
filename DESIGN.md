# winpkgs — design

Declarative Windows desktop configuration in the shape of nix-darwin: **Nix
evaluates, PowerShell applies.**

Nix cannot run natively on Windows, and a native port is a multi-year project
before it configures a single registry key (that road was explored and
abandoned). Instead, Nix stays where it already works — WSL, or CI — and
evaluates a module tree into a **desired-state document**. A small,
Nix-agnostic PowerShell runtime converges the machine to that document.

## Goals

- Boot a clean Windows install and return to a known state with one command.
- Idempotent apply: running it twice changes nothing the second time.
- Declarative in the strong sense: something removed from the configuration is
  removed from the machine (for the things winpkgs installed).
- Readable configuration that shares values with an existing Nix flake
  (`stewos`): the same username, git identity, fonts, theme and aliases feed
  NixOS, nix-darwin and Windows.
- Generations as NixOS and home-manager have them: each keeps the whole
  configuration it applied, and rolling back goes to one, running its own
  runtime, without WSL.

## Non-goals

- A content-addressed store, purity or build isolation. Windows configuration
  is mutation of shared global state; winpkgs converges it (Terraform/Ansible
  semantics), it does not build it.
- Managing the opaque tier: Start menu pins, taskbar pins, default browser,
  Store sign-in, Windows Hello. These resist automation and belong in a manual
  checklist rather than a fight.

## Architecture

```
 stewos (consumer flake)                 winpkgs (this repo)
 +----------------------+                +-------------------------------+
 | windowsConfigurations|---imports----->| modules/   option schema      |
 |   .desktop = winpkgs |                | lib/       windowsSystem      |
 |   .lib.windowsSystem |                | runtime/   PowerShell applier |
 +----------+-----------+                +-------------------------------+
            | nix build
            v
 result/                       <- the "system closure"
   config.json                 desired-state document
   files/                      every declared file's content
   runtime/                    the applier, pinned by construction
   bin/activate                wslpath + pwsh.exe ... apply
```

The two halves live in one repository on purpose: the option schema and the
runtime that consumes it are one contract. The closure carries its own runtime
so schema/runtime skew is impossible — the same reason a NixOS system
derivation bundles its own `activate` script.

### The WSL distro is part of the machine

`wsl.enable` makes the Windows configuration also carry the NixOS
configuration of the machine's WSL distro. winpkgs calls `nixosSystem` itself
with the NixOS-WSL module and a slim base -- flakes enabled and `git`, which is
all winpkgs needs from the distro in order to evaluate and apply -- plus the
consumer's optional `wsl.modules`, `specialArgs` and `pkgs`. The whole
evaluation is exposed as `config.system.build.wsl` -- a real nixosConfiguration,
so a consumer can surface it under its own `nixosConfigurations` for
`nixos-rebuild` and docs. The distro's toplevel is linked into the closure as
`result/wsl`, which is what makes one `nix build` build both halves.

The distro is deliberately not a workstation. It is the evaluator that lives on
the Windows machine; the machine the person sits at is Windows. A consumer that
wants more in the distro adds modules; nothing is imposed.

The one thing `wsl.enable` implies on the Windows side is the Virtual Machine
Platform feature (`windows.features.VirtualMachinePlatform`, at `mkDefault`),
because a WSL 2 distro cannot start without it -- `virtualisation.docker.enable`
bringing in what Docker needs. Not the `Microsoft-Windows-Subsystem-Linux`
feature, which the Store build of WSL on Windows 11 no longer needs, and not
Hyper-V, which WSL does not use and which is the consumer's to want. No other
module pre-populates the feature list: a feature that arrived by default would
break the rule that no opinion writes nothing.

This is the NixOS `containers.<name>` / nix-darwin-embeds-home-manager pattern:
one module system evaluating another. It exists so a clean machine needs one
configuration and one command (`activate switch`: activate the distro, then
converge Windows), not two configurations kept in step by hand. Activation is
deliberately sequential and explicit -- WSL first, since it is the evaluator;
Windows second -- rather than one side's activation hooking the other's.

### The `winpkgs` command installs itself

`winpkgs.cli.enable` (default on) makes the apply install a `winpkgs` command
into `%LOCALAPPDATA%\winpkgs\bin`, put that directory on the user's `PATH`, and
drop a copy of the runtime plus a `cli.json` of defaults (`flake`, `name`,
`distro`) beside it -- all as ordinary `windows.files` / `home.sessionPath`
resources, so they are versioned with the closure and refreshed by every apply.
This is `programs.home-manager.enable`: the tool that manages the system is part
of what it manages.

After the first activation from WSL, nothing needs a WSL shell. Every verb
names its kind -- `winpkgs system …` or `winpkgs home …` -- because a command
that did "both" would make elevation contextual again, which the split exists
to prevent; `nixos-rebuild` and `home-manager` are two commands for the same
reason. `winpkgs system|home plan|apply|switch|build` translate the configured
Windows flake path with `wslpath` *inside the distro* and run `nix run
<path>#…toplevel -- <cmd>` there. `winpkgs system|home generations|rollback|gc`
run locally, without WSL at all -- so a wedged distro cannot stop a Windows
rollback. `rollback [N]` goes to generation N, by default the one before the
current, and hands over to that generation's own runtime; `generations` and
`gc` use the installed one. Only `config`, `shell` and `help` take no kind.

`winpkgs.cli.flake` is the analogue of `programs.nh.flake`: the configuration
states where it lives.

### `pkgs` targets Windows; a shared surface carries home-manager's names

Modules receive `pkgs` as a nixpkgs **cross** package set for the Windows
target (`pkgsCross.mingwW64`, or `ucrtAarch64` for `platform =
"aarch64-windows"`). That is Nix's own vocabulary for "evaluated here, for
there": `pkgs.stdenv.hostPlatform.isWindows` is true and `isLinux`/`isDarwin`
are false, so a module guarded the way NixOS and nix-darwin modules are guarded
-- `lib.mkIf pkgs.stdenv.hostPlatform.isLinux` -- means the right thing inside a
Windows configuration. Nothing new for a module author to learn. The one
discipline is the cross one: anything that must *run* while the closure is
built (`writeText`, `runCommand`, `jq`) comes from `pkgs.buildPackages`.

On top of that, a home configuration **evaluates home-manager's own modules**
(`lib/default.nix` appends home-manager's module list, with its extended `lib`,
exactly as `homeManagerConfiguration` does, `useNixpkgsModule = false` so the
Windows `pkgs` is the one they see). `programs.*`, `home.file`, `xdg.*`,
`home.sessionVariables`, `home.sessionPath`, `home.packages` are therefore
home-manager's real options, not look-alikes, and a module written for
home-manager evaluates unchanged. home-manager knows nothing about Windows; what
it produces is a set of files relative to a home directory, environment
variables, a PATH prefix and a package list, and `modules/home/home-manager.nix`
carries exactly those four across:

| home-manager | Windows |
|---|---|
| `home.file` (fed by `xdg.configFile` & co.) | `windows.files` under `%USERPROFILE%`, `%APPDATA%` or `%LOCALAPPDATA%` |
| `home.sessionVariables` | `HKCU\Environment` |
| `home.sessionPath` | the user `PATH` |
| `home.packages` | winget, through the overlay's annotations; fonts installed per user from their files |

### Fonts are packages, installed from their files

NixOS has `fonts.packages`; home-manager has no font option at all -- a font
is an ordinary member of `home.packages`, and fontconfig finds it in the
profile. winpkgs keeps both shapes. A font package is data (fetched, unpacked,
copied to `share/fonts`), so it builds on the Windows cross set like anywhere
else, and its files travel in the closure as `windows.files` do, flattened into
`fonts/<package>/`. On the machine a font is a file in the scope's fonts
directory plus a value under the `Fonts` key -- per user in
`%LOCALAPPDATA%\Microsoft\Windows\Fonts` and `HKCU`, machine-wide in
`%WINDIR%\Fonts` and `HKLM` -- and the `winpkgs/font` resource does both, one
resource per package, then `AddFontResource` and a `WM_FONTCHANGE` broadcast so
the font is usable without signing out.

What tells a font in `home.packages` apart from a program that needs a winget
id is the overlay's `isFont` mark (`overlays/fonts.nix`, and every member of
`nerd-fonts`; `pkgs.winpkgs.font pkg` for one the table lacks). The mark is an
evaluation-time fact on purpose: the alternative, treating "no winget mapping"
as "must be a font" and finding out at build time, would send a stray
`pkgs.htop` off to cross-compile for Windows before failing. A system's
`fonts.packages` needs no mark; being listed there is the declaration, and the
closure build refuses a package with nothing under `share/fonts`.

winget's own font support (`InstallerType: font`, a `winget-font` source) is
real but not usable yet -- the source is empty and closed to submissions, and
the command is still gated as experimental -- so fonts do not go through the
package manager. Nothing in the document format precludes that later.

The home directory is a fiction, `/home/<user>`: home-manager needs an absolute
POSIX path to normalise targets against (its option type insists on a leading
slash, so the real `C:/Users/<user>` cannot be the value), and on the way out
any target, variable or PATH entry that starts with it or with `$HOME` becomes
`%USERPROFILE%`, or `%APPDATA%` / `%LOCALAPPDATA%` for the AppData subtrees.

**XDG on Windows is the AppData split.** Programs fall into two camps there:
those that honour `XDG_CONFIG_HOME` (Neovim, git, starship, wezterm) follow the
variable wherever it points, and those that do not (alacritty, bat, helix --
anything on Rust's `dirs::config_dir`) read `%APPDATA%` regardless. So the XDG
directories default to where the second camp looks, and `xdg.enable` defaults
to true so the variables bring the first camp along: `configHome` is
`%APPDATA%`, `dataHome` and `stateHome` are `%LOCALAPPDATA%`, `cacheHome` is
`%LOCALAPPDATA%\Temp` -- Roaming for settings, Local for data and caches, the
Known Folder convention. `programs.starship` therefore sets `STARSHIP_CONFIG` to
`%APPDATA%\starship.toml` and alacritty finds `xdg.configFile."alacritty/…"`
without being told. `~/.config`, the first cut, was only ever right for the
first camp. All of it is `mkDefault`, so a host may put it back. File
*contents* are handled on the machine: the
document carries `substitutions` (`winpkgs.substitutions`), and the runtime
replaces the placeholder in every text file it writes with the real profile
directory, forward slashes, `C:/Users/<user>`, comparing after substitution so
nothing is rewritten needlessly. A module that writes
`${config.home.homeDirectory}/.ssh/id_ed25519` into its git config therefore
means the right file on every platform, which is the whole point of sharing it. What has no Windows
meaning is left unevaluated: the activation script, the Nix profile, systemd and
launchd services, news, the manual. What home-manager adds *for* the Nix profile
(man-db, the manual, `.cache/.keep`, the session-variables script) is filtered
out; `onChange` hooks are a warning; a target outside the home directory is an
error pointing at `windows.files`. `winpkgs.cli` is `programs.home-manager`.

The real prize is `programs.git.enable = true` installing Git through winget
*and* writing the same git config a NixOS or macOS home gets, from one
module. `home.file` with `text` builds through home-manager's own
`pkgs.writeTextFile` on the cross set; that works because writing a file needs
nothing from the target platform.

`home.packages` is aligned through the **winpkgs overlay** on the cross set.
nixpkgs is the only package namespace a shared module can speak, and winget is
the only installer Windows has, so the overlay bridges them: `pkgs.git` carries
`winget = { id = "Git.Git"; }` from a table (`overlays/winget.nix`) of names
grown from use, each checked against the pinned winget-pkgs by the `packages`
flake check; `null` records "no Windows build" so the error can say so;
`pkgs.winpkgs.fromWinget "Publisher.Id"`
is a stub derivation for software winget has and nixpkgs does not. The cross set
is instantiated with `allowUnsupportedSystem`, so `pkgs.neovim` *evaluates* on
the Windows platform -- it is read for its annotation, never built. This is the
Windows stand-in for what `nixpkgs-darwin` gives nix-darwin: a `pkgs` whose
names mean something on the target. The set also allows broken packages, for
the same reason it allows unsupported systems: nixpkgs' verdict on whether
`python3` *would build* for Windows is irrelevant to a set that is never built,
and a module that so much as mentions it must evaluate. What genuinely cannot
reach Windows is a **store path inside a file** -- a home-manager module that
wraps a Nix-built program (nixvim, a wrapped shell) writes where its plugins and
providers live into its own config -- and the closure build refuses such a file
by name, since there is no Nix store on the machine for it to point into. The
translation module still reads packages for `name` and `winget` only, never
comparing them with `==`.

### Package versions have nixpkgs' semantics

microsoft/winget-pkgs -- the winget manifest repository, manifests only, no
binaries -- is to winget what nixpkgs is to Nix: a commit of it says, for every
id, which version is latest. So it is a flake input (`winget-pkgs`, not a
flake), and a `winget.packages` entry that names no version gets the latest the
pin knows, the way `pkgs.git` is whatever the pinned nixpkgs says. Updating
packages is `nix flake update winget-pkgs`; a consumer moves the pin on their
own schedule with `inputs.winpkgs.inputs.winget-pkgs.follows`, exactly as with
nixpkgs. `lib/winget.nix` is the reader, `winget.manifests` the option that
names the tree, and the `packages` check holds every id in the mapping table
against it, which the table's header used to ask of whoever added an entry.

Two things differ from nixpkgs. Windows programs update themselves, so a
resolved version is a **floor, not a target**: the runtime installs it when the
package is absent and upgrades to it when what is installed is older, and a
newer install is not drift. A `version` the user wrote is a pin and is enforced
exactly, downgrade included; `pinned` in the document is what lets the runtime
tell the two apart, and `upgrade = true` opts out of the pin to follow winget's
latest. And **a version is read from directory names**: `<letter>/<id split
at dots>/<version>/` under `manifests/`, a version directory recognised by the
`<id>.yaml` inside it (a package's directory also holds the packages named
under it, `Microsoft.PowerShell/Preview`). No manifest is opened to resolve a
version.

What it costs: a commit of winget-pkgs is hundreds of thousands of small files,
fetched and copied into the store on every pin move, by every consumer, in
minutes rather than seconds (CI caches the store). What it risks: winget-pkgs
prunes old manifests, so a pin older than the live winget source can name a
version winget refuses; the apply fails with the hint (move the pin, set
`upgrade`, or pin a version the source has) rather than quietly installing
latest.

### Installer manifests are read in pure Nix

Media that installs packages without a network (#44) has to carry each
installer and run it without winget, and what that takes -- the installer's
URL and SHA-256, its type and silent switches, its scope, what it registers in
Add/Remove Programs, what it depends on -- is in the version's
`<id>.installer.yaml`. `lib/winget.nix` reads it with **a YAML subset parser
of its own**, not an import-from-derivation through `yq`: winget-pkgs'
manifests are schema-validated block YAML written by a handful of tools, and a
line-based reader for that shape is small. It was measured against the whole
of winget-pkgs at the pin it was written at: of 171,854 installer manifests,
171,815 read exactly as PyYAML reads them and 39 are refused -- anchors (old
Python releases), non-empty flow collections, block scalars -- each refusal
naming the manifest and line and suggesting another version. Every scalar is a
string, as winget reads each field by its schema, so `PackageVersion: 1.10`
stays "1.10"; the record that leaves Nix gives return codes their numbers.

Reading one follows winget: the root's installer keys are defaults for each
entry of `Installers`, switches merging key by key, and a root product code,
Add/Remove Programs entry or package family name reaching only the types that
use it. Selection is winget's in miniature -- the configuration's scope, then
architecture, then a fixed preference across types -- with winget's scope
rules measured rather than guessed: an entry that declares no scope is taken
for a machine (the runtime's `SystemOrUnknown`) and, for a user, only when it
is a portable or an MSIX (`winget show --scope user` takes those and refuses
an undeclared exe). The `packages` check reads the installer manifest of every
id in the mapping table at the pin, so a manifest the reader cannot take fails
CI when the pin moves rather than when a configuration builds media.

### Offline media carries a sidecar, not a second document

`winpkgs.installer.offline` puts every winget package's installer on the media
as a fixed-output fetch of its manifest's URL and hash, and **the documents do
not change**: the payload gains `installers/` and `installers.json`, and the
`winpkgs/winget` resource has an offline mode that reads them (`winpkgs.ps1
-Installers`), rather than the document gaining a second resource type. The
ledger stays
`owned.winget`, so the first online `winpkgs switch` finds the packages
installed and carries on managing them through winget's own Add/Remove
Programs correlation. winget itself cannot do this: `winget install
--manifest` downloads from the manifest's URL whatever file sits beside it.

`setup.ps1` knows it is offline **from the payload**, not from a switch:
`installers.json` at the payload's root is the whole signal, read off the copy
on disk so the run after the reboot knows too. It hands both applies that copy
(`-Installers`) and does not wait for winget, whose repair fetches App
Installer and is the one other thing in setup that would reach the network.
The WinGet client module is still installed, for the first online apply.

The sidecar is split by **phase**, the way setup applies the documents:
system elevated, then home as the user, keyed by id within each, since one id
can be in both documents at different scopes. The plan reads both documents,
so a package a home hands to the system (`winpkgs.homes`) is carried once, by
the system. Dependencies resolve against the same pin, the newest version
meeting the minimum, and a home package's dependency the system already carries
is satisfied by the earlier phase. A home package's dependency that installs
machine-wide only is **refused, not hoisted** into the system phase: no
document would own it, so the first online apply's prune would uninstall what
another package needs. The fix the refusal names -- list it in the system
configuration -- makes a document own it.

A **portable** is the one kind of install winget recognises only by what winget
itself wrote, so offline mode writes exactly that: the files under
`WinGet\Packages\<id>_Microsoft.Winget.Source_8wekyb3d8bbwe`, a link per
command in `WinGet\Links` (made the way winget makes them, unprivileged where
Developer Mode allows, else the program's directory on PATH), the Add/Remove
Programs key winget writes, and the SQLite index it keeps beside the files
(schema 1.0, through Windows' own `winsqlite3.dll`). Then winget upgrades and
uninstalls them later as its own. The cost is a dependence on that index's
format, which is winget's to change.

The key's name and publisher are the package's own, from its default-locale
manifest, and they are not cosmetic. A portable has no product code, so they
are what winget recognises the install as the package by. The first offline VM
run named the key by the package id, and winget listed ripgrep and gh as
Add/Remove Programs entries of no source, which a `winpkgs switch` would have
installed again. Only `PackageName` and `Publisher` are read from that
manifest, each off its own line, because its description is usually a block
scalar the parser refuses.

Refusals happen **when the installer is evaluated**, not as module
assertions: offline is a property of the media, and a Store package must not
stop `winpkgs system apply` from evaluating. They are collected as data
(`offlinePlan`) and thrown together, so one evaluation reports every package
that cannot be carried. Which installer types can be carried is the
runtime's to say (`WinGet.Offline.json` beside the resource), not the
manifest parser's: media never carries what the machine cannot run.

The payload links to the fetched installers rather than copying them, so the
store holds each once however many payloads carry it; `build-iso` already
copies with `-L`. It costs what it says: a real configuration's installers are
around two gigabytes, fetched once per release into the store, which is also
what lets media be rebuilt after upstream deletes a release.

### The option surface is sorted by what it is about

`nixpkgs.*` configures nixpkgs and `nix.*` configures Nix; neither holds
`services.openssh`. winpkgs keeps the same discipline:

| About | Options | Precedent |
|---|---|---|
| the tool: identity, state, its own installs | `winpkgs.name`, `.kind`, `.generations`, `.prune`, `.cli`, `.powershell`, `.substitutions`, `.homes`, `.machinePackages` | `nix.*`, `programs.home-manager` |
| Windows, the OS being configured | `windows.explorer`, `.taskbar`, `.theme`, `.privacy`, `.keyboard`, `.developer`; the escape hatches `windows.registry`, `.registryKeys`, `.files` beside them | nix-darwin `system.defaults.*` with `CustomUserPreferences` next to it |
| the installer that is not Nix | `winget.packages` | `homebrew.*` |
| the distro on the machine | `wsl.*` | `virtualisation.*` |
| NixOS's names, system tree | `networking.hostName`, `environment.systemPackages`, `environment.variables`, `environment.path`, `security.sudo` | NixOS |
| home-manager's names, home tree | `home.*`, `xdg.*`, `programs.*` | home-manager |

The first cut had everything under `winpkgs.*`, which read as "the tool owns
the OS". The old names remain as `mkRenamedOptionModule` aliases, warning on
use, until no consumer needs them. `winpkgs.environment.*` survives as the
internal primitive both trees write to; nothing user-facing names it.

### Sugar modules are tri-state and lose on purpose

`windows.explorer`, `windows.taskbar`, `windows.theme`, `windows.privacy`,
`windows.keyboard` and `windows.developer` are ergonomics over
`windows.registry` -- the way NixOS wraps a config file. Nothing in them emits
`winpkgs.resources` directly, so value typing, scope and deduplication stay in
one place.

Two rules make them safe on a machine that already exists:

**Every option defaults to `null`, meaning unmanaged.** A NixOS module can own
a config file outright. A Windows registry arrives carrying years of settings
someone chose by hand, so "no opinion" has to mean *write nothing* rather than
*write the upstream default*. Turning a module on never rewrites a setting you
did not name. The cost is that `null` is spoken for, so there is no sugar for
*deleting* a value: that stays a raw `windows.registry.<key>.<name> = null`.

**Sugar writes at `mkDefault`, so a hand-written entry wins.** `windows.registry`
is the escape hatch, and an escape hatch that loses to the thing it is escaping
is not one. Two sugar modules that disagreed would still be an evaluation error,
which is the collision worth erroring on because both sides are winpkgs' fault.
The priority goes on the *leaf* value: at the key level the module system drops
the whole attrset, siblings included, as soon as anything else defines that key.

The settings a module writes are a table, one entry declaring both the option
and the value it maps to, so the two cannot drift apart. Some settings resist
this and are named as non-goals in the modules themselves: taskbar auto-hide is
a byte inside the packed `StuckRects3` blob, and wallpaper needs a
`SystemParametersInfo` call rather than a registry write.

### The runtime is Nix-agnostic

`runtime/winpkgs.ps1 apply -Config <path>` takes a JSON document and converges.
It does not know or care whether the JSON came from `nix build` five seconds
ago or was committed to a repo and cloned onto a machine with no WSL. Both
bootstrap paths therefore work with the same code:

- **WSL-first (mirrors macOS).** OOBE -> WSL + NixOS-WSL -> clone stewos ->
  `nixos-rebuild switch` for the distro -> `nix run .#...toplevel` for the
  host. The host apply then takes over managing WSL itself.
- **Committed closure (break-glass).** `nix build` in CI, commit the closure,
  `bootstrap.ps1 -Repo ... -Path ...` on a machine with nothing but winget.
  This exists so a wedged WSL cannot lock you out of converging the host.
  Commit the closure *without* its `wsl` link -- that is a whole NixOS system.

## Document format

A flat list of typed resources. Flat rather than nested because it maps
directly onto the runtime's dispatch table and leaves the door open to
translating into DSC v3 documents later; the Nix module tree is where the
nesting and ergonomics live.

```json
{
  "version": 2,
  "kind": "home",
  "name": "me@desktop",
  "settings": { "prune": { "winget": true } },
  "resources": [
    {
      "type": "winpkgs/registry",
      "id": "HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced\\Hidden",
      "scope": "user",
      "properties": { "key": "HKCU\\...\\Advanced", "name": "Hidden",
                      "type": "DWord", "value": 1, "restartExplorer": true }
    },
    { "type": "winpkgs/winget", "id": "BurntSushi.ripgrep.MSVC", "scope": "user",
      "properties": { "id": "BurntSushi.ripgrep.MSVC", "version": "14.1.1", "pinned": false,
                      "upgrade": false, "source": "winget", "scope": "user" } },
    { "type": "winpkgs/file", "id": "%APPDATA%\\wezterm\\wezterm.lua", "scope": "user",
      "properties": { "target": "%APPDATA%\\wezterm\\wezterm.lua", "source": "files/0-wezterm.lua" } },
    { "type": "winpkgs/font", "id": "nerd-fonts-jetbrains-mono", "scope": "user",
      "properties": { "name": "nerd-fonts-jetbrains-mono", "source": "fonts/nerd-fonts-jetbrains-mono", "scope": "user" } }
  ]
}
```

Every resource has `type`, `id` (unique, human-readable), `scope`
(`user` | `machine`) and `properties`. File and font sources are paths
relative to the document, so the closure is self-contained; a font's source is
a directory, and the runtime installs whatever font files it finds there.

## Resource contract

Each resource type registers these functions, all taking plain hashtables:

| Function | Purpose |
|---|---|
| `Get(props, ctx)` | Observe current state. Returns `@{ exists = bool; ... }`. Never mutates. |
| `Test(props, current, ctx)` | `$true` iff `current` satisfies `props`. Pure. |
| `Set(props, current, ctx)` | Converge. Called only when `Test` is false. |
| `Remove(props, ctx)` | Optional. Delete what winpkgs put there and forget it in the ledger. Only prune calls it, so only the types it prunes have one: `winget`, `file`, `font`, `service`, `task`, `optionalFeature`, `groupMember`, `activation`. |
| `Backup(props, current, ctx, dir)` | Optional. Stash anything `Get` cannot carry (file contents) before `Set` or `Remove`. Returns extra keys merged into `before`. |

This is the DSC Get/Test/Set contract plus removal for what winpkgs owns.
`plan` is `Get` + `Test` over every resource, plus a `remove` for what the
ledger owns and the document no longer declares; `apply` adds `Backup` + `Set`
for the ones that fail `Test`, and `Backup` + `Remove` for the removes. What
`Get` and `Backup` saw before each change goes into the generation's journal,
as a record. Rolling back goes to a generation rather than replaying the
journal, so there is no general inverse; restoring a value's original when it
leaves the configuration (see rollback, below) would bring one back, called by
apply with the original it keeps.

## Elevation

A system document is applied elevated. From an unelevated session the runtime
plans first (reading `HKLM` needs no rights), and only if something is out of
state, or the configuration is not the current generation's, launches **one**
elevated child under an unpackaged PowerShell host (`-Verb RunAs`, hidden
window, output tee'd to a log the parent prints). One UAC prompt per apply,
never per resource, and none for applying the current configuration again when
nothing has drifted. A new configuration asks even when nothing on the machine
changes, since recording its generation is itself a change to the system state
-- as `nixos-rebuild switch` needs root for a system whose activation does
nothing. Rolling back or garbage-collecting system generations elevates the
same way. A home document never elevates; a home apply is also the only thing
that restarts Explorer, the shell being the user's.

## State and rollback

State lives on the Windows side, never in the store, one tree per kind:

```
%ProgramData%\winpkgs\system\    the machine; written elevated, writable by administrators only
%LOCALAPPDATA%\winpkgs\home\     this user
  state.json                     ledger: { owned: { winget: [ids], files: [targets], fonts: { name: [files] }, services: [names], scheduledTasks: [paths], features: [names], groupMembers: ["<group SID>/<member SID>"] } },
                                 activation revisions, and `current`: the generation the kind is on
  generations\NNN\               one sequence per kind
    closure\                     the closure applied: config.json, runtime\, files\, fonts\
    manifest.json                every closure file's SHA-256, and the fingerprint they add up to
    journal.json                 [{ resource, action, before }] in apply order: the apply that created it
    journal-K.json               the same for its K-th run: going back to it, applying it again over drift
    files\                       Backup() output
```

The system tree is trusted by elevated processes -- its ledger decides what a
prune deletes, and a rollback runs a generation's runtime from it -- so it
does not keep the ACL it would inherit from `%ProgramData%`, which lets every
user create files anywhere beneath it. The first elevated apply gives it a
protected one: SYSTEM and Administrators full control, Users read and
execute. Before running a system generation's runtime, rollback also checks
that an administrator or this user owns what it runs from, in case another
user planted something before the ACL was in place.

The **ledger** records what winpkgs installed (`owned.winget`), the files it
*created* (`owned.files` -- a file that already existed when winpkgs first wrote
it is managed but not owned) and the fonts it installed (`owned.fonts`, each
with the file names it put in the fonts directory, since the closure no longer
carries them once the package has left the configuration). Pruning removes
`owned - declared`, never anything winpkgs did not put there itself. That is what makes package lists and file
sets declarative rather than a bootstrap script, and it is the same rule
home-manager follows for files that leave a configuration. `winpkgs.prune.*`
switches each kind off.

A **generation** is a configuration that was applied, as in NixOS and
home-manager: every apply keeps its closure -- the document, the files and
fonts it names, the runtime that understands them -- in the generation's
directory, and the runtime applies the resources from that copy rather than
from where the closure was built. Each kind numbers its own. The runtime tells
one closure from another by a fingerprint over the SHA-256 of every file in it
(a store path would do, but the runtime does not know what built the closure),
and applying one picks its generation the way Nix moves a profile link:

- the current generation's closure again: converge whatever drifted, and
  record the run beside that generation; nothing new;
- the newest generation's, after going back from it: switch back to it;
- anything else: a new generation, numbered after the newest, and it becomes
  current even when nothing on the machine changes.

`current` moves before anything is changed, as a profile link moves before a
system is activated, so after an apply that failed part-way, going back means
going to the generation before it. Kept closures are cheap: the system one is
a few hundred KB, the home one a few MB plus its fonts, and a file some other
generation keeps with the same content is a hard link to it (NTFS hard links
need no elevation), so an unchanged font costs nothing per generation. The
closure is assembled beside its directory and renamed into place, so a
generation never holds part of one. Reading the closure from local disk also
makes an apply faster than reading it over `\\wsl.localhost`, where hashing
230 MB of fonts took 16 s.

**Rollback goes to a generation.** `winpkgs system|home rollback [N]` runs
generation N's own runtime against the closure N keeps -- `winpkgs.ps1 apply
-Config <N>\closure\config.json -Generation N`, in a child process, since it
is another version of the module -- and N becomes current; nothing new is
recorded, and the next apply is numbered after the newest. N defaults to the
generation before the current one. It is exactly an apply of N's
configuration, prune included, and does no more than that apply would: a
registry value first set by a later generation and not owned by winpkgs stays
as it is, as it would if it were deleted from the configuration and applied.
Fixing that belongs in apply -- remembering a value's original and restoring
it when the value leaves the configuration -- which would fix both at once.
Running the generation's own runtime is what NixOS does with a generation's
`switch-to-configuration` and home-manager with its `activate`, and it means a
system generation that uses a resource type the installed runtime has never
heard of still rolls back. No WSL is involved, so a wedged distro cannot stop
it. Generations recorded before closures were kept are listed and cannot be
gone back to.

The **journal** stays as the record of what each run changed: every change,
with what `Get` and `Backup` saw before it, written as it is made, so a crash
mid-apply still leaves a record. Nothing replays it.

Generations are kept by policy, not forever: `winpkgs.generations.keep` (the
newest N per kind, untouchable whatever their age) and `deleteOlderThan` are
applied at the end of every apply, and `winpkgs system|home gc` does the same
by hand. The current generation is never deleted, wherever it is in the
sequence. Deleting a generation deletes its closure, journals and backups.

## Decisions

**PowerShell for the runtime, not Rust.** Native registry/COM/WMI/policy
access, ships inside the closure as text with no cross-compilation, testable
with Pester on a hosted Windows runner. The resource contract is
language-neutral if this ever changes.

**The runtime runs on Windows PowerShell 5.1 as well as pwsh 7, and the
elevated phase uses an unpackaged host.** Found the hard way: a UAC-elevated
MSIX-packaged pwsh cannot open `HKLM\SOFTWARE` for write or delete registry
keys -- even the raw .NET API is refused -- while it *can* set values in
existing keys, which is how the failure hides (the first machine-scope apply
created the key and died writing the value). winget installs the MSIX by
default since 7.6 and only the MSIX from 7.7, so "use the MSI" is not a fix.
The machine-scope child therefore runs under this pwsh only if it is
unpackaged, else an MSI/zip pwsh in Program Files, else Windows PowerShell
5.1, which every machine has. That is why the runtime avoids PS7-only syntax
and polyfills `ConvertFrom-Json -AsHashtable`, and why CI runs the suite on
both hosts. The `winpkgs` CLI itself still wants pwsh 7 and is launched via a
5.1-compatible shim.

**Own reconciler first, DSC v3 later if it earns it.** DSC v3 (GA 2025, v3.2
April 2026) is the natural engine for this and its resource contract is what
ours mirrors. But cross-cutting concerns — restart Explorer once at the end,
prune-by-ledger, the generation journal — sit outside DSC's document model,
and the desktop-settings resource catalogue is thin enough that custom
resources would be needed anyway. Because the Nix side emits a flat typed
list, translating to a DSC document is a later, additive step.

**winget via `Microsoft.WinGet.Client`, not by parsing CLI output -- except
under an elevated Windows PowerShell, where everything goes through
`winget.exe`.** The module returns objects; `winget list` output is a formatted
table. Bootstrap installs the module.

The exception is forced. The module ships two payloads and Windows PowerShell
loads `net48`, whose WinRT activation goes through its own shim
(`SharedDependencies\<arch>\winrtact.dll`). From a high-integrity process that
shim cannot bring up the package catalog, and every cmdlet that needs it fails
with `0x800706BA` (`RPC_S_SERVER_UNAVAILABLE`): `Get-WinGetPackage` stalls,
then fails, and `Install-`, `Update-` and `Uninstall-WinGetPackage` throw
`Failed to create instance: -2147023174` before winget has heard of the
request. `Get-WinGetVersion` answers normally in the same process, so COM
itself is fine and nothing looks wrong until a package is touched -- and
`winget.exe` answers normally too, which is the way out. Unelevated Windows
PowerShell works and so does pwsh either way, so this is not "Windows
PowerShell cannot": it is the elevated pair, which is exactly the machine-scope
phase on a machine whose only pwsh is the MSIX. `Test-WinPkgsWinGetModuleWorks`
names that cell; `Get-WinPkgsWinGetPackageFromCli` reads the row out of
`winget list` for it and `Invoke-WinPkgsWinGetCli` makes the module's install,
upgrade and uninstall requests as switches. The module is still primary
everywhere else.

The reads came first (the first machine-scope apply died reading its first
package) and the writes were left on the module, which held until an apply had
something to install: the same `Failed to create instance` from
`Update-WinGetPackage`, dressed by the version hint as a missing manifest. The
symptom is the same for every cmdlet that touches the catalog, so the predicate
now covers them all.

The one request that does not translate is the machine scope. The module asks
for `SystemOrUnknown`; `winget.exe --scope machine` is a requirement with no
"or unknown", and an installer whose manifest declares no scope fails it
(`0x8A150010`, "Installer scope does not match required scope: Unknown !=
Machine"). So the CLI path asks with `--scope machine` first and, on exactly
that answer, again without a scope: it only ever runs elevated, where an
unscoped installer installs for the machine, which is what `SystemOrUnknown`
means. An upgrade does the same on `0x8A150014`, because `upgrade --scope`
also filters the installed packages by the scope winget read off Add/Remove
Programs, which the module's request never did. User stays strict in both
paths.

The row is found by its Id rather than by column, because winget pads each
column to its widest cell and separates them with a *single* space
(`Git  Git.Git 2.55.0.3 winget`) -- spacing does not mark the fields, and the
header that would give the offsets is localized.

Bootstrap asks winget for PowerShell's `.msi` (installer type `wix`) so that an
unpackaged pwsh exists and the elevated phase need not fall back to 5.1 at all.
That is a stopgap, not the fix: the manifest offers only the MSIX from 7.7, at
which point the request fails, bootstrap warns and takes the default. The CLI
read path is what has to keep working.

**Files are copied, not symlinked.** Symlinks to `\\wsl.localhost\...` need
developer mode or elevation, and break when WSL is down. Content-hash
comparison keeps copies idempotent.

**A file in use is moved aside, not fought.** Replacing a running program --
a service's binary, a portable tool someone has open -- meets a file that
cannot be deleted or overwritten. It can be renamed, though, into another
directory of the same volume (how updaters work), so the file resource moves
such a file into the kind's trash (`<state>\trash`) and writes what replaces
it. The trash is emptied at the end of every apply and rollback; a file still
in use then (another session still running the old program) is scheduled
for deletion at the next restart when the apply is elevated
(`MOVEFILE_DELAY_UNTIL_REBOOT`), and otherwise waits for a later apply. So
the apply succeeds either way, and nothing is left behind for long. For the
service case to work, services are applied after everything else in every
document but activations: a service restarted for a new binary finds it
already written.

**A file the program writes too is still owned whole, except where that
breaks the program.** Most programs that rewrite their own configuration
(Flow Launcher, Terminal's settings UI) only cost a plan that shows the file
as drifted until the next apply. Windows Terminal is different: it adds an
entry to `settings.json` for each profile it generates and records it in
`state.json`, and a recorded profile missing from `settings.json` counts as
deleted, so it is hidden -- after an apply, all of them, and Terminal refuses
the file (#22). `windows.files.<name>.merge = "windows-terminal"` handles
exactly that: the file resource writes the declared document plus the
machine's entries for generated profiles the configuration does not declare,
and compares the file as parsed JSON, since Terminal writes it back in its
own formatting. Everything else in the file is still the configuration's.
Resetting `state.json` on every write would also have worked, but Terminal
would then add its entries at every launch, and every plan would show drift.
A general JSON merge would need rules for arrays that only the program knows,
so each program that needs one gets its own named merge.

**Activations run a command, and only what no resource can say.** Every
resource is a state to test and converge; "tell the running program" is not
one. `winpkgs.activation.<name> = { command; triggers; }` is that step --
home-manager's `home.activation`, NixOS's activation scripts -- kept narrow:
PowerShell, run in a child process with the PATH a new session would have,
only when the hash of its command and triggers differs from the one the
kind's ledger recorded for it (so a no-op apply stays a no-op, and the plan
shows it as a change exactly when it will run), and after every resource
*and* after pruning, since what it reacts to includes a file deleted for
leaving the configuration. A failed command fails the apply and is not
recorded, so the next apply runs it again. An activation that leaves the
configuration is forgotten, so it runs again whenever it comes back, even at
the revision it last ran at: what it tells may have moved on in between.
Going to another generation is an apply like any other, so its activations
run by the same rules. How a service is replaced when it changes is not an
activation but the service's own `restartControl`. The first user: steward's
home module, which runs `stewardctl switch` when the unit files change.

**A daemon's module can run it as a user service.** `programs.whkd`,
`programs.komorebi` and `programs.masir` start their daemons from the Run
key by default, which starts them once and forgets them. `service.enable`
declares them as home-manager's own `systemd.user.services.<name>` instead,
and removes the Run entry. That option is home-manager's surface, not a
service manager's, so winpkgs depends on none; on Windows steward's home
module turns the declarations into units, and steward keeps the daemons up.
How each daemon is run stays with its module, next to its Run entry: whkd
with `KillMode=process`, since what its bindings start is the user's, and
its whkdrc as a restart trigger, since it reads it only at start; komorebi
run directly and stopped through `komorebic stop`, which gives back the
windows it hid, with a unit per bar part of komorebi's; masir ordered after
komorebi. A daemon a service manager starts has no claim on the foreground,
and komorebi will not start without one, so `programs.komorebi` turns
focus-stealing protection off (`focusStealingProtection`, default `false`)
-- in either mode, since a slow sign-in costs the Run entry the same race.
Flow Launcher has no such mode: its stub starts the versioned
executable and exits, and what the user launches from Flow is Flow's child,
so a service manager could follow Flow only through a process tree that
includes those launched programs, and would stop them with Flow.

**`security.sudo` borrows the NixOS name for the half of it Windows has.**
Sudo for Windows answers one of the questions `security.sudo` answers -- may a
user elevate a command from an unelevated console -- and none of the rest,
because it has no sudoers file: it elevates through UAC to the caller's own
administrator token and cannot run anything as another user. So `enable`
carries over, and `wheelNeedsPassword`, `extraRules`, `execWheelOnly` and
`package` are questions this sudo does not have rather than gaps in the
mapping. The Windows-only remainder -- `security.sudo.mode`, which console the
elevated process gets and whether the unelevated one may type at it -- sits in
the same tree the way `power.fastStartup` sits among nix-darwin's names. Where
the two rules collide, the local one wins: `enable` is tri-state though NixOS'
is `true` by default, because sudo is off on a fresh Windows and turning it on
is a choice this tool does not make for you.

**`security.gsudo` is the other answer to the same question, and only one of
them is the machine's.** gsudo predates Microsoft's sudo, is installed rather
than shipped, and does what Sudo for Windows does not: it knows which shell
called it, so a PowerShell alias or cmdlet elevates, and it can cache
credentials so a run of elevated commands costs one prompt. Which sudo a
machine has is the machine's question -- two users cannot each have their own
`sudo` -- so `enable` is in the system tree, and `programs.gsudo` in the home
tree only configures it. The two are exclusive by assertion rather than by
merge, but enabling gsudo does *not* write `Enabled = 0` for Sudo for Windows:
a disabled sudo.exe does not stand aside, it says "Sudo is disabled on this
machine", and System32 comes before winget's Links directory on the PATH either
way. What the name `sudo` resolves to is PATH order, or an alias in the shell
where it matters. gsudo's own settings are REG_SZ values it parses itself, so the module
writes strings, not DWORDs; the four it reads from `HKLM` only -- the cache and
the isolation switch -- are options here, and the rest are a user's to choose.

**Leading a `PATH` entry is one resource, not one per directory.** NixOS,
nix-darwin and home-manager order `PATH` by ordering a list, because each of
them composes the whole variable and exports it; nothing else writes what they
write. Windows' `PATH` is a registry value that Windows, winget and every
installer append to, so `winpkgs/path` merges into it -- which is enough to say
a directory is *there* and no use at all for saying it is *ahead* of
`System32`. `position = "lead"` on an `environment.path` entry says that, and
the lead entries of a configuration become a single `winpkgs/pathOrder`
resource: "is this directory first?" cannot be answered one directory at a
time, because the second would always find the first in the way. It moves
entries rather than rewriting them, so a directory the machine already spells
its own way keeps that spelling, and it runs after the installs, since a winget
portable puts its own links directory on `PATH` as it installs. The claim is
bigger than `winpkgs/path`'s and is stated as such: it reorders entries winpkgs
does not own, and neither dropping the option nor rolling back puts the old
order back -- only the journal remembers it.

**The name `sudo` in a profile is claimed once.** Microsoft ships a PowerShell
wrapper (`scripts/sudo.ps1`) because sudo.exe resolves commands the way
CreateProcess does, and a cmdlet is not a program. It does not go far enough:
an alias is neither an Application nor a Cmdlet, so `sudo ls` fails there too;
it elevates the rest of the input line along with the command, because it reads
`$MyInvocation.Line`; and it never decides the `-NoProfile` question its own
header raises. `programs.powershell.sudoForWindows.enableWrapper` writes a
wrapper that resolves aliases, carries a function's own source across, elevates
only its arguments, and reads the mode per run so that `forceNewWindow` holds
the window open. It lives in `runtime/profile/`, not in a Nix string, so that
CI parses it on 5.1, lints it, and Pester can ask what an invocation becomes
without elevating anything. `programs.gsudo.sudoAlias` is the same claim for
the other sudo, and declaring both is a refusal.

**Services are read from the registry and changed through the SCM's API.**
`windows.services.<name>` (system tree) declares a service -- its command line,
start type, account, failure actions -- and `winpkgs/service` creates it or
brings an existing one into line. Reading the service's key needs no
elevation, so a plan stays unelevated; writing goes through
`CreateService`/`ChangeServiceConfig`, compiled once per process like the
other P/Invokes, because `sc.exe create ... binPath= "\"C:\Program Files\...\""`
depends on embedded quotes that Windows PowerShell 5.1 -- a host the elevated
phase may run under -- strips from a native command's arguments. Services
winpkgs created are owned (`owned.services`) and pruned like files; a service
that was already there is managed and never deleted. A service's type is not
changed in place.

`type = "userOwn"` is a per-user service template: Windows starts an instance,
`<name>_<suffix>`, in every session that signs in, as that user -- how a user
service manager such as steward is
hosted without a Run key. Instances copy the template when they are created,
and Windows refuses any change to one afterwards: `ChangeServiceConfig` on an
instance fails with `ERROR_INVALID_PARAMETER` even when it changes nothing
(found by the first real apply that tried, 2026-09-12). So the resource
changes only the template, a change reaches each user at their next sign-in,
and creating a template starts nothing before then.
`restartTriggers` borrows NixOS's name and meaning: a hash of them is kept
beside the service (`WinPkgsRevision`, a value the SCM ignores), and when it
changes, whatever runs the service -- the service, or every running instance
of a template -- is restarted once the new definition is in place. An
instance restarts with the definition it was created with, so a template's
instances are restarted for a new revision (a program replaced where they
already look for it) and not for a new command, which would only run the old
one again.

How that restart ends the old process is the service's to say, as NixOS's
`reloadIfChanged` and home-manager's `X-SwitchMethod` are the unit's:
`restartControl` names a user-defined control (128-255) sent in place of
Stop, which the service answers by stopping itself. steward needs it because
its Stop -- which is also what sign-out sends -- stops every service it runs;
its control 128 hands them over instead, and the instance winpkgs then
starts adopts them, so they carry on. A service that does not accept the
control (the older build being replaced, typically) is stopped the ordinary
way. This is an attribute of the service rather than an activation step
(#13): the resource already finds, stops, waits for and starts every
instance, and only the control differs.

`securityDescriptor` says who may do what to the service: its DACL in SDDL,
the string `sc sdshow` prints and `sc sdset` takes, set with
`SetServiceObjectSecurity` and compared by meaning through .NET's
`RawSecurityDescriptor`, so `S-1-5-18` and `SY` are one trustee. It is read
from the SCM with `READ_CONTROL`, which Windows' default descriptor grants
interactive users -- the registry's copy under the service's `Security` key
is administrators' only, and a plan runs unelevated -- and only when one is
declared, so a plan never opens a service it was not asked about. The
default descriptor also lets any interactive user send a service
user-defined controls, and for steward that meant anyone signed in to the
machine could send another session's manager its hand-over control and
leave that session without one until its next sign-in (steward #11); its
template now withholds the right from interactive users. A template's
instances copy the descriptor at sign-in, as they copy the rest.

**Scheduled tasks are one option with two resources behind it.**
`windows.scheduledTasks.<path>` began as `true`/`false` over Windows' own
tasks (`winpkgs/scheduledTask`, which only enables and disables), because
redefining one of those replaces part of the operating system. A system
module that needs something run as SYSTEM at every sign-in -- steward's
per-user event log channels -- is a different thing: its own task, which an
activation script would register once and leave behind forever. So an entry
with a `command` is a task winpkgs defines (`winpkgs/task`), registered and
owned (`owned.scheduledTasks`, pruned under `winpkgs.prune.scheduledTasks`),
and plain booleans still mean what they did (`types.coercedTo`). One name,
as `windows.services` covers created and existing services; two resources,
since the lifecycles differ. Unlike a service, an existing task that
winpkgs did not create is refused rather than managed: the tasks already on
a machine are Windows' or an application's, and managing one would be the
redefinition the option was written to avoid.

The definition is rendered as Task Scheduler XML and registered through the
Task Scheduler's COM API (`ITaskFolder::RegisterTask`, create or update),
the only interface that takes a security descriptor with the definition --
`schtasks.exe` has no way to set one at all, and a task that runs as SYSTEM
and that users may rewrite lets them run anything as SYSTEM. On a 25H2 VM
(2026-09-14) RegisterTask applied the descriptor to a task it created and
ignored it for one it updated, so the resource sets it again with
`SetSecurityDescriptor` after every registration. Windows hands back a
normalised XML -- settings at their defaults left out, a trigger's user
named where it was given a SID, its own element order -- so both sides are
read into the same fields with Windows' defaults filled in, and anything
winpkgs does not write (another trigger type, a second action) counts as a
difference. Descriptors are compared by explicit entries, as rights masks
and SIDs: Windows adds the folder's inherited entries and read access for
the task's own account, and neither is the configuration's to declare.
Rights are never compared by name -- `ConvertFrom-SddlString` reports
`0x1200a9`, read and execute, as including `GenericWrite`. A plan runs
unelevated and needs read access to compare a task, which Windows' default
descriptor does not give users, so a task declared without a descriptor
granting it is counted as a change by every plan. Some defaults are
winpkgs' rather than Windows': `disallowStartIfOnBatteries` and
`stopIfGoingOnBatteries` are `false`, since Windows' `true` makes a trigger
silently do nothing on a laptop away from its charger. `WINPKGS_TASK_ROOT`
stands a directory in for the Task Scheduler in tests, and the suite has the
real one validate every shape of definition the resource writes, which
registers nothing and needs no elevation.

**Optional features are read through CIM and changed through DISM.**
`windows.features.<name>` (system tree) says whether a Windows optional
feature -- Hyper-V, Windows Sandbox, the WSL and Virtual Machine Platform
features -- is enabled, and `winpkgs/optionalFeature` converges it.
`Get-WindowsOptionalFeature` refuses even a read without elevation, which
would make every plan a UAC prompt, so an unelevated process reads
`Win32_OptionalFeature` instead; the elevated apply asks DISM, which also
tells a change waiting on a restart apart from the state it is leaving, and
counts such a change as made. Enabling goes through
`Enable-WindowsOptionalFeature -All -NoRestart`: the parents a feature needs
come with it, since declaring it means wanting it to work, and whether it
needs a restart is only known afterwards -- the resource records it, the apply
reports it and leaves with 3010, and nothing restarts the machine. Ownership
follows services: a feature winpkgs enabled is owned (`owned.features`) and
disabled again when it leaves the configuration, under
`winpkgs.prune.features`; one that was already on is managed and never
disabled by its absence. `false` disables whatever the ownership, because
writing it is an explicit ask, where leaving a line out is not.

**Group membership is group-shaped and compared by SID.** NixOS would say
`users.users.<name>.extraGroups`, and does, now that `users.users` exists (see
below); `windows.localGroups.<group>.members` is what that is translated to,
because it says the same thing from the side that maps one-to-one onto
`Get-/Add-/Remove-LocalGroupMember`, and it covers any group and any account,
including the ones winpkgs does not declare; each member is its own
`winpkgs/groupMember` resource, so the ledger and prune work exactly as for
services. Built-in group names are localised and their SIDs are not, so the
module carries the built-ins as their well-known SIDs (`S-1-5-32-578` for
Hyper-V Administrators, the case this was written for: UAC's filtered token
keeps that group, so an administrator's unelevated shell and any per-user
service started from their logon control VMs without elevating). Every other
group and every member is resolved on the machine and compared as a SID,
which also makes a member whose account has since been deleted removable.
This option creates nothing; a group or account missing when the membership
is applied is an error naming it. Membership lands in the logon token at the
next sign-in, which the plan says, since "applied but nothing changed" is the
obvious confusion. Group members are applied with services, after installs,
because the group may be one an installer creates -- and after the accounts
and groups `users.*` creates, which a membership read before the apply began
reads again rather than trusting. Exporting a user's groups from their home
configuration through `winpkgs.homes`, the way `machinePackages` travel, is
the natural next step and not done yet.

**Accounts are `users.users`, and are created but not owned like files.** A
first draft left `users.users` out: a configuration that never creates
accounts has no honest reason to describe them. The installer is what changed
that -- it creates the account it sets the machine up as, and which account
that is, and that it is an administrator, is the configuration's to say --
and once one account is the configuration's, the rest may as well be.
NixOS's names are used where they mean the same thing: `description` is the
full name, `extraGroups` and `users.groups.<name>.members` are membership,
`wheel` is Administrators, `isNormalUser` is the built-in Users group,
`initialPassword` is what the account starts with. What has no Windows
meaning is left undeclared rather than faked: a SID is assigned, not chosen
(`uid`, `gid`); a profile is made at the first sign-in (`home`,
`createHome`); and there is no `hashedPassword`, because a password Nix could
keep is one anyone can read out of the store. The initial password is
deliberately not a secret either: it is written only when the account is
created, expired as it is written, so the first sign-in replaces it (and
Windows never lets it -- or a blank one -- in over the network until then).
An account that already exists is managed, its password never touched.
Created groups are owned and pruned like services; created accounts are
owned but pruned only under `winpkgs.prune.users`, off by default, because an
account is more than its entry -- a profile, what was encrypted for it, the
SID every ACL names -- and declaring it again makes a different one.

**Registry keys are double-quoted with doubled backslashes.** The first draft
used indented strings (`''HKCU\Software\...''`) as attribute names; Nix does
not allow that — attribute names may only be `"..."` or `${...}`. Substituting
`/` for `\` was rejected because real keys contain slashes
(`...\Content Type\application/json`). File targets, by contrast, may use
forward slashes since Win32 accepts them, so `windows.files` keys stay readable.

## System and home are separate configurations

A machine has one **system configuration** (`windowsConfigurations.<host>`,
`winpkgs.lib.windowsSystem`) and, per user, a **home configuration**
(`windowsHomeConfigurations."<user>@<host>"`, `winpkgs.lib.homeConfiguration`)
-- the NixOS + home-manager shape, and nix-darwin's. They are separate module
trees (`modules/system`, `modules/home`) over shared primitives
(`modules/common`), and the kind fixes the scope of every resource:

| | system | home |
|---|---|---|
| owns | `HKLM`, `%ProgramData%`, machine-scope winget, the WSL distro | `HKCU`, `%USERPROFILE%`, user-scope winget, the shell, the `winpkgs` command |
| applied | elevated, by construction; one UAC prompt, only if something changed | as the user; never elevates |
| sugar | NixOS's names: `environment.systemPackages`, `environment.variables` | home-manager's names: `home.*`, `xdg.*` |
| state | `%ProgramData%\winpkgs\system\`, its own generation sequence | `%LOCALAPPDATA%\winpkgs\home\`, its own |
| command | `winpkgs system ...` | `winpkgs home ...` |

Modules that span both hives (`windows.privacy`, `windows.keyboard`) are
imported by both trees and declare only the half whose keys belong there, so
`windows.privacy.telemetry` exists in a system configuration and
`windows.privacy.advertisingId` in a home one. A resource that lands in the
wrong tree -- an `HKLM` key in a home configuration, an `%APPDATA%` path in a
system one, a `scope = "machine"` package in a home one -- is an evaluation
error naming the other tree. That one rule replaced every scope heuristic the
runtime used to apply per resource.

Why it was worth a refactor: **elevation stopped being a contextual check** --
"does this need UAC" is answered by which configuration is being applied -- and
**home-manager compatibility became well-defined** -- a home-manager module can
only ever be valid in the home tree, and keeping system options out of it is
what lets its names mean what they mean on Linux and macOS. winget's own
`--scope user|machine` maps onto the split directly: a home configuration passes
`user`, so a machine-only installer fails with "no applicable installer" rather
than a home apply quietly prompting for UAC.

That failure has a proper answer, because which scope an installer supports is
a fact about the *package*, not about who wants it. The overlay table records
it (`alacritty = { id = "Alacritty.Alacritty"; scope = "machine"; }`;
`fromWinget` takes the same form), and a home configuration that finds a
machine-scope package in `home.packages` does not install it: it exports the
id on the read-only `winpkgs.machinePackages`, and the system configuration
that lists the home in `winpkgs.homes` installs it, elevated, with machine
scope. This is `home-manager.useUserPackages` -- the user declares, the system
installs -- and it keeps shared modules shared: `home.packages = [ pkgs.alacritty ]`
means the same thing on NixOS, macOS and Windows, and only the overlay and the
host's `homes` list know that Windows needs help. The mirror case, a user-only
installer in `environment.systemPackages`, is an assertion. Apply order
follows: system, then home.

Standalone home configurations only, for now. Embedding a user's home
configuration in the system one (`home-manager.users.<name>`-style) is possible
for the invoking user and left for later. The document carries `kind` (format
version 2); the runtime keeps state per kind and migrated the pre-split
per-scope directories on first use.

## Roadmap

| Slice | Scope |
|---|---|
| **0** | This scaffold: `windowsSystem`, registry/winget/file modules, plan/apply/rollback, bootstrap, CI. |
| 1 | First real apply against a desktop from WSL; `stewos` consumes winpkgs as an input. |
| 2 | Resources: `policy` (registry.pol / `PolicyFileEditor`), `service` (done: `windows.services`, per-user templates included), `optionalFeature` (done: `windows.features`), `scheduledTask` and `task` (done: `windows.scheduledTasks`), `font` (done), `shortcut`, `env` (done), `wallpaper` (done). |
| **3** | Done: `windows.explorer`, `.taskbar`, `.theme`, `.privacy`, `.keyboard`, `.developer` over the registry. Still open: `winpkgs.terminal` (a settings.json builder, so a file rather than registry), `winpkgs.startMenu`, and per-key ownership so `winpkgs/registryKey` can refuse to delete keys winpkgs did not create. |
| **3b** | Done: home configurations evaluate home-manager's modules; files, variables, PATH and packages translate. A command-running step exists (`winpkgs.activation`); `onChange` and `home.activation` stay unmapped, being POSIX shell. |
| 4 | `autounattend.xml` generation from the same module tree — layer zero of a clean install. Done: `system.build.installer`. Offline media (#44), done: installer manifests are read in pure Nix, the media carries the installers (`winpkgs.installer.offline`, above), and setup installs from them without winget, so nothing is fetched at first logon. |
| 4b | Done: package versions from a pinned `winget-pkgs` input, nixpkgs semantics, a floor at apply time (above). |
| 5 | Evaluate DSC v3 as an execution engine; scoop as a second package backend. |
