# Packages installed through Scoop, and the buckets they come from. Scoop has
# no manifest tree to pin versions against here: an entry names the app and
# optionally the bucket it comes from, and `version`, when given, is a pin the
# installed version must equal.
{
  lib,
  config,
  winpkgsKind,
  ...
}:
let
  inherit (lib) mkOption types;
  sugar = import ./sugar.nix { inherit lib; };
  cfg = config.scoop;
  scope = sugar.scopeOfKind winpkgsKind;

  bucket = types.submodule {
    options = {
      name = mkOption {
        type = types.str;
        example = "extras";
        description = ''
          The bucket's name, as `scoop bucket add <name>` takes it.
        '';
      };
      source = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "https://github.com/ScoopInstaller/Extras";
        description = ''
          The bucket repository's URL. `null` loads one of Scoop's known
          buckets by name (`scoop bucket known` lists them).
        '';
      };
    };
  };

  distinct = f: ps: lib.unique (lib.filter (v: v != null) (map f ps));
  bucketSources = distinct (b: b.source);
  bucketsByName = lib.groupBy (b: b.name) cfg.buckets;
  buckets = lib.mapAttrsToList (name: bs: {
    inherit name;
    source =
      let
        sources = bucketSources bs;
      in
      if sources == [ ] then null else lib.head sources;
  }) bucketsByName;

  bucketConflicts = lib.concatLists (
    lib.mapAttrsToList (
      name: bs:
      lib.optional (lib.length (bucketSources bs) > 1) {
        assertion = false;
        message = "scoop.buckets: ${name} is given conflicting sources: ${lib.concatStringsSep ", " (bucketSources bs)}";
      }
    ) bucketsByName
  );

  scoopPackage = types.submodule {
    options = {
      name = mkOption {
        type = types.str;
        example = "neovim";
        description = ''
          The Scoop app name: the manifest file's name in its bucket, as
          `scoop install` takes it.
        '';
      };
      bucket = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "extras";
        description = ''
          The bucket to install the app from, when more than one carries the
          name. `scoop buckets` adds the bucket first when it is declared there.
          Used when the app is installed; an install already present is not
          moved between buckets. `null` lets Scoop search its buckets.
        '';
      };
      version = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "0.13.0";
        description = ''
          Pin the installed version: an install at another version is changed
          to this one with `scoop install <app>@<version>` (and `scoop reset`
          if Scoop leaves the old one current). `null` means present is
          enough -- an installed app is not updated or downgraded.
        '';
      };
      scope = mkOption {
        type = types.nullOr (
          types.enum [
            "user"
            "machine"
          ]
        );
        default = null;
        description = ''
          Where to install it: `user` (Scoop's default root) or `machine`
          (`--global`, which needs elevation). Defaults to the scope of the
          configuration: `user` in a home configuration, `machine` in a
          system one; the other scope is an error, since that package belongs
          in the other configuration.
        '';
      };
    };
  };

  byName = lib.groupBy (p: p.name) cfg.packages;
  merged = lib.mapAttrsToList (
    name: ps:
    let
      buckets = distinct (p: p.bucket) ps;
      versions = distinct (p: p.version) ps;
      scopes = distinct (p: p.scope) ps;
    in
    {
      inherit name;
      bucket = if buckets == [ ] then null else lib.head buckets;
      version = if versions == [ ] then null else lib.head versions;
      scope = if scopes == [ ] then null else lib.head scopes;
    }
  ) byName;

  conflicts = lib.concatLists (
    lib.mapAttrsToList (
      name: ps:
      lib.optional (lib.length (distinct (p: p.version) ps) > 1) {
        assertion = false;
        message = "scoop.packages: ${name} is pinned to conflicting versions: ${
          lib.concatStringsSep ", " (distinct (p: p.version) ps)
        }";
      }
      ++ lib.optional (lib.length (distinct (p: p.bucket) ps) > 1) {
        assertion = false;
        message = "scoop.packages: ${name} is given conflicting buckets";
      }
      ++ lib.optional (lib.length (distinct (p: p.scope) ps) > 1) {
        assertion = false;
        message = "scoop.packages: ${name} is given conflicting scopes";
      }
    ) byName
  );

  installerScope = p: if p.scope != null then p.scope else scope;
  wrongKind = lib.filter (p: p.scope != null && p.scope != scope) merged;
in
{
  options.scoop = {
    buckets = mkOption {
      type = types.listOf (types.coercedTo types.str (name: { inherit name; }) bucket);
      default = [ ];
      example = lib.literalExpression ''
        [
          "extras"
          {
            name = "my-bucket";
            source = "https://github.com/me/scoop-bucket";
          }
        ]
      '';
      description = ''
        Scoop buckets to add before packages from them are installed. A bare
        string is the name of one of Scoop's known buckets; an entry with a
        `source` adds a bucket from a repository URL. Listing a name more than
        once is fine; the entries are merged and must not disagree on `source`.
      '';
    };

    packages = mkOption {
      type = types.listOf (types.coercedTo types.str (name: { inherit name; }) scoopPackage);
      default = [ ];
      example = lib.literalExpression ''
        [
          "neovim"
          { name = "firefox"; bucket = "extras"; }
          { name = "nodejs"; version = "26.15.1"; }
        ]
      '';
      description = ''
        Packages to install with Scoop. A bare string is the app name. Listing a
        name more than once (e.g. from several modules) is fine; the entries are
        merged and must not disagree on `bucket`, `version` or `scope`.
      '';
    };
  };

  config = {
    assertions =
      bucketConflicts
      ++ conflicts
      ++ [
        {
          assertion = wrongKind == [ ];
          message = "scoop.packages: ${lib.concatStringsSep ", " (map (p: p.name) wrongKind)}: scope `${
            sugar.scopeOfKind (if winpkgsKind == "system" then "home" else "system")
          }` belongs in the ${if winpkgsKind == "system" then "home" else "system"} configuration";
        }
      ];

    # Buckets come before the packages that install from them.
    winpkgs.resources =
      map (b: {
        type = "winpkgs/scoopBucket";
        id = b.name;
        inherit scope;
        properties = { inherit (b) name source; };
      }) buckets
      ++ map (p: {
        type = "winpkgs/scoop";
        id = p.name;
        inherit scope;
        properties = {
          inherit (p)
            name
            bucket
            version
            ;
          scope = installerScope p;
        };
      }) merged;
  };
}
