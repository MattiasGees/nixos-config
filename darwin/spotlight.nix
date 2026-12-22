#
#  Keep Spotlight out of source checkouts. Adds spotlight.excludedPaths to the
#  Data volume's Spotlight exclusion list (the same list as System Settings →
#  Spotlight → Search Privacy), then restarts mds so it takes effect.
#
#  Only adds: entries added by hand in System Settings are left alone, and
#  removing a path here doesn't remove it from the list.
#
#  Reading VolumeConfiguration.plist needs Full Disk Access, even as root, so
#  the terminal that runs `darwin-rebuild switch` must have it. Without it this
#  prints a warning and activation carries on.
#

{ config, pkgs, lib, user, ... }:
let
  plist = "/System/Volumes/Data/.Spotlight-V100/VolumeConfiguration.plist";

  # Append the missing paths to Exclusions, keeping the file's format.
  # Prints each path it added; prints nothing when all are already there.
  addExclusions = pkgs.writeText "spotlight-add-exclusions.py" ''
    import plistlib, sys

    path, want = sys.argv[1], sys.argv[2:]
    with open(path, "rb") as f:
        raw = f.read()
    fmt = plistlib.FMT_BINARY if raw.startswith(b"bplist") else plistlib.FMT_XML
    data = plistlib.loads(raw)
    exclusions = data.setdefault("Exclusions", [])
    added = [p for p in want if p not in exclusions]
    if added:
        exclusions.extend(added)
        with open(path, "wb") as f:
            plistlib.dump(data, f, fmt=fmt)
        for p in added:
            print(p)
  '';
in
{
  options.spotlight.excludedPaths = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [
      "/Users/${user}/Documents/git"
      "/Users/${user}/.paseo/worktrees"   # Paseo's per-agent checkouts
    ];
    description = "Directories Spotlight must not index.";
  };

  config.system.activationScripts.postActivation.text = lib.mkAfter ''
    # Spotlight exclusions (darwin/spotlight.nix)
    if spotlightAdded=$(${pkgs.python3}/bin/python3 ${addExclusions} ${plist} \
        ${lib.escapeShellArgs config.spotlight.excludedPaths} 2>&1); then
      if [ -n "$spotlightAdded" ]; then
        echo "spotlight: excluded from indexing:"
        echo "$spotlightAdded" | /usr/bin/sed 's/^/  /'
        /usr/bin/killall mds 2>/dev/null || true   # launchd restarts it with the new list
      fi
    else
      echo "spotlight: could not update ${plist} (does this terminal have Full Disk Access?):" >&2
      echo "$spotlightAdded" | /usr/bin/sed 's/^/  /' >&2
    fi
  '';
}
