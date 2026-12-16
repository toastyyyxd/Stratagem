{
  description = "Zig project flake";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";

    zig2nix.url = "github:cloudef/zig2nix";

    zls-overlay.url = "github:zigtools/zls";
    zls-overlay.inputs.nixpkgs.follows = "nixpkgs";

    z-wgpu-native.url = "git+https://git.toastyx.dev/toasty/z-wgpu-native.git?ref=refs/tags/v1.4.0-zig0.18-dev";
  };

  outputs = { self, flake-utils, zig2nix, z-wgpu-native, zls-overlay, ... }:
    flake-utils.lib.eachDefaultSystem (system: let

      zig-bin = zig2nix.outputs.packages.${system}.zig-master;

      env = zig2nix.outputs.zig-env.${system} { zig = zig-bin; };

      hostPkgs = env.pkgs;
      inherit (hostPkgs) lib;

      zls = zls-overlay.packages.${system}.zls;

      z-wgpu-native-pkg = z-wgpu-native.packages.${system}.default;
      depsBuildInputs = z-wgpu-native-pkg.buildInputs ++ [ hostPkgs.hwloc ];

      # NB: don't inherit z-wgpu-native's nativeBuildInputs here: that drags in
      # rust/cargo hooks which run against this pure-Zig derivation and fail at
      # unpack with an unset cargoDeps.
      depsNativeBuildInputs = [ hostPkgs.pkg-config ];

      packages = rec {
        foreign = env.package {
          src = lib.cleanSource ./.;
          nativeBuildInputs = depsNativeBuildInputs;
          buildInputs = depsBuildInputs;
          zigPreferMusl = true;
        };

        default = foreign.override (attrs: {
          zigPreferMusl = false;
          # Pin the host glibc version, otherwise zig targets plain "gnu" and
          # rejects the nixpkgs-built shared libraries newer symbol versions.
          zigTarget = "${system}-gnu.${hostPkgs.stdenv.cc.libc.version}";
          zigWrapperBins = [];
          zigWrapperLibs = attrs.buildInputs or [];
        });
      };

      # NB: pass the dependencies so `shell-runtime` exports PKG_CONFIG_PATH etc.,
      # otherwise `nix run`/`nix build` can't resolve hwloc.
      appDeps = depsBuildInputs ++ depsNativeBuildInputs;

      apps = {
        bundle = {
          type = "app";
          program = "${packages.foreign}/bin/default";
        };
        default = env.app appDeps "zig build run -- \"$@\"";
        build   = env.app appDeps "zig build \"$@\"";
        test    = env.app appDeps "zig build test -- \"$@\"";
        zig2nix = env.app [] "zig2nix \"$@\"";
      };

      devShells = {
        default = env.mkShell {
          buildInputs = packages.default.buildInputs;
          nativeBuildInputs = with hostPkgs; [
            python314Packages.lizard
            gdb
            zls
            zig-bin
            pkg-config
            hwloc
          ] ++ packages.default.nativeBuildInputs
            ++ packages.default.zigWrapperBins
            ++ packages.default.zigWrapperLibs;

          shellHook = ''
            export ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-cache"
            mkdir -p "$ZIG_GLOBAL_CACHE_DIR"
          '';
        };
      };

    in {
      inherit packages apps devShells;
    });
}
