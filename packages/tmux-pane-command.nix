{ writeShellApplication }:

let
  name = "tmux-pane-command";
in
writeShellApplication {
  inherit name;
  text = /* sh */ ''
    main_program=$1
    pid=$2
    while kids=$(pgrep -P "$pid") && [ "$(echo "$kids" | wc -l)" -eq 1 ]; do pid=$kids; done
    comm=$(cat "/proc/$pid/comm" 2>/dev/null || echo "?")
    comm=''${comm#.}
    case $comm in *-wrapp) comm=''${comm%-wrapp};; *-wrapper) comm=''${comm%-wrapper};; esac
    if [ "$comm" = "$main_program" ]; then
      basename "$(readlink "/proc/$pid/cwd" 2>/dev/null || echo "?")"
    else
      echo "$comm"
    fi
  '';
  meta.mainProgram = name;
}
