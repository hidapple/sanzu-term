{
  description = "iPad SSH client built on libghostty-vt";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixpkgs-unstable";

    # Same Zig distribution mechanism as Ghostty's own flake.
    # Ghostty main (1.3.2-dev) requires Zig 0.16.0 exactly.
    zig-overlay = {
      url = "github:mitchellh/zig-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, zig-overlay }:
    let
      systems = [ "aarch64-darwin" "x86_64-darwin" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems f;
    in
    {
      devShells = forAllSystems (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          # mkShellNoCC: the Nix stdenv's cc/xcrun shims would shadow the real
          # Xcode toolchain and Zig then fails with DarwinSdkNotFound. Zig is a
          # self-contained toolchain; Xcode (xcodebuild, iOS SDK, Metal) must
          # come from /Applications/Xcode.app, not Nix.
          default = pkgs.mkShellNoCC {
            packages = [
              zig-overlay.packages.${system}."0.16.0"
              pkgs.xcodegen
            ];

            shellHook = ''
              unset SDKROOT
              export DEVELOPER_DIR="$(/usr/bin/xcode-select -p)"
            '';
          };
        });
    };
}
