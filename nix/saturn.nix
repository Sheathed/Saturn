{ config, lib, pkgs, ... }:

let
  pname = "saturn";
  # Update version, build, and the AppImage hash when a stable release ships.
  version = "4.1.1";
  build = "101";

  src = pkgs.fetchurl {
    url = "https://github.com/Sheathed/Saturn/releases/download/v${version}/saturn-stable-${version}+${build}-linux.AppImage";
    hash = "sha256-iLRlIMgjSQL4Pjjxkz5Z0Sd4FB6NWSLBywDe9tPwvC4=";
  };

  appimageContents = pkgs.appimageTools.extract {
    inherit pname version src;
  };

  appimage = pkgs.appimageTools.wrapType2 {
    inherit pname version src;
    extraPkgs = pkgs: with pkgs; [
      ayatana-ido
      fontconfig
      gcc.cc.lib
      glib
      libayatana-appindicator
      libayatana-indicator
      libdbusmenu-gtk3
      mpv
      webkitgtk_4_1
    ];
  };

  saturn = pkgs.symlinkJoin {
    name = "${pname}-${version}";
    paths = [
      (pkgs.writeShellScriptBin pname ''
        export XDG_DOWNLOAD_DIR="''${XDG_DOWNLOAD_DIR:-$HOME/Downloads}"
        export XDG_DOCUMENTS_DIR="''${XDG_DOCUMENTS_DIR:-$HOME/Documents}"
        exec ${appimage}/bin/${pname} "$@"
      '')
    ];

    postBuild = ''
      install -Dm644 ${appimageContents}/saturn.png \
        $out/share/icons/hicolor/256x256/apps/saturn.png
      install -d $out/share/applications
      cat > $out/share/applications/saturn.desktop <<'EOF'
      [Desktop Entry]
      Name=Saturn
      GenericName=Music Application
      Comment=Music player
      Exec=saturn %u
      Icon=saturn
      Terminal=false
      Type=Application
      StartupNotify=true
      Categories=AudioVideo;Audio;Player;
      Keywords=Music;Deezer;Player;Audio;Saturn;
      EOF
    '';
  };
in
{
  environment.systemPackages = [ saturn ];
}
