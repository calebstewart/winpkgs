{
  lib,
  config,
  pkgs,
  winpkgsSrc,
  winpkgsKind,
  ...
}:
let
  cfg = config.winpkgs;

  # `pkgs` targets Windows; everything here runs on the machine doing the
  # evaluating, so it comes from the build platform's package set.
  bp = pkgs.buildPackages;

  failedAssertions = map (a: a.message) (lib.filter (a: !a.assertion) config.assertions);
  # `warnings` are printed when the closure is evaluated, as NixOS and home-manager do.
  withWarnings = x: lib.foldr (w: lib.warn w) x config.warnings;

  document = {
    version = 2;
    kind = winpkgsKind;
    name = cfg.name;
    settings = {
      prune = {
        inherit (cfg.prune)
          winget
          scoop
          scoopBuckets
          files
          services
          scheduledTasks
          features
          groupMembers
          ;
      };
      generations = {
        inherit (cfg.generations) keep deleteOlderThan;
      };
      substitutions = map (s: { inherit (s) from to; }) cfg.substitutions;
    };
    # Applied in this order. Services run what the rest installs, so they come
    # after it: a service restarted for a new binary finds it in place. Tasks
    # winpkgs defines run it too, and come with them, as do group members: the
    # group may be one an installer creates (docker-users). PATH order is
    # settled there as well, after the installs that add to PATH themselves --
    # a winget portable puts its links directory on the machine PATH as it
    # installs, and leading that directory before it exists would leave the
    # installer's own spelling of it at the end. Activations react to all of
    # it, so they come last (and the runtime runs them after pruning as well).
    resources = lib.concatMap (kind: lib.filter (r: rank r == kind) cfg.resources) [
      0
      1
      2
    ];
  };
  rank =
    r:
    if r.type == "winpkgs/activation" then
      2
    else if
      lib.elem r.type [
        "winpkgs/service"
        "winpkgs/task"
        "winpkgs/groupMember"
        "winpkgs/pathOrder"
      ]
    then
      1
    else
      0;

  ids = map (r: r.id) cfg.resources;
  duplicateIds = lib.filter (id: lib.count (x: x == id) ids > 1) (lib.unique ids);

  checked =
    if failedAssertions != [ ] then
      throw "\nFailed assertions:\n${lib.concatMapStrings (m: "- ${m}\n") failedAssertions}"
    else if duplicateIds != [ ] then
      throw "\nDuplicate resource ids:\n${lib.concatMapStrings (m: "- ${m}\n") duplicateIds}"
    else
      document;

  rawJson = bp.writeText "winpkgs-${cfg.name}.raw.json" (builtins.toJSON checked);

  # Strings no declared file may contain, because what they name is not there
  # on Windows. The store is the common case: a home-manager module that wraps
  # a Nix-built program (nixvim, a wrapped shell) writes where its plugins live
  # into its own config. The home tree adds its home-directory placeholder.
  forbiddenInFiles = [
    {
      needle = "${builtins.storeDir}/";
      why = "the Nix store, which does not exist on Windows";
      hint = "Install the program through winget and write a configuration that does not depend on store paths.";
    }
  ]
  ++ (config.system.build.forbiddenInFiles or [ ]);

  # A font package's files, flattened into one directory per package: the
  # runtime installs what it finds there, so nothing about the package's
  # layout has to be known at evaluation time. Refused here when a package
  # listed as a font has none.
  copyFonts = lib.concatMapStrings (e: ''
    mkdir -p $out/fonts/${e.closureName}
    n=0
    while IFS= read -r -d "" f; do
      b=$(basename "$f")
      if [ -e "$out/fonts/${e.closureName}/$b" ]; then
        echo "winpkgs: ${e.name} contains two font files named $b" >&2
        exit 1
      fi
      cp "$f" "$out/fonts/${e.closureName}/$b"
      n=$((n + 1))
    done < <(find ${e.package}/share/fonts -type f \( -iname '*.ttf' -o -iname '*.otf' -o -iname '*.ttc' \) -print0 2>/dev/null)
    if [ "$n" = 0 ]; then
      echo "winpkgs: ${e.name} is listed as a font but has no font files under share/fonts" >&2
      exit 1
    fi
  '') config.system.build.fontEntries;

  # Linking the distro's toplevel into the closure is what makes one `nix build`
  # build both halves.
  # Only a system configuration has a distro.
  wslToplevel =
    if (config.wsl.enable or false) then config.system.build.wsl.config.system.build.toplevel else null;
in
{
  system.build.document = checked;

  system.build.configJson = bp.runCommand "winpkgs-${cfg.name}.json" { } ''
    ${bp.jq}/bin/jq . ${rawJson} > $out
  '';

  # The self-contained closure: document + file contents + fonts + the runtime
  # that understands them. `nix run` executes bin/activate via meta.mainProgram.
  system.build.toplevel = withWarnings (
    bp.runCommand "winpkgs-${cfg.name}"
      {
        meta.mainProgram = "activate";
        passthru = {
          inherit (config.system.build) configJson document;
        };
      }
      ''
        mkdir -p $out/bin $out/files
        cp ${config.system.build.configJson} $out/config.json
        cp -r ${winpkgsSrc}/runtime $out/runtime
        chmod -R u+w $out/runtime
        ${lib.concatMapStrings (e: ''
          cp -r ${e.src} $out/files/${e.closureName}
        '') config.system.build.fileEntries}
        ${copyFonts}

        # A file whose content names something that does not exist on the
        # machine is refused here, by target, rather than discovered there.
        failed=0
        ${lib.concatMapStrings (f: ''
          bad=""
          ${lib.concatMapStrings (e: ''
            if grep -rIqF -- ${lib.escapeShellArg f.needle} $out/files/${e.closureName}; then
              bad="$bad  ${e.target}"$'\n'
            fi
          '') config.system.build.fileEntries}
          if [ -n "$bad" ]; then
            echo "winpkgs: these files reference ${f.why}:" >&2
            printf '%s' "$bad" >&2
            echo ${lib.escapeShellArg f.hint} >&2
            failed=1
          fi
        '') forbiddenInFiles}
        [ "$failed" = 0 ] || exit 1

        ${lib.optionalString (wslToplevel != null) "ln -s ${wslToplevel} $out/wsl"}
        substitute ${winpkgsSrc}/runtime/activate.sh $out/bin/activate --subst-var out
        chmod +x $out/bin/activate
      ''
  );
}
