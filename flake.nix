# Kymo (github.com/cbrnr/kymo) on Nix.
#
#   nix run github:DerAndereJohannes/kymo-nix -- file.vhdr   viewer, latest release
#   nix run github:DerAndereJohannes/kymo-nix#kymo-nightly   viewer, upstream main
#
# In a kymo checkout:
#   nix develop github:DerAndereJohannes/kymo-nix        dev shell (real GPU)
#   nix run github:DerAndereJohannes/kymo-nix#ci         CI checks on lavapipe
#   nix develop github:DerAndereJohannes/kymo-nix#test   dev shell for single tests on lavapipe
# In the dev shell, `kymo-ci` runs the CI checks; its args go to `cargo test`.
#
# overlays.default adds pkgs.kymo and pkgs.kymo-nightly, built with the user's nixpkgs.
# Other source: inputs.kymo-nix.inputs.kymo.url = "github:cbrnr/kymo/<commit>".
#
# The viewer needs the host's GPU driver (NixOS: hardware.graphics; elsewhere nixGL).
{
  description = "Kymo, a viewer for large EEG/MEG recordings: package, overlay and dev shells";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    kymo = {
      url = "github:cbrnr/kymo/v0.7.0";
      flake = false;
    };
    kymo-nightly = {
      url = "github:cbrnr/kymo";
      flake = false;
    };
  };

  outputs =
    {
      nixpkgs,
      kymo,
      kymo-nightly,
      ...
    }:
    let
      lib = nixpkgs.lib;
      forAllSystems =
        f: lib.genAttrs [ "x86_64-linux" "aarch64-linux" ] (system: f nixpkgs.legacyPackages.${system});

      # dlopen'd by winit and wgpu. Found via RPATH, so LD_LIBRARY_PATH doesn't leak into
      # child processes.
      libraryPath =
        pkgs:
        lib.makeLibraryPath (
          with pkgs;
          [
            wayland
            libxkbcommon
            vulkan-loader
            libGL
            # X11
            libx11
            libxcursor
            libxi
            libxrandr
            # system fonts in the UI tests
            fontconfig
          ]
        );

      mkKymo =
        pkgs: src:
        pkgs.rustPlatform.buildRustPackage {
          pname = "kymo";
          # <Cargo.toml version>+<commit>; a local source has no commit.
          version = "${(lib.importTOML "${src}/Cargo.toml").workspace.package.version}+${
            src.shortRev or src.dirtyShortRev or "local"
          }";
          inherit src;
          cargoLock.lockFile = "${src}/Cargo.lock";

          nativeBuildInputs = [ pkgs.pkg-config ];
          buildInputs = [ pkgs.aws-lc ];

          # Nix handles updates: no startup update check.
          postPatch = ''
            substituteInPlace crates/kymo/src/app.rs --replace-fail \
              'if self.options.settings.check_updates' \
              'if false && self.options.settings.check_updates'
          '';

          # Upstream's line tables would be stripped anyway: skip generating them.
          env.CARGO_PROFILE_RELEASE_DEBUG = "false";

          cargoBuildFlags = [
            "-p"
            "kymo"
          ];
          # Viewer tests need a GPU and fonts; kymo-ci runs them.
          cargoTestFlags = [
            "-p"
            "kymo-core"
          ];

          # Same files as upstream's Linux release archive.
          postInstall = ''
            install -Dm644 packaging/linux/kymo.desktop $out/share/applications/kymo.desktop
            install -Dm644 packaging/linux/kymo.xml $out/share/mime/packages/kymo.xml
            for size in 16 24 32 48 64 128 256 512; do
              install -Dm644 crates/kymo/assets/png/kymo-$size.png \
                $out/share/icons/hicolor/''${size}x''${size}/apps/kymo.png
            done
            install -Dm644 crates/kymo/assets/kymo.svg $out/share/icons/hicolor/scalable/apps/kymo.svg
          '';

          # After fixup, whose RPATH shrinking would drop it.
          postFixup = ''
            patchelf --add-rpath ${libraryPath pkgs} $out/bin/kymo
          '';

          meta = {
            description = "Viewer for large EEG/MEG recordings";
            homepage = "https://github.com/cbrnr/kymo";
            license = lib.licenses.bsd3;
            mainProgram = "kymo";
            platforms = lib.platforms.linux;
          };
        };

      perSystem =
        pkgs:
        let
          toolchain = with pkgs; [
            cargo
            rustc
            clippy
            rustfmt
          ];
          rustflags = "-C link-arg=-Wl,-rpath,${libraryPath pkgs}";
          release = mkKymo pkgs kymo;

          # As upstream CI: lavapipe instead of the GPU, fixed fonts instead of the system's.
          ciEnv = {
            VK_DRIVER_FILES = "${pkgs.mesa}/share/vulkan/icd.d/lvp_icd.${pkgs.stdenv.hostPlatform.parsed.cpu.name}.json";
            KYMO_REQUIRE_GPU = "1";
            FONTCONFIG_FILE = pkgs.makeFontsConf {
              fontDirectories = with pkgs; [
                noto-fonts
                noto-fonts-color-emoji
              ];
            };
          };

          ci = pkgs.writeShellApplication {
            name = "kymo-ci";
            runtimeInputs = toolchain ++ [ pkgs.stdenv.cc ];
            text = ''
              export RUSTFLAGS="${rustflags}"
              ${lib.concatStrings (lib.mapAttrsToList (k: v: "export ${k}=${v}\n") ciEnv)}
              cargo fmt --all --check
              cargo clippy --workspace --all-targets -- -D warnings
              cargo test --workspace "$@"
            '';
          };

          shell = pkgs.mkShell {
            packages = toolchain ++ [
              pkgs.rust-analyzer
              ci
            ];
            RUST_SRC_PATH = "${pkgs.rustPlatform.rustLibSrc}";
            RUSTFLAGS = rustflags;
          };
        in
        {
          inherit ci;
          packages = {
            kymo = release;
            kymo-nightly = mkKymo pkgs kymo-nightly;
            default = release;
          };
          shells = {
            default = shell;
            test = shell.overrideAttrs ciEnv;
          };
        };
    in
    {
      overlays.default = final: prev: {
        kymo = mkKymo final kymo;
        kymo-nightly = mkKymo final kymo-nightly;
      };
      packages = forAllSystems (pkgs: (perSystem pkgs).packages);
      devShells = forAllSystems (pkgs: (perSystem pkgs).shells);
      apps = forAllSystems (pkgs: {
        default = {
          type = "app";
          program = lib.getExe (perSystem pkgs).packages.default;
          meta.description = "Kymo, the viewer (latest release)";
        };
        ci = {
          type = "app";
          program = lib.getExe (perSystem pkgs).ci;
          meta.description = "CI's checks (fmt, clippy, tests) on lavapipe";
        };
      });
    };
}
