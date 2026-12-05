# Steam - Gaming platform

(import ../../../lib/apps.nix).mkApp (
  {
    config,
    lib,
    pkgs,
    ...
  }:
  {
    imports = [
      ../../../lib/features/gui.nix
      ../../../lib/features/needs-gpu.nix
      ../../../lib/features/network.nix
      ../../../lib/features/microphone.nix # in-game voice chat (asks you first)
      ../../../lib/features/xdg-desktop.nix
      # Proton, game wrapper scripts, and r2modman's modded-launch wrapper
      # (web_start_wrapper.sh, see r2modman.nix) all exec a hardcoded /bin/sh,
      # absent from a bwrap tmpfs root.
      ../../../lib/features/bin-sh.nix
      # The Steam client (and most Proton games) are X11/XWayland-only.
      ../../../lib/features/x11.nix
    ];

    config.app = {
      name = "steam";
      # MangoHud in Steam's FHS env, where a game's launch options
      # (`mangohud %command%`) and pressure-vessel find it.
      package = pkgs.steam.override { extraPkgs = p: [ p.mangohud ]; };
      packageName = "steam";
      # The kernel surface Steam needs (lib/backends/bwrap-syscalls.nix):
      # pressure-vessel is bwrap and steamwebhelper is Chromium (user
      # namespaces), the client and many games are 32-bit (the i386 ABI;
      # their socket families then go unchecked), and Proton/Wine sets up
      # segments with modify_ldt.
      capabilities.nestedUserns = true;
      capabilities.seccomp = {
        i386 = true;
        modifyLdt = true;
      };
      # The client now starts inside the SteamRT3 container itself
      # (srt-client-container), whose steam-runtime-launcher-service must own
      # com.steampowered.PressureVessel.LaunchAlongsideSteam.Instance<pid> on
      # the session bus, or the client exits (code 69) before it shows a window.
      capabilities.dbus.policies."com.steampowered.PressureVessel.*" = "own";

      # Every storage entry is location = "home" (host-visible at ~, NOT a hidden
      # stash). Two reasons this is mandatory:
      #   1. r2modman (a separate same-uid sandbox) binds ~/.steam and
      #      ~/.local/share/Steam rw to install mods into Steam's game dirs — a stash
      #      would hide them from r2modman and break modding. (Full isolation waits on
      #      the steam+r2modman shared-namespace work.)
      #   2. the 135G library stays at its existing impermanence path — no data
      #      movement.
      # Same-uid nixpak (not dedicated): steam runs as jrt so jrt/r2modman can reach
      # the library; the sandbox is the boundary, not host-hiding.
      defaultBackend = "nixpak";
      storage = [
        # Library + installs: large (persisted, not backed up), host-visible.
        {
          path = ".steam";
          tier = "large";
          location = "home";
        }
        {
          path = ".local/share/Steam";
          tier = "large";
          location = "home";
        }
        # Non-Steam-cloud game saves: persist (backed up), host-visible.
        {
          path = ".local/share/FasterThanLight";
          tier = "persist";
          location = "home";
        }
        {
          path = ".local/share/Paradox Interactive/Stellaris";
          tier = "persist";
          location = "home";
        }
      ];

      # Controller support via uinput only. /dev/input is intentionally NOT
      # bound: it exposes every evdev node (keyboards included = keylogging), and
      # the sandbox runs as jrt. If a specific physical controller needs raw evdev
      # later, add a udev-scoped rule for that device rather than all of /dev/input.
      nixpakModules = [
        (
          { lib, sloth, ... }:
          {
            # That launcher service tells its caller (steam-runtime-launch-client,
            # which owns no bus name) that a process has exited with a signal
            # addressed to it, which the bus filter drops: the client then waits
            # for ever and Steam never opens (steam-for-linux#13863; fixed in
            # steam-runtime-tools 0.20261110, which the client doesn't ship yet).
            # Steam alone runs a filter build that lets such a signal through
            # (overlays/xdg-dbus-proxy-signal-callers.patch). Drop this once the
            # client's launcher broadcasts ProcessExited.
            dbus.args = [ "--signal-callers" ];

            bubblewrap.bind.dev = [
              "/dev/uinput"
            ];

            bubblewrap.bind.rw = [
              # r2modman mod data
              (sloth.concat' sloth.homeDir "/.config/r2modmanPlus-local")
            ];
          }
        )
      ];

      # Gamescope — micro-compositor for running games in an isolated Wayland
      # session (upscaling, frame limiting, HDR). Enabling it here installs the
      # binary with the CAP_SYS_NICE capability needed for realtime scheduling.
      # Use via Steam per-game launch options: `gamescope -- %command%`.
      customConfig =
        { lib, ... }:
        {
          # Game VM sizing (shared by prismlauncher, lunar-client): 12 vCPUs, pinned
          # in pairs on six whole cores of the second CCD (two left free beside
          # them; at 16, which fills the CCD, the fork finds no layout wins);
          # 24 GiB, committed whole at start; a 24 GiB window, of which one game
          # may hold 90% of each zone.
          modules.apps.steam.sandbox.vm.vcpus = lib.mkDefault 12;
          modules.apps.steam.sandbox.vm.memory = lib.mkDefault 24576;
          modules.apps.steam.sandbox.vm.gpuMemoryMiB = lib.mkDefault 24576;
          modules.apps.steam.sandbox.vm.gpuMemoryProcessPercent = lib.mkDefault 90;
          # Slice, shared core-scheduling cookie, smt pinning, THP, ntsync.
          modules.apps.steam.sandbox.vm.tuning = lib.mkDefault "game";
          programs.gamescope.enable = true;
          # The OpenURI portal hands steam:// links (r2modman's modded launches,
          # store links) to the default handler: Steam's own sandboxed launcher.
          home-manager.users.jrt.xdg.mimeApps.defaultApplications."x-scheme-handler/steam" = [
            "steam.desktop"
          ];
        };
    };
  }
)
