# Build the inner nixpak/bwrap-wrapped package from app.storage + features.
# Shared by the nixpak (in-session) and systemd (stash) backends.
#
#   stashAtHome = false → in-session nixpak: stash entries bind
#                         [stashPath -> ~/path] (jrt reaches the jrt-owned leaf
#                         through the 0711-root parents directly).
#   stashAtHome = true  → systemd backend: the root service has already grafted
#                         each stash leaf onto ~/path inside its private mount
#                         namespace, so the inner bwrap binds ~/path same-same
#                         (it must NOT touch the 0700-root stash path itself,
#                         which it can't traverse as jrt).
#
# Stash binds are HARD (--bind via bind.rwHard): the source is guaranteed by
# tmpfiles / the service, so a missing source must fail the sandbox loudly, not
# silently skip and run ephemeral.
#
# TODO: replace nixpak with our own launcher, written in Rust or O(x)Caml: it
# would build the bwrap command line from app.storage and the capabilities
# directly, without the source patches below.
{
  appCfg,
  cfg,
  lib,
  pkgs,
  inputs,
  storage,
  stashAtHome ? false,
  # When the app runs as a DIFFERENT uid than jrt (dedicated), relative extraBinds
  # (shared jrt data like a vault) must resolve against jrt's home literal, not the
  # app's own $HOME. null → resolve against $HOME (same-uid).
  sharedHome ? null,
  # Cross-uid document portal (dedicated only): a [src dst] pair binding the
  # runScript-relayed doc FUSE at jrt's IDENTITY path inside the sandbox, so the
  # doc:// paths the portal returns (jrt-absolute) resolve. null → same-uid, where
  # nixpak's own mountDocumentPortal already handles it. See lib/backends/systemd.nix.
  docBind ? null,
  # Dedicated apps proxy D-Bus through the jrt-side bridge, which is where the filter
  # belongs — it's the trusted-uid boundary, and it avoids chaining two
  # xdg-dbus-proxy --filter instances (that breaks: see systemd.nix). true → run
  # nixpak's INNER proxy TRANSPARENT (no --filter); the bridge filters instead.
  transparentDbus ? false,
  # Dedicated only: expose jrt's X socket (/tmp/.X11-unix) + DISPLAY to the sandbox so
  # the app can use XWayland. Auth is granted by the launcher's xhost. See
  # nixos/modules/apps/xwayland-forward.md.
  x11Forward ? false,
  # Per-app shared downloads (dedicated only): bind jrt's ~/Downloads/<app> in AS the
  # app's ~/Downloads, so saved files land host-visible under a per-app subdir instead
  # of the app's hidden home. null → off. Value is the app name (the subdir).
  sharedDownloads ? null,
  # Host override for the gpu capability's device-node list
  # (modules.sandbox.gpuDevices). null → capabilities-nixpak.nix default (all GPUs).
  gpuDevices ? null,
  # The sandbox broker's socket for this sandbox (modules/system/sandbox-broker.nix),
  # relative to the sandbox's $XDG_RUNTIME_DIR; bound at /run/sbx/broker.sock.
  # Soft: absent when the broker isn't running. null → none.
  brokerSocketName ? null,
  # The broker's filtered PulseAudio socket for this sandbox, relative to
  # $XDG_RUNTIME_DIR, bound over pulse/native (same-uid apps, whose runtime dir
  # is the user's own). null → the sandbox's own pulse/native as is (the systemd
  # backend relays the filtered socket there itself).
  pulseSocketName ? null,
  # systemd + dedicatedUser + sandbox.appearAsUser: the app runs as app-<name> but
  # sees itself as the user. { uid; gid; home; oldHome; } — bwrap maps the app's
  # uid/gid to the user's, the runScript has put the app's home at the user's
  # home (`home`) in its mount namespace, and the app's previous home path
  # (`oldHome`) stays bound to the same data for paths saved before. sharedHome
  # is then the runScript's stage of the user's real home. null → off.
  identity ? null,
}:
let
  nixpakSrc = inputs.nixpak or (builtins.throw "nixpak not available - add nixpak to flake inputs");
  # nixpak hardcodes `--filter` on its inner proxy (modules/launch.nix). Patch the
  # source to gate it on a new `dbus.filter` option (default true), so the inner
  # proxy can run transparently for dedicated apps. nixpak's lib is `import ./modules`
  # (flake.lib.nixpak), so we import the patched modules the same way.
  patchedNixpak = pkgs.applyPatches {
    name = "nixpak-dbus-filter-toggle";
    src = nixpakSrc;
    postPatch = ''
      substituteInPlace modules/dbus.nix --replace-fail \
        'mountDocumentPortal = mkOption {' \
        'filter = mkOption { default = true; type = bool; description = "Apply xdg-dbus-proxy --filter (deny-by-default); off = transparent relay."; }; mountDocumentPortal = mkOption {'
      substituteInPlace modules/launch.nix --replace-fail \
        '++ config.dbus.args ++ [ "--filter" ];' \
        '++ config.dbus.args ++ (optional config.dbus.filter "--filter");'
      # The inner proxy is our patched build (overlays: xdg-dbus-proxy-sbx), which
      # knows --own-numbered (features/system-tray.nix). An app that passes
      # --signal-callers (Steam) gets the build that has it instead, and is
      # the only one to run that build (overlays: xdg-dbus-proxy-signal-callers).
      substituteInPlace modules/launch.nix --replace-fail \
        "\''${pkgs.xdg-dbus-proxy}/bin/xdg-dbus-proxy" \
        "\''${if builtins.elem \"--signal-callers\" config.dbus.args then pkgs.xdg-dbus-proxy-signal-callers else pkgs.xdg-dbus-proxy-sbx}/bin/xdg-dbus-proxy"
      # bubblewrap.uid/gid: the uid/gid the app sees inside its user namespace
      # (bwrap --uid/--gid, which need a definite --unshare-user).
      substituteInPlace modules/bubblewrap.nix --replace-fail \
        '    dieWithParent = mkOption {' \
        '    uid = mkOption { default = null; type = types.nullOr types.int; description = "UID inside the sandbox (bwrap --uid)."; };
    gid = mkOption { default = null; type = types.nullOr types.int; description = "GID inside the sandbox (bwrap --gid)."; };
    preLaunch = mkOption { default = ""; type = types.lines; description = "Shell run by the wrapper (makeWrapper --run, bash -e) before the launcher reads its bwrap args."; };
    dieWithParent = mkOption {'
      # bubblewrap.preLaunch: host-side shell in the wrapper, before nixpak's
      # launcher resolves the bwrap args (the git guard below sets env vars there).
      substituteInPlace modules/launch.nix --replace-fail \
        '"--set BWRAP_EXE ''${config.bubblewrap.package}/bin/bwrap"' \
        '(optionals (config.bubblewrap.preLaunch != "") "--run ''${escapeShellArg config.bubblewrap.preLaunch}") "--set BWRAP_EXE ''${config.bubblewrap.package}/bin/bwrap"'
      substituteInPlace modules/launch.nix --replace-fail \
        '    "--unshare-user-try"' \
        '    "--unshare-user-try"
    (optionals (config.bubblewrap.uid != null) [ "--unshare-user" "--uid" (toString config.bubblewrap.uid) "--gid" (toString config.bubblewrap.gid) ])'
      # bubblewrap.disableUserns: bwrap --disable-userns, so the app can't make
      # nested user namespaces (bwrap-syscalls.nix sets it from
      # capabilities.nestedUserns). It needs a definite --unshare-user (with
      # only --unshare-user-try bwrap refuses it); a second one, with uid set,
      # is harmless. The anchor is the uid/gid patch's own line above (which
      # it leaves unindented: this string's common indentation is stripped).
      substituteInPlace modules/bubblewrap.nix --replace-fail \
        'dieWithParent = mkOption {' \
        '    disableUserns = mkOption { default = false; type = types.bool; description = "bwrap --disable-userns: no nested user namespaces."; };
    dieWithParent = mkOption {'
      substituteInPlace modules/launch.nix --replace-fail \
        '    (optionals (!config.bubblewrap.shareIpc) "--unshare-ipc")' \
        '    (optionals config.bubblewrap.disableUserns [ "--unshare-user" "--disable-userns" ])
    (optionals (!config.bubblewrap.shareIpc) "--unshare-ipc")'
      # Mount tmpfs entries BEFORE the binds (upstream mounts them after), so a
      # bind under a tmpfs path — $PWD under /tmp, /tmp/.X11-unix, anything under a
      # tmpfs $HOME — stays visible instead of being hidden by it.
      sed -i -e '/^    tmpfs$/d' -e 's/^    bindPaths$/    tmpfs\n    bindPaths/' modules/launch.nix
      [ "$(grep -c '^    tmpfs$' modules/launch.nix)" = 1 ] \
        && grep -A1 '^    tmpfs$' modules/launch.nix | grep -q '^    bindPaths$' \
        || { echo "nixpak launch.nix tmpfs reorder did not apply" >&2; exit 1; }
      # bubblewrap.bind.afterStore: read-only binds (--ro-bind-try) emitted
      # AFTER the entire-store bind, the last mount, so they can cover /nix
      # (features/nix-store.nix: the sbx-nix daemon's view of the store). Only
      # with bindEntireStore: otherwise nixpak appends the closure's binds
      # after everything, and evaluation fails instead.
      substituteInPlace modules/bubblewrap.nix --replace-fail \
        '    bindEntireStore = mkEnableOption' \
        '    bind.afterStore = mkOption { description = "Read-only paths bound after the entire-store bind (so they can cover /nix)."; type = bindType; default = []; };
    bindEntireStore = mkEnableOption'
      substituteInPlace modules/launch.nix --replace-fail \
        '    (optionals config.bubblewrap.bindEntireStore (bindRo "/nix/store"))' \
        '    (optionals config.bubblewrap.bindEntireStore (bindRo "/nix/store"))
    (if config.bubblewrap.bind.afterStore != [ ] && !config.bubblewrap.bindEntireStore then throw "bubblewrap.bind.afterStore needs bindEntireStore: without it the closure binds come after it" else map bindRo config.bubblewrap.bind.afterStore)'
    '';
  };
  mkNixPak = (import "${patchedNixpak}/modules") { inherit lib pkgs; };
  bindPath = import ../paths.nix { inherit lib; };
  # Nested user namespaces and the seccomp filter (sbx.syscalls, set from the
  # capabilities in capabilities-nixpak.nix).
  syscallsModule = (import ./bwrap-syscalls.nix { inherit lib pkgs; }).module;

  # ── Git guard ──────────────────────────────────────────────────────────────
  # A folder the sandbox gets read-write must not let it change what the HOST's
  # git runs when the user later runs git there: <root>/.git/config (aliases,
  # core.fsmonitor, core.pager, filters, ...) and <root>/.git/hooks are
  # read-only inside (the user's ask: "make git ro"), and so are
  # .git/commondir and .git/config.worktree where they exist. .git itself is
  # bound onto itself, so the sandbox can't rename it away and put its own in
  # its place (a mount point can't be renamed or removed: EBUSY). A .git FILE
  # (a linked worktree's or submodule's "gitdir: ..." pointer) is bound
  # read-only, so it can't be pointed at a gitdir of the sandbox's.
  #
  # Inside, git still commits, branches, checks out, fetches, pushes, stashes
  # and gcs; what writes .git/config fails ("could not write config file
  # .git/config: Device or resource busy"): git config, git remote add,
  # branch --set-upstream-to, push -u (its tracking setup), submodule init.
  #
  # Each root's binds are bind-try (skipped when the source is missing; bwrap
  # never creates anything on the host for a missing SOURCE), but bwrap fails
  # outright on a source path THROUGH a file (.git/config when .git is a
  # worktree's .git file: ENOTDIR). So the wrapper (bubblewrap.preLaunch, on
  # the host side, before the launcher reads its args) looks at each root and
  # exports SBX_GIT_<key>_D (a real .git directory) or SBX_GIT_<key>_F (a
  # regular .git file); unset, a source falls back to a path that can't exist
  # (/var/empty is root's and empty) and its binds are skipped. Ordering: our
  # patched nixpak emits tmpfs, bind.rw, bind.ro, then the hard binds (see its
  # launch.nix); the pins are mkAfter in bind.rw, so they land on top of every
  # folder bind, and the read-only binds come after all of them.
  #
  # The wrapper also makes a missing .git/hooks (a repo made with an empty
  # template) as an empty folder, when it's the caller's own: git's behaviour
  # doesn't change, and the read-only bind then has something to cover (a
  # mount needs an existing target, and one bwrap made would be left on disk).
  #
  # Not covered (no mount can cover a name that doesn't exist yet without
  # leaving a file on the host):
  #   - .git/commondir created inside: git then takes config and hooks from the
  #     directory it names (one of the sandbox's) on the host's next git run.
  #   - a repo the sandbox makes (git init/clone), or a .git it makes in any
  #     subfolder, and a gitlink it adds to the index pointing at a nested repo
  #     of its own: the host's `git status` at the root recurses into that
  #     submodule and runs its config's core.fsmonitor/filters. Also the
  #     existing submodules' .git/modules/*/{config,hooks}.
  #   - folders it gets that CONTAIN repos (the guard is per granted root).
  #   - a repo whose .git didn't exist when the sandbox started (persistent
  #     group sandboxes: git init in a project afterwards).
  #   - a .git/config or .git/hooks that is a symlink: bwrap binds over what it
  #     points to, and the link itself stays replaceable.
  # So this raises the bar; a repo a sandbox could write is still one to look
  # at before running the host's git in it.
  #
  # Roots: sbx.gitGuard.<key> = { src; dst; }: `src` the root's host path as a
  # shell word (expanded in the wrapper: "$PWD", "$HOME"/x), `dst` its path in
  # the sandbox (a sloth value). Keys are hashes of both, so the same root
  # declared by several modules (a group's members) merges into one. A module
  # with a fixed `key`, so a group sandbox importing every member's module
  # evaluates it once.
  gitGuardModule =
    {
      config,
      lib,
      sloth,
      ...
    }:
    let
      roots = config.sbx.gitGuard;
      absent = "/var/empty/.sbx-no-git";
      var = k: kind: "SBX_GIT_${k}_${kind}";
      gitDir = k: sloth.envOr (var k "D") absent;
      dstGit = r: sloth.concat' r.dst "/.git";
      readOnly = [
        "config"
        "config.worktree"
        "commondir"
        "hooks"
      ];
      mkdir = "${pkgs.coreutils}/bin/mkdir";
      check = k: r: ''
        __sbx_g=${r.src}/.git
        if [ -d "$__sbx_g" ] && [ ! -L "$__sbx_g" ]; then
          if [ ! -e "$__sbx_g/hooks" ] && [ ! -L "$__sbx_g/hooks" ] && [ -O "$__sbx_g" ]; then
            ${mkdir} -m 0755 -- "$__sbx_g/hooks" 2>/dev/null || true
          fi
          export ${var k "D"}="$__sbx_g"; unset ${var k "F"}
        elif [ -f "$__sbx_g" ] && [ ! -L "$__sbx_g" ]; then
          export ${var k "F"}="$__sbx_g"; unset ${var k "D"}
        else
          unset ${var k "D"} ${var k "F"}
        fi
      '';
    in
    {
      key = "sbx-git-guard";
      options.sbx.gitGuard = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        default = { };
        description = "Read-write roots whose .git the sandbox may not repoint or reconfigure (see nixpak-pkg.nix).";
      };
      config = lib.mkIf (roots != { }) {
        bubblewrap.preLaunch = lib.concatStrings (lib.mapAttrsToList check roots) + "unset __sbx_g\n";
        bubblewrap.bind.rw = lib.mkAfter (
          lib.mapAttrsToList (k: r: [
            (gitDir k)
            (dstGit r)
          ]) roots
        );
        bubblewrap.bind.ro = lib.mkAfter (
          lib.concatLists (
            lib.mapAttrsToList (
              k: r:
              map (n: [
                (sloth.concat' (gitDir k) "/${n}")
                (sloth.concat' (dstGit r) "/${n}")
              ]) readOnly
              ++ [
                [
                  (sloth.envOr (var k "F") absent)
                  (dstGit r)
                ]
              ]
            ) roots
          )
        );
      };
    };
  # One root: its sbx.gitGuard entry, keyed by a hash of where it is.
  gitRoot =
    src: dst:
    let
      key = builtins.hashString "sha256" (
        builtins.toJSON [
          src
          dst
        ]
      );
    in
    {
      ${builtins.substring 0 16 key} = { inherit src dst; };
    };
in
let
  # The app's sandbox as a nixpak module, without its entry point: this app's
  # own wrapper below, or one member of a persistent group's shared sandbox
  # (nixpak-group.nix), which imports every member's.
  appModule =
    {
      config,
      lib,
      pkgs,
      sloth,
      ...
    }:
    {
      # Layer-1 capabilities lowered to bwrap, alongside the raw-nixpakModules
      # escape hatch (both consumed by this bwrap lowering; they compose freely).
      imports =
        appCfg.nixpakModules
        # x11Forward reuses the existing x11 capability (binds /tmp/.X11-unix, no
        # XAUTHORITY — nixpak's sockets.x11 handler DOES read XAUTHORITY and panics
        # when unset, which is why we go through the capability, not that socket).
        ++ [
          (import ../capabilities-nixpak.nix (
            { inherit lib; } // lib.optionalAttrs (gpuDevices != null) { inherit gpuDevices; }
          ) (appCfg.capabilities // { x11 = appCfg.capabilities.x11 || x11Forward; }))
          gitGuardModule
          syscallsModule
        ]
        ++ cfg.sandbox.nixpakModules;

      # The git guard (gitGuardModule above) on every read-write extraBind (a
      # group's projects among them): checked at its source, bound at its path
      # in the sandbox, as the binds below resolve them. ($PWD's, for
      # capabilities.cwd, is in capabilities-nixpak.nix.)
      sbx.gitGuard =
        let
          lit = lib.escapeShellArg;
        in
        lib.mkMerge (
          lib.concatMap (
            p:
            if bindPath.isAbsolute p then
              if identity != null && lib.hasPrefix "${identity.home}/" p then
                [ (gitRoot (lit "${sharedHome}/${lib.removePrefix "${identity.home}/" p}") p) ]
              else
                [ (gitRoot (lit p) p) ]
            else if bindPath.isPwdRelative p then
              [ (gitRoot ''"$PWD"/${lit p}'' (sloth.concat' (sloth.env "PWD") "/${p}")) ]
            else if sharedHome != null then
              [ (gitRoot (lit "${sharedHome}/${p}") (sloth.concat' sloth.homeDir "/${p}")) ]
              ++ lib.optional (identity != null) (gitRoot (lit "${sharedHome}/${p}") "${identity.oldHome}/${p}")
            else
              [ (gitRoot ''"$HOME"/${lit p}'' (sloth.concat' sloth.homeDir "/${p}")) ]
          ) cfg.sandbox.extraBinds
        );

      # (X11 forward: the socket is bound via the x11 capability above, DISPLAY comes
      # from gui.nix's envOr "DISPLAY" ":0", and auth from the launcher's xhost.)
      bubblewrap.network = lib.mkOverride 999 false;
      bubblewrap.env = appCfg.environment;

      bubblewrap.uid = lib.mkIf (identity != null) identity.uid;
      bubblewrap.gid = lib.mkIf (identity != null) identity.gid;

      # Stash entries (parent-first from storage.entries) — hard bind.
      bubblewrap.bind.rwHard = map (
        e:
        if stashAtHome then
          sloth.concat' sloth.homeDir "/${e.path}"
        else
          [
            e.stashPath
            (sloth.concat' sloth.homeDir "/${e.path}")
          ]
      ) (lib.filter (e: e.location == "stash") storage.entries);

      bubblewrap.bind.rw =
        # home-located entries: same-path bind of the impermanence-mounted ~/path
        # (soft — may legitimately not exist yet).
        (map (e: sloth.concat' sloth.homeDir "/${e.path}") (
          lib.filter (e: e.location == "home") storage.entries
        ))
        # extra binds. For a dedicated uid, a home-relative extraBind means "share
        # jrt's ~/<p> into this app" — and we bind it at the APP's OWN ~/<p> (a [src
        # dst] pair: jrt's path → app's home path), so e.g. extraBinds=["Downloads"]
        # makes the app's default ~/Downloads transparently BE jrt's ~/Downloads
        # (host-visible, no download-dir pref to change). The launcher ACLs the jrt-side
        # source (systemd.nix). Same-uid apps and absolute/$PWD paths bind as-is.
        #
        # appearAsUser (identity): $HOME is the user's home path, which the runScript
        # has made the app's home, so jrt's real data comes from its stage
        # (sharedHome), and the app's previous home path gets the same view: its
        # home first, then each shared bind again under it. Only for an app that
        # keeps data: an ephemeral one (no storage entries, e.g. the browsers with
        # a tmpfs home) must not get its on-disk home, writable and kept across
        # launches, at the old path.
        ++ lib.optional (identity != null && storage.entries != [ ]) [
          sloth.homeDir
          identity.oldHome
        ]
        ++ (lib.concatMap (
          p:
          if bindPath.isAbsolute p then
            if identity != null && lib.hasPrefix "${identity.home}/" p then
              [
                [
                  "${sharedHome}/${lib.removePrefix "${identity.home}/" p}"
                  p
                ]
              ]
            else
              [ p ]
          else if bindPath.isPwdRelative p then
            [ (sloth.concat' (sloth.env "PWD") "/${p}") ]
          else if sharedHome != null then
            [
              [
                "${sharedHome}/${p}"
                (sloth.concat' sloth.homeDir "/${p}")
              ]
            ]
            ++ lib.optional (identity != null) [
              "${sharedHome}/${p}"
              "${identity.oldHome}/${p}"
            ]
          else
            [ (sloth.concat' sloth.homeDir "/${p}") ]
        ) cfg.sandbox.extraBinds)
        # Per-app shared downloads: jrt's ~/Downloads/<app> → the app's ~/Downloads.
        # The launcher ACLs the jrt-side subdir + tmpfiles creates it (systemd.nix).
        ++ lib.optional (sharedDownloads != null) [
          "${sharedHome}/Downloads/${sharedDownloads}"
          (sloth.concat' sloth.homeDir "/Downloads")
        ]
        ++ lib.optional (sharedDownloads != null && identity != null) [
          "${sharedHome}/Downloads/${sharedDownloads}"
          "${identity.oldHome}/Downloads"
        ]
        # Cross-uid doc-portal identity bind (dedicated). Soft (--bind-try): the
        # runScript only relays it when jrt actually has a doc portal running.
        ++ lib.optional (docBind != null) docBind
        ++ lib.optional (brokerSocketName != null) [
          (sloth.concat' sloth.runtimeDir "/${brokerSocketName}")
          "/run/sbx/broker.sock"
        ]
        ++ lib.optional (pulseSocketName != null && appCfg.capabilities.audio) [
          (sloth.concat' sloth.runtimeDir "/${pulseSocketName}")
          (sloth.concat' sloth.runtimeDir "/pulse/native")
        ];
      # Read-only extra binds (same-uid apps only: systemd.nix refuses them for
      # a dedicated uid, which would need jrt's data ACL'd to it).
      bubblewrap.bind.ro = map (
        p:
        if bindPath.isAbsolute p then
          p
        else if bindPath.isPwdRelative p then
          sloth.concat' (sloth.env "PWD") "/${p}"
        else
          sloth.concat' sloth.homeDir "/${p}"
      ) (cfg.sandbox.extraBindsReadOnly or [ ]);
      bubblewrap.sockets.pulse = lib.mkIf (pulseSocketName != null) (lib.mkForce false);
    };

  built = mkNixPak {
    config = {
      imports = [ appModule ];
      app.package = cfg.package;
      app.binPath = "bin/${appCfg.packageName}";
      # Dedicated apps: run the inner proxy transparent and let the jrt-side bridge
      # be the (single) filter. Same-uid apps keep the inner filter (default true).
      dbus.filter = !transparentDbus;
    };
  };
in
{
  inherit appModule mkNixPak;
  package = built.config.env;
  # nixpak's generated .flatpak-info (Application name = the app-id, session-bus
  # policy). The systemd backend binds this onto the cross-uid bridge's /proc/root
  # so the portal identifies the dedicated app as sandboxed → hands out doc:// paths.
  flatpakInfoFile = built.config.flatpak.infoFile;
  # The flatpak app-id — used to scope the cross-uid doc-portal bind to this app's
  # by-app/<appId> subtree instead of the whole doc FUSE.
  appId = built.config.flatpak.appId;
  # Whether the sandbox gets a Wayland socket (gui.nix / capabilities.wayland).
  # The backends then hand it a wp_security_context_v1 socket, never the raw one.
  usesWayland = built.config.bubblewrap.sockets.wayland;
  # nixpak's inner launcher script; its env rewrites absolute Exec=/D-Bus paths
  # in share/ to point here (see the Wayland wrapper in nixpak.nix).
  script = built.config.script;
  # The app's session-bus filter policies (--talk/--own/--call/--broadcast). With
  # the inner proxy transparent (transparentDbus), the jrt-side bridge applies these
  # as its --filter, so the filter lives on the trusted uid.
  dbusArgs = built.config.dbus.args;
}
