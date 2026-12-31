# Tailscale — private access to polaris from outside the LAN (CGNAT rules out
# port-forwarding). Authenticate once after deploy: `sudo tailscale up`.
{ ... }:
{
  services.tailscale = {
    enable = true;
    # Open the UDP port so peers connect directly instead of via DERP relays.
    openFirewall = true;
    # Keep polaris on its own resolvers (networking.nameservers). With MagicDNS
    # on, tailscaled would otherwise take over /etc/resolv.conf, and polaris runs
    # a Pi-hole, so its DNS shouldn't depend on Tailscale.
    extraSetFlags = [ "--accept-dns=false" ];
  };
}
