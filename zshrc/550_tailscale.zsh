# Keep the token in the invoked command's environment, not the parent shell.
tailscale-auth() {
  command swift "${XDG_CONFIG_HOME:-$HOME/.config}/scripts/tailscale-auth.swift" "$@"
}
